/**
 * Model calls: translation and visual question answering.
 *
 * Every call goes through the harness LLM service (`ctx.get('llm')`) with the
 * route the user already configured for DSH, so this plugin never needs its own
 * API key, base URL or provider list. The service owns adapter selection,
 * credentials, retries and capability metadata.
 *
 * Input channel is image-first: the crop is attached and sent as pixels, OCR is
 * skipped entirely. Windows OCR mangles 9-11pt UI type at any upscale, so pixels
 * are both more accurate and cheaper (no extra subprocess round-trip) for the
 * short labels this plugin exists for. `inputModalities` decides: when the route
 * has no `image` modality the caller falls back to OCR text instead.
 */
import { readFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { pathToFileURL } from 'node:url'
import { fileLog } from './log.js'

const DEFAULT_MAX_TOKENS = 1200
const MAX_RESULT_CHARS = 4000

let helpersPromise = null

/**
 * `createUserMessage` and `BlockAssembler` live in `@deepseek-ai/dsh-llm`. A
 * `link:`-installed plugin usually cannot resolve that specifier (Node realpaths
 * the plugin outside the profile), so fall back to the sibling package inside the
 * running DSH installation, then to hand-built equivalents.
 *
 * Which one got used is logged once: the fallback reader is home-grown, and a
 * chunk-shape mismatch in it once hid every "the model returned nothing" case.
 */
function loadLlmHelpers() {
  if (helpersPromise === null) {
    helpersPromise = (async () => {
      try {
        const mod = await import('@deepseek-ai/dsh-llm')
        fileLog('llm helpers: loaded through package resolution')
        return mod
      } catch { }
      const installDir = process.env.DSH_INSTALL_DIR
      if (installDir) {
        const candidates = [
          join(dirname(installDir), 'dsh-llm', 'lib', 'index.js'),
          join(installDir, 'node_modules', '@deepseek-ai', 'dsh-llm', 'lib', 'index.js'),
        ]
        for (const candidate of candidates) {
          try {
            const mod = await import(pathToFileURL(candidate).href)
            fileLog('llm helpers: loaded from ' + candidate)
            return mod
          } catch { }
        }
      }
      fileLog('llm helpers: built-in fallback reader (installDir=' + String(installDir) + ')')
      return null
    })()
  }
  return helpersPromise
}

/**
 * Resolve the model route: explicit plugin config first, then the harness
 * default selection (what the user picked in DSH).
 * @returns {{provider: string, model: string, reasoningEffort?: string}}
 */
export function resolveRoute(ctx, config = {}) {
  const explicitProvider = config.provider ?? process.env.DSH_SEARCH_OUT_PROVIDER
  const explicitModel = config.model ?? process.env.DSH_SEARCH_OUT_MODEL
  if (explicitProvider && explicitModel) return { provider: explicitProvider, model: explicitModel }

  const defaultModel = ctx.get('agentDefaultModel')
  if (defaultModel && typeof defaultModel.currentSelection === 'function') {
    const selection = defaultModel.currentSelection()
    if (selection?.provider && selection?.model) {
      return {
        provider: selection.provider,
        model: selection.model,
        ...(selection.reasoningEffort ? { reasoningEffort: selection.reasoningEffort } : {}),
      }
    }
  }
  throw new Error('no model route: configure provider/model for dsh-search-out or pick a default model in DSH')
}

/**
 * Capability probe, cached per `provider/model`.
 *
 * `prepareCall` only resolves adapter + config; it does not hit the network, so
 * this is a cheap way to learn whether the route can take an image before paying
 * for OCR. The answer is a property of the model, not of the request, hence the
 * cache. Failures are not cached: a temporary key problem must not permanently
 * demote the route.
 *
 * Three answers matter, not two. An adapter that declares `inputModalities`
 * without `image` really is text-only (DSH swaps the picture for a placeholder
 * string before dispatch, so sending one is pointless), while an adapter that
 * declares nothing may well accept one. That case is `'unknown'` and is worth an
 * attempt, because the alternative is OCR on a vision model.
 *
 * @returns {Promise<'yes'|'no'|'unknown'>}
 */
const imageSupport = new Map()

export async function routeImageSupport(ctx, route, signal) {
  const llm = ctx.get('llm')
  if (!llm || typeof llm.prepareCall !== 'function' || !route?.provider || !route?.model) return 'no'
  const key = `${route.provider}/${route.model}`
  if (imageSupport.has(key)) return imageSupport.get(key)
  try {
    const call = await llm.prepareCall({ provider: route.provider, model: route.model, maxTokens: 16 }, signal, (controls) => controls)
    const support = Array.isArray(call.inputModalities)
      ? (call.inputModalities.includes('image') ? 'yes' : 'no')
      : 'unknown'
    imageSupport.set(key, support)
    return support
  } catch {
    return 'unknown'
  }
}

/** Boolean convenience wrapper: send a picture unless the route says it cannot. */
export async function routeAcceptsImages(ctx, route, signal) {
  return (await routeImageSupport(ctx, route, signal)) !== 'no'
}

/**
 * Human-readable capability summary for one route, for the startup log.
 * Cheap (no network) and it answers "which model should I use" without guessing.
 * @returns {Promise<{image: string, efforts?: string[], defaultEffort?: string|null, error?: string}>}
 */
export async function describeRoute(ctx, route, signal) {
  const llm = ctx.get('llm')
  if (!llm || typeof llm.prepareCall !== 'function') return { image: 'no-llm' }
  try {
    let info = null
    const call = await llm.prepareCall(
      { provider: route.provider, model: route.model, maxTokens: 16 },
      signal,
      (controls, modelInfo) => {
        info = modelInfo
        return controls
      },
    )
    const modalities = call.inputModalities ?? info?.inputModalities
    return {
      image: Array.isArray(modalities) ? (modalities.includes('image') ? 'yes' : 'no') : 'unknown',
      efforts: (info?.reasoning?.efforts ?? []).map((effort) => effort?.id),
      defaultEffort: info?.reasoning?.defaultEffort ?? null,
    }
  } catch (error) {
    return { image: 'error', error: error?.message ?? String(error) }
  }
}

/** Test hook: forget cached capabilities. */
export function resetImageCapability() {
  imageSupport.clear()
  catalogCache = { at: 0, routes: null, promise: null }
}

// ---------------------------------------------------------------- model catalog
/**
 * Catalog scan, cached with a TTL.
 *
 * `routeImageSupport` answers "can THIS route see pixels", which is not enough
 * when the answer is no: the plugin's whole job is to hand the model the cropped
 * pixels, so it needs to know which routes CAN. `llm.listProviders()` plus
 * `llm.listModels(provider)` is the harness's own catalog - the same source the
 * model picker in the GUI reads - so this never guesses a model name and never
 * needs a hardcoded list.
 *
 * The TTL exists because adapters can be registered or reconfigured at runtime;
 * a permanently cached catalog would keep recommending a route that is gone.
 */
const CATALOG_TTL_MS = 5 * 60 * 1000
let catalogCache = { at: 0, routes: null, promise: null }

/**
 * @returns {Promise<Array<{provider: string, model: string, name: string, image: boolean|null}>>}
 *   `image` is null when the adapter declared no modalities at all.
 */
export async function listCatalogRoutes(ctx, signal) {
  const llm = ctx.get('llm')
  if (!llm || typeof llm.listProviders !== 'function' || typeof llm.listModels !== 'function') return []
  if (catalogCache.routes && Date.now() - catalogCache.at < CATALOG_TTL_MS) return catalogCache.routes
  if (catalogCache.promise) return catalogCache.promise
  catalogCache.promise = (async () => {
    const out = []
    let providers = []
    try {
      providers = (await llm.listProviders()) ?? []
    } catch (error) {
      fileLog('catalog scan: listProviders failed: ' + (error?.message ?? String(error)))
      return out
    }
    for (const entry of providers) {
      const provider = String(entry?.id ?? entry?.provider ?? '').trim()
      if (!provider) continue
      let models = []
      try {
        models = (await llm.listModels(provider)) ?? []
      } catch (error) {
        fileLog('catalog scan: listModels(' + provider + ') failed: ' + (error?.message ?? String(error)))
        continue
      }
      for (const model of models) {
        const id = String(model?.id ?? '').trim()
        if (!id) continue
        const modalities = Array.isArray(model?.inputModalities) ? model.inputModalities : null
        out.push({
          provider,
          model: id,
          name: String(model?.name ?? id),
          image: modalities === null ? null : modalities.includes('image'),
        })
      }
    }
    catalogCache.routes = out
    catalogCache.at = Date.now()
    fileLog('catalog scan: ' + out.length + ' models, ' + out.filter((m) => m.image === true).length + ' accept images')
    return out
  })()
  try {
    return await catalogCache.promise
  } finally {
    catalogCache.promise = null
  }
}

/**
 * Every image-capable route in the catalog, best candidate first.
 *
 * Preference order: a route the user already listed (config fallbacks, then the
 * harness default) → another model from the same provider as the configured
 * route → catalog order. Same-provider first because credentials, proxying and
 * quota usually follow the provider.
 *
 * The catalog is advisory: an adapter can advertise `image` in `listModels` and
 * still reject the picture at dispatch time. Callers walk this list and confirm
 * each entry with `routeImageSupport` (which reads the real adapter config and
 * is cached) instead of trusting the first hit blindly.
 *
 * @param {Array<{provider: string, model: string}>} candidates preferred order
 * @returns {Promise<Array<{provider: string, model: string}>>}
 */
export async function rankImageRoutes(ctx, candidates = [], signal) {
  const catalog = await listCatalogRoutes(ctx, signal)
  const vision = catalog.filter((entry) => entry.image === true)
  if (vision.length === 0) return []
  const key = (entry) => entry.provider + '/' + entry.model
  const wanted = new Set(candidates.filter(Boolean).map(key))
  const wantedProvider = candidates[0]?.provider
  const listed = vision.filter((entry) => wanted.has(key(entry)))
  const sameProvider = vision.filter((entry) => !wanted.has(key(entry)) && entry.provider === wantedProvider)
  const others = vision.filter((entry) => !wanted.has(key(entry)) && entry.provider !== wantedProvider)
  return [...listed, ...sameProvider, ...others].map((entry) => ({ provider: entry.provider, model: entry.model }))
}

/** Convenience wrapper: the single best image-capable route, or null. */
export async function pickImageRoute(ctx, candidates = [], signal) {
  const ranked = await rankImageRoutes(ctx, candidates, signal)
  return ranked.length > 0 ? ranked[0] : null
}

/**
 * Classify a model failure so the caller can choose between "try another route"
 * and "give up and say why".
 *
 * A raw upstream body used to reach the user verbatim - a 400-character JSON
 * blob about `quota_exceeded` in a 5-second bubble, which is indistinguishable
 * from "the plugin is broken". Naming the failure lets the caller pick a route
 * that still has quota and write a result window the user can act on.
 *
 * @returns {'rate-limit'|'server'|'network'|'image-unsupported'|'aborted'|'other'}
 */
export function classifyError(error) {
  const code = String(error?.code ?? '')
  if (code === 'IMAGE_UNSUPPORTED') return 'image-unsupported'
  if (error?.name === 'AbortError' || code === 'ABORT_ERR') return 'aborted'
  const message = String(error?.message ?? error ?? '')
  if (/aborted/i.test(message)) return 'aborted'
  if (/429|quota_exceeded|soft_rate|rate.?limit|too many requests|被限流|超出频率限制|余额不足|insufficient/i.test(message)) return 'rate-limit'
  if (/\b50[0-9]\b|internal server error|bad gateway|service unavailable|gateway timeout|上游失败/i.test(message)) return 'server'
  if (/ECONNRESET|ETIMEDOUT|ECONNREFUSED|ENOTFOUND|EAI_AGAIN|EPIPE|socket hang up|fetch failed|network/i.test(message)) return 'network'
  return 'other'
}

/** True when another route (or a later retry) has a real chance of succeeding. */
export function isTransientError(error) {
  const kind = classifyError(error)
  return kind === 'rate-limit' || kind === 'server' || kind === 'network'
}

/**
 * One short line the user can act on, instead of an upstream JSON body.
 * @returns {{summary: string, hint: string}}
 */
export function explainError(error, route) {
  const kind = classifyError(error)
  const where = route ? `${route.provider} / ${route.model}` : '当前模型'
  const raw = String(error?.message ?? error ?? '').replace(/\s+/g, ' ').trim()
  switch (kind) {
    case 'rate-limit':
      return {
        kind,
        summary: `${where} 被限流或额度已用尽。`,
        hint: '换一个还有额度的模型：/searchout model <provider>/<model>，或等额度重置后再试。',
      }
    case 'server':
      return { kind, summary: `${where} 上游服务异常。`, hint: '稍后重试，或换一个模型。' }
    case 'network':
      return { kind, summary: `连不上 ${where}。`, hint: '检查网络/代理后重试。' }
    case 'image-unsupported':
      return { kind, summary: `${where} 不接受图片输入。`, hint: '已尝试改用 OCR 文本；也可以换成支持图片的模型。' }
    case 'aborted':
      return { kind, summary: '本次调用被中断或超时。', hint: '重试一次；若反复出现，调大 modelTimeoutMs。' }
    default:
      return { kind, summary: `${where} 调用失败。`, hint: raw.slice(0, 300) }
  }
}

/** Store the crop as a durable image attachment so it can be sent to the model. */
async function saveImageAttachment(ctx, imagePath) {
  const attachments = ctx.get('attachments')
  if (!attachments || typeof attachments.saveImages !== 'function') return null
  const data = new Uint8Array(readFileSync(imagePath))
  const refs = await attachments.saveImages([{ data, mediaType: 'image/png' }])
  return Array.isArray(refs) && refs.length > 0 ? refs[0] : null
}

function buildMessage(helpers, content) {
  if (helpers && typeof helpers.createUserMessage === 'function') {
    return helpers.createUserMessage({ content, source: { kind: 'dsh-search-out' } })
  }
  return { role: 'user', content, source: { kind: 'dsh-search-out' } }
}

/**
 * Collect the assistant text from a stream.
 *
 * Also reports *why* it ended and how much hidden reasoning it burned: a
 * reasoning model that answers with an empty text block looks identical to "the
 * model had nothing to say" if you only keep the string. The finish reason lives
 * on `chunk.reason` (not `chunk.finish`) in the raw protocol - reading the wrong
 * field silently lost every truncation diagnosis.
 *
 * @returns {Promise<{text: string, finish: object|null, reasoningChars: number, chunkTypes: string}>}
 */
async function readStream(stream, helpers) {
  const seen = new Map()
  let finish = null
  let text = ''
  let reasoningChars = 0

  const count = (type) => {
    if (typeof type === 'string') seen.set(type, (seen.get(type) ?? 0) + 1)
  }

  if (helpers && typeof helpers.BlockAssembler === 'function') {
    const assembler = new helpers.BlockAssembler()
    for await (const chunk of stream) {
      count(chunk?.type)
      assembler.push(chunk)
    }
    finish = assembler.finish ?? null
    if (finish && finish.kind === 'error') throw new Error(finish.failure?.message ?? 'model call failed')
    if (finish && finish.kind === 'aborted') throw new Error('model call aborted')
    const blocks = assembler.blocks()
    text = blocks.filter((block) => block.type === 'text').map((block) => block.text).join('').trim()
    reasoningChars = blocks
      .filter((block) => block.type === 'reasoning')
      .reduce((total, block) => total + (block.text?.length ?? 0), 0)
  } else {
    for await (const chunk of stream) {
      if (!chunk || typeof chunk !== 'object') continue
      count(chunk.type)
      if (chunk.type === 'text-delta' && typeof chunk.text === 'string') text += chunk.text
      else if (chunk.type === 'reasoning-delta' && typeof chunk.text === 'string') reasoningChars += chunk.text.length
      else if (chunk.type === 'finish') {
        finish = chunk.reason ?? chunk.finish ?? null
        if (finish?.kind === 'error') throw new Error(finish.failure?.message ?? 'model call failed')
        if (finish?.kind === 'aborted') throw new Error('model call aborted')
      }
    }
    text = text.trim()
  }

  return {
    text,
    finish,
    reasoningChars,
    chunkTypes: [...seen.entries()].map(([type, n]) => `${type}:${n}`).join(' ') || 'none',
  }
}

/** Cheapest-first effort names; adapters may order `efforts` however they like. */
const EFFORT_ORDER = ['none', 'minimal', 'off', 'low', 'medium', 'high', 'max']

/**
 * One-shot text completion on the configured route.
 *
 * Two things here are about failing predictably, both learned the hard way:
 *
 *  - Reasoning models spend the budget on hidden thinking first. With a small
 *    cap the answer arrives as an empty text block plus `finish=max-tokens`,
 *    which used to reach the user as 「（模型没有返回内容）」. One retry with a
 *    4x cap fixes it, and the reason is returned so the window can say why.
 *  - The effort we ask for is the cheapest by *name*, not by position.
 *
 * @returns {Promise<{text: string, model: object, usedImage: boolean, finish: object|null, reasoningChars: number, chunkTypes: string, retried?: boolean}>}
 */
async function complete(ctx, { system, user, imageRef = null, maxTokens = DEFAULT_MAX_TOKENS, route, signal, logger }) {
  const llm = ctx.get('llm')
  if (!llm || typeof llm.prepareCall !== 'function') throw new Error('LLM service is not available in this profile')

  const resolvedRoute = route ?? resolveRoute(ctx)

  const pickEffort = (controls, modelInfo) => {
    const efforts = modelInfo?.reasoning?.efforts
    if (!Array.isArray(efforts) || efforts.length === 0) return controls
    const ids = efforts.map((effort) => String(effort?.id ?? ''))
    const best = EFFORT_ORDER.find((name) => ids.includes(name)) ?? ids[0]
    return { ...controls, reasoningEffort: best }
  }

  // one line per route per process: first thing to read when an answer is empty
  const described = new Set()
  const describe = (modelInfo) => {
    const key = `${resolvedRoute.provider}/${resolvedRoute.model}`
    if (described.has(key)) return
    described.add(key)
    const ids = (modelInfo?.reasoning?.efforts ?? []).map((effort) => effort?.id)
    fileLog(
      `route ${key}: image=${JSON.stringify(modelInfo?.inputModalities ?? null)} ` +
      `efforts=${JSON.stringify(ids)} defaultEffort=${JSON.stringify(modelInfo?.reasoning?.defaultEffort ?? null)} ` +
      `defaultMaxTokens=${JSON.stringify(modelInfo?.defaultMaxTokens ?? null)}`,
    )
  }

  const helpers = await loadLlmHelpers()

  const dispatch = async (budget, nudge = '') => {
    const call = await llm.prepareCall(
      { provider: resolvedRoute.provider, model: resolvedRoute.model, maxTokens: budget },
      signal,
      (controls, modelInfo) => {
        describe(modelInfo)
        return pickEffort(controls, modelInfo)
      },
    )
    const supportsImage = Array.isArray(call.inputModalities) ? call.inputModalities.includes('image') : false
    const useImage = Boolean(imageRef) && supportsImage
    if (imageRef && !supportsImage) {
      // Never send a prompt that says "translate this screenshot" with no
      // screenshot attached: the caller turns this into an OCR retry.
      const error = new Error(`模型 ${resolvedRoute.model} 不接受图片输入`)
      error.code = 'IMAGE_UNSUPPORTED'
      logger?.info(
        'model %s/%s does not accept images; caller should fall back to OCR text',
        resolvedRoute.provider,
        resolvedRoute.model,
      )
      throw error
    }
    const content = []
    if (useImage) content.push({ type: 'image', attachment: imageRef })
    content.push({ type: 'text', text: nudge ? user + nudge : user })
    const messages = [buildMessage(helpers, content)]
    const options = { ...call.config, messages, system, signal }
    const read = await readStream(call.stream(options), helpers)
    return { ...read, model: resolvedRoute, usedImage: useImage }
  }

  const first = await dispatch(maxTokens)
  if (first.text !== '') {
    fileLog(
      `answer: ${first.text.length} chars, finish=${first.finish?.kind ?? 'n/a'}, ` +
      `reasoning=${first.reasoningChars}, chunks=${first.chunkTypes}`,
    )
    return first
  }

  const finishKind = first.finish?.kind ?? 'unknown'
  const firstAttempt = {
    finish: first.finish,
    reasoningChars: first.reasoningChars,
    chunkTypes: first.chunkTypes,
  }

  // Reasoning models spend the budget on hidden thinking first. With a small cap
  // the answer arrives as an empty text block plus `finish=max-tokens`, which
  // used to reach the user as 「（模型没有返回内容）」 - a 4x cap fixes that.
  // Any OTHER empty answer means the model thought and then stopped without
  // saying anything: a bigger budget changes nothing there, but an explicit
  // "output the answer itself" instruction usually does. Both get one retry.
  const budget = finishKind === 'max-tokens' ? Math.min(12000, Math.max(maxTokens * 4, 4000)) : maxTokens
  const nudge = '\n\n（注意：请直接输出最终结果本身，不要输出思考过程、标题、前言或任何说明文字。）'
  fileLog(
    `empty answer: finish=${finishKind} after ${first.reasoningChars} reasoning chars ` +
    `(chunks=${first.chunkTypes}); retrying with maxTokens=${budget} + direct-answer nudge`,
  )
  logger?.warn(
    'empty answer from %s/%s (finish=%s after %d reasoning chars); retrying with maxTokens=%d',
    resolvedRoute.provider,
    resolvedRoute.model,
    finishKind,
    first.reasoningChars,
    budget,
  )
  const second = await dispatch(budget, nudge)
  return { ...second, retried: true, firstAttempt }
}

/**
 * Translate the selected region.
 *
 * Image-first: the crop is attached and the model reads the pixels. Windows OCR
 * needs ~20px of glyph height and real UI text is 9-11pt (~12-15px), so short
 * labels came back mangled or empty no matter how far the crop was upscaled -
 * which is exactly why pixels took over as the default input channel.
 *
 * `preferImage: false` is the degraded path used when the route has no `image`
 * modality: only OCR text is sent, and the caller marks that in the footer.
 * `text` may be empty on the image path; it is then passed as an optional hint.
 */
export async function translate(ctx, { text, imagePath, rect, route, signal, logger, preferImage = true }) {
  const system = [
    '你是一个屏幕翻译助手。用户框选了屏幕上一块区域，你要把其中的文字翻译出来。',
    '规则：',
    '1. 只输出译文本身，不要解释、不要加引号、不要重复原文。',
    '2. 如果内容主要是中文，翻译成英文；否则翻译成简体中文。',
    '3. 保留原有的换行与条目结构；识别噪声导致的明显错字请按上下文合理修正。',
    '4. 如果这块区域几乎没有可翻译的自然语言（例如只有图标、数字或代码符号），',
    '   只输出：未识别到可翻译的文字。',
    '5. 直接给译文，不要输出思考过程、分析、标题或任何说明文字。',
    '6. 输入可能来自 OCR，字词未必通顺，也要尽力给出最接近的译文，不要因此拒绝作答。',
  ].join('\n')

  const ocrText = String(text ?? '').trim()
  let imageRef = null
  if (imagePath && preferImage) {
    try {
      imageRef = await saveImageAttachment(ctx, imagePath)
    } catch (error) {
      logger?.warn('could not attach the crop for translation (%s)', error.message)
    }
  }

  const user = imageRef
    ? [
        '请翻译这张截图里的文字。',
        ocrText ? `\n附带 OCR 结果（可能有错字，仅供参照，一律以图片为准）：${ocrText}` : '',
        '\n请以图片实际内容为准。',
      ].join('')
    : ocrText
      ? `待翻译的屏幕文字：\n\n${ocrText}`
      : '待翻译的屏幕文字：（这块区域没有识别到文字，也没有可用的截图）'

  logger?.debug?.('translate: image=%s ocrChars=%d rect=%s', Boolean(imageRef), ocrText.length, rect ? `${rect.w}x${rect.h}` : 'n/a')

  const result = await complete(ctx, {
    system,
    user,
    imageRef,
    route,
    signal,
    logger,
    maxTokens: 3000,
  })
  return { ...result, text: clip(result) }
}

/**
 * Answer a question about the selected region.
 * Sends the crop whenever the route accepts images; OCR text is only an
 * optional reference, never a second payload that has to be produced first.
 *
 * The prompt is deliberately strict about scope: a screen assistant must answer
 * the question about *this crop* and nothing else, and must not pad the answer
 * (long unrelated replies were the main "答非所问" complaint).
 */
export async function ask(ctx, { text, question, imagePath, route, signal, logger, preferImage = true }) {
  const ocrText = String(text ?? '').trim()
  let imageRef = null
  if (imagePath && preferImage) {
    try {
      imageRef = await saveImageAttachment(ctx, imagePath)
    } catch (error) {
      logger?.warn('could not attach the crop (%s); falling back to OCR text', error.message)
    }
  }

  const system = [
    '你是一个屏幕内容问答助手。用户框选了屏幕上的某一块区域，并针对这块区域提出了一个问题。',
    '这块区域是问题的主语：先看它，再回答。',
    '',
    '规则：',
    '1. 直接回答用户的问题，不要复述问题，不要写开场白或结尾客套。',
    '2. 答案要短：一般 1-3 句话。只有当问题本身要求列举或解释步骤时才用列表。',
    '3. 以这块区域为主要依据。区域内能直接看出的内容，必须优先且准确地用上。',
    '4. 当问题需要区域外的常识才能回答时（例如问某个名字是什么、属于哪家公司、',
    '   某个报错通常意味着什么、某个术语指什么），可以并且应该用公认常识作答——',
    '   这是解释这块区域，不是在跑题。但要让用户分得清哪些信息来自区域、哪些是补充：',
    '   区域内的直接陈述，区域外的一律加「（补充：…）」或「据常识，…」引出。',
    '5. 只有两种情况才说「看不出」：区域内容与问题确实无关（框选错了），',
    '   或者问题在问一个只有这块区域才能提供、而区域里确实没有的事实',
    '   （例如「这个按钮的快捷键是什么」而区域里没写）。',
    '   不要因为「区域里没写答案」就拒绝回答一个可以用常识回答的问题。',
    '6. 不确定就说不确定；不要编造区域里不存在的内容，也不要编造你不确定的常识。',
    '7. 默认用简体中文回答；问题本身是其他语言时才用该语言。',
    '8. 直接给答案，不要输出思考过程或分析。',
  ].join('\n')

  const parts = [`用户的问题：${question}`]
  if (imageRef) {
    parts.push(
      ocrText
        ? `这块区域的 OCR 文本（可能有识别误差，仅作辅助，一律以截图为准）：\n${ocrText}`
        : '这块区域以附带的截图为准。',
    )
  } else if (ocrText) {
    parts.push(`这块区域的 OCR 文本（可能有识别误差）：\n${ocrText}`)
  } else {
    parts.push('这块区域没有识别到文字，也没有可用的截图。')
  }

  const result = await complete(ctx, {
    system,
    user: parts.join('\n\n'),
    imageRef,
    route,
    signal,
    logger,
    maxTokens: 2000,
  })
  return { ...result, text: clip(result) }
}

/**
 * Result text, or an explanation the user can act on.
 *
 * 「（模型没有返回内容）」was a dead end: it said nothing about *why*. Every
 * empty answer now carries the finish reason, the hidden-reasoning length and
 * the chunk kinds seen, so a "no result" report is diagnosable from the result
 * window itself.
 */
function clip(result) {
  const trimmed = String(result?.text ?? '').trim()
  if (trimmed === '') {
    const finish = result?.finish?.kind ?? 'unknown'
    const reason = result?.reasoningChars ? `，思考过程 ${result.reasoningChars} 字没有产出答案` : ''
    // Which retry already ran matters: "we raised the cap" tells the user the
    // model is a slow thinker, "we asked again bluntly" tells them the route is
    // producing nothing usable at all and they should switch models.
    let retried = ''
    if (result?.retried) {
      retried = result?.firstAttempt?.finish?.kind === 'max-tokens'
        ? '（已放大 token 上限重试过）'
        : '（已用「直接输出答案」重试过）'
    }
    return `（模型没有返回文字：finish=${finish}${reason}${retried}。chunks: ${result?.chunkTypes ?? 'none'}）`
  }
  return trimmed.length > MAX_RESULT_CHARS ? trimmed.slice(0, MAX_RESULT_CHARS) + '\n…（已截断）' : trimmed
}