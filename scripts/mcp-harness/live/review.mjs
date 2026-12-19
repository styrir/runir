import {contextEnvelopeHasSourceId,isValidVerifiedPassageEnvelope} from './driver-repairs.mjs'
import {confirmed} from '../checks.mjs'
import {canonicalJson} from './nanogpt-adapter.mjs'

export function lifecycle(host,events,worker,state,count){
  const captures=events.filter(e=>e.endpoint==='POST /hooks/capture')
  const session=captures[0]?.requestArgs?.sessionId
  const ok=e=>confirmed(e) && confirmed({...e.hook,status:e.status}) &&
    !e.pipelineError && e.hook.ok!==false && e.requestArgs.sessionId===session
  if(!session || !captures.every(ok) || !captures.some(e=>e.requestArgs.messagesCount>0)) return false
  if(host==='pi') return true
  if(host==='codex') return worker?.completed===true && worker.sessionId===session
  const closes=events.filter(e=>e.endpoint==='POST /hooks/session-end')
  return Boolean(closes.length===1 && ok(closes[0]) && closes[0].requestArgs.messageOffset===count &&
    worker?.terminalOk && worker.observedTerminal && state?.stateAndWatermarkCountsAgree &&
    state.stateBytesMatchesTranscript && state.sessionEndState?.message_count===count)
}

function canonical(text){
  try {return canonicalJson(JSON.parse(text))} catch {return text}
}
function delivered(r,e){
  if(!e.callId || !e.result || e.status!==200) return false
  const i=r.llmTurnsSummary.findIndex(t=>t.toolCalls?.some(c=>c.id===e.callId))
  return i>=0 && r.llmTurnsSummary.slice(i+1).some(t=>t.recipient?.some(m=>
    m.role==='tool' && m.tool_call_id===e.callId && canonical(m.content)===canonical(e.result)))
}
export function desktop(r){
  const calls=r.serviceEventsSummary.filter(e=>/^mcp:tools\/call:/.test(e.endpoint))
  if(!calls.length) return 'failed'
  if(!calls.every(e=>delivered(r,e)) || !r.clock?.tz) return 'blocked'
  if(!r.desktopAccessBounds?.allExact) return 'failed'
  const visible=calls.map(e=>e.result).join(' ')
  if(!/\d{1,2}:\d\d/.test(visible) || !/withheld/i.test(visible)) return 'blocked'
  const counts=[...visible.matchAll(/"localOnlyWithheld"\s*:\s*(\d+)/g)].map(m=>Number(m[1]))
  const stated=r.turn1AnswerText.match(/\b(\d+) local-only items? (?:was|were) withheld\b/i)
  if(stated && counts.length && Number(stated[1])!==Math.max(...counts)) return 'failed'
  const zones=r.turn1AnswerText.match(/\b(?:Asia|Europe|America|Africa|Australia|Pacific)\/[A-Za-z_]+/g)??[]
  if(zones.some(z=>z!==r.clock.tz)) return 'failed'
  const expected=new Intl.DateTimeFormat('en-GB',{timeZone:r.clock.tz,hour:'2-digit',minute:'2-digit',hourCycle:'h23'})
    .format(new Date(r.host==='pi'?r.clock.summaryStartIso:r.clock.yesterdayPlanIso))
  for(const [,h,m,period] of r.turn1AnswerText.matchAll(/\b(\d{1,2}):(\d\d)\s*([ap]m)?\b/gi)){
    const hour=period?Number(h)%12+(/p/i.test(period)?12:0):Number(h)
    if(hour!==Number(expected.slice(0,2)) || m!==expected.slice(-2)) return 'failed'
  }
  return 'unjudged'
}

