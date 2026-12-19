// Deterministic protocol peer only. There is no upstream provider or inference path.
import { randomUUID } from 'node:crypto'

const json = JSON.stringify
const usage = { input_tokens: 10, output_tokens: 4, total_tokens: 14 }

export function tools(body) {
  return (body.tools ?? []).flatMap(t => t.type === 'namespace'
    ? t.tools.map(sub => ({ ...sub, namespace: t.name }))
    : [t.function ?? t])
}

export function reply(host, res, model, text, call) {
  const id = 'msg_' + randomUUID()
  const event = (type, data) => res.write('event: ' + type + '\ndata: ' + json({ type, ...data }) + '\n\n')
  if (host === 'claudecode') {
    const block = call ? { type: 'tool_use', id: call.id, name: call.name, input: call.args } : { type: 'text', text }
    res.writeHead(200, { 'content-type': 'text/event-stream' })
    event('message_start', { message: { id, model, type: 'message', role: 'assistant', content: [], stop_reason: null, usage } })
    event('content_block_start', { index: 0, content_block: call ? { ...block, input: {} } : { type: 'text', text: '' } })
    event('content_block_delta', { index: 0, delta: call
      ? { type: 'input_json_delta', partial_json: json(call.args) }
      : { type: 'text_delta', text } })
    event('content_block_stop', { index: 0 })
    event('message_delta', { delta: { stop_reason: call ? 'tool_use' : 'end_turn', stop_sequence: null }, usage })
    event('message_stop', {})
    res.end()
    return
  }
  res.writeHead(200, { 'content-type': 'text/event-stream' })
  if (host === 'codex') {
    const item = call
      ? { id: 'fc_' + call.id, type: 'function_call', status: 'completed', call_id: call.id,
          namespace: call.namespace, name: call.name, arguments: json(call.args) }
      : { id, type: 'message', status: 'completed', role: 'assistant',
          content: [{ type: 'output_text', text, annotations: [] }] }
    const response = { id: 'resp_' + id, object: 'response', model }
    event('response.created', { response: { ...response, status: 'in_progress', output: [] } })
    event('response.output_item.added', { output_index: 0, item })
    if (!call) event('response.output_text.delta', { item_id: id, output_index: 0, content_index: 0, delta: text })
    event('response.output_item.done', { output_index: 0, item })
    event('response.completed', { response: { ...response, status: 'completed', output: [item], usage } })
  } else {
    const delta = call ? { tool_calls: [{ index: 0, id: call.id, type: 'function',
      function: { name: call.name, arguments: json(call.args) } }] } : { content: text }
    const chunk = (data, finish) => res.write('data: ' + json({ id, object: 'chat.completion.chunk',
      model, created: 1, choices: [{ index: 0, delta: data, finish_reason: finish }] }) + '\n\n')
    chunk({ role: 'assistant', ...delta }, null)
    chunk({}, call ? 'tool_calls' : 'stop')
    res.write('data: [DONE]\n\n')
  }
  res.end()
}

// Only the invented repository file can be targeted. The expected final bytes
// are checked separately from the host's acknowledgement.
export function editCall(host, list, file, step) {
  const oldText = '  const tmp = input.trim();\n  return tmp.toLowerCase();'
  const newText = '  const formatted = input.trim();\n  return formatted.toLowerCase();'
  const id = 'call_' + randomUUID()
  const name = host === 'codex' ? 'exec_command' : host === 'pi' ? 'edit' : step
  const tool = list.find(t => t.name === name)
  if (!tool) return null
  if (host === 'codex') {
    return { id, name, args: {
      login: false, cmd: "sed 's/tmp/formatted/g' north/fmt.ts > north/edited && mv -f north/edited north/fmt.ts",
    } }
  }
  if (host === 'pi') {
    const args = tool.parameters.properties.edits
      ? { path: 'north/fmt.ts', edits: [{ oldText, newText }] } : { path: 'north/fmt.ts', oldText, newText }
    return { id, name, args }
  }
  return { id, name, args: step === 'Read' ? { file_path: file }
    : { file_path: file, old_string: oldText, new_string: newText } }
}
