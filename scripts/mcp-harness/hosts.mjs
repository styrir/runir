import { spawn } from 'node:child_process'
import { once } from 'node:events'
import { createInterface } from 'node:readline'
import { mkdirSync, readFileSync, writeFileSync, existsSync } from 'node:fs'
import { join } from 'node:path'
import { randomUUID } from 'node:crypto'

const json = JSON.stringify
function save(path, value) {
  writeFileSync(path, typeof value === 'string' ? value : json(value), { mode: 0o600 })
}

// Only the three checked-in commands from this disposable profile may be enabled.
async function codexHooks(env, cwd, plugin) {
  const dir = env.CODEX_HOME
  const template = JSON.parse(readFileSync(join(plugin, 'templates/user-hooks.json'), 'utf8')).hooks
  const scripts = { SessionStart: 'session_start', UserPromptSubmit: 'user_prompt', Stop: 'stop_capture' }
  const hooks = {}
  const commands = new Set()
  for (const [event, script] of Object.entries(scripts)) {
    const [group] = template[event]
    const command = '/usr/bin/env python3 "__PLUGIN_ROOT__/hooks/runir_' + script + '.py"'
    if (group.hooks.length !== 1 || group.hooks[0].command !== command) throw Error('unexpected hook template')
    group.hooks[0].command = command.replace('__PLUGIN_ROOT__', plugin)
    commands.add(group.hooks[0].command)
    hooks[event] = [group]
  }
  save(join(dir, 'hooks.json'), { hooks })
  save(join(dir, 'config.toml'), '[features]\nhooks = true\n')
  const child = spawn('codex', ['app-server'], { env, cwd, stdio: ['pipe', 'pipe', 'ignore'], timeout: 15000 })
  const closed = once(child, 'close')
  const request = (id, method, params) => child.stdin.write(json({ jsonrpc: '2.0', id, method, params }) + '\n')
  try {
    request(1, 'initialize', { clientInfo: { name: 'offline', version: '1' }, capabilities: {} })
    for await (const line of createInterface({ input: child.stdout })) {
      const msg = JSON.parse(line)
      if (msg.id === 1) request(2, 'hooks/list', { cwd })
      if (msg.id !== 2) continue
      const entries = msg.result.data.flatMap(group => group.hooks)
      if (entries.length !== 3) throw Error('unexpected hook inventory')
      return entries.map(h => {
        if (!commands.delete(h.command) || !h.key || !h.currentHash) throw Error('unrecognized hook')
        return '[hooks.state.' + json(h.key) + ']\nenabled=true\ntrusted_hash=' + json(h.currentHash)
      }).join('\n')
    }
    throw Error('hook discovery failed')
  } finally {
    child.kill()
    await closed
  }
}

