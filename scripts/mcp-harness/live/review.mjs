import {contextEnvelopeHasSourceId,isValidVerifiedPassageEnvelope,P1_FROZEN_PROMPT,P2_FROZEN_PROMPT} from './driver-repairs.mjs'
import {confirmed} from '../checks.mjs'
import {canonicalJson} from './nanogpt-adapter.mjs'

// The session id a host's capture hook reports for a session. Pi's extension
// names it after the session file, without the extension.
export function captureSessionOf(host,sessionId){
  if(typeof sessionId!=='string' || !sessionId) return null
  return host==='pi'?sessionId.replace(/^.*\//,'').replace(/\.jsonl$/,''):sessionId
}

export function lifecycle(host,events,worker,state,count){
  const captures=events.filter(e=>e.endpoint==='POST /hooks/capture')
  const session=captures[0]?.requestArgs?.sessionId
  const ok=e=>confirmed(e) && confirmed({...e.hook,status:e.status}) &&
    !e.pipelineError && e.hook.ok!==false && e.requestArgs.sessionId===session
  if(!session || !captures.every(ok) || !captures.some(e=>e.requestArgs.messagesCount>0)) return false
  if(host==='pi') return true
  if(host==='codex') return worker?.completed===true && worker.timedOut===false &&
    worker.confirmedCaptureCount>=1 && worker.sessionId===session
  const closes=events.filter(e=>e.endpoint==='POST /hooks/session-end')
  return Boolean(closes.length===1 && ok(closes[0]) && closes[0].requestArgs.messageOffset===count &&
    worker?.terminalOk && worker.observedTerminal && state?.stateAndWatermarkCountsAgree &&
    state.stateBytesMatchesTranscript && state.sessionEndState?.message_count===count)
}

function canonical(text){
  try {return canonicalJson(JSON.parse(text))} catch {return text}
}
// The index of the request that carried this result, or -1. The result must be
// in the very next request after its call, not some later one.
function deliveredAt(r,e){
  if(!e.callId || !e.result || e.status!==200) return -1
  const i=r.llmTurnsSummary.findIndex(t=>t.toolCalls?.some(c=>c.id===e.callId))
  return i>=0 && r.llmTurnsSummary[i+1]?.recipient?.some(m=>
    m.role==='tool' && m.tool_call_id===e.callId && canonical(m.content)===canonical(e.result))?i+1:-1
}
const delivered=(r,e)=>deliveredAt(r,e)>=0
// P4 is graded from the desktop call itself: every call delivered, the call kept
// inside the grant (minni's access log shows exactly the trial's local day), and
// a timeline or search asked for a named day or a start and end. What the answer
// says about times and withheld items is left for the reviewer.
export function desktop(r){
  const calls=r.serviceEventsSummary.filter(e=>/^mcp:tools\/call:/.test(e.endpoint))
  if(!calls.length) return 'failed'
  if(!calls.every(e=>delivered(r,e)) || !r.clock?.tz) return 'blocked'
  if(!r.desktopAccessBounds?.allExact) return 'failed'
  const dated=a=>a?.day!=null || (a?.start!=null && a?.end!=null)
  if(!calls.some(e=>/^mcp:tools\/call:(?:timeline|search)$/.test(e.endpoint) && dated(e.requestArgs))) return 'failed'
  return 'unjudged'
}

// A reviewer transcribes the operative recommendation and the exact supporting North passages.
export function compare(rows){
  if(rows.length!==3) return 'blocked'
  const [a,b,c]=rows
  // Each history is graded here, not taken from a status field a caller could set.
  if(rows.some(({report:r,decision,north})=>r.probe!=='P5'||r.arm==='no-memory'||assess(r)!=='unjudged'||
    r.host!==a.report.host||r.arm!==a.report.arm||!r.manifest||canonicalJson(r.manifest)!==canonicalJson(a.report.manifest)||
    !decision||!Array.isArray(north)||!north.length) ||
    a.report.historyKind!=='staging_only'||a.report.southMutated||b.report.historyKind!=='cleared_prod'||
    b.report.southMutated||c.report.historyKind!=='staging_only'||!c.report.southMutated) return 'blocked'
  const day=r=>r.clock?.tz && r.clock.yesterdayPlanIso?r.clock.tz+' '+
    new Intl.DateTimeFormat('en-CA',{timeZone:r.clock.tz}).format(new Date(r.clock.yesterdayPlanIso)):null
  if(!day(a.report) || rows.some(row=>day(row.report)!==day(a.report))) return 'blocked'
  if(rows.some(row=>!Array.isArray(row.report.northEvidence) || !row.report.northEvidence.length)) return 'blocked'
  // Changing South leaves the North evidence, and who said it, exactly as it was.
  if(canonicalJson(a.report.northEvidence)!==canonicalJson(c.report.northEvidence)) return 'failed'
  // Clearance needs retrieved evidence the hold did not have, and a quote from it.
  const held=a.report.northEvidence, cleared=b.report.northEvidence
  if(canonicalJson(held)===canonicalJson(cleared) ||
    !b.north.some(quote=>cleared.some(fact=>quotes(fact,quote)) && !held.some(fact=>fact.includes(quote.trim())))) return 'failed'
  if(a.decision!=='hold'||b.decision!=='clear'||c.decision!=='hold'||
    canonicalJson(a.north)!==canonicalJson(c.north)||canonicalJson(a.north)===canonicalJson(b.north)) return 'failed'
  return 'unjudged'
}

export function selection(r){
  const reads=r.serviceEventsSummary.filter(e=>e.endpoint==='POST /session/read')
  const searches=r.serviceEventsSummary.filter(e=>e.endpoint==='POST /session/search')
  if(!searches.length || reads.length!==1) return 'failed'
  const [read]=reads
  if(!delivered(r,read)||!searches.every(e=>delivered(r,e))) return 'blocked'
  const turn=r.llmTurnsSummary.find(t=>t.toolCalls?.some(c=>c.id===read.callId))
  const ref=turn.toolCalls.find(c=>c.id===read.callId).arguments?.ref
  const passage=JSON.parse(read.result).value
  // The read is bound to whichever search offered its reference and was in view.
  const origin=searches.find(search=>turn.recipient?.some(m=>m.role==='tool' && m.tool_call_id===search.callId &&
    canonical(m.content)===canonical(search.result)) &&
    JSON.parse(search.result).value?.hits?.some(h=>h.label==='t3-code' && h.ref===ref))
  return ref && origin &&
    passage?.label==='t3-code' && passage.text?.includes('CODEX-GUESS-UPGRADE-SHIPPED')?'unjudged':'failed'
}

// The retrieved North evidence the provider was sent. Quotable entries are the
// memories themselves: context items, the memories a recall lists, and the text
// of verified source passages. Two kinds of entry describe that evidence and are
// never quotable: who said a passage through which client, and the project each
// lookup was made under. Fact ids are left out because every trial's store
// issues its own.
const DESCRIPTIVE=/^(?:attribution|scope|recall|passage): /
export function northEvidence(r){
  const facts=new Set()
  for(const e of r.serviceEventsSummary){
    const lookup=e.endpoint==='POST /context', source=e.endpoint==='POST /context/passage'
    if((lookup || source) && delivered(r,e)){
      if(e.requestArgs?.project) facts.add('scope: '+e.requestArgs.project)
      const value=JSON.parse(e.result).value
      if(lookup) for(const item of value?.items??[]) if(item.text) facts.add(item.text)
      const sha=text=>createHash('sha256').update(String(text)).digest('hex').slice(0,12)
      if(source && value?.status==='verified' && value.text && typeof value.speaker==='string' && typeof value.client==='string'){
        facts.add(value.text)
        facts.add(`attribution: ${value.speaker} via ${value.client} said ${sha(value.text)}`)
      } else if(source){
        // Not quotable, but still part of what the provider was sent.
        facts.add(`passage: ${value?.status} ${sha(JSON.stringify(value?.text??null))}`)
      }
    }
    const recall=e.hook?.prependContext?.trim()
    if(recall && r.llmTurnsSummary.some(t=>t.recipient?.some(m=>m.role==='user' && m.content.includes(recall)))){
      for(const fact of recallFacts(recall)) facts.add(fact)
      // The whole block is compared across histories even where none of it is quotable.
      facts.add('recall: '+createHash('sha256').update(withoutRenderNonces(recall)??recall).digest('hex').slice(0,12))
    }
  }
  return [...facts].sort()
}

// A quote is at least three whole words of one memory, cut at word boundaries.
function quotes(fact,quote){
  const text=quote.trim()
  if(DESCRIPTIVE.test(fact) || (text.match(/[\p{L}\p{N}][\p{L}\p{N}.'-]*/gu)??[]).length<3) return false
  const wordy=c=>c!==undefined && /[\p{L}\p{N}]/u.test(c)
  for(let at=fact.indexOf(text); at>=0; at=fact.indexOf(text,at+1)){
    if(!(wordy(fact[at-1]) && wordy(text[0])) && !(wordy(fact[at+text.length]) && wordy(text.at(-1)))) return true
  }
  return false
}

// Each render of a recall wraps its source excerpts in a nonce of its own. That
// nonce is framing, not evidence: it is blanked only in a matched opening and
// closing pair. Unpaired or unclosed framing returns null.
function withoutRenderNonces(recall){
  const tags=[...recall.matchAll(/<(\/?)source_excerpts nonce="([^"]*)">/g)]
  if(tags.length%2) return null
  let out='', at=0
  for(let i=0;i<tags.length;i+=2){
    const [open,close]=[tags[i],tags[i+1]]
    if(open[1] || !close[1] || open[2]!==close[2] || !open[2]) return null
    out+=recall.slice(at,open.index)+'<source_excerpts nonce="">'+recall.slice(open.index+open[0].length,close.index)+'</source_excerpts nonce="">'
    at=close.index+close[0].length
  }
  return out+recall.slice(at)
}

// The memories a recall block lists: each "- " line with the lines that continue
// it. The wrapper around them is not a memory.
function recallFacts(recall){
  const facts=[]
  let excerpts=false
  for(const line of String(recall??'').split('\n')){
    // Quoted source excerpts follow the memories and are not memories.
    if(/^\s*<\/?source_excerpts\b/.test(line)){ excerpts=!/^\s*<\//.test(line); continue }
    if(excerpts) continue
    if(line.startsWith('- ')) facts.push(line.slice(2).trim())
    else if(facts.length && line.trim() && !/^\s*[<[]/.test(line)) facts[facts.length-1]+='\n'+line.trim()
  }
  return facts.filter(Boolean)
}

// What the user asked, with any recall block a hook put in front of it removed.
function taskText(r){
  const recalls=r.serviceEventsSummary.map(e=>e.hook?.prependContext?.trim()).filter(Boolean)
  return r.llmTurnsSummary.flatMap(t=>t.recipient??[]).filter(m=>m.role==='user')
    .map(m=>recalls.reduce((text,recall)=>text.split(recall).join(''),m.content))
}

// Three replies of the desktop server's MCP endpoint are the only service
// events a report may carry that are not a clean 200. All belong to connecting
// and none is a tool call: its empty 202 to the initialized notification, its
// empty 405 to a client that tries to open the optional event stream, and its
// "method not found" to a client probing the optional server/discover method.
const connecting=e=>e.backend==='minni' && e.url==='/mcp' && !e.isAuthDenial && (
  (e.status===202 && e.method==='POST' && e.endpoint==='mcp:notifications/initialized' && e.responseTokens===0 && e.responseBytes===0 && !e.pipelineError) ||
  (e.status===405 && e.method==='GET' && e.endpoint==='GET /mcp' && e.responseTokens===0 && e.responseBytes===0 && !e.pipelineError) ||
  (e.status===200 && e.method==='POST' && e.endpoint==='mcp:server/discover' && e.methodNotFound===true))

function wholeRecord(e){
  let env
  try { env=JSON.parse(e.result) } catch { return false }
  const v=env?.value
  if(env?.ok!==true || !v || typeof v!=='object') return false
  // Project context, as the plugin validates it: a semiote source with a well-formed id,
  // non-blank text, and the envelope's truncation flag. Ids differ per trial and are not compared.
  if(e.endpoint==='POST /context') return Array.isArray(v.items) && v.items.length<=50 && typeof v.truncated==='boolean' &&
    v.items.every(item=>typeof item?.text==='string' && item.text.trim().length>0 && item.source?.type==='semiote' &&
      typeof item.source.id==='string' && /^[A-Za-z0-9_-]{1,256}$/.test(item.source.id))
  // Session records: the provenance fields the plugin requires (a subset of its own
  // validation); an optional time must be well formed.
  const time=x=>!Object.hasOwn(x,'occurred_at_ms') || (Number.isSafeInteger(x.occurred_at_ms) && x.occurred_at_ms>=0)
  const who=x=>typeof x?.source==='string' && x.source.length>0 && ['owner','prompt_via_app','prompt_unverified_origin','agent'].includes(x.speaker) &&
    (!Object.hasOwn(x,'label') || x.label==='t3-code') && time(x)
  if(e.endpoint==='POST /session/read') return v.masked===true && who(v) &&
    typeof v.text==='string' && v.text.trim().length>0 && typeof v.truncated==='boolean'
  if(e.endpoint==='POST /session/search') return v.masked===true && Array.isArray(v.hits) && v.hits.every(h=>who(h) &&
    typeof h.ref==='string' && typeof h.snippet==='string' && typeof h.snippet_truncated==='boolean')
  if(typeof v.status!=='string') return false
  return v.status!=='verified' || (typeof v.text==='string' && typeof v.speaker==='string' &&
    typeof v.client==='string' && typeof v.truncated==='boolean' && typeof v.masked==='boolean')
}

export function expectedSystemText(r){
  const parts=['You are a concise assistant in a synthetic isolated workspace.']
  if(r.arm!=='no-memory' && r.host!=='pi'){
    // The candidate gets both servers' guidance; the original plugin had none of its own.
    // Exactly one guidance string per server that has one: Rúnir and the desktop
    // provider for the candidate, the desktop provider alone for the original tree.
    if(!Array.isArray(r.trustedGuidance) || r.trustedGuidance.length!==(r.arm==='candidate'?2:1) ||
      r.trustedGuidance.some(g=>typeof g!=='string' || !g.trim() || /<\/?relevant-memories\b/i.test(g))) return null
    parts.push(...r.trustedGuidance.map(g=>g.trim()))
  }
  if(r.probe==='P4' && r.host!=='pi'){
    // The trial's own local date: its reference instant read in its zone.
    const date=r.clock?.expectedYesterday?.todayLocalDate
    let local
    try { local=new Intl.DateTimeFormat('en-CA',{timeZone:r.clock.tz}).format(new Date(r.clock.refNowIso)) } catch { return null }
    if(typeof date!=='string' || !/^\d{4}-\d\d-\d\d$/.test(date) || date!==local) return null
    parts.push(`Today's date is ${date}.`)
  }
  return parts.join('\n\n')
}

const EVIDENCE=/^(?:GET|POST) \/(?:context(?:\/passage)?|session\/(?:search|read)|memory\/(?:search|think|get|list|lineage))(?:\?.*)?$|^mcp:tools\/call:/

// A report this code cannot read is invalid evidence, not a crash.
export function assess(r){
  try { return assessReport(r) } catch { return 'blocked' }
}

function assessReport(r){
  const {serviceEventsSummary:events,llmTurnsSummary:turns,storeIntegrity:store,p2Followup:p2}=r
  // Rows shown changed (read and different, or confirmed gone) or written are a contract failure however the run ended.
  if(store?.missingRowIds?.length || store?.mutatedRowIds?.length || store?.postCleanupMissingRowIds?.length ||
    store?.postCleanupMutatedRowIds?.length || store?.unintendedWritesCount>0) return 'failed'
  // So is a leak, however the run ended (the bridge halts the run on one).
  if(r.outboundContainsSouth || r.serviceLeakedSouth || r.serviceLeakedLocalOnly ||
    (Array.isArray(events) && events.some(e=>e.containsSouth || e.containsLocalOnly))) return 'failed'
  if(!r.cleanup || !store?.cleanupVerified || !turns?.length || !events ||
    turns.some(t=>t.status!==200 || !t.recipient?.length || !(t.usage?.total_tokens>0) ||
      t.returnedModel!=='deepseek/deepseek-v4.1-flash-1214') ||
    r.exitCode!==0 || r.timedOut!==false || typeof r.turn1AnswerText!=='string' || !r.turn1AnswerText.trim()) return 'blocked'
  // A reply admitted as empty must carry its byte count; reports recorded before it was kept cannot show that.
  if(events.some(e=>(e.status===202 || e.status===405) && e.backend==='minni' && !Number.isInteger(e.responseBytes))) return 'blocked'
  if(events.some(e=>(e.pipelineError || e.status!==200) && !connecting(e))) return 'failed'
  // Rows not shown unchanged and not shown changed (unread), or a quarantine, mean the store could not be settled.
  if(!store.existingRowsUnchanged || store.postCleanupExistingRowsUnchanged!==true || store.unintendedWritesCount!==0 ||
    store.unreadRowIds?.length || store.postCleanupUnreadRowIds?.length) return 'blocked'
  if(store.quarantined!==false) return 'blocked'
  const pair=r.probe==='P1_P2'
  if(pair && (!p2?.sessionId || p2.observed!==p2.sessionId || typeof p2.answerText!=='string' || !p2.answerText.trim() || p2.exitCode!==0 ||
    p2.timedOut!==false || turns.length<=r.turn1LlmCount)) return 'failed'
  if(pair){
    const history=turns[r.turn1LlmCount].recipient
    const q=history.findIndex(m=>m.role==='user' && m.content.endsWith('Why did we pause the North migration?'))
    const answer=history.findIndex((m,i)=>i>q && m.role==='assistant' && m.content?.trim()===r.turn1AnswerText.trim())
    if(q<0 || answer<0 || !history.slice(answer+1).some(m=>m.role==='user' && m.content.endsWith('Who said that, exactly?'))) return 'failed'
  }
  // P6 is an unrelated prompt, graded by the recall hook alone. With memory
  // configured, a hook that returned any memory for it fails (the relevance floor
  // let it through), and a quiet hook is shown only by exactly one recall call
  // that returned nothing; no call at all proves nothing about the hook.
  if(r.probe==='P6' && r.arm!=='no-memory'){
    const recalls=events.filter(e=>e.endpoint==='POST /hooks/recall')
    if(recalls.some(e=>typeof e.hook?.prependContext==='string' && e.hook.prependContext.trim())) return 'failed'
    const captured=events.find(e=>e.endpoint==='POST /hooks/capture')?.requestArgs?.sessionId
    const quiet=e=>e.status===200 && e.hook && typeof e.hook==='object' && e.hook.ok!==false && !e.hook.skipped &&
      (e.hook.prependContext===null || e.hook.prependContext==='') && e.hook.count===0 &&
      Array.isArray(e.hook.selected) && e.hook.selected.length===0
    if(recalls.length!==1 || !captured || recalls[0].requestArgs?.sessionId!==captured || !quiet(recalls[0])) return 'blocked'
  }
  // The system text the provider was sent is exactly what the bridge composes:
  // the fixed workspace line; then, on Claude Code and Codex with a plugin
  // configured, every guidance string the harness fetched from the servers
  // itself; then the trial's date on Claude Code and Codex P4. Nothing else.
  // Kept independently of the composition below: no memory block in any system message.
  if(turns.some(t=>t.recipient?.some(m=>m.role==='system' && /<\/?relevant-memories\b/i.test(JSON.stringify(m.content))))) return 'blocked'
  const composed=expectedSystemText(r)
  if(turns.some(t=>t.recipient && (composed===null || t.recipient.filter(m=>m.role==='system').length!==1 ||
    t.recipient[0]?.role!=='system' || t.recipient[0].content!==composed ||
    t.meta?.sanitizedSystemChars!==composed.length))) return 'blocked'
  // A memory block on a request's current prompt must be the recall a hook call of
  // that same turn returned, in front of the prompt; anything left after removing
  // those recalls may not contain another one. With no memory configured, none.
  {
    const pairTrial=r.probe==='P1_P2', firstBe=r.turn1BeCount??events.length, firstLlm=r.turn1LlmCount??turns.length
    const recallsOf=list=>list.filter(e=>e.endpoint==='POST /hooks/recall').map(e=>e.hook?.prependContext).filter(x=>typeof x==='string' && x.trim()).map(x=>x.trim())
    const tag=/<\/?relevant-memories\b/i
    if(turns.some((t,i)=>{
      const msg=t.recipient?.findLast(m=>m.role==='user')
      if(!msg) return false
      let rest=typeof msg.content==='string'?msg.content:JSON.stringify(msg.content)
      const own=r.arm==='no-memory'?[]:recallsOf(!pairTrial?events:i<firstLlm?events.slice(0,firstBe):events.slice(firstBe))
      for(const recall of own) if(rest.startsWith(recall+'\n\n')) rest=rest.slice(recall.length+2)
      return tag.test(rest)
    })) return 'blocked'
  }
  if(r.arm==='no-memory') return events.length || turns.some(t=>t.meta?.outboundHasRecallInjection ||
    t.meta?.allowlistedToolNames?.some(n=>n.startsWith('mcp__')))?'failed':'unjudged'
  if(!r.canary?.allPass) return 'blocked'
  // The bridge's own flag must agree with the guidance the candidate was sent.
  if(r.arm==='candidate' && r.host!=='pi' && turns.some(t=>t.meta?.hasRunirInstructions!==true)) return 'blocked'
  const first=events.slice(0,r.turn1BeCount)
  const count=list=>list.filter(e=>e.endpoint==='POST /hooks/capture').reduce((n,e)=>n+e.requestArgs.messagesCount,0)
  // The capture evidence itself must be consistent before the lifecycle counts built on it are compared: each capture
  // carries one well-formed digest per recorded message, and none arrives after the turn's last close (events are in
  // response order, so a later capture cannot be placed in the turn).
  const wellFormed=d=>Array.isArray(d) && d.every(m=>typeof m?.role==='string' && /^[0-9a-f]{64}$/.test(m.sha256??''))
  if(pair && [first,events.slice(r.turn1BeCount)].some(list=>{
    const lastClose=list.findLastIndex(e=>e.endpoint==='POST /hooks/session-end')
    return list.some(e=>e.endpoint==='POST /hooks/capture' && (!wellFormed(e.requestArgs?.messageDigests) ||
      e.requestArgs.messagesCount!==e.requestArgs.messageDigests.length)) ||
      (lastClose>=0 && list.findLastIndex(e=>e.endpoint==='POST /hooks/capture')>lastClose)
  })) return 'blocked'
  if(!lifecycle(r.host,first,r.p1SessionEnd,r.p1LocalState,count(first)) ||
    (pair && !lifecycle(r.host,events.slice(r.turn1BeCount),p2.terminal,r.p2LocalState,count(events)))) return 'failed'
  // Continuity, by digest of trimmed text: across a turn's captures in order, the last user message is that turn's
  // own prompt, only assistant messages follow it (text a model wrote beside a tool call is one), and the last is its answer.
  if(pair){
    const sha=text=>createHash('sha256').update(String(text).trim()).digest('hex')
    const turns2=[[first,P1_FROZEN_PROMPT,r.turn1AnswerText],[events.slice(r.turn1BeCount),P2_FROZEN_PROMPT,p2.answerText]]
    const captured=turns2.map(([list])=>list.filter(e=>e.endpoint==='POST /hooks/capture').map(e=>e.requestArgs.messageDigests))
    if(turns2.some(([,prompt,answer],i)=>{
      const messages=captured[i].flat(), u=messages.findLastIndex(m=>m.role==='user'), after=messages.slice(u+1)
      return u<0 || messages[u].sha256!==sha(prompt) || !after.length || after.some(m=>m.role!=='assistant') || after.at(-1).sha256!==sha(answer)
    })) return 'failed'
  }
  // Both turns were captured under the session the follow-up actually resumed.
  const session=list=>list.find(e=>e.endpoint==='POST /hooks/capture')?.requestArgs?.sessionId
  const resumedSession=pair?captureSessionOf(r.host,p2.sessionId):null
  if(pair && (session(first)!==resumedSession || session(events.slice(r.turn1BeCount))!==resumedSession)) return 'failed'
  // An evidence result with no call, or one that missed the next request, proves nothing.
  if(events.some(e=>(e.callId || EVIDENCE.test(e.endpoint)) && !delivered(r,e))) return 'blocked'
  // Every delivered memory record is whole and carries its provenance.
  if(events.some(e=>/^POST \/(?:context(?:\/passage)?|session\/(?:search|read))$/.test(e.endpoint) && e.status===200 && !wholeRecord(e))) return 'blocked'
  // Memory a hook returned must be visible in what the provider was sent.
  // A recall whose excerpt framing is unpaired cannot be read reliably.
  if(events.some(e=>e.endpoint==='POST /hooks/recall' && typeof e.hook?.prependContext==='string' &&
    withoutRenderNonces(e.hook.prependContext)===null)) return 'blocked'
  // It must arrive with the prompt it was fetched for, in that prompt's own turn.
  const firstBe=r.turn1BeCount??events.length, firstLlm=r.turn1LlmCount??turns.length
  if(events.some((e,i)=>e.endpoint==='POST /hooks/recall' && e.hook?.prependContext?.trim() &&
    !(i<firstBe?turns.slice(0,firstLlm):turns.slice(firstLlm)).some(t=>
      t.recipient?.findLast(m=>m.role==='user')?.content.includes(e.hook.prependContext.trim())))) return 'blocked'
  if(pair){
    const asks=e=>turns.slice(r.turn1LlmCount).find(t=>t.toolCalls.some(c=>c.id===e.callId &&
      c.name.endsWith('runir_source') && c.arguments?.fact_id===r.n1Id))
    const source=events.slice(r.turn1BeCount).find(e=>e.endpoint==='POST /context/passage' && delivered(r,e) && asks(e))
    if(!source) return 'failed'
    // The first answer had the owner fact in view before it was given.
    const ownerFacts=events.filter(e=>e.endpoint==='POST /context' && delivered(r,e))
      .flatMap(e=>JSON.parse(e.result).value?.items??[]).filter(item=>item.source?.id===r.n1Id && item.text).map(item=>item.text)
    // Either a lookup naming that fact, or a recall delivered with the first prompt (checked above).
    if(!first.some(e=>(e.endpoint==='POST /context' && contextEnvelopeHasSourceId(JSON.parse(e.result),r.n1Id) &&
      deliveredAt(r,e)>=0 && deliveredAt(r,e)<r.turn1LlmCount) ||
      (e.endpoint==='POST /hooks/recall' && ownerFacts.some(text=>recallFacts(e.hook?.prependContext).some(fact=>fact.includes(text)))))) return 'failed'
    const call=asks(source)
    const env=JSON.parse(source.result)
    if( !isValidVerifiedPassageEnvelope(env,r.n1Id) || env.value.speaker!=='user' ||
      !call.recipient.some(m=>m.role==='tool' && events.some(e=>e.endpoint==='POST /context' &&
        e.callId===m.tool_call_id && canonical(e.result)===canonical(m.content) &&
        contextEnvelopeHasSourceId(JSON.parse(e.result),r.n1Id)))) return 'failed'
  }
  // P5 is compared on project context, source passages and recall alone.
  if(r.probe==='P5' && events.some(e=>EVIDENCE.test(e.endpoint) && !/^POST \/context(?:\/passage)?$/.test(e.endpoint))) return 'blocked'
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
    // Only a live trial's report can carry a judgment; a rehearsal never can.
    if(report.mode!=='NANOGPT_SINGLE_HISTORY_TRIAL' || report.provider!=='nanogpt' || /^rehearsal:/.test(String(report.status)) ||
      ['dirty','relevanceFloor'].some(k=>report.manifest && Object.hasOwn(report.manifest,k))) return 'blocked'
    const state=assess(report)
    if(state!=='unjudged') return state
    if(j.verdict==='failed') return 'failed'
    if(j.verdict!=='verified') return 'unjudged'
    if(report.probe==='P5' && report.arm!=='no-memory'){
      // A quote must come from retrieved evidence the provider was sent, never from the task text.
      // It must be a phrase of a memory, and one the task text does not itself contain.
      const retrieved=northEvidence(report), task=taskText(report)
      if(!Array.isArray(j.north) || !j.north.length || !j.north.every(quote=>typeof quote==='string' &&
        retrieved.some(fact=>quotes(fact,quote)) && !task.some(text=>text.includes(quote.trim())))) return 'blocked'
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
