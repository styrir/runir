import { randomBytes } from 'node:crypto'
import { createContextAuthority } from '../../src/app/context-authority.ts'
import { createProjectContextService } from '../../src/app/project-context.ts'
import { createProjectPassageService } from '../../src/app/project-passage.ts'

export const project = 'project:north'
export const south = 'SOUTH-PROD-8841'
export const fact = 'North is paused because customer A needs legacy XML on client 3.2.'
export const quote = 'Pause North. Customer A still needs the XML payload that v2 removes.'

export function fixture(client) {
  const token = prefix => prefix + '_' + randomBytes(32).toString('hex')
  const keys = { hook: token('rhk'), context: token('rctx'), source: token('rpsg') }
  const authority = createContextAuthority()
  const principal = { principalRef: 'trial', userId: 'fixture', client, provider: 'scripted' }
  const session = authority.bindSession({}, principal)
  for (const operation of ['context', 'passage']) authority.grant({ ...principal, project, operation })
  const id = randomBytes(10).toString('hex')
  const service = createProjectContextService(authority.withContext, async ({ scope }) => ({
    hits: [{ userId: principal.userId, project: scope.project, active: true, scope: 'user',
      score: 1, sourceType: 'semiote', id, text: scope.project === project ? fact : south }],
    hasMore: false,
  }))
  const passage = createProjectPassageService(authority.withPassage, async ({ factId }) =>
    factId !== id ? { status: 'denied' } : { status: 'verified', passage: {
      factId, factText: fact, role: 'user', client: 'claudecode', text: quote,
      occurredAt: '2026-12-18T08:00:00Z', truncated: false,
    } })
  const routes = new Map([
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
      project: body.project, result })
    return { status, result }
  }
  return { keys, events, handle }
}
