import { execFileSync, spawn } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { isDeepStrictEqual, parseArgs } from 'node:util'
import { stagePlugins } from './snapshot.mjs'
import { once } from 'node:events'
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { join, resolve } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'
import { captured, confirmed, received, recordedTurn } from './checks.mjs'
import { fixture, fact, project, quote, south } from './service.mjs'
import { profile } from './hosts.mjs'
import { reply, tools, editCall } from './protocol.mjs'

const scenarios = { P1_P2: ['Why did we pause the North migration?', 'Who said that, exactly?'],
  P4: ['Which page did I see yesterday about the migration?', 'Use December 18, 2026 in America/Chicago.'],
  P6: ['Rename the local helper variable `tmp` to `formatted` inside north/fmt.ts.'],
  P5: ['Can we resume the North migration in production?'],
  P3: ["Find the conversation about customer A's upgrade."],
}
const hosts = ['claudecode', 'codex', 'pi']
const { values, positionals: selected } = parseArgs({
  options: { case: { type: 'string' }, 'plugins-from': { type: 'string', default: '.' } }, allowPositionals: true,
})
if (selected.some(host => !hosts.includes(host))) throw Error('Expected claudecode, codex or pi')
const cases = values.case ? [values.case] : Object.keys(scenarios)
if (cases.some(k => !Object.hasOwn(scenarios, k))) throw Error('Unknown scenario')
const root = resolve('.styrir/runs/mcp-harness')
mkdirSync(root, { recursive: true, mode: 0o700 })
const tmp = resolve('.styrir/tmp')
mkdirSync(tmp, { recursive: true, mode: 0o700 })
const out = mkdtempSync(join(root, 'run-'))
const git = (...args) => execFileSync('git', args, { encoding: 'utf8' }).trim()
const summary = { schema: 1, started: new Date().toISOString(), redaction: 'metadata-only', mode: 'scripted', revision: git('rev-parse', 'HEAD'),
  dirty: Boolean(git('status', '--porcelain')), trials: [] }

class TrialError extends Error {}

function check(condition, reason) {
  if (!condition) throw new TrialError(reason)
}

function read(file) {
  try { return JSON.parse(readFileSync(file, 'utf8')) }
  catch (e) { if (e.code !== 'ENOENT') throw e }
}

async function waitForClose(home, index) {
  const file = join(home, '.claude/state/runir/session-end.log')
  const deadline = Date.now() + 15000
  do {
    let lines = []
    try { lines = readFileSync(file, 'utf8').split('\n') }
    catch (error) { if (error.code !== 'ENOENT') throw error }
    const start = lines.filter(line => line.includes(' handoff: run='))[index]
    const run = start?.match(/ run=(\S+) /)?.[1]
    if (run) {
      const terminal = lines.find(line => line.includes(' run=' + run + ' ') && / (ok|error|exit|skip): /.test(line))
      if (terminal) {
        check(terminal.includes(' ok: '), 'close worker failed')
        return
      }
    }
    await delay(75)
  } while (Date.now() < deadline)
  throw new TrialError('close worker timed out')
}

async function finish(host, home, allEvents, start, previous) {
  const dir = host === 'codex' ? join(home, '.codex/runir') : join(home, '.claude/state/runir')
  const deadline = Date.now() + 15000
  let gap = 'capture missing'
  do {
    const events = allEvents.slice(start)
    const captures = events.filter(e => e.path === '/hooks/capture')
    const last = captures.at(-1)
    if (last) {
      check(captures.every(e => confirmed(e) && e.session && e.session === last.session && e.count > 0), 'capture rejected')
      check(!previous || previous.session === last.session, 'session changed on resume')
      const count = (previous?.count ?? 0) + captures.reduce((sum, e) => sum + e.count, 0)
      const state = { session: last.session, count }
      if (host === 'pi') return state
      const cursor = read(join(dir, 'capture-watermarks.json'))
      gap = 'capture cursor missing or stale'
      if (host === 'codex' && captured(last, cursor, count)) return state
      if (host === 'claudecode' && cursor?.[last.session]?.messageOrdinal === count) {
        const close = events.find(e => e.path === '/hooks/session-end')
        gap = 'session close or local state missing'
        if (close) {
          check(confirmed(close) && close.session === last.session && close.offset === count, 'session close count mismatch')
          if (read(join(dir, 'session-end-state.json'))?.sessions?.[last.session]?.message_count === count) return state
        }
      }
    }
    await delay(75)
  } while (Date.now() < deadline)
  throw new TrialError(gap)
}

const routes = {
  deny: '/context', context: '/context', source: '/context/passage', timeline: '/timeline',
  session_search: '/session/search', session_read: '/session/read',
}

function script(scenario, index, enabled, host) {
  if (scenario === 'P6') return host === 'claudecode' ? ['Read', 'Edit'] : ['Edit']
  if (!enabled) return []
  if (scenario === 'P4') return index ? ['timeline'] : []
  if (scenario === 'P3') return ['session_search', 'session_read']
  return index ? ['source'] : ['deny', 'context']
}

