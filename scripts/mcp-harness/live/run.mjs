import {parseArgs} from 'node:util'
import {readFileSync} from 'node:fs'
import {createHash} from 'node:crypto'

const {values: cfg, tokens} = parseArgs({ tokens:true, options:{
  ...Object.fromEntries(['host','arm','probe','history','scope','candidate'].map(k=>[k,{type:'string'}])),
  preflight:{type:'boolean'},live:{type:'boolean'}
}})
if (new Set(tokens.map(t=>t.name)).size !== tokens.length ||
    (cfg.preflight ? (cfg.live || cfg.scope || cfg.arm==='no-memory') : !['vk-4800','vk-4802'].includes(cfg.scope)) ||
    !['claudecode','pi','codex'].includes(cfg.host) ||
    !['original','candidate','no-memory'].includes(cfg.arm) ||
    !['P1_P2','P3','P4','P5','P6'].includes(cfg.probe) ||
    !(cfg.probe==='P5'?['staging','cleared','south']:['staging']).includes(cfg.history))
  throw Error('Select one authorized scope, host, arm, probe and history')
const bytes = readFileSync(new URL('north-south-corpus.json',import.meta.url))
if(createHash('sha256').update(bytes).digest('hex') !== '9cc0d362e90665cabe1c7119f10a311b8ab553739bf4e218f27dc14b1dee32da') throw Error('Fixture drift')
const corpus=JSON.parse(bytes)
const prompts=cfg.probe.split('_').map(id=>corpus.probes.find(p=>p.id===id).prompt)
if (!cfg.live && !cfg.preflight) console.log(JSON.stringify({mode:'offline',prompts}))
else {
  const {run}=await import('./driver.mjs')
  await run(cfg)
}
