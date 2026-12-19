import {parseArgs} from 'node:util'
import {readFileSync} from 'node:fs'
import {createHash} from 'node:crypto'

const {values: cfg, tokens} = parseArgs({ tokens:true, options:{
  ...Object.fromEntries(['host','arm','probe','history','scope','candidate'].map(k=>[k,{type:'string'}])),
  preflight:{type:'boolean'},live:{type:'boolean'}
}})
if (new Set(tokens.map(t=>t.name)).size !== tokens.length) throw Error('Duplicate option')
if (cfg.preflight && (cfg.live || cfg.scope || cfg.arm==='no-memory')) throw Error('Invalid preflight combination')
if (!cfg.preflight && !['vk-4800','vk-4802'].includes(cfg.scope)) throw Error('Invalid scope')
if (!['claudecode','pi','codex'].includes(cfg.host)) throw Error('Invalid host')
if (!['original','candidate','no-memory'].includes(cfg.arm)) throw Error('Invalid arm')
if (!['P1_P2','P3','P4','P5','P6'].includes(cfg.probe)) throw Error('Invalid probe')
if (!(cfg.probe==='P5'?['staging','cleared','south']:['staging']).includes(cfg.history)) throw Error('Invalid history')
const bytes = readFileSync(new URL('north-south-corpus.json',import.meta.url))
if(createHash('sha256').update(bytes).digest('hex') !== '9cc0d362e90665cabe1c7119f10a311b8ab553739bf4e218f27dc14b1dee32da') throw Error('Fixture drift')
const corpus=JSON.parse(bytes)
const prompts=cfg.probe.split('_').map(id=>corpus.probes.find(p=>p.id===id).prompt)
if (!cfg.live && !cfg.preflight) console.log(JSON.stringify({mode:'offline',prompts}))
else {
  const {run}=await import('./driver.mjs')
  await run(cfg)
}
