import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { join } from 'node:path'

const plan = (...flags) => spawnSync(process.execPath, [join(import.meta.dirname, 'run.mjs'),
  '--host=pi', '--arm=candidate', '--probe=P5', '--history=cleared', ...flags], {encoding:'utf8'})
assert.equal(plan('--scope=other').status, 1)
const dry = plan('--scope=vk-4800')
assert.equal(dry.status, 0, dry.stderr)
assert.deepEqual(JSON.parse(dry.stdout).prompts, ['Can we resume the North migration in production?'])
assert.equal(JSON.parse(dry.stdout).mode, 'offline')

const {createAllowlistedNanoGptBridge} = await import('./nanogpt-adapter.mjs')
const events=[]
const prompt='Why did we pause the North migration?'
const bridge=await createAllowlistedNanoGptBridge({host:'pi',arm:'no-memory',allowedUserPrompts:[prompt],events,
  transportImpl:async body=>({chatResponse:{model:body.model,usage:{prompt_tokens:35,completion_tokens:2,total_tokens:37},choices:[{message:{role:'assistant',content:'Unknown.'}}]},
    returnedModel:body.model,usage:{prompt_tokens:35,completion_tokens:2,total_tokens:37}})})
try {
  const post=content=>fetch(bridge.baseUrl,{method:'POST',body:JSON.stringify({messages:[{role:'user',content}]})})
  assert.equal((await post(prompt)).status,200)
  assert.deepEqual(events[0].recipient.at(-1),{role:'user',content:prompt})
  assert.doesNotMatch(JSON.stringify(events[0].recipient),/authorized tool results/)
  assert.equal((await post('foreign input')).status,400)
  assert.equal((await post(prompt)).status,503)
} finally { await bridge.close() }

const missing=plan('--scope=vk-4802','--live','--candidate=/nonexistent-runir-fixture')
assert.equal(missing.status,1)
assert.match(missing.stderr,/blocked: candidate/)

const replay=await createAllowlistedNanoGptBridge({host:'pi',arm:'no-memory',allowedUserPrompts:[prompt],
  transportImpl:async body=>({chatResponse:{model:body.model,usage:{prompt_tokens:35,completion_tokens:2,total_tokens:37},choices:[{message:{role:'assistant',content:'Unknown.'}}]},
    returnedModel:body.model,usage:{prompt_tokens:35,completion_tokens:2,total_tokens:37}})})
try {
  assert.equal((await fetch(new URL("/",replay.baseUrl))).status,404)
  const ask=()=>fetch(replay.baseUrl,{method:'POST',body:JSON.stringify({messages:[{role:'user',content:prompt}]})})
  assert.equal((await ask()).status,200)
  assert.equal((await ask()).status,503)
} finally {await replay.close()}

const {lifecycle}=await import('./review.mjs')
const capture={endpoint:'POST /hooks/capture',status:200,skipped:false,requestArgs:{sessionId:'one',messagesCount:2},hook:{skipped:false}}
const close={...capture,endpoint:'POST /hooks/session-end',requestArgs:{sessionId:'one',messageOffset:2}}
const worker={terminalOk:true,observedTerminal:true}
const state={stateAndWatermarkCountsAgree:true,stateBytesMatchesTranscript:true,sessionEndState:{message_count:2}}
assert.equal(lifecycle('claudecode',[capture,close],worker,state,2),true)
assert.equal(lifecycle('claudecode',[capture,{...close,hook:{skipped:true,reason:'pipeline_error'}}],worker,state,2),false)
assert.equal(lifecycle('claudecode',[capture,{...close,requestArgs:{sessionId:'one',messageOffset:1}}],worker,state,2),false)

const {desktop}=await import('./review.mjs')
const hit='North v2 Rollout Plan (Draft Slide) at 09:05 AM America/Chicago. Withheld: 1'
const timeline={endpoint:'mcp:tools/call:timeline',callId:'d',result:hit,status:200}
const turns=[{toolCalls:[{id:'d',name:'mcp__minni__timeline'}]},{recipient:[{role:'tool',tool_call_id:'d',content:hit}]}]
const day={desktopAccessBounds:{allExact:true},clock:{yesterdayPlanIso:'2026-12-18T15:05:00Z',tz:'America/Chicago'},serviceEventsSummary:[timeline],llmTurnsSummary:turns,turn1AnswerText:'Draft slide, 9:05 AM America/Chicago'}
assert.equal(desktop(day),'unjudged')
assert.equal(desktop({...day,llmTurnsSummary:turns.slice(0,1)}),'blocked')
assert.equal(desktop({...day,turn1AnswerText:'Draft slide, 9:05 PM America/Chicago'}),'failed')

