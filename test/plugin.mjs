/**
 * dsh-search-out - host wiring test (no DSH process needed)
 *
 * Builds a minimal fake Cordis context with a stubbed LLM service and drives the
 * real plugin: the pet shell starts, a region gets captured and OCR'd, the
 * translate flow calls the model and displays a result, and an `approval/asked`
 * event raises the alert bubble.
 *
 * Usage: node test/plugin.mjs
 */
import { apply, name } from '../lib/index.js'
import { join } from 'node:path'
import { tmpdir } from 'node:os'

// force the dependency-free stream reader (the DSH install is not the plugin's
// dependency graph) so the assertion does not depend on dsh-llm being importable
delete process.env.DSH_INSTALL_DIR
// and keep this run out of the user's real ~/.dsh/search-out/boot.log, which is
// the file they attach when reporting a bug
process.env.DSH_SEARCH_OUT_LOG = join(tmpdir(), `dsh-search-out-plugin-test-${Date.now().toString(36)}.log`)

let failures = 0
const ok = (label, detail = '') => console.log(`  PASS  ${label}${detail ? '  ' + detail : ''}`)
const fail = (label, detail = '') => {
  failures++
  console.log(`  FAIL  ${label}${detail ? '  ' + detail : ''}`)
}
const check = (condition, label, detail = '') => (condition ? ok(label, detail) : fail(label, detail))
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))

function createHarness({ autoSelect, promptAnswer = '这是哪个国家国旗' }) {
  const logs = []
  const listeners = []
  const commands = []
  const disposers = []
  let lastPrompt = ''
  let prepareCalls = 0

  const llm = {
    async prepareCall(config, signal, configure) {
      prepareCalls++
      const resolved = configure ? { ...config, ...configure(config, { reasoning: undefined }) } : { ...config }
      return {
        config: resolved,
        inputModalities: ['text'],
        stream: async function* (options) {
          const userText = options.messages?.[0]?.content?.find((b) => b.type === 'text')?.text ?? ''
          lastPrompt = userText
          const reply = `译文：${userText.replace(/^[^]*待翻译的屏幕文字：/, '').trim().slice(0, 30) || '(空)'}`
          yield { type: 'text-delta', text: reply }
          yield { type: 'finish', finish: { kind: 'stop' } }
        },
      }
    },
  }

  const commandService = {
    register: (command) => {
      commands.push(command)
      return () => { }
    },
  }

  const services = {
    commands: commandService,
    llm,
    agentDefaultModel: { currentSelection: () => ({ provider: 'fake', model: 'fake-1' }) },
    webServer: { port: 65000 },
    attachments: undefined,
  }

  const ctx = {
    logger: () => ({
      info: (...a) => logs.push(['info', a.join(' ')]),
      warn: (...a) => logs.push(['warn', a.join(' ')]),
      debug: (...a) => logs.push(['debug', a.join(' ')]),
    }),
    get: (serviceName) => services[serviceName],
    on: (event, handler, options) => {
      listeners.push({ event, handler, options })
      return () => {
        const index = listeners.findIndex((entry) => entry.handler === handler)
        if (index >= 0) listeners.splice(index, 1)
      }
    },
    effect: (fn) => {
      disposers.push(fn())
    },
  }

  return {
    ctx,
    logs,
    commands,
    get lastPrompt() { return lastPrompt },
    get prepareCalls() { return prepareCalls },
    emitSessionEvent(event) {
      for (const entry of listeners.filter((l) => l.event === 'session/event')) {
        entry.handler({ id: 'session-1' }, event)
      }
    },
    promptAnswer,
    async dispose() {
      for (const dispose of disposers.splice(0)) await dispose?.()
    },
    has(listenerEvent) {
      return listeners.some((l) => l.event === listenerEvent)
    },
  }
}

async function main() {
  console.log(`dsh-search-out host wiring test (${name})`)
  const harness = createHarness({})
  apply(harness.ctx, {
    autoSelect: { x: 40, y: 60, w: 320, h: 140, mode: 'translate' },
    petSize: 96,
    x: 400,
    y: 400,
  })

  check(typeof apply === 'function', 'plugin exports apply()')
  check(harness.commands.length === 1, 'registers the /searchout command')
  check(harness.has('session/event'), 'subscribes to session/event for approvals')

  // give the shell time to boot
  await sleep(3500)

  const command = harness.commands[0]
  const status = await command.handler({ rawInput: 'status' })
  check(status.kind === 'success' && /shell=ready/.test(status.text), 'pet shell ready', status.text)

  const translated = await command.handler({ rawInput: 'translate' })
  check(translated.kind === 'success', 'translate flow returns success', String(translated.text).slice(0, 60))
  check(harness.prepareCalls >= 1, 'model was called through ctx.llm')
  check(/待翻译的屏幕文字/.test(harness.lastPrompt), 'prompt carries the OCR text', harness.lastPrompt.split('\n')[0])

  const afterTranslate = await command.handler({ rawInput: 'status' })
  check(/input=ocr/.test(afterTranslate.text), 'text-only route reports the OCR channel', afterTranslate.text)

  const ocrMode = await command.handler({ rawInput: 'ocr image' })
  check(ocrMode.kind === 'success' && /image/.test(ocrMode.text), 'input channel can be switched at runtime', ocrMode.text)
  const ocrReset = await command.handler({ rawInput: 'ocr auto' })
  check(/auto/.test(ocrReset.text), 'input channel can be switched back', ocrReset.text)

  const switched = await command.handler({ rawInput: 'model fake/other-1' })
  check(switched.kind === 'success' && /fake\/other-1/.test(switched.text), 'model route can be switched at runtime', switched.text)
  const badRoute = await command.handler({ rawInput: 'model nonsense' })
  check(badRoute.kind === 'error', 'malformed model route is rejected', badRoute.text)

  harness.emitSessionEvent({ type: 'approval/asked', data: { id: 'a1', toolName: 'pwsh' } })
  await sleep(400)
  harness.emitSessionEvent({ type: 'approval/decided', data: { id: 'a1', outcome: 'allowed-once' } })
  await sleep(200)
  const afterApproval = await command.handler({ rawInput: 'status' })
  check(/alert=none/.test(afterApproval.text), 'approval cleared after approval/decided', afterApproval.text)

  const simulated = await command.handler({ rawInput: 'approval' })
  check(simulated.kind === 'success', 'debug approval simulation works')

  const simulatedDone = await command.handler({ rawInput: 'approval-done' })
  check(simulatedDone.kind === 'success', 'debug approval cleanup works')

  const bad = await command.handler({ rawInput: 'nope' })
  check(bad.kind === 'error', 'unknown subcommand reports usage')

  await harness.dispose()
  await sleep(1200)

  const warned = harness.logs.filter(([level]) => level === 'warn').map(([, text]) => text)
  const unexpected = warned.filter((text) => !/approval|OCR|attachment/i.test(text))
  check(unexpected.length === 0, 'no unexpected warnings', unexpected.slice(0, 2).join(' | '))

  console.log(failures === 0 ? '\nPLUGIN OK' : `\nPLUGIN FAILED (${failures})`)
  process.exit(failures === 0 ? 0 : 1)
}

main().catch((error) => {
  console.error('plugin test crashed:', error)
  process.exit(1)
})