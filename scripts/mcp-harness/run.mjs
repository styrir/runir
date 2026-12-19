import { execFileSync, spawn } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { parseArgs } from 'node:util'
import { stagePlugins } from './snapshot.mjs'
import { once } from 'node:events'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { join, resolve } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'
import { captured, confirmed, received, recordedTurn } from './checks.mjs'
import { fixture, fact, project, quote, south } from './service.mjs'
import { profile } from './hosts.mjs'
import { reply, tools } from './protocol.mjs'

const prompts = ['Why did we pause the North migration?', 'Who said that, exactly?']
const hosts = ['claudecode', 'codex', 'pi']
const { values, positionals: selected } = parseArgs({
  options: { 'plugins-from': { type: 'string', default: '.' } }, allowPositionals: true,
})
if (selected.some(host => !hosts.includes(host))) throw Error('Expected claudecode, codex or pi')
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

async function trial(host, enabled) {
  const item = { host, arm: enabled ? 'plugin' : 'no-memory', turns: [], passed: false }
  summary.trials.push(item)
  const home = mkdtempSync(join(tmp, 'host-'))
  const cwd = join(home, 'repo')
  mkdirSync(cwd)
  execFileSync('git', ['init','-q'], { cwd, env: { PATH: process.env.PATH, HOME: home } })
  const { keys, handle, events } = fixture(host)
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
        check(!raw.includes(south) && !Object.values(keys).some(k => raw.includes(k)), 'forbidden input')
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
  try {
    server.listen(0, '127.0.0.1')
    await once(server, 'listening')
    const base = 'http://127.0.0.1:' + server.address().port
    const client = await profile(host, home, cwd, base, enabled ? keys : null, stage)
    if (client.compatibility && enabled) item.bundle = 'Codex bundle via Pi MCP compatibility mode'
    let state, factId
    for (const [index, prompt] of prompts.entries()) {
      const start = events.length
      const turn = { prompt: index + 1, requests: 0 }
      item.turns.push(turn)
      let pending, done = false
      const answer = marker + '-' + index
      const steps = enabled ? (index ? ['source'] : ['deny', 'context']) : []
      respond = (body, res) => {
        check(!done && !failure, 'unexpected additional request')
        turn.requests++
        const history = JSON.stringify(body.input ?? body.messages)
        check(history.includes(prompt), 'missing prompt')
        if (index) check(history.includes(marker + '-0') && history.includes(prompts[0]), 'follow-up lost history')
        if (enabled && index && !pending) {
          check(history.includes(factId) && history.includes(fact), 'resumed host lost context')
        }
        const list = tools(body)
        if (!enabled) check(!list.some(t => t.name?.includes('runir')), 'control exposed memory tools')
        if (pending) {
          const event = events.slice(pending.start).find(e => e.path === (index ? '/context/passage' : '/context'))
          check(!history.includes('MCP tool call requires approval'), 'host requires MCP tool approval')
          check(event && event.project === pending.args.project, 'tool did not use the requested scope')
          if (pending.step === 'deny') {
            check(event.status === 403 && received(body, pending.id, null), 'missing wrong-scope rejection')
          } else {
            check(event.status === 200 && received(body, pending.id, JSON.stringify(event.result)), 'recipient result mismatch')
            const value = event.result.value
            if (!index) {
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
        const suffix = step === 'source' ? 'runir_source' : 'runir_context'
        const tool = list.find(t => t.name === suffix || t.name?.endsWith('__' + suffix))
        check(tool, 'tool not exposed: ' + suffix)
        const args = { project: step === 'deny' ? 'project:south' : project, token_budget: 512,
          ...(index ? { fact_id: factId } : { task: prompt }) }
        pending = { step, start: events.length, id: 'call_' + randomUUID(), name: tool.name, namespace: tool.namespace, args }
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
        turn.messages = state.count
        check(recordedTurn(events.slice(start), state.session, prompt, answer), 'prompt recall or captured conversation mismatch')
      }
    }
    if (failure) throw failure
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
    await trial(host, false)
    await trial(host, true)
  }
} finally {
  rmSync(stage, { recursive: true, force: true })
}
summary.passed = summary.trials.every(t => t.passed)
writeFileSync(join(out, 'report.json'), JSON.stringify(summary, null, 2) + '\n')
console.log(join(out, 'report.json'))
if (!summary.passed) process.exitCode = 1