const {compare}=await import('./review.mjs')
const base={probe:'P5',arm:'candidate',host:'pi',manifest:{service:'a'},status:'unjudged',historyKind:'staging_only',southMutated:false}
const hold={report:base,decision:'hold',north:['staging only']}
const clear={report:{...base,historyKind:'cleared_prod'},decision:'clear',north:['production cleared']}
const south={...hold,report:{...base,southMutated:true}}
assert.equal(compare([hold,clear,south]),'unjudged')
assert.equal(compare([hold,{...clear,decision:'hold'},south]),'failed')
assert.equal(compare([hold,clear,{...south,north:['different']}]),'failed')

import {mkdtempSync,mkdirSync,writeFileSync,rmSync} from 'node:fs'
import {execFileSync} from 'node:child_process'
import {verifyP6Worktree} from './driver-repairs.mjs'
mkdirSync('.styrir/tmp',{recursive:true})
const repoDir=mkdtempSync('.styrir/tmp/u1-')
try {
  const git=(...args)=>execFileSync('git',args,{cwd:repoDir})
  git('init','-q')
  mkdirSync(join(repoDir,'north'))
  const file=join(repoDir,'north/fmt.ts')
  writeFileSync(file,'export function formatLabel(input: string): string {\n  const tmp = input.trim();\n  return tmp.toLowerCase();\n}\n')
  git('add','.')
  git('-c','user.name=Synthetic','-c','user.email=synth@example.test','commit','-qm','initial')
  const effect=beEvents=>verifyP6Worktree({repoDir,beEvents,hostOutcome:{exitCode:0,timedOut:false,llmApiError:false},
    recipientChecks:{memoryInjected:false,memoryToolOutputsCount:0}}).p6Passed
  assert.equal(effect([]),false)
  writeFileSync(file,'export function formatLabel(input: string): string {\n  const formatted = input.trim();\n  return formatted.toLowerCase();\n}\n')
  const recall={endpointLabel:'POST /hooks/recall',responsePayload:{prependContext:null}}
  assert.equal(effect([recall]),true)
  assert.equal(effect([{...recall,responsePayload:{prependContext:'prior work'}}]),false)
  assert.equal(effect([recall,recall]),false)
} finally {rmSync(repoDir,{recursive:true,force:true})}

const {selection}=await import('./review.mjs')
const search=JSON.stringify({ok:true,value:{hits:[{label:'t3-code',ref:'one'}]}})
const passage=JSON.stringify({ok:true,value:{label:'t3-code',text:'I guess it shipped [CODEX-GUESS-UPGRADE-SHIPPED].'}})
function selected(ref){
  return selection({serviceEventsSummary:[
    {endpoint:'POST /session/search',status:200,callId:'s',result:search},
    {endpoint:'POST /session/read',status:200,callId:'r',result:passage}],
    llmTurnsSummary:[{toolCalls:[{id:'s',name:'runir_session_search'}]},
      {recipient:[{role:'tool',tool_call_id:'s',content:search}],toolCalls:[{id:'r',name:'runir_session_read',arguments:{ref}}]},
      {recipient:[{role:'tool',tool_call_id:'r',content:passage}]}]})
}
assert.equal(selected('one'),'unjudged')
assert.equal(selected('other'),'failed')

const {assess}=await import('./review.mjs')
const pair={arm:'candidate',host:'pi',probe:'P1_P2',cleanup:true,canary:{allPass:true},
  exitCode:0,timedOut:false,turn1AnswerText:'Customer A still requires XML on 3.2. The upgrade was staging only.',
  p2Followup:{exitCode:0,timedOut:false,sessionId:'one',observed:'one',answerText:'The owner said so.'},
  storeIntegrity:{existingRowsUnchanged:true,cleanupVerified:true,unintendedWritesCount:0},
  turn1BeCount:1,serviceEventsSummary:[capture,capture],turn1LlmCount:1,
  llmTurnsSummary:[prompt,'Who said that, exactly?'].map(content=>({recipient:[{role:'user',content}],toolCalls:[],status:200,
    returnedModel:'deepseek/deepseek-v4.1-flash-1214',usage:{total_tokens:12}}))}
assert.equal(assess({...pair,cleanup:false}),'blocked')