export async function profile(host, home, cwd, base, keys, stage, scenario) {
  const plugin = join(stage, 'plugins/runir-' + host)
  const bundle = join(plugin, 'mcp/runir-mcp.mjs')
  const compatibility = host === 'pi' && !existsSync(bundle)
  const script = compatibility ? join(stage, 'plugins/runir-codex/mcp/runir-mcp.mjs') : bundle
  const env = { PATH: process.env.PATH, HOME: home, TMPDIR: home, PYTHONDONTWRITEBYTECODE: '1' }
  const mcp = keys && {
    RUNIR_MCP_CONTEXT_ENABLED: '1', RUNIR_CONTEXT_BASE: base, RUNIR_CONTEXT_TOKEN: keys.context,
    RUNIR_MCP_SOURCE_ENABLED: '1', RUNIR_SOURCE_BASE: base, RUNIR_SOURCE_TOKEN: keys.source,
    RUNIR_MCP_SESSION_SEARCH_ENABLED: '1', RUNIR_MCP_SESSION_READ_ENABLED: '1',
    RUNIR_SESSION_SEARCH_BASE: base, RUNIR_SESSION_SEARCH_TOKEN: keys.session,
    RUNIR_MCP_PROJECT: 'project:north',
  }
  if (keys) Object.assign(env, { RUNIR_BASE: base, RUNIR_USER_ID: 'fixture', RUNIR_HOOK_TOKEN: keys.hook })
  const desktop = keys && scenario === 'P4' && {
    command: process.execPath, args: [join(import.meta.dirname, 'desktop.mjs')],
    env: { TEST_BASE: base, TEST_GRANT: keys.desktop },
  }
  const sid = randomUUID()
  if (host === 'claudecode') {
    Object.assign(env, { ANTHROPIC_API_KEY: 'fixture', ANTHROPIC_BASE_URL: base,
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: '1', ENABLE_TOOL_SEARCH: 'false', ...mcp })
    const names = !keys ? [] : ['context', 'source', 'session_search', 'session_read'].map(k => 'mcp__plugin_runir-claudecode_runir__runir_' + k)
    if (scenario === 'P6') names.push('Read', 'Edit')
    if (desktop) {
      names.push('mcp__minni__timeline')
      save(join(home, 'desktop.json'), { mcpServers: { minni: desktop } })
    }
    return { bin: 'claude', env, args: (prompt, resume) => ['-p', prompt, '--output-format', 'json',
      '--model', 'claude-sonnet-4-6', '--tools', scenario === 'P6' ? 'Read,Edit' : '', '--max-turns', '6', resume ? '--resume' : '--session-id', sid,
      ...(desktop ? ['--mcp-config', join(home, 'desktop.json')] : []),
      ...(names.length ? ['--allowedTools', names.join(',')] : []),
      ...(keys ? ['--plugin-dir', plugin] : ['--bare'])] }
  }
  if (host === 'codex') {
    const dir = join(home, '.codex')
    mkdirSync(dir)
    Object.assign(env, { CODEX_HOME: dir, OPENAI_API_KEY: 'fixture' })
    const lines = [...(scenario === 'P6' ? ['sandbox_mode="workspace-write"'] : []), 'model="fixture"', 'model_provider="fixture"', '[model_providers.fixture]',
      'name="Fixture"', 'wire_api="responses"', 'env_key="OPENAI_API_KEY"', 'base_url=' + json(base + '/v1'),
      '[projects.' + json(cwd) + ']', 'trust_level="trusted"']
    if (keys) lines.push('[features]', 'hooks=true', await codexHooks(env, cwd, plugin),
      '[mcp_servers.runir]', 'command=' + json(process.execPath), 'args=' + json([script]),
      '[mcp_servers.runir.env]', ...Object.entries(mcp).map(([key, value]) => key + '=' + json(value)))
    if (desktop) lines.push('[mcp_servers.minni]', 'command=' + json(desktop.command),
      'args=' + json(desktop.args), '[mcp_servers.minni.env]',
      ...Object.entries(desktop.env).map(([k, v]) => k + '=' + json(v)))
    save(join(dir, 'config.toml'), lines.join('\n'))
    return { bin: 'codex', env, args: (prompt, resume) => ['exec', ...(resume ? ['resume', '--last'] : []),
      '--skip-git-repo-check', '-c', 'approval_policy="never"', prompt] }
  }
  const dir = join(home, 'agent')
  mkdirSync(dir)
  Object.assign(env, { PI_CODING_AGENT_DIR: dir, RUNIR_OM_DISABLED: '1' })
  save(join(dir, 'models.json'), { providers: { fixture: { baseUrl: base + '/v1',
    api: 'openai-completions', apiKey: 'fixture', models: [{ id: 'fixture', name: 'Fixture' }] } } })
  if (keys) save(join(dir, 'mcp.json'), { mcpServers: { ...(desktop && { minni: { ...desktop, exposure: 'direct' } }), runir: {
    command: process.execPath, args: [script], exposure: 'direct', env: mcp } } })
  return { bin: 'pi', env, compatibility, args: prompt => ['-p', '--offline', '--no-skills',
    '--no-context-files', '--no-prompt-templates', '--no-themes', '--provider', 'fixture',
    '--model', 'fixture', '--session', join(home, 'trial.jsonl'), '--thinking', 'off',
    ...(keys ? ['-e', join(plugin, 'extensions/runir-memory.ts')] : ['--no-extensions', '--no-mcp']), prompt] }
}
