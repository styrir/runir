export function confirmed(event) {
  return event?.status === 200 && event.skipped === false && !event.error && !event.reason
}

export function captured(event, cursors, expected) {
  return confirmed(event) && expected > 0 && event.count > 0 &&
    cursors?.[event.session]?.messageCount === expected
}
// Inspect the last tool result, never a substring of the entire chat history.
export function received(body, id, expected) {
  const last = (body.input ?? body.messages).at(-1)
  let content
  if (last.type === 'function_call_output' && last.call_id === id) content = last.output
  else if (last.role === 'tool' && last.tool_call_id === id) content = last.content
  else if (last.role === 'user' && Array.isArray(last.content)) {
    const results = last.content.filter(b => b.type === 'tool_result')
    if (results.length !== 1 || results[0].tool_use_id !== id || Boolean(results[0].is_error) !== (expected === null)) return false
    content = results[0].content
  }
  const matches = text => expected === null ? text.startsWith('context_denied:') : text.trim() === expected
  if (typeof content === 'string') return matches(content)
  if (!Array.isArray(content)) return false
  const reminder = /^<system-reminder>\n<total_tokens>\d+ tokens left<\/total_tokens>\n<\/system-reminder>$/
  const data = content.filter(b => !reminder.test(b.text) && !/^Wall time: [0-9.]+ seconds?\nOutput:$/.test(b.text))
  return data.length === 1 && ['text', 'input_text'].includes(data[0].type) && matches(data[0].text)
}

export function recordedTurn(events, session, prompt, answer) {
  const own = events.filter(e => e.session === session && e.status === 200)
  const messages = own.filter(e => e.path === '/hooks/capture').flatMap(e => e.messages)
  const user = messages.findIndex(m => m.role === 'user' && m.content === prompt)
  return own.some(e => e.path === '/hooks/recall' && e.prompt === prompt) &&
    user >= 0 && messages.slice(user + 1).some(m => m.role === 'assistant' && m.content === answer)
}