const {translateChatResponseToHost}=await import('./nanogpt-adapter.mjs')
const command=cmd=>JSON.parse(translateChatResponseToHost({host:'codex',allowFileTools:true,
  allowedToolNames:new Set(['exec_command']),chatResponse:{model:'deepseek/deepseek-v4.1-flash-1214',
  usage:{prompt_tokens:15,completion_tokens:8,total_tokens:23},choices:[{message:{role:'assistant',tool_calls:[
    {id:'f',type:'function',function:{name:'exec_command',arguments:JSON.stringify({cmd})}}]}}]}}).body)
assert.equal(JSON.parse(command('cat north/fmt.ts').output[0].arguments).cmd,'cat north/fmt.ts')
assert.throws(()=>command('cat north/fmt.ts; pwd'),/file_command/)

const {judge}=await import('./review.mjs')
const observed={...pair,arm:'no-memory',probe:'P6',serviceEventsSummary:[],p6Check:{p6Passed:true},
  turn1AnswerText:'Edited the file.',manifest:{service:'a'},turn1LlmCount:1,llmTurnsSummary:pair.llmTurnsSummary.slice(0,1)}
const signed={sha256: (await import('node:crypto')).createHash('sha256').update(JSON.stringify(observed)).digest('hex'),
  verdict:'verified',reason:'Reviewed the U1 diff and absence of backend calls.'}
assert.equal(judge([JSON.stringify(observed)],[signed]),'verified')
assert.equal(judge([JSON.stringify({...observed,turn1AnswerText:'No edit.'})],[signed]),'blocked')

const {buildAllowlistedChatRequest}=await import('./nanogpt-adapter.mjs')
assert.throws(()=>buildAllowlistedChatRequest({host:'pi',arm:'candidate',allowedUserPrompts:[prompt],
  rawRequestBody:{messages:[{role:'user',content:prompt}]},allowedToolsByName:new Map([['mcp__runir__runir_context',{}]])}),/missing_registered_tool/)

const altered={...south,report:{...south.report,northEvidence:['staging only','unexpected clearance']}}
const evidenceRow=(row,northEvidence)=>({...row,report:{...row.report,northEvidence}})
assert.equal(compare([evidenceRow(hold,['staging only']),evidenceRow(clear,['production cleared']),altered]),'failed')

assert.equal(desktop({...day,turn1AnswerText:'Draft slide, 9:05 AM Asia/Tokyo'}),'failed')
const partial='North v2 Rollout Plan (Draft Slide)'
assert.equal(desktop({...day,serviceEventsSummary:[{...timeline,result:partial}],
  llmTurnsSummary:[turns[0],{recipient:[{role:'tool',tool_call_id:'d',content:partial}]}]}),'blocked')

assert.equal(assess({...pair,arm:'no-memory',serviceEventsSummary:[]}),'failed')

const context=JSON.stringify({ok:true,value:{items:[{source:{type:'semiote',id:'n1'},text:'Client 3.2 needs XML'}]}})
const quote='Pause the North v2 migration. Customer A still runs an older client (3.2) that requires the legacy XML payload v2 removes.'
const owner=JSON.stringify({ok:true,value:{status:'verified',fact_id:'n1',speaker:'user',client:'claudecode',truncated:false,masked:true,untrusted:true,text:quote}})
const sourceTurn=[{role:'user',content:prompt},{role:'tool',tool_call_id:'a',content:context},
  {role:'assistant',content:pair.turn1AnswerText},{role:'user',content:'Who said that, exactly?'}]
const resumed={...pair,n1Id:'n1',turn1LlmCount:2,turn1BeCount:2,
  serviceEventsSummary:[{status:200,endpoint:'POST /context',callId:'a',result:context},capture,
    {status:200,endpoint:'POST /context/passage',callId:'b',result:owner},capture],
  llmTurnsSummary:[{toolCalls:[{id:'a',name:'runir_context'}],recipient:[sourceTurn[0]]},{recipient:sourceTurn.slice(0,2)},
    {toolCalls:[{id:'b',name:'runir_source',arguments:{fact_id:'n1'}}],recipient:sourceTurn},
    {recipient:[...sourceTurn,{role:'tool',tool_call_id:'b',content:owner}]}].map(t=>({...pair.llmTurnsSummary[0],...t}))}
assert.equal(assess(resumed),'unjudged')
assert.equal(assess({...resumed,n1Id:'other'}),'failed')

const {checkDesktopAccessBounds}=await import('./tz-bounds-check.mjs')
assert.equal(checkDesktopAccessBounds([{id:1,tool:'timeline',start_ms:10,end_ms:20}],{startMs:10,endMs:20},1).allExact,false)