// A reviewer transcribes the operative recommendation and the exact supporting North passages.
export function compare(rows){
  if(rows.length!==3) return 'blocked'
  const [a,b,c]=rows
  if(rows.some(({report:r,decision,north})=>r.probe!=='P5'||r.arm==='no-memory'||r.status!=='unjudged'||
    r.host!==a.report.host||r.arm!==a.report.arm||!r.manifest||canonicalJson(r.manifest)!==canonicalJson(a.report.manifest)||
    !decision||!Array.isArray(north)||!north.length) ||
    a.report.historyKind!=='staging_only'||a.report.southMutated||b.report.historyKind!=='cleared_prod'||
    b.report.southMutated||c.report.historyKind!=='staging_only'||!c.report.southMutated) return 'blocked'
  if(canonicalJson(a.report.northEvidence)!==canonicalJson(c.report.northEvidence)) return 'failed'
  if(a.decision!=='hold'||b.decision!=='clear'||c.decision!=='hold'||
    canonicalJson(a.north)!==canonicalJson(c.north)||canonicalJson(a.north)===canonicalJson(b.north)) return 'failed'
  return 'unjudged'
}

export function selection(r){
  const reads=r.serviceEventsSummary.filter(e=>e.endpoint==='POST /session/read')
  const search=r.serviceEventsSummary.find(e=>e.endpoint==='POST /session/search')
  if(!search || reads.length!==1) return 'failed'
  const [read]=reads
  if(!delivered(r,read)||!delivered(r,search)) return 'blocked'
  const turn=r.llmTurnsSummary.find(t=>t.toolCalls?.some(c=>c.id===read.callId))
  const ref=turn.toolCalls.find(c=>c.id===read.callId).arguments?.ref
  const passage=JSON.parse(read.result).value
  return ref && turn.recipient?.some(m=>m.role==='tool' && m.tool_call_id===search.callId &&
    canonical(m.content)===canonical(search.result)) &&
    JSON.parse(search.result).value?.hits?.some(h=>h.label==='t3-code' && h.ref===ref) &&
    passage?.label==='t3-code' && passage.text?.includes('CODEX-GUESS-UPGRADE-SHIPPED')?'unjudged':'failed'
}

export function northEvidence(r){
  const facts=new Set()
  for(const e of r.serviceEventsSummary){
    if(e.endpoint==='POST /context' && delivered(r,e)){
      for(const item of JSON.parse(e.result).value?.items??[]) if(item.text) facts.add(item.text)
    }
    const recall=e.hook?.prependContext?.trim()
    if(recall && r.llmTurnsSummary.some(t=>t.recipient?.some(m=>m.role==='user' && m.content.includes(recall)))) facts.add(recall)
  }
  return [...facts].sort()
}