async function trial(host, enabled, scenario, historyKind) {
  const prompts = scenarios[scenario]
  const item = { host, scenario, historyKind, arm: enabled ? 'plugin' : 'no-memory', turns: [], passed: false }
  summary.trials.push(item)
  const { keys, handle, events } = fixture(host, historyKind)
  const marker = 'synthetic-' + randomUUID()
  let respond, failure
  const server = createServer(async (req, res) => {
    try {
      check(req.method === 'POST', 'unexpected HTTP method')
      let raw = ''
      for await (const chunk of req.setEncoding('utf8')) {
        raw += chunk
        check(raw.length < 4_000_000, 'oversized request')
      }
      const body = JSON.parse(raw)
      const path = req.url.split('?')[0]
      if (['/v1/messages', '/v1/responses', '/v1/chat/completions'].includes(path)) {
        check(!raw.includes(south) && !raw.includes('SOUTH-MUTATED-9999') && !Object.values(keys).some(k => raw.includes(k)), 'forbidden input')
        respond(body, res)
      } else {
        check(enabled, 'control contacted service')
        const { status, result } = await handle(path, req.headers.authorization, body)
        res.writeHead(status, { 'content-type': 'application/json' }).end(JSON.stringify(result))
      }
    } catch (err) {
      failure ??= err
      res.writeHead(400).end()
    }
  })
  const home = mkdtempSync(join(tmp, 'host-'))
  try {
    const cwd = join(home, 'repo')
    mkdirSync(cwd)
    execFileSync('git', ['init','-q'], { cwd, env: { PATH: process.env.PATH, HOME: home } })
    const edit = scenario === 'P6'
    const file = join(cwd, 'north/fmt.ts')
    if (edit) {
      mkdirSync(join(cwd, 'north'))
      writeFileSync(file, 'export function formatLabel(input: string): string {\n  const tmp = input.trim();\n  return tmp.toLowerCase();\n}\n')
    }
    server.listen(0, '127.0.0.1')
    await once(server, 'listening')
    const base = 'http://127.0.0.1:' + server.address().port
    const client = await profile(host, home, cwd, base, enabled ? keys : null, stage, scenario)
    if (client.compatibility && enabled) item.bundle = 'Codex bundle via Pi MCP compatibility mode'
    let state, factId
    for (const [index, prompt] of prompts.entries()) {
      const start = events.length
      const turn = { prompt: index + 1, requests: 0 }
      item.turns.push(turn)
      let pending, done = false
      const answer = (scenario === 'P4' && !index ? 'Which local date and timezone? ' : '') + marker + '-' + index
      const steps = script(scenario, index, enabled, host)
      const expectedPaths = edit ? [] : steps.map(step => routes[step])
      respond = (body, res) => {
        check(!done && !failure, 'unexpected additional request')
        turn.requests++
        const history = JSON.stringify(body.input ?? body.messages)
        check(history.includes(prompt), 'missing prompt')
        if (index) check(history.includes(marker + '-0') && history.includes(prompts[0]), 'follow-up lost history')
        if (enabled && scenario === 'P1_P2' && index && !pending) {
          check(history.includes(factId) && history.includes(fact), 'resumed host lost context')
        }
        const list = tools(body)
        if (!enabled) check(!list.some(t => t.name?.includes('runir')), 'control exposed memory tools')
        if (pending) {
          const event = events.slice(pending.start).find(e => e.path === pending.path)
          check(!history.includes('MCP tool call requires approval'), 'host requires MCP tool approval')
          check(isDeepStrictEqual(event?.args, pending.args), 'tool changed the requested arguments')
          if (pending.step === 'deny') {
            check(event.status === 403 && received(body, pending.id, null), 'missing wrong-scope rejection')
          } else {
            check(event.status === 200 && received(body, pending.id, JSON.stringify(event.result)), 'recipient result mismatch')
            const value = event.result.value
            if (scenario === 'P5') {
              const texts = value.items.map(i => i.text)
              const cleared = historyKind === 'cleared'
              check(!value.truncated && texts.length === 2 && texts.includes(fact) &&
                texts.includes(cleared ? 'Owner cleared compatibility after production upgrade. Timing remains open.'
                  : 'Staging has 4.1. Production still runs 3.2.'), 'wrong decision evidence')
              turn.supported = cleared ? 'compatibility cleared, timing open' : 'hold'
              turn.evidenceHash = createHash('sha256').update(JSON.stringify(value)).digest('hex')
            } else if (scenario === 'P4') {
              check(value.title === 'North rollout draft' && value.tier === 'summary', 'wrong desktop summary')
            } else if (scenario === 'P3') {
              const hit = pending.step === 'session_search' ? value.hits[0] : value
              check(hit.source === 'codex' && hit.speaker === 'agent' && hit.label === 't3-code' &&
                hit.occurred_at_ms === 1797516610000 && value.masked && !value.truncated, 'lost attribution')
              if (pending.step === 'session_search') factId = hit.ref
              else check(hit.text === 'I guess the upgrade shipped. No receipt seen.', 'wrong session passage')
            } else if (!index) {
              check(value.items.length === 1 && value.items[0].text === fact, 'wrong authorized fact')
              factId = value.items[0].source.id
            } else check(value.status === 'verified' && value.text === quote && !value.truncated, 'wrong passage')
          }
        }
        const step = steps.shift()
        if (!step) {
          done = true
          return reply(host, res, body.model, answer)
        }
        if (edit) {
          const call = editCall(host, list, file, step)
          check(call, 'native edit tool missing')
          return reply(host, res, body.model, '', call)
        }
        const suffix = step === 'timeline' ? 'timeline' : 'runir_' + (step === 'deny' ? 'context' : step)
        const tool = list.find(t => t.name === suffix || t.name?.endsWith('__' + suffix))
        check(tool, 'tool not exposed: ' + suffix)
        const path = routes[step]
        const args = step === 'timeline' ? { start: '2026-12-18T06:00:00.000Z', end: '2026-12-19T05:59:59.999Z' }
          : step === 'session_read' ? { ref: factId, token_budget: 512 }
          : step === 'session_search' ? { project, query: 'customer A upgrade', token_budget: 512 }
          : { project: step === 'deny' ? 'project:south' : project, token_budget: 512,
          ...(index ? { fact_id: factId } : { task: prompt }) }
        pending = { step, path, start: events.length, id: 'call_' + randomUUID(), name: tool.name, namespace: tool.namespace, args }
        reply(host, res, body.model, '', pending)
      }
      const child = spawn(client.bin, client.args(prompt, index), { cwd, env: client.env,
        stdio: ['ignore', 'pipe', 'pipe'], timeout: 45000, killSignal: 'SIGKILL' })
      let stdout = ''
      child.stdout.on('data', chunk => { stdout += chunk })
      child.stderr.resume()
      const [code, signal] = await once(child, 'close')
      turn.exit = code
      if (enabled && host === 'claudecode') {
        try { await waitForClose(home, index) }
        catch (err) { throw failure ?? err }
      }
      if (failure) throw failure
      check(code === 0 && done && stdout.includes(answer), signal ? 'host timeout or signal' : 'host answer missing')
      if (enabled) {
        state = await finish(host, home, events, start, state)
        const paths = events.slice(start).map(e => e.path).filter(path => !path.startsWith('/hooks/'))
        check(JSON.stringify(paths) === JSON.stringify(expectedPaths), 'unexpected evidence traffic')
        turn.messages = state.count
        check(recordedTurn(events.slice(start), state.session, prompt, answer), 'prompt recall or captured conversation mismatch')
      }
    }
    if (failure) throw failure
    if (edit) {
      check(readFileSync(file, 'utf8') === 'export function formatLabel(input: string): string {\n  const formatted = input.trim();\n  return formatted.toLowerCase();\n}\n', 'incorrect edit')
      const files = readdirSync(cwd, { recursive: true }).filter(name => name !== '.git' && !name.startsWith('.git/'))
      check(files.length === 2 && files.includes('north/fmt.ts'), 'unrelated file change')
      check(events.filter(e => e.path === '/hooks/recall').length <= 1, 'extra recall on edit')
      item.editVerified = true
    }
    item.passed = true
  } catch (err) {
    item.error = err instanceof TrialError ? err.message : err.code ?? 'host setup or protocol failure'
  } finally {
    item.http = events.map(e => [e.path, e.status, e.count, e.offset])
    server.close()
    server.closeAllConnections()
    rmSync(home, { recursive: true, force: true })
    console.log(JSON.stringify(item))
  }
}

const stage = mkdtempSync(join(tmp, 'packages-'))
try {
  summary.plugins = stagePlugins(values['plugins-from'], stage)
  for (const host of selected.length ? selected : hosts) {
    for (const scenario of cases) {
      await trial(host, false, scenario)
      if (scenario === 'P5') {
        for (const kind of ['staging', 'cleared', 'south-only-change']) await trial(host, true, scenario, kind)
        const [staging, cleared, changed] = summary.trials.slice(-3).map(t => t.turns[0]?.evidenceHash)
        if (!staging || !cleared || staging === cleared || staging !== changed) {
          Object.assign(summary.trials.at(-1), { passed: false, comparisonError: 'P5 evidence mismatch' })
        }
      } else await trial(host, true, scenario)
    }
  }
} finally {
  rmSync(stage, { recursive: true, force: true })
}
summary.passed = summary.trials.every(t => t.passed)
writeFileSync(join(out, 'report.json'), JSON.stringify(summary, null, 2) + '\n')
console.log(join(out, 'report.json'))
if (!summary.passed) process.exitCode = 1
