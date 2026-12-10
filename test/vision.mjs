/**
 * dsh-search-out - input channel test (no DSH process, no windows)
 *
 * Locks down the image-first policy:
 *   - the capability probe is cached per route and never cached on failure
 *   - a selected region is sent as a screenshot with no OCR text at all
 *   - a text-only route still works through the OCR fallback
 *   - a route that refuses images raises IMAGE_UNSUPPORTED so the flow can retry
 *     with OCR instead of quietly sending a prompt about a picture nobody sees
 *
 * Usage: node test/vision.mjs
 */
import { mkdtempSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { normalizeOcrMode } from '../lib/index.js'
import { ask, resetImageCapability, routeAcceptsImages, routeImageSupport, translate } from '../lib/model.js'

// force the dependency-free stream reader, like test/plugin.mjs
delete process.env.DSH_INSTALL_DIR
// and keep this run out of the user's real ~/.dsh/search-out/boot.log
process.env.DSH_SEARCH_OUT_LOG = join(tmpdir(), `dsh-search-out-vision-${Date.now().toString(36)}.log`)

let failures = 0
const ok = (label, detail = '') => console.log(`  PASS  ${label}${detail ? '  ' + detail : ''}`)
const fail = (label, detail = '') => {
  failures++
  console.log(`  FAIL  ${label}${detail ? '  ' + detail : ''}`)
}
const check = (condition, label, detail = '') => (condition ? ok(label, detail) : fail(label, detail))

function cropFile() {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-search-out-vision-'))
  const file = join(dir, 'crop.png')
  // the attachment store is stubbed, so the bytes never get decoded
  writeFileSync(file, Buffer.from([0x89, 0x50, 0x4e, 0x47]))
  return file
}

function makeCtx({ modalities = ['text', 'image'], attachments = true, model = 'pick-1', prepareError = null, truncateFirst = false, silent = false } = {}) {
  const state = { prepareCalls: 0, content: null, system: '', savedImages: null, budgets: [], streams: 0 }
  const llm = {
    async prepareCall(config, signal, configure) {
      state.prepareCalls++
      state.budgets.push(config.maxTokens)
      if (prepareError) throw new Error(prepareError)
      const resolved = configure ? configure(config, { reasoning: { efforts: [{ id: 'low' }] } }) : config
      const first = state.streams === 0
      state.streams++
      return {
        config: resolved,
        ...(modalities === null ? {} : { inputModalities: modalities }),
        stream: async function* (options) {
          state.content = options.messages[0].content
          state.system = options.system
          if (silent) {
            yield { type: 'finish', reason: { kind: 'stop' } }
            return
          }
          if (truncateFirst && first) {
            // a reasoning model that spends the whole budget thinking
            yield { type: 'reasoning-delta', text: '让我先想想…' }
            yield { type: 'finish', reason: { kind: 'max-tokens' } }
            return
          }
          yield { type: 'text-delta', text: '译文示例' }
          yield { type: 'finish', reason: { kind: 'stop' } }
        },
      }
    },
  }
  const services = {
    llm,
    agentDefaultModel: { currentSelection: () => ({ provider: 'fake', model }) },
    attachments: attachments
      ? {
          async saveImages(items) {
            state.savedImages = items
            return [{ id: 'att-1', mediaType: 'image/png' }]
          },
        }
      : undefined,
  }
  const ctx = {
    get: (service) => services[service],
    logger: () => ({ info() { }, warn() { }, debug() { } }),
  }
  return { ctx, state }
}

const imageBlock = (content) => (Array.isArray(content) ? content.find((block) => block.type === 'image') : undefined)
const textOf = (content) => (Array.isArray(content) ? content.filter((b) => b.type === 'text').map((b) => b.text).join('') : String(content ?? ''))

async function main() {
  console.log('dsh-search-out input channel test')

  // ------------------------------------------------------------ ocr option
  check(normalizeOcrMode(undefined) === 'auto', 'default channel is auto')
  check(normalizeOcrMode('off') === 'image', "'off' means screenshot only")
  check(normalizeOcrMode('screenshot') === 'image', "'screenshot' maps to image")
  check(normalizeOcrMode('always') === 'ocr', "'always' maps to OCR text")
  check(normalizeOcrMode('nonsense') === 'auto', 'unknown value falls back to auto')

  // -------------------------------------------------------- capability probe
  resetImageCapability()
  {
    const { ctx, state } = makeCtx({ modalities: ['text', 'image'], model: 'probe-vision' })
    const route = { provider: 'fake', model: 'probe-vision' }
    check(await routeAcceptsImages(ctx, route) === true, 'vision route accepts images')
    await routeAcceptsImages(ctx, route)
    check(state.prepareCalls === 1, 'capability is cached per route', `${state.prepareCalls} probe(s)`)
  }
  {
    const { ctx, state } = makeCtx({ modalities: ['text'], model: 'probe-text' })
    check(await routeImageSupport(ctx, { provider: 'fake', model: 'probe-text' }) === 'no', "text-only route says 'no'")
  }
  {
    const { ctx } = makeCtx({ modalities: null, model: 'probe-silent' })
    check(await routeImageSupport(ctx, { provider: 'fake', model: 'probe-silent' }) === 'unknown', "undeclared modalities say 'unknown'")
    check(await routeAcceptsImages(ctx, { provider: 'fake', model: 'probe-silent' }) === true, 'unknown still tries the screenshot')
  }
  {
    const { ctx, state } = makeCtx({ model: 'probe-broken', prepareError: 'no api key' })
    const route = { provider: 'fake', model: 'probe-broken' }
    check(await routeImageSupport(ctx, route) === 'unknown', 'probe failure reports unknown, not no')
    await routeImageSupport(ctx, route)
    check(state.prepareCalls === 2, 'probe failures are not cached', `${state.prepareCalls} probe(s)`)
  }

  // ------------------------------------------------------ translate: image
  resetImageCapability()
  {
    const { ctx, state } = makeCtx({ model: 'tr-vision' })
    const result = await translate(ctx, { text: '', imagePath: cropFile(), route: { provider: 'fake', model: 'tr-vision' }, rect: { w: 320, h: 120 } })
    const prompt = textOf(state.content)
    check(result.usedImage === true, 'translation sends the screenshot')
    check(!!imageBlock(state.content), 'message carries an image block')
    check(state.content[0].type === 'image', 'image block comes first')
    check(/请翻译这张截图里的文字/.test(prompt), 'prompt asks for the screenshot text', prompt.split('\n')[0])
    check(!/OCR 结果/.test(prompt), 'no OCR section when OCR was skipped')
    check(state.savedImages?.[0].mediaType === 'image/png', 'attachment saved as image/png')
  }

  // ------------------------------------------------------ translate: text
  {
    const { ctx, state } = makeCtx({ model: 'tr-vision' })
    const result = await translate(ctx, { text: 'Hello world', imagePath: cropFile(), preferImage: false, route: { provider: 'fake', model: 'tr-vision' } })
    check(result.usedImage === false, 'text path does not attach the crop')
    check(!imageBlock(state.content), 'text path message has no image block')
    check(/待翻译的屏幕文字：\n\nHello world/.test(textOf(state.content)), 'text path sends the OCR text')
  }

  // ------------------------------------------- translate: model says no image
  resetImageCapability()
  {
    const { ctx } = makeCtx({ modalities: ['text'], model: 'tr-text' })
    let code = null
    try {
      await translate(ctx, { text: '', imagePath: cropFile(), route: { provider: 'fake', model: 'tr-text' } })
    } catch (error) {
      code = error.code ?? null
    }
    check(code === 'IMAGE_UNSUPPORTED', 'text-only model raises IMAGE_UNSUPPORTED', String(code))
  }

  // ---------------------------------------------------------------- ask
  resetImageCapability()
  {
    const { ctx, state } = makeCtx({ model: 'ask-vision' })
    const result = await ask(ctx, { text: '', question: '这个按钮做什么？', imagePath: cropFile(), route: { provider: 'fake', model: 'ask-vision' } })
    const prompt = textOf(state.content)
    check(result.usedImage === true, 'question is answered from the screenshot')
    check(/用户的问题：这个按钮做什么？/.test(prompt), 'prompt carries the question')
    check(/以附带的截图为准/.test(prompt), 'prompt points the model at the screenshot')
    check(!/OCR 文本/.test(prompt), 'no OCR reference when OCR was skipped')
  }
  {
    const { ctx, state } = makeCtx({ model: 'ask-vision' })
    await ask(ctx, { text: '', question: '这是什么？', route: { provider: 'fake', model: 'ask-vision' } })
    check(/没有识别到文字/.test(textOf(state.content)), 'empty selection is reported honestly')
  }

  // ------------------------------------- outside knowledge is allowed, labelled
  // Regression lock for a real report: a crop showing just the words
  // "GPT Claude Gemini DeepSeek Qwen Seedance Wan" was asked what those models
  // are, and every answer was 「这块区域只列出了模型名称…无法判断」. The system
  // prompt used to say "不要补充区域外的知识", so the model obeyed and refused a
  // question any human answers instantly. The rule now allows common knowledge
  // as long as it is marked as a supplement.
  {
    const { ctx, state } = makeCtx({ model: 'ask-vision' })
    await ask(ctx, { text: '', question: '这些分别是什么模型？', imagePath: cropFile(), route: { provider: 'fake', model: 'ask-vision' } })
    const system = state.system
    check(/以这块区域为主要依据/.test(system), 'the region is the subject of the answer', 'rule 3')
    check(/公认常识|常识/.test(system), 'common knowledge outside the region is permitted', 'rule 4')
    check(/（补充|据常识/.test(system), 'outside knowledge must be labelled as a supplement', 'rule 4')
    check(!/不要补充区域外的知识/.test(system), 'the old blanket ban on outside knowledge is gone')
    check(/只有两种情况才说「看不出」/.test(system), 'refusal is limited to genuinely unanswerable cases', 'rule 5')
  }

  // ------------------------------------------------ missing attachment store
  resetImageCapability()
  {
    const { ctx, state } = makeCtx({ model: 'no-store', attachments: false })
    const result = await translate(ctx, { text: 'Plain text', imagePath: cropFile(), route: { provider: 'fake', model: 'no-store' } })
    check(result.usedImage === false, 'no attachment store degrades to text')
    check(/Plain text/.test(textOf(state.content)), 'text survives the missing store')
  }

  // -------------------------------------------------- empty answer recovery
  resetImageCapability()
  {
    const { ctx, state } = makeCtx({ model: 'tr-thinky', truncateFirst: true })
    const result = await translate(ctx, { text: 'Hello world', route: { provider: 'fake', model: 'tr-thinky' } })
    check(result.retried === true, 'empty answer (finish=max-tokens) is retried')
    check(result.text === '译文示例', 'the retry returns the real answer', result.text)
    check(state.budgets.length === 2 && state.budgets[1] > state.budgets[0], 'the retry raises maxTokens', JSON.stringify(state.budgets))
  }
  {
    const { ctx } = makeCtx({ model: 'tr-silent', silent: true })
    const result = await translate(ctx, { text: 'Hello', route: { provider: 'fake', model: 'tr-silent' } })
    check(/finish=stop/.test(result.text), 'an empty answer explains itself instead of saying nothing', result.text)
  }

  console.log(failures === 0 ? '\nVISION OK' : `\nVISION FAILED (${failures} check(s))`)
  process.exit(failures === 0 ? 0 : 1)
}

main().catch((error) => {
  console.error('vision test crashed:', error)
  process.exit(1)
})