import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { mkdirSync, readFileSync, realpathSync, statSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'

// Stage one immutable input set for all arms. Never load an untracked host config.
export function stagePlugins(source, target) {
  const git = (...args) => execFileSync('git', args, { cwd: source, encoding: 'utf8' })
  const paths = ['plugins/runir-claudecode', 'plugins/runir-codex', 'plugins/runir-pi']
  const hash = createHash('sha256')
  const root = realpathSync(source)
  if (git('rev-parse', '--show-toplevel').trim() !== root) throw Error('Expected a checkout root')
  for (const name of git('ls-files', '-z', '--', ...paths).split('\0').filter(Boolean)) {
    const file = join(root, name)
    if (realpathSync(file) !== file || !statSync(file).isFile()) throw Error('Expected regular plugin files')
    const content = readFileSync(file)
    const mode = statSync(file).mode & 0o777
    hash.update(JSON.stringify([name, mode, content.length])).update(content)
    const dest = join(target, name)
    mkdirSync(dirname(dest), { recursive: true })
    writeFileSync(dest, content, { mode })
  }
  return { revision: git('rev-parse', 'HEAD').trim(),
    modified: Boolean(git('diff', '--name-only', 'HEAD', '--', ...paths)), sha256: hash.digest('hex') }
}
