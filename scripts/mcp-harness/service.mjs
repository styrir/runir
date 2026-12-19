import { randomBytes } from 'node:crypto'
import { createContextAuthority } from '../../src/app/context-authority.ts'
import { createProjectContextService } from '../../src/app/project-context.ts'
import { createProjectPassageService } from '../../src/app/project-passage.ts'

export const project = 'project:north'
export const south = 'SOUTH-PROD-8841'
export const fact = 'North is paused because customer A needs legacy XML on client 3.2.'
export const quote = 'Pause North. Customer A still needs the XML payload that v2 removes.'

export function fixture(client, historyKind) {
  const token = prefix => prefix + '_' + randomBytes(32).toString('hex')
  const keys = { hook: token('rhk'), context: token('rctx'), source: token('rpsg'), session: token('rses'), desktop: token('fixture') }
  const authority = createContextAuthority()
  const principal = { principalRef: 'trial', userId: 'fixture', client, provider: 'scripted' }
  const session = authority.bindSession({}, principal)
  for (const operation of ['context', 'passage']) authority.grant({ ...principal, project, operation })
  const id = historyKind ? 'pause' : randomBytes(10).toString('hex')
  const correction = historyKind === 'cleared' ? 'Owner cleared compatibility after production upgrade. Timing remains open.'
    : 'Staging has 4.1. Production still runs 3.2.'
  const records = new Map([[project, historyKind ? [fact, correction] : [fact]],
    ['project:south', [historyKind === 'south-only-change' ? 'SOUTH-MUTATED-9999' : south]]])
  const service = createProjectContextService(authority.withContext, async ({ scope }) => ({
    hits: records.get(scope.project).map((text, index) => ({ userId: principal.userId, project: scope.project, active: true, scope: 'user',
      score: index + 1, sourceType: 'semiote', id: index ? 'correction' : id, text })),
    hasMore: false,
  }))
  const passage = createProjectPassageService(authority.withPassage, async ({ factId }) =>
    factId !== id ? { status: 'denied' } : { status: 'verified', passage: {
      factId, factText: fact, role: 'user', client: 'claudecode', text: quote,
      occurredAt: '2026-12-18T08:00:00Z', truncated: false,
    } })
  const ref = 'sref_' + randomBytes(48).toString('hex')
  const attribution = { source: 'codex', label: 't3-code', speaker: 'agent', occurred_at_ms: 1797516610000 }
  const routes = new Map([
    ['/timeline', [keys.desktop, body => {
      const start = Date.parse(body.start)
      const end = Date.parse(body.end)
      if (start !== Date.UTC(2026, 11, 18, 6) || end !== start + 86400000 - 1) {
        return { ok: false, code: 'range_denied' }
      }
      return { ok: true, value: { title: 'North rollout draft', tier: 'summary' } }
    }]],
    ['/session/search', [keys.session, body => body.project !== project ? { ok: false, code: 'session_search_denied' }
      : { ok: true, value: { untrusted: true, masked: true,
        hits: [{ ref, ...attribution, snippet: 'I guess the upgrade shipped.', snippet_truncated: false }],
        truncated: false, has_more: false,
        freshness: { authorized_newest_ms: attribution.occurred_at_ms, sources: [{ source: 'codex', status: 'indexed' }] } } }]],
    ['/session/read', [keys.session, body => body.ref !== ref ? { ok: false, code: 'session_read_denied' }
      : { ok: true, value: { untrusted: true, masked: true, ...attribution,
        text: 'I guess the upgrade shipped. No receipt seen.', truncated: false } }]],
    ['/context', [keys.context, body => service.assemble(session, body)]],
    ['/context/passage', [keys.source, body => passage.deliver(session, body)]],
    ['/hooks/recall', [keys.hook, () => ({ ok: true, prependContext: '' })]],
    ['/hooks/capture', [keys.hook, () => ({ ok: true, factsFound: 0, skipped: false })]],
    ['/hooks/session-end', [keys.hook, () => ({ ok: true, skipped: false })]],
  ])
  const events = []
  async function handle(path, auth, body) {
    const route = routes.get(path)
    if (!route || auth !== 'Bearer ' + route[0]) throw Error('Unexpected route or credential')
    const result = await route[1](body)
    const status = result.ok ? 200 : result.code?.endsWith('_denied') ? 403 : 400
    events.push({ path, status, session: body.sessionId, prompt: body.prompt, messages: body.messages, count: body.messages?.length,
      offset: body.messageOffset, skipped: result.skipped, reason: result.reason, error: result.error,
      args: path.startsWith('/hooks/') ? undefined : body, result })
    return { status, result }
  }
  return { keys, events, handle }
}
