// A summaries-only test peer. No native desktop service or owner data.
import { createInterface } from 'node:readline'

const timeline = {
  name: 'timeline', description: 'Read a synthetic desktop summary for a local day.',
  annotations: { readOnlyHint: true, destructiveHint: false, openWorldHint: false },
  inputSchema: { type: 'object', properties: { start: { type: 'string' }, end: { type: 'string' } },
    required: ['start', 'end'], additionalProperties: false },
}

for await (const line of createInterface({ input: process.stdin })) {
  const { id, method, params } = JSON.parse(line)
  if (id === undefined) continue
  let result
  if (method === 'initialize') result = { protocolVersion: params.protocolVersion,
    capabilities: { tools: {} }, serverInfo: { name: 'fixture', version: '1' } }
  if (method === 'tools/list') result = { tools: [timeline] }
  if (method === 'ping') result = {}
  if (method === 'tools/call' && params.name === timeline.name) {
    const response = await fetch(process.env.TEST_BASE + '/timeline', {
      method: 'POST', redirect: 'error', signal: AbortSignal.timeout(5000),
      headers: { authorization: 'Bearer ' + process.env.TEST_GRANT },
      body: JSON.stringify(params.arguments),
    })
    result = { content: [{ type: 'text', text: await response.text() }], isError: !response.ok }
  }
  const reply = result ? { result } : { error: { code: -32601, message: 'Unsupported' } }
  console.log(JSON.stringify({ jsonrpc: '2.0', id, ...reply }))
}
