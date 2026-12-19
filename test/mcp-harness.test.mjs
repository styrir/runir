import { test } from 'vitest'
import assert from 'node:assert/strict'
import { captured, received, recordedTurn } from '../scripts/mcp-harness/checks.mjs'

test('capture requires a successful response and progress in the same session', () => {
  const ok = { status: 200, skipped: false, session: 'north', count: 2 }
  const recall = { prompt: 'Who?', session: 'north', status: 200, path: '/hooks/recall' }
  const capture = { ...ok, path: '/hooks/capture', messages: [
    { role: 'user', content: 'Who?' }, { role: 'assistant', content: 'Sam' },
  ] }
  const current = (r, c) => recordedTurn([r, c], 'north', 'Who?', 'Sam')
  assert.equal(current(recall, capture), true)
  assert.equal(current({ ...recall, prompt: '' }, capture), false)
  assert.equal(current({ ...recall, session: 'south' }, capture), false)
  assert.equal(current(recall, { ...capture, messages: [{ role: 'assistant', content: 'Earlier' }] }), false)
  const cursor = { north: { messageCount: 2 } }
  assert.equal(captured(ok, cursor, 2), true)
  for (const bad of [{ status: 500 }, { skipped: true }, { reason: 'pipeline_error' }, { error: true }]) {
    assert.equal(captured({ ...ok, ...bad }, cursor, 2), false)
  }
  for (const stale of [null, { south: { messageCount: 2 } }, { north: { messageCount: 1 } }]) {
    assert.equal(captured(ok, stale, 2), false)
  }
})

test('a matching result must belong to the scripted call in the current turn', () => {
  const expected = '{"ok":true}'
  const block = { type: 'text', text: expected }
  const tool = { type: 'tool_result', tool_use_id: 'read', content: [block] }
  const body = { messages: [{ role: 'user', content: [tool] }] }
  assert.equal(received(body, 'read', expected), true)
  assert.equal(received(body, 'other', expected), false)
  block.text += '\n'
  tool.content.push({ type: 'text', text: '<system-reminder>\n<total_tokens>123 tokens left</total_tokens>\n</system-reminder>' })
  assert.equal(received(body, 'read', expected), true)
  tool.content.push({ type: 'text', text: 'another claim' })
  assert.equal(received(body, 'read', expected), false)

  const earlier = { role: 'user', content: [{ ...tool, content: expected }] }
  body.messages.unshift(earlier)
  tool.tool_use_id = 'new-call'
  assert.equal(received(body, 'read', expected), false)
  tool.tool_use_id = 'read'
  tool.is_error = true
  tool.content = 'context_denied: no grant'
  assert.equal(received(body, 'read', null), true)
  assert.equal(received(body, 'wrong', null), false)
  tool.content = 'approval required'
  assert.equal(received(body, 'read', null), false)
})