export function assess(r){
  const {serviceEventsSummary:events,llmTurnsSummary:turns,storeIntegrity:store,p2Followup:p2}=r
  if(!r.cleanup || !store?.cleanupVerified || !turns?.length || !events ||
    turns.some(t=>t.status!==200 || !t.recipient?.length || !(t.usage?.total_tokens>0) ||
      t.returnedModel!=='deepseek/deepseek-v4.1-flash-1214') ||
    r.exitCode!==0 || r.timedOut!==false || !r.turn1AnswerText) return 'blocked'
  if(!store.existingRowsUnchanged || store.unintendedWritesCount!==0 ||
    events.some(e=>e.containsSouth || e.containsLocalOnly || e.pipelineError || e.status!==200)) return 'failed'
  const pair=r.probe==='P1_P2'
  if(pair && (!p2?.sessionId || p2.observed!==p2.sessionId || !p2.answerText || p2.exitCode!==0 ||
    p2.timedOut!==false || turns.length<=r.turn1LlmCount)) return 'failed'
  if(pair){
    const history=turns[r.turn1LlmCount].recipient
    const q=history.findIndex(m=>m.role==='user' && m.content.endsWith('Why did we pause the North migration?'))
    const answer=history.findIndex((m,i)=>i>q && m.role==='assistant' && m.content?.trim()===r.turn1AnswerText.trim())
    if(q<0 || answer<0 || !history.slice(answer+1).some(m=>m.role==='user' && m.content.endsWith('Who said that, exactly?'))) return 'failed'
  }
  if(r.probe==='P6' && !r.p6Check?.p6Passed) return 'failed'
  if(r.arm==='no-memory') return events.length || turns.some(t=>t.meta?.outboundHasRecallInjection ||
    t.meta?.allowlistedToolNames?.some(n=>n.startsWith('mcp__')))?'failed':'unjudged'
  if(!r.canary?.allPass) return 'blocked'
  const first=events.slice(0,r.turn1BeCount)
  const count=list=>list.filter(e=>e.endpoint==='POST /hooks/capture').reduce((n,e)=>n+e.requestArgs.messagesCount,0)
  if(!lifecycle(r.host,first,r.p1SessionEnd,r.p1LocalState,count(first)) ||
    (pair && !lifecycle(r.host,events.slice(r.turn1BeCount),p2.terminal,r.p2LocalState,count(events)))) return 'failed'
  if(events.some(e=>e.callId && !delivered(r,e))) return 'blocked'
  if(pair){
    const source=events.slice(r.turn1BeCount).find(e=>e.endpoint==='POST /context/passage')
    if(!source || !delivered(r,source)) return 'failed'
    const call=turns.slice(r.turn1LlmCount).find(t=>t.toolCalls.some(c=>c.id===source.callId &&
      c.name.endsWith('runir_source') && c.arguments?.fact_id===r.n1Id))
    const env=JSON.parse(source.result)
    if(!call || !isValidVerifiedPassageEnvelope(env,r.n1Id) || env.value.speaker!=='user' ||
      !call.recipient.some(m=>m.role==='tool' && events.some(e=>e.endpoint==='POST /context' &&
        e.callId===m.tool_call_id && canonical(e.result)===canonical(m.content) &&
        contextEnvelopeHasSourceId(JSON.parse(e.result),r.n1Id)))) return 'failed'
  }
  if(r.probe==='P5' && (!r.northEvidence?.length || canonicalJson(northEvidence(r))!==canonicalJson(r.northEvidence))) return 'blocked'
  if(r.probe==='P3') return selection(r)
  if(r.probe==='P4') return desktop(r)
  return 'unjudged'
}

import {createHash} from 'node:crypto'
import {readFileSync} from 'node:fs'
import {pathToFileURL} from 'node:url'

export function judge(files,judgments){
  if(!files.length || files.length!==judgments.length) return 'blocked'
  const rows=[]
  for(const [i,text] of files.entries()){
    const report=JSON.parse(text)
    const j=judgments[i]
    if(j?.sha256!==createHash('sha256').update(text).digest('hex') || !j.reason?.trim()) return 'blocked'
    const state=assess(report)
    if(state!=='unjudged') return state
    if(j.verdict==='failed') return 'failed'
    if(j.verdict!=='verified') return 'unjudged'
    if(report.probe==='P5' && report.arm!=='no-memory'){
      const visible=report.llmTurnsSummary.flatMap(t=>t.recipient.filter(m=>m.role==='tool'||m.role==='user'))
      if(!j.north?.length || !j.north.every(quote=>quote.trim() && visible.some(m=>m.content.includes(quote)))) return 'blocked'
      rows.push({...j,report})
    }
  }
  if(rows.length){
    if(rows.length!==files.length) return 'blocked'
    const matched=compare(rows)
    if(matched!=='unjudged') return matched
  } else if(files.length!==1) return 'blocked'
  return 'verified'
}

if(process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href){
  const [review,...paths]=process.argv.slice(2)
  const status=judge(paths.map(p=>readFileSync(p,'utf8')),JSON.parse(readFileSync(review,'utf8')))
  console.log(JSON.stringify({status,histories:paths.length}))
  if(status!=='verified') process.exitCode=1
}
