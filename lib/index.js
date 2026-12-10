/**
 * dsh-search-out - a desktop search assistant built on the pet shell.
 *
 * Three capabilities, all living on the desktop:
 *   1. click the pet, drag a region, read the translation in a small window
 *   2. double-click the pet, drag a region, type a question, read the answer
 *   3. when DSH asks for approval, the pet raises an alert bubble; clicking it
 *      brings the DSH window back to the front
 *
 * Nothing here talks to the DSH core internals beyond documented services
 * (`llm`, `agentDefaultModel`, `attachments`, `commands`, `session/event`), and
 * the plugin never touches the workspace or the harness source.
 */
import { copyFileSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { asset } from './paths.js'
import { ShellBridge } from './shell.js'
import { captureScreen, cropSelection, scaleForRect } from './capture.js'
import { recognize } from './ocr.js'
import { ask, classifyError, describeRoute, explainError, isTransientError, listCatalogRoutes, rankImageRoutes, resolveRoute, routeImageSupport, translate } from './model.js'
import { focusDshWindow } from './activate.js'
import { cleanupTempDir } from './tmp.js'
import { fileLog, logFilePath } from './log.js'

export const name = 'search-out'
export const inject = []

const DEFAULTS = {
  enabled: true,
  petSize: 192,
  x: null,
  y: null,
  /** Test hook: `{"x":..,"y":..,"w":..,"h":..,"mode":"translate"}` skips the mouse. */
  autoSelect: null,
  /**
   * Input channel for the selected region.
   *   'image' - send the cropped pixels (the default, and the point of the
   *             plugin). If the configured route cannot see pictures, another
   *             image-capable route from the harness catalog is used instead.
   *             OCR only runs when no reachable model accepts an image at all,
   *             or when an image call fails mid-flight.
   *   'auto'  - same as 'image'; kept as an accepted alias
   *   'ocr'   - never send the picture, always send OCR text (text-only setups
   *             that deliberately want the cheap path)
   */
  ocr: 'image',
  /** Window titles tried when raising DSH (comma separated, contains-match). */
  matchTitles: 'DeepSeek Harness,DeepSeek,dsh,DSH',
  /** Opened when no DSH window exists (headless / browser-only setup). */
  webUrl: null,
  /** Run one real model translation at startup and log it (diagnostics). */
  selftest: false,
  /** Abort a stuck model call instead of waiting forever. */
  modelTimeoutMs: 120000,
  /** How long a region selection may stay open (must stay below busyStaleMs). */
  selectTimeoutMs: 180000,
  /**
   * Extra `provider/model` routes tried, in order, when the primary one is rate
   * limited, unreachable or refuses the picture. Accepts an array or a comma
   * separated string. Empty by default: the harness default model is always the
   * last fallback anyway (see `fallbackToDefault`).
   */
  fallbackRoutes: [],
  /** Append the DSH default model as the last fallback route. */
  fallbackToDefault: true,
  /** Persist the crop that was sent and preview answers in the log (`/searchout debug on`). */
  debug: false,
  /**
   * When the configured route is text-only, use the first fallback route that
   * can actually see the picture instead of forcing every translation through
   * Windows OCR. Off means "never switch models behind my back".
   */
  preferVisionRoute: true,
}

/** Normalize the `ocr` option (and its aliases) to 'auto' | 'image' | 'ocr'. */
export function normalizeOcrMode(value) {
  const mode = String(value ?? 'auto').trim().toLowerCase()
  if (mode === 'image' || mode === 'off' || mode === 'screenshot' || mode === 'img') return 'image'
  if (mode === 'ocr' || mode === 'always' || mode === 'text') return 'ocr'
  return 'auto'
}

const OCR_MODE_LABEL = {
  auto: '截图直送（等价于 image）',
  image: '截图直送（当前模型不支持图片时，自动换到能看图的模型）',
  ocr: '只发 OCR 文字（从不发图）',
}

const POSITION_FILE = join(homedir(), '.dsh', 'search-out', 'position.json')
const USER_CONFIG_FILE = join(homedir(), '.dsh', 'search-out', 'config.json')

/**
 * Opt-in evidence directory for `/searchout debug on`.
 *
 * "The model could not read my selection" was unanswerable from the outside: the
 * log records only the crop's dimensions, never the pixels, and never what the
 * model said back - deliberately, because both are screen content. That is the
 * right default and the wrong debugging tool. This switch turns the evidence on
 * for one session, keeps the newest 20 crops, and writes answer previews to the
 * log, so "is the picture bad or is the model bad" becomes a look instead of a
 * guess.
 */
const DEBUG_DIR = join(homedir(), '.dsh', 'search-out', 'debug')
const DEBUG_KEEP = 20

function pruneDebugDir() {
  try {
    const entries = readdirSync(DEBUG_DIR)
      .map((name) => ({ name, mtime: statSync(join(DEBUG_DIR, name)).mtimeMs }))
      .sort((a, b) => b.mtime - a.mtime)
    for (const entry of entries.slice(DEBUG_KEEP)) {
      try {
        rmSync(join(DEBUG_DIR, entry.name), { force: true })
      } catch { }
    }
  } catch { }
}

/** Persist the exact PNG that is about to be sent to the model. */
function saveDebugCrop(sourcePath, label) {
  try {
    mkdirSync(DEBUG_DIR, { recursive: true })
    const stamp = new Date().toISOString().replace(/[:]/g, '-').slice(0, 19)
    const target = join(DEBUG_DIR, `${stamp}-${label}.png`)
    copyFileSync(sourcePath, target)
    pruneDebugDir()
    return target
  } catch (error) {
    fileLog('debug: could not save the crop: ' + (error?.message ?? String(error)))
    return null
  }
}

/**
 * Optional user config, read at apply time.
 *
 * The bundle patch in the profile is not always editable (profiles can be
 * application-managed), so this file is the escape hatch for "use this route /
 * this input channel" without touching the harness. It wins over the plugin
 * config on purpose: it is the more deliberate of the two.
 */
function loadUserConfig() {
  try {
    const raw = JSON.parse(readFileSync(USER_CONFIG_FILE, 'utf8'))
    if (raw && typeof raw === 'object' && !Array.isArray(raw)) return raw
  } catch { }
  return null
}

function loadPosition() {
  try {
    const raw = JSON.parse(readFileSync(POSITION_FILE, 'utf8'))
    if (Number.isFinite(raw.x) && Number.isFinite(raw.y)) return { x: raw.x, y: raw.y }
  } catch { }
  return null
}

function savePosition(position) {
  try {
    mkdirSync(join(homedir(), '.dsh', 'search-out'), { recursive: true })
    writeFileSync(POSITION_FILE, JSON.stringify(position))
  } catch { }
}

export function apply(ctx, rawConfig = {}) {
  const userConfig = loadUserConfig()
  const config = { ...DEFAULTS, ...(rawConfig ?? {}), ...(userConfig ?? {}) }
  const log = ctx.logger('search-out')
  fileLog('apply start (log: ' + logFilePath() + ')')
  // one line that identifies the loaded build: "did the reload really happen"
  // was unanswerable from the log before
  fileLog('build 0.2.5 - input channel ' + normalizeOcrMode(config.ocr) + ' (screenshot is the payload)')
  if (userConfig) fileLog('user config: ' + JSON.stringify(userConfig))

  if (config.enabled === false) {
    log.info('disabled by config; not starting')
    return
  }

  ctx.effect(() => {
    fileLog('effect start')
    let disposed = false
    let shell = null
    let starting = null
    let busy = false
    let busySince = 0
    let flowSeq = 0
    let flowCleanup = null
    let selecting = false
    let alert = null
    let ocrMode = normalizeOcrMode(config.ocr)
    /** 'image' | 'ocr' | 'none' - which channel the last flow actually used. */
    let lastInput = 'none'
    /** `/searchout debug on` - persist the crop sent and preview the answer. */
    let debugCapture = config.debug === true
    /** Runtime route override via /searchout model (config provider/model also wins). */
    let routeOverride = config.provider && config.model ? { provider: config.provider, model: config.model } : null
    const currentRoute = () => routeOverride ?? resolveRoute(ctx, config)

    /**
     * Routes to try, best first: the one the flow picked, then `fallbackRoutes`,
     * then the harness default model.
     *
     * A rate-limited upstream used to end the whole flow with a five-second
     * bubble: the user框选了半天, the model refused, and nothing came back that
     * explained why. Walking this list turns that into an answer from a route
     * that still has quota.
     */
    function routeCandidates(primary) {
      const out = []
      const push = (candidate) => {
        const provider = String(candidate?.provider ?? '').trim()
        const model = String(candidate?.model ?? '').trim()
        if (!provider || !model) return
        if (out.some((entry) => entry.provider === provider && entry.model === model)) return
        out.push({ provider, model })
      }
      push(primary)
      const configured = config.fallbackRoutes
      const list = typeof configured === 'string' ? configured.split(',') : (Array.isArray(configured) ? configured : [])
      for (const entry of list) {
        const spec = String(entry ?? '').trim()
        if (!spec) continue
        const [provider, model] = spec.split('/').map((part) => part.trim())
        push({ provider, model })
      }
      if (config.fallbackToDefault !== false) {
        // the default selection is a different route whenever provider/model are
        // pinned in the config, which is exactly the case that needs a fallback
        try {
          push(resolveRoute(ctx, {}))
        } catch { }
      }
      return out
    }

    const disposers = []

    /**
     * Say it once when the channel or the route had to change.
     *
     * Repeating it on every translation is noise; never saying it means a model
     * switch the user did not ask for leaves no trace outside the log. The note
     * also goes into the result footer, so it stays readable after the bubble
     * is gone.
     */
    let lastChannelNote = ''
    function announceChannel(note, tone) {
      if (!note || note === lastChannelNote) return
      lastChannelNote = note
      shell?.bubble(note, { tone: tone ?? 'info', timeoutMs: 4000 })
    }

    /**
     * The first route that the catalog AND the adapter both agree can take a
     * picture.
     *
     * `listModels` is advisory: an adapter can advertise an `image` modality and
     * still refuse the attachment at dispatch time, which would burn a call and
     * then degrade to OCR anyway. So every ranked candidate is confirmed through
     * `prepareCall` (cached per route) before it is adopted.
     */
    async function findVisionRoute(primary, timeoutMs) {
      const budget = Math.min(timeoutMs, 20000)
      let ranked = []
      try {
        ranked = await rankImageRoutes(ctx, routeCandidates(primary), AbortSignal.timeout(budget))
      } catch (error) {
        fileLog('flow: vision route lookup failed: ' + (error?.message ?? String(error)))
        return null
      }
      for (const candidate of ranked) {
        const confirmed = await routeImageSupport(ctx, candidate, AbortSignal.timeout(budget)).catch(() => 'unknown')
        if (confirmed !== 'no') {
          if (confirmed === 'unknown') {
            fileLog('flow: ' + candidate.provider + '/' + candidate.model + ' declares no modalities; trying it for the screenshot anyway')
          }
          return candidate
        }
        fileLog('flow: catalog lists ' + candidate.provider + '/' + candidate.model + ' as image-capable but the adapter disagrees; trying the next one')
      }
      return null
    }

    // ---------------------------------------------------------------- shell
    async function ensureShell() {
      if (shell?.isReady) return shell
      if (starting) return starting
      starting = (async () => {
        fileLog('shell starting')
        const position = loadPosition()
        // Position is clamped inside the shell, which is the only side that knows
        // the real physical desktop bounds.
        const bridge = new ShellBridge({
          sprite: asset('pet', 'pet.png'),
          x: config.x ?? position?.x ?? 1200,
          y: config.y ?? position?.y ?? 700,
          size: config.petSize,
          logger: log,
        })
        bridge.on((event) => {
          if (event.evt === 'drag') savePosition({ x: event.x, y: event.y })
          if (event.evt === 'click' || event.evt === 'bubble-click') onPetClick()
          if (event.evt === 'doubleclick') void onPetDoubleClick()
          if (event.evt === 'menu') void onMenu(event.id)
          if (event.evt === 'closed') log.info('shell closed by the user')
          if (event.evt === 'shell-exit') {
            shell = null
            starting = null
          }
        })
        try {
          await bridge.start()
        } catch (error) {
          fileLog('shell start failed: ' + (error?.message ?? String(error)))
          throw error
        }
        if (disposed) {
          // the effect was disposed while the window was still starting: never leak it
          await bridge.stop().catch(() => { })
          throw new Error('plugin disposed while the shell was starting')
        }
        fileLog('shell ready')
        shell = bridge
        return bridge
      })().finally(() => {
        starting = null
      })
      return starting
    }

    // --------------------------------------------------------------- flows
    // Must stay above the longest legitimate wait (an open region selection),
    // or the recovery path dismisses a selector the user is still dragging on
    // and the flow reports a timeout instead of a cancellation.
    const BUSY_STALE_MS = Math.max(200 * 1000, (config.selectTimeoutMs ?? 180000) + 20000)

    async function runFlow(kind) {
      // a second click while a selection is open must never start a parallel flow:
      // both would await the same event stream and the real confirm would be lost
      if (selecting) {
        fileLog('flow refused: a selection is already open')
        // silent refusal looked like a dead pet: the overlay is up on another
        // monitor or behind a window and the click appears to do nothing
        shell?.bubble('已经在框选了，请先完成或按 Esc 取消', { tone: 'busy', timeoutMs: 2000 })
        return { kind: 'error', text: 'selecting' }
      }
      if (busy) {
        const age = Date.now() - busySince
        if (age < BUSY_STALE_MS) {
          // Logged: a silently swallowed click is indistinguishable from a dead
          // pet, and this guard is the one early return that used to leave no
          // trace in boot.log at all.
          fileLog('flow refused: busy for ' + Math.round(age / 1000) + 's (stale after ' + Math.round(BUSY_STALE_MS / 1000) + 's)')
          shell?.bubble('上一个请求还在处理中…', { tone: 'busy', timeoutMs: 1500 })
          return { kind: 'error', text: 'busy' }
        }
        // the previous flow is wedged (a window closed without reporting back): recover
        fileLog('busy for ' + Math.round(age / 1000) + 's, recovering')
        shell?.dismiss()
        busy = false
      }
      busy = true
      busySince = Date.now()
      const myFlow = (flowSeq += 1)
      const mode = kind === 'ask' ? 'ask' : 'translate'
      // Declared outside the try so the catch block can say which mode and which
      // route actually failed: the user can pick 提问 on the selector even after
      // a single click started a translate flow, and a fallback route may have
      // taken over before the failure.
      let failureMode = mode
      let failureRoute = null
      try {
        const bridge = await ensureShell()
        bridge.bubble('拖动选择区域，松开后选「翻译」或「提问」', { tone: 'busy', timeoutMs: 4000 })

        let route = currentRoute()
        // Compared by string, never by reference: `routeCandidates()` builds fresh
        // objects, so `usedRoute === route` was false on every single flow and the
        // log claimed "via fallback route" even when the primary route answered.
        const initialRouteKey = routeKey(route)
        const timeoutMs = config.modelTimeoutMs ?? 120000

        // ---------------------------------------------------- input channel
        // The selected region is sent to the model AS A PICTURE. That is the
        // whole point of the plugin: Windows OCR needs ~20px of glyph height and
        // real UI type is 12-15px, so the text detour yields one or two garbage
        // characters and the model faithfully "translates" them into nonsense.
        // OCR is a last resort, never the plan.
        //
        // When the configured route declares no `image` modality, DSH swaps the
        // picture for a placeholder string before dispatch - so instead of
        // degrading to OCR, ask the harness catalog for a route that can see.
        let useImage = ocrMode !== 'ocr'
        let channelNote = ''
        if (useImage) {
          const support = await routeImageSupport(ctx, route, AbortSignal.timeout(Math.min(timeoutMs, 20000)))
          if (support === 'no') {
            const vision = config.preferVisionRoute === false ? null : await findVisionRoute(route, timeoutMs)
            if (vision) {
              channelNote = route.provider + '/' + route.model + ' 不支持图片 → 改用 ' + vision.provider + '/' + vision.model + ' 截图直送'
              fileLog('flow: ' + route.provider + '/' + route.model + ' is text-only; sending the screenshot to ' + vision.provider + '/' + vision.model + ' instead')
              route = vision
              announceChannel(channelNote, 'info')
            } else {
              useImage = false
              channelNote = '没有任何可用模型支持图片输入，本次退回 OCR 文本'
              fileLog('flow: no image-capable route in the catalog; degrading to OCR text')
              announceChannel(channelNote, 'alert')
            }
          } else {
            fileLog('flow: image support = ' + support + ' (' + route.provider + '/' + route.model + ') -> screenshot')
          }
        } else {
          channelNote = '配置为只发 OCR 文字（ocr: "ocr"）'
          fileLog('flow: text-only channel forced by config (ocr=' + ocrMode + ')')
        }

        fileLog('flow: capture')
        const shot = await captureScreen()
        fileLog('flow: captured ' + shot.rect.w + 'x' + shot.rect.h)
        if (disposed) return { kind: 'error', text: 'disposed' }

        selecting = true
        const choice = await bridge.select({
          image: shot.path,
          screen: shot.rect,
          auto: config.autoSelect ?? undefined,
        }, {
          timeoutMs: config.selectTimeoutMs ?? 180000,
          // The overlay stays open on the same request id, so the user just
          // redraws. Without this hint a too-small drag looked like the selector
          // had frozen - and the old code re-issued the whole request, whose
          // window teardown then cancelled the flow behind the user's back.
          onTooSmall: (event) => {
            // Logged, not just bubbled: a too-small drag used to leave no trace
            // anywhere, so "I selected something and nothing happened" was
            // impossible to tell apart from a wedged flow.
            fileLog('flow: selection too small (' + (event?.w ?? '?') + 'x' + (event?.h ?? '?') + '), overlay stays open for a redraw')
            bridge.bubble('选区太小（' + (event?.w ?? '?') + 'x' + (event?.h ?? '?') + '），请重新框选', { tone: 'alert', timeoutMs: 2500 })
          },
        })
        selecting = false
        if (disposed) return { kind: 'error', text: 'disposed' }
        if (!choice) {
          bridge.clearBubble()
          bridge.setState(alert ? 'alert' : 'idle')
          fileLog('flow: selection cancelled')
          return { kind: 'success', text: 'cancelled' }
        }

        const finalMode = config.autoSelect?.mode ? mode : choice.mode
        failureMode = finalMode
        bridge.bubble('读取区域…', { tone: 'busy' })
        fileLog('flow: crop rect=' + JSON.stringify(choice.rect))
        const crop = await cropSelection(shot, choice.rect, shot.rect, { upscale: !useImage })
        // Both numbers matter: `rect` is what the user dragged, `cropped` is what
        // the model actually receives. A small selection enlarged from 64x20 to
        // 256x80 is the difference between a readable answer and noise.
        fileLog(
          'flow: cropped ' + crop.width + 'x' + crop.height +
          ' from ' + choice.rect.w + 'x' + choice.rect.h +
          ' (scale ' + crop.scale + 'x, ' + crop.filter + ', ' + (useImage ? 'screenshot' : 'ocr') + ' path)',
        )
        if (debugCapture) {
          const saved = saveDebugCrop(crop.path, crop.width + 'x' + crop.height + '-s' + crop.scale + 'x-' + crop.filter)
          fileLog('debug: crop the model will receive -> ' + (saved ?? 'could not be saved'))
        }

        let ocrText = ''
        let ocr = { text: '', engine: 'none' }
        // The image path crops at 1x; a degraded text channel needs the upscale,
        // so it gets its own crop instead of mutating the one the model may see.
        let ocrCrop = crop

        if (useImage) {
          fileLog('flow: ocr skipped (screenshot only)')
        } else {
          bridge.bubble('识别文字…', { tone: 'busy' })
          ocr = await recognize(crop.path, { logger: log })
          ocrText = String(ocr.text ?? '')
          fileLog('flow: ocr ' + (ocrText ? ocrText.length + ' chars' : 'empty') + ' (scale ' + crop.scale + 'x)' + (ocr.error ? ' error=' + ocr.error : ''))
          // Windows OCR needs roughly 20px of glyph height. A small selection at
          // the automatic scale often yields one or two garbage characters, which
          // the model then faithfully "translates" into nonsense: the user gets a
          // result window saying 搜索未知 and reports "翻译不出结果". One step up
          // is cheap and recovers a surprising number of those.
          if (ocrText.trim().length < 4 && crop.scale < 4 && choice.rect.w * choice.rect.h <= 400 * 200) {
            const bigger = await cropSelection(shot, choice.rect, shot.rect, { scale: crop.scale + 1 })
            const retry = await recognize(bigger.path, { logger: log })
            const retryText = String(retry.text ?? '')
            fileLog('flow: ocr retry at ' + bigger.scale + 'x -> ' + (retryText ? retryText.length + ' chars' : 'empty'))
            if (retryText.trim().length > ocrText.trim().length) {
              ocrCrop = bigger
              ocr = retry
              ocrText = retryText
            }
          }
        }
        lastInput = useImage ? 'image' : 'ocr'

        /** OCR text for a degraded channel, re-cropping if the screenshot path used a smaller scale. */
        const ensureOcrText = async () => {
          if (ocrText.trim() !== '') return ocrText
          bridge.bubble('识别文字…', { tone: 'busy' })
          // The screenshot path now enlarges small crops on its own rules, so
          // compare against what we already have instead of assuming it was 1x.
          if (scaleForRect(choice.rect) > ocrCrop.scale) {
            ocrCrop = await cropSelection(shot, choice.rect, shot.rect, { upscale: true })
            fileLog('flow: re-cropped for ocr ' + ocrCrop.width + 'x' + ocrCrop.height + ' (scale ' + ocrCrop.scale + 'x)')
          }
          ocr = await recognize(ocrCrop.path, { logger: log })
          ocrText = String(ocr.text ?? '')
          lastInput = 'ocr'
          fileLog('flow: ocr fallback ' + (ocrText ? ocrText.length + ' chars' : 'empty') + (ocr.error ? ' error=' + ocr.error : ''))
          if (debugCapture) {
            const saved = saveDebugCrop(ocrCrop.path, ocrCrop.width + 'x' + ocrCrop.height + '-ocr')
            fileLog('debug: crop OCR read -> ' + (saved ?? 'could not be saved'))
            fileLog('debug: ocr text: ' + shorten(ocrText, 200))
          }
          return ocrText
        }

        let question = null
        if (finalMode === 'ask') {
          question = await bridge.prompt({
            title: '对选中区域提问',
            placeholder: ocrText ? '例如：这段报错是什么意思？' : '例如：图里这个按钮是做什么的？',
          })
          if (!question) {
            bridge.clearBubble()
            bridge.setState(alert ? 'alert' : 'idle')
            fileLog('flow: question cancelled')
            return { kind: 'success', text: 'cancelled' }
          }
          fileLog('flow: question ' + question.length + ' chars')
        }

        // ---------------------------------------------------------- model call
        // Progress bubble: the call can take several seconds, and a static
        // "提问中…" looked frozen. Count the seconds so the wait is legible.
        const startedAt = Date.now()
        const deadline = startedAt + timeoutMs
        const remaining = () => Math.max(15000, deadline - Date.now())
        const progressTimer = setInterval(() => {
          const secs = Math.round((Date.now() - startedAt) / 1000)
          bridge.bubble((finalMode === 'ask' ? '提问中… ' : '翻译中… ') + secs + 's', { tone: 'busy' })
        }, 1000)
        progressTimer.unref?.()
        flowCleanup = () => clearInterval(progressTimer)
        bridge.bubble(finalMode === 'ask' ? '提问中… 0s' : '翻译中… 0s', { tone: 'busy' })
        const started = Date.now()

        const callOnce = (candidate, wantImage, signal) => {
          const shared = {
            text: ocrText,
            imagePath: wantImage ? crop.path : null,
            route: candidate,
            signal,
            logger: log,
            preferImage: wantImage,
          }
          return finalMode === 'ask'
            ? ask(ctx, { ...shared, question })
            : translate(ctx, { ...shared, rect: choice.rect })
        }

        // Route x channel walk. The configured channel on the configured route
        // goes first, then the other channel on the same route, then every
        // fallback route with its own probed channel. Each failure is classified:
        // a quota or upstream error moves on, an abort or a genuine misuse stops.
        // Before this, one 429 from the primary route ended the flow with a
        // five-second bubble and the user never saw a translation at all.
        const candidates = routeCandidates(route)
        let outcome = null
        let lastError = null
        let usedRoute = route
        let usedImage = useImage
        failureRoute = route

        walk: for (let index = 0; index < candidates.length; index++) {
          const candidate = candidates[index]
          failureRoute = candidate
          let wantImage
          if (index === 0) {
            wantImage = useImage
          } else if (ocrMode === 'image') {
            wantImage = true
          } else if (ocrMode === 'ocr') {
            wantImage = false
          } else {
            const support = await routeImageSupport(ctx, candidate, AbortSignal.timeout(Math.min(20000, remaining()))).catch(() => 'unknown')
            wantImage = support !== 'no'
            fileLog('flow: fallback route ' + candidate.provider + '/' + candidate.model + ' image=' + support)
          }
          for (let flip = 0; flip < 2; flip++) {
            const channel = flip === 0 ? wantImage : !wantImage
            if (Date.now() >= deadline) break walk
            if (!channel) {
              // the text channel is worthless without text
              await ensureOcrText().catch((error) => fileLog('flow: ocr for the text channel failed: ' + shorten(error?.message ?? String(error))))
              if (ocrText.trim() === '') continue
            }
            fileLog(
              'flow: model call (' + finalMode + ', ' + candidate.provider + '/' + candidate.model + ', ' +
              (channel ? 'image' : 'ocr text') + (flip ? ', degraded channel' : '') + (index ? ', fallback route' : '') + ')',
            )
            try {
              outcome = await callOnce(candidate, channel, AbortSignal.timeout(remaining()))
              usedRoute = candidate
              usedImage = channel
              break walk
            } catch (error) {
              lastError = error
              const errorKind = classifyError(error)
              fileLog('flow: call failed (' + errorKind + '): ' + shorten(error?.message ?? String(error), 220))
              // our own budget is gone, or the run was aborted: another route
              // would only delay the same failure
              if (errorKind === 'aborted' || disposed || Date.now() >= deadline) break walk
              // A failure on the image channel always earns the text-channel retry
              // on the same route, whatever the error looked like: an unsupported
              // modality, a provider that 400s on a small picture, an attachment
              // the store refused. Skipping that degrade turned "this model would
              // not take the crop" into "no result at all".
              const degradeAvailable = channel && flip === 0
              if (!degradeAvailable && errorKind !== 'image-unsupported' && !isTransientError(error)) break walk
              if (index === candidates.length - 1 && flip === 1) break walk
              bridge.bubble(
                errorKind === 'rate-limit' ? '当前模型被限流，换备用模型…'
                  : degradeAvailable ? '图片没被接受，改用文字识别重试…'
                    : '重试中…',
                { tone: 'busy' },
              )
            }
          }
        }
        if (!outcome) throw lastError ?? new Error('模型没有返回结果')
        failureRoute = usedRoute
        if (debugCapture) {
          if (question) fileLog('debug: question: ' + shorten(question, 200))
          fileLog('debug: answer (' + outcome.text.length + ' chars): ' + shorten(outcome.text, 200))
          fileLog('debug: route=' + routeKey(usedRoute) + ' channel=' + (usedImage ? 'image' : 'ocr') + ' sentImage=' + (usedImage ? crop.width + 'x' + crop.height : 'n/a'))
        }

        const elapsed = ((Date.now() - started) / 1000).toFixed(1)
        fileLog(
          'flow: done in ' + elapsed + 's, ' + outcome.text.length + ' chars' +
          (outcome.finish?.kind ? ', finish=' + outcome.finish.kind : '') +
          (outcome.reasoningChars ? ', reasoning=' + outcome.reasoningChars : '') +
          (outcome.retried ? ', retried-empty-answer' : '') +
          (routeKey(usedRoute) === initialRouteKey ? '' : ', via fallback route ' + routeKey(usedRoute) + ' (wanted ' + initialRouteKey + ')'),
        )
        const meta = [
          `${outcome.model.provider} / ${outcome.model.model}`,
          outcome.usedImage ? `截图直送 ${crop.width}x${crop.height}` : 'OCR 文本（降级）',
          ocr.engine && ocr.engine !== 'none' ? `OCR ${ocr.engine}` : null,
          `${elapsed}s`,
        ].filter(Boolean).join(' · ')
        // A degraded answer explains itself at the top; a screenshot-direct
        // answer stays clean, because the footer already names the route.
        const body = outcome.usedImage || !channelNote ? outcome.text : channelNote + '\n\n' + outcome.text

        bridge.clearBubble()
        bridge.setState(alert ? 'alert' : 'idle')
        bridge.showResult({
          title: finalMode === 'ask' ? '问答结果' : '翻译结果',
          text: body,
          meta,
        })
        return { kind: 'success', text: outcome.text }
      } catch (error) {
        const errorKind = classifyError(error)
        const raw = String(error?.message ?? error ?? '')
        // `split('\n')`, not `split('\\n')`: the escaped form never matched a real
        // stack line, so every failure wrote the entire multi-line stack into one
        // 2000-char-clipped log line and hid the actual message.
        fileLog(
          'flow failed (' + failureMode + ') [' + errorKind + ']: ' + raw + ' | ' +
          (error?.stack ?? '').split('\n').slice(1, 4).map((line) => line.trim()).join(' / '),
        )
        log.warn('%s flow failed (%s): %s', failureMode, errorKind, raw)
        shell?.setState(alert ? 'alert' : 'idle')

        // A cancellation or a disposed plugin is not something the user needs to
        // read about. Everything else goes into the same window the answer would
        // have arrived in: a five-second bubble was the entire feedback for a
        // rate-limited upstream, which is indistinguishable from "翻译不出来".
        if (disposed || /cancelled|取消|stopped|disposed/i.test(raw)) {
          shell?.clearBubble()
          return { kind: 'error', text: raw }
        }
        const explained = explainError(error, failureRoute)
        shell?.bubble(explained.summary, { tone: 'alert', timeoutMs: 5000 })
        shell?.showResult({
          title: failureMode === 'ask' ? '提问失败' : '翻译失败',
          text: [
            explained.summary,
            '',
            explained.hint,
            '',
            '原始错误：' + shorten(raw, 500),
          ].join('\n'),
          meta: '日志：' + logFilePath(),
        })
        return { kind: 'error', text: raw }
      } finally {
        if (typeof flowCleanup === 'function') { try { flowCleanup() } catch { } flowCleanup = null }
        // only the newest flow owns the busy flag (a recovered old flow must not clear it)
        if (myFlow === flowSeq) {
          busy = false
          busySince = 0
        }
        selecting = false
      }
    }

    async function onPetClick() {
      if (alert) {
        const url = config.webUrl ?? webUiUrl()
        const result = await focusDshWindow({ match: config.matchTitles, url: url ?? undefined, logger: log })
        if (result.ok) {
          shell?.bubble('已切换到 DSH', { tone: 'info', timeoutMs: 1500 })
        } else if (result.openedUrl) {
          shell?.bubble('已打开 DSH 网页', { tone: 'info', timeoutMs: 2000 })
        } else {
          shell?.bubble('没找到 DSH 窗口', { tone: 'alert', timeoutMs: 2500 })
        }
        return
      }
      await runFlow('translate')
    }

    async function onPetDoubleClick() {
      if (alert) {
        await onPetClick()
        return
      }
      await runFlow('ask')
    }

    async function onMenu(id) {
      if (id === 'translate') return void (await runFlow('translate'))
      if (id === 'ask') return void (await runFlow('ask'))
      if (id === 'settings') return void showSettings()
      if (id === 'close') {
        shell?.bubble('桌宠已关闭；在 DSH 里执行 /searchout 可以重新唤起', { tone: 'info', timeoutMs: 2500 })
        await shell?.stop()
        shell = null
        return
      }
    }

    function showSettings() {
      let route = null
      try {
        route = currentRoute()
      } catch { }
      const rest = route ? routeCandidates(route).slice(1).map((entry) => `${entry.provider}/${entry.model}`) : []
      const lines = [
        `模型：${route ? `${route.provider} / ${route.model}` : '未配置（使用 DSH 默认模型）'}`,
        `备用：${rest.length > 0 ? rest.join('、') : '无（限流/故障时不会自动换模型）'}`,
        `输入：${OCR_MODE_LABEL[ocrMode]}`,
        ocrMode === 'ocr' ? '' : `看图：${config.preferVisionRoute === false ? '只用当前模型（它不支持图片时才退回 OCR）' : '当前模型不支持图片时，自动改用模型目录里能看图的模型'}`,
        `OCR 引擎（仅降级时用）：${process.env.DSH_SEARCH_OUT_OCR_CMD ? '外部命令' : 'Windows 系统 OCR'}`,
        `引用：${config.autoSelect ? '测试自动框选' : '鼠标框选'}`,
        `上次：${lastInput === 'image' ? '截图直送' : lastInput === 'ocr' ? 'OCR 文本（降级）' : '—'}`,
        `调试抓取：${debugCapture ? '开（裁剪图存到 ~/.dsh/search-out/debug）' : '关（/searchout debug on 开启）'}`,
        '左键单击 = 翻译　双击 = 提问　右键 = 菜单',
        '/searchout models 列出所有能看图的模型',
      ].filter(Boolean)
      shell?.showResult({ title: '搜索助手设置', text: lines.join('\n'), meta: '只读概览；详细配置见 README' })
    }

    function webUiUrl() {
      try {
        const server = ctx.get('webServer')
        if (server && Number.isInteger(server.port) && server.port > 0) return `http://127.0.0.1:${server.port}`
      } catch { }
      return null
    }

    /** One real model round-trip, used by /searchout selftest and selftest: true. */
    async function runSelftest(showWindow) {
      const sample = 'The quick brown fox jumps over the lazy dog.'
      try {
        const route = currentRoute()
        const started = Date.now()
        const outcome = await translate(ctx, { text: sample, route, logger: log })
        const elapsed = ((Date.now() - started) / 1000).toFixed(1)
        fileLog('flow: done in ' + elapsed + 's, ' + outcome.text.length + ' chars')
        fileLog(
          'selftest ok in ' + elapsed + 's: ' + outcome.text.replace(/\s+/g, ' ').slice(0, 120) +
          ' | finish=' + (outcome.finish?.kind ?? 'n/a') +
          ' reasoning=' + (outcome.reasoningChars ?? 0) +
          ' chunks=' + (outcome.chunkTypes ?? 'n/a') +
          (outcome.retried ? ' retried' : ''),
        )
        if (showWindow !== false) {
          shell?.showResult({
            title: '模型自检',
            text: outcome.text,
            meta: outcome.model.provider + ' / ' + outcome.model.model + ' · ' + elapsed + 's',
          })
        }
        return { kind: 'success', text: outcome.text }
      } catch (error) {
        fileLog('selftest failed: ' + (error?.message ?? String(error)))
        if (showWindow !== false) shell?.bubble(shorten(error?.message ?? String(error)), { tone: 'alert', timeoutMs: 6000 })
        return { kind: 'error', text: error?.message ?? String(error) }
      }
    }

    // ------------------------------------------------------------- approval
    function onApprovalAsked(session, data) {
      const toolName = typeof data?.toolName === 'string' ? data.toolName : '工具'
      alert = { id: data?.id, toolName, sessionId: session?.id ?? session?.sessionId ?? null }
      fileLog('approval asked: ' + toolName)
      log.info('approval requested by %s', toolName)
      if (selecting) {
        // never interrupt an in-progress selection: bubble only
        shell?.bubble('DSH 需要你授权（框选完成后处理）', { tone: 'alert', timeoutMs: 6000 })
        return
      }
      shell?.setState('alert')
      shell?.bubble('DSH 需要你授权', { tone: 'alert' })
      shell?.bubbleClickable(true)
    }

    function onApprovalDecided() {
      if (!alert) return
      alert = null
      shell?.bubbleClickable(false)
      shell?.clearBubble()
      shell?.setState(busy ? 'busy' : 'idle')
    }

    function clearAlertFor(toolName) {
      if (!alert) return
      if (toolName && alert.toolName && toolName !== alert.toolName) return
      onApprovalDecided()
    }

    // ------------------------------------------------------------- wiring
    if (typeof ctx.on === 'function') {
      disposers.push(
        ctx.on('session/event', (session, event) => {
          const type = event?.type
          if (type === 'approval/asked') onApprovalAsked(session, event.data)
          else if (type === 'approval/decided') onApprovalDecided()
          else if (type === 'tool/call' && event.data?.name) clearAlertFor(event.data.name)
        }, { global: true }),
      )
    }

    const commandService = ctx.get('commands')
    if (commandService && typeof commandService.register === 'function') {
      disposers.push(
        commandService.register({
          name: 'searchout',
          description: '桌面搜索助手：翻译框选区域 / 截图提问 / 模拟授权提醒（Debug）',
          input: { hint: 'translate | ask | ocr image|auto|ocr | model provider/model | models | routes | debug on|off | selftest | approval | approval-done | status | settings | reset | hide' },
          handler: async (invocation) => {
            const raw = String(invocation?.rawInput ?? '').trim()
            const arg = raw.toLowerCase()
            if (arg === 'ask') return runFlow('ask')
            if (arg === 'translate' || arg === '') return runFlow('translate')
            if (arg === 'status') {
              let routeText = 'unset'
              let fallbackText = 'none'
              try {
                const r = currentRoute()
                routeText = `${r.provider}/${r.model}`
                const rest = routeCandidates(r).slice(1).map((entry) => `${entry.provider}/${entry.model}`)
                fallbackText = rest.length > 0 ? rest.join(',') : 'none'
              } catch { }
              return {
                kind: 'success',
                text: `shell=${shell?.isReady ? 'ready' : 'stopped'} busy=${busy} alert=${alert ? alert.toolName : 'none'} ocr=${ocrMode} input=${lastInput} model=${routeText} fallback=${fallbackText} debug=${debugCapture ? 'on' : 'off'}`,
              }
            }
            if (arg === 'routes') {
              let primary = null
              try {
                primary = currentRoute()
              } catch { }
              const list = routeCandidates(primary)
              const catalog = await listCatalogRoutes(ctx, AbortSignal.timeout(20000)).catch(() => [])
              const supportOf = (entry) => {
                const hit = catalog.find((m) => m.provider === entry.provider && m.model === entry.model)
                return hit ? (hit.image === true ? '能看图' : hit.image === false ? '纯文本' : '未声明') : '不在目录里'
              }
              const lines = list.map((entry, index) =>
                `${index + 1}. ${entry.provider}/${entry.model} — ${supportOf(entry)}${index === 0 ? '（当前）' : ''}`)
              return {
                kind: 'success',
                text: lines.length > 0
                  ? '按顺序尝试的模型路由：\n' + lines.join('\n') +
                    '\n\n纯文本路由会被自动跳过，改用目录里第一个能看图的模型（preferVisionRoute: false 可关闭）。' +
                    '\n/searchout models 列出全部可用模型。'
                  : '没有可用路由：请在 DSH 里选择默认模型，或执行 /searchout model <provider>/<model>。',
              }
            }
            if (arg === 'models') {
              const catalog = await listCatalogRoutes(ctx, AbortSignal.timeout(30000)).catch(() => [])
              if (catalog.length === 0) {
                return {
                  kind: 'error',
                  text: '没有拿到模型目录：当前 llm 服务未提供 listProviders/listModels。\n' +
                    '用 /searchout model <provider>/<model> 手动指定一个支持图片的模型，' +
                    '或在 fallbackRoutes 里列出候选。',
                }
              }
              const vision = catalog.filter((entry) => entry.image === true)
              const rest = catalog.filter((entry) => entry.image !== true)
              let current = 'unset'
              try {
                const r = currentRoute()
                current = `${r.provider}/${r.model}`
              } catch { }
              const lines = [
                `当前路由：${current}　输入通道：${ocrMode}`,
                `目录共 ${catalog.length} 个模型，其中 ${vision.length} 个支持图片输入。`,
                '',
                '✅ 支持图片（框选区域可截图直送）：',
                ...(vision.length > 0 ? vision.slice(0, 40).map((entry) => `   ${entry.provider}/${entry.model}`) : ['   （没有）']),
              ]
              if (rest.length > 0) {
                lines.push('', `❌/❔ 纯文本或未声明（共 ${rest.length} 个，最多列 15 个）：`)
                lines.push(...rest.slice(0, 15).map((entry) => `   ${entry.image === null ? '❔' : '❌'} ${entry.provider}/${entry.model}`))
              }
              lines.push('', '换模型：/searchout model <provider>/<model>')
              return { kind: 'success', text: lines.join('\n') }
            }
            if (arg === 'debug' || arg.startsWith('debug ')) {
              const wanted = raw.slice(5).trim().toLowerCase()
              if (wanted === '' || wanted === 'status') {
                return {
                  kind: 'success',
                  text: `debug=${debugCapture ? 'on' : 'off'}\n` +
                    `开启后每次框选会：把实际发出的裁剪图存到 ${DEBUG_DIR}（保留最近 ${DEBUG_KEEP} 张），` +
                    `并把问题、OCR 文本、模型回答前 200 字写进 ${logFilePath()}。\n` +
                    '用途：判断「模型认不出小框选」到底是图不够清楚还是模型能力不足。\n' +
                    '注意：会把屏幕内容与模型回答落盘，仅在本次会话内有效，排查完请 /searchout debug off。',
                }
              }
              if (wanted === 'on' || wanted === 'true' || wanted === '1') {
                debugCapture = true
                try {
                  mkdirSync(DEBUG_DIR, { recursive: true })
                } catch { }
                fileLog('debug capture ON -> ' + DEBUG_DIR)
                return {
                  kind: 'success',
                  text: `已开启调试抓取。\n裁剪图：${DEBUG_DIR}\n日志：${logFilePath()}\n关闭：/searchout debug off`,
                }
              }
              if (wanted === 'off' || wanted === 'false' || wanted === '0') {
                debugCapture = false
                fileLog('debug capture OFF')
                return { kind: 'success', text: '已关闭调试抓取。已保存的裁剪图仍留在 ' + DEBUG_DIR + '，可自行删除。' }
              }
              return { kind: 'error', text: '用法：/searchout debug on|off|status' }
            }
            if (arg === 'model' || arg.startsWith('model ')) {
              const spec = raw.slice(5).trim()
              if (spec === '') {
                let current = '未配置'
                try {
                  const r = currentRoute()
                  current = `${r.provider}/${r.model}`
                } catch { }
                return { kind: 'success', text: `当前模型路由：${current}。用法：/searchout model <provider>/<model>` }
              }
              const [provider, model] = spec.split('/').map((part) => part.trim())
              if (spec.toLowerCase() === 'default' || spec.toLowerCase() === 'auto') {
                routeOverride = null
                let current = '未配置'
                try {
                  const r = currentRoute()
                  current = `${r.provider}/${r.model}`
                } catch { }
                fileLog('route override cleared')
                return { kind: 'success', text: `已恢复使用 DSH 默认模型：${current}。` }
              }
              if (!provider || !model) return { kind: 'error', text: '用法：/searchout model <provider>/<model>（或 /searchout model default 恢复默认）' }
              routeOverride = { provider, model }
              const support = await routeImageSupport(ctx, routeOverride).catch(() => 'unknown')
              fileLog('route override: ' + provider + '/' + model + ' image=' + support)
              const verdict = support === 'yes'
                ? '支持图片，会截图直送'
                : support === 'no'
                  ? '不接受图片，会自动走 OCR 文本'
                  : '未声明图片能力，先试截图，失败自动回退 OCR'
              return { kind: 'success', text: `模型已切换为 ${provider}/${model}（${verdict}）。下一次框选生效。` }
            }
            if (arg === 'ocr' || arg.startsWith('ocr ')) {
              const wanted = raw.slice(4).trim()
              if (wanted === '') return { kind: 'success', text: `输入通道：${ocrMode}（${OCR_MODE_LABEL[ocrMode]}）` }
              ocrMode = normalizeOcrMode(wanted)
              fileLog('ocr mode set to ' + ocrMode)
              return { kind: 'success', text: `输入通道已切换为 ${ocrMode}（${OCR_MODE_LABEL[ocrMode]}）。` }
            }
            if (arg === 'settings') {
              await ensureShell()
              showSettings()
              return { kind: 'success', text: '已显示设置概览。' }
            }
            if (arg === 'approval') {
              await ensureShell()
              onApprovalAsked({ id: 'debug' }, { toolName: 'pwsh' })
              return { kind: 'success', text: '已模拟 approval/asked：桌宠应高亮并显示「DSH 需要你授权」。' }
            }
            if (arg === 'approval-done') {
              onApprovalDecided()
              return { kind: 'success', text: '已模拟 approval/decided。' }
            }
            if (arg === 'selftest') {
              await ensureShell()
              return runSelftest(true)
            }
            if (arg === 'pet' || arg === 'show') {
              await ensureShell()
              return { kind: 'success', text: '桌宠已就绪。' }
            }
            if (arg === 'reset') {
              shell?.dismiss()
              busy = false
              busySince = 0
              selecting = false
              alert = null
              shell?.setState('idle')
              return { kind: 'success', text: '已清空：关闭所有小窗，busy 与授权状态复位。' }
            }
            if (arg === 'hide') {
              shell?.dismiss()
              busy = false
              busySince = 0
              await shell?.stop()
              shell = null
              return { kind: 'success', text: '桌宠已停止。' }
            }
            return { kind: 'error', text: '用法：/searchout [translate|ask|ocr image|auto|ocr|model provider/model|models|routes|debug on|off|selftest|approval|approval-done|status|settings|reset|hide]' }
          },
        }),
      )
    }

    if (config.selftest === true) {
      void ensureShell()
        .then(() => runSelftest(false))
        .catch((error) => fileLog('selftest could not start: ' + (error?.message ?? String(error))))
    }

    void ensureShell().catch((error) => {
      fileLog('could not start the desktop shell: ' + (error?.message ?? String(error)))
      log.warn('could not start the desktop shell: %s', error?.message ?? String(error))
    })

    // Startup route check: answers "did the model get picked, can it see pixels,
    // and if not, which route will take the screenshot instead" in boot.log
    // without waiting for a selection.
    //
    // Retried, because `agentDefaultModel` is frequently not populated yet when
    // this plugin applies: the first attempt used to log `no model route` and
    // leave the whole diagnosis missing even though the very next flow resolved
    // a route fine.
    void (async () => {
      for (let attempt = 1; attempt <= 6; attempt++) {
        try {
          const route = currentRoute()
          const info = await describeRoute(ctx, route)
          fileLog(
            'route check: ' + route.provider + '/' + route.model +
            ' image=' + info.image +
            ' efforts=' + JSON.stringify(info.efforts ?? null) +
            ' defaultEffort=' + JSON.stringify(info.defaultEffort ?? null) +
            (info.error ? ' error=' + info.error : '') +
            ' ocr=' + ocrMode,
          )
          if (info.image !== 'yes' && ocrMode !== 'ocr') {
            const vision = config.preferVisionRoute === false ? null : await findVisionRoute(route, 20000)
            fileLog(
              vision
                ? 'vision fallback: ' + route.provider + '/' + route.model + ' cannot take images -> screenshots will go to ' + vision.provider + '/' + vision.model
                : 'vision fallback: none - no image-capable model in the catalog, selections will degrade to OCR text',
            )
          }
          return
        } catch (error) {
          if (disposed || attempt === 6) {
            fileLog('route check failed: ' + (error?.message ?? String(error)))
            return
          }
          await new Promise((resolve) => setTimeout(resolve, 5000))
        }
      }
    })()

    return async () => {
      disposed = true
      for (const dispose of disposers.splice(0)) {
        try {
          dispose()
        } catch { }
      }
      await shell?.stop().catch(() => { })
      shell = null
      cleanupTempDir()
    }
  })
}

function shorten(text, max = 90) {
  const single = String(text).replace(/\s+/g, ' ').trim()
  return single.length > max ? single.slice(0, max) + '…' : single
}

/** Stable identity of a route, for comparisons that must not be by reference. */
function routeKey(route) {
  return route ? `${route.provider}/${route.model}` : 'none'
}