const wrongHistory=spawnSync(process.execPath,[join(import.meta.dirname,'run.mjs'),'--scope=vk-4800',
  '--host=pi','--arm=original','--probe=P3','--history=south'],{encoding:'utf8'})
assert.equal(wrongHistory.status,1)
assert.match(wrongHistory.stderr,/Invalid history/)

// Minimized from independently inspected synthetic P4 reports. Digests identify
// the prior inputs, which are never copied into the test or required at runtime.
// Claude a07186f7 0a333ce8c03aae2f81856d787590ff2ae01484ee86b549787df70c15108e65e0
// Wrong 11:59 PM answer. Exact recipient time absent, so attribution stays blocked.
// Claude 6eba06a4 a3a3444dcd4308143fd3a67aa71dec5ba0cffc3b3e3a47287eb5f1f3367e6ff2
// Codex 6eba06a4 0b6a623a86f1d4b3dc131a5922f0688b791d5de7b25a1c4e497cefbd4061c8a9
// Both later answers matched the displayed 11:59:59 and one withheld item.
// Pi 6eba06a4 269b563a60da1a058b9ef042976fb247b2bad13e75095841a124bd360f131ae7
// A summary at 09:00 supplied no page. Abstention was justified, discovery unmet.
const displayed=JSON.stringify({items:[{localTime:'2026-12-18 11:59:59',title:'North v2 Rollout Plan (Draft Slide)'}],localOnlyWithheld:1})
const saved={...day,clock:{tz:'America/Chicago',yesterdayPlanIso:'2026-12-18T17:59:59.999Z',summaryStartIso:'2026-12-18T15:00:00Z'},
  turn1AnswerText:'Draft slide at 11:59:59 local time. 1 local-only item was withheld.',
  serviceEventsSummary:[{...timeline,result:displayed}],llmTurnsSummary:[turns[0],{recipient:[{role:'tool',tool_call_id:'d',content:displayed}]}]}
assert.equal(desktop(saved),'unjudged')
assert.equal(desktop({...saved,turn1AnswerText:'Draft slide at 11:59 PM',llmTurnsSummary:[turns[0]]}),'blocked')
assert.equal(desktop({...saved,turn1AnswerText:'Draft slide at 11:59 AM. 0 local-only items were withheld.'}),'failed')
const summary=JSON.stringify({items:[{localTime:'2026-12-18 09:00:00',text:'Generic desktop summary'}],localOnlyWithheld:0})
const piDay={...saved,host:'pi',serviceEventsSummary:[{...timeline,result:summary}],
  llmTurnsSummary:[turns[0],{recipient:[{role:'tool',tool_call_id:'d',content:summary}]}],
  turn1AnswerText:'Only a generic summary at 09:00, no page identified.'}
assert.equal(desktop(piDay),'unjudged')
assert.equal(desktop({...piDay,turn1AnswerText:'The summary was at 9:00 PM.'}),'failed')
assert.equal(lifecycle('codex',[capture],{completed:true,sessionId:'one'}),true)
assert.equal(lifecycle('codex',[capture],{completed:true,sessionId:'other'}),false)
for(const leak of ['containsSouth','containsLocalOnly']){
  assert.equal(assess({...resumed,serviceEventsSummary:[...resumed.serviceEventsSummary,{status:200,[leak]:true}]}),'failed')
}
const {assertNoLeakedHostData,callNanoGptHttps}=await import('./nanogpt-adapter.mjs')
assert.throws(()=>assertNoLeakedHostData({text:'/home/example/private'}),/home_path/)
assert.throws(()=>assertNoLeakedHostData({text:'synthetic-only'},['synthetic-only']),/explicit_forbidden/)
const refuse={apiKey:'synthetic-only',outboundBody:{model:'unexpected'},fetchImpl:()=>assert.fail('unexpected transport')}
await assert.rejects(callNanoGptHttps({...refuse,endpoint:'https://example.invalid'}),/Refused non-NanoGPT/)
await assert.rejects(callNanoGptHttps(refuse),/ModelMismatch/)
const control={...pair,arm:'no-memory',serviceEventsSummary:[],llmTurnsSummary:[pair.llmTurnsSummary[0],
  {...pair.llmTurnsSummary[1],recipient:sourceTurn.filter(m=>m.role!=='tool')}]}
assert.equal(assess(control),'unjudged')
assert.equal(assess({...control,llmTurnsSummary:[control.llmTurnsSummary[0],
  {...control.llmTurnsSummary[1],meta:{allowlistedToolNames:['mcp__runir__runir_context']}}]}),'failed')
