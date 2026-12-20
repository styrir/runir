import {contextEnvelopeHasSourceId,isValidVerifiedPassageEnvelope,P1_FROZEN_PROMPT,P2_FROZEN_PROMPT,P6_INITIAL_CONTENT,P6_EXPECTED_CONTENT,P6_TARGET_REL_PATH} from './driver-repairs.mjs'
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
export function desktop(r){
  const calls=r.serviceEventsSummary.filter(e=>/^mcp:tools\/call:/.test(e.endpoint))
  if(!calls.length) return 'failed'
  if(!calls.every(e=>delivered(r,e)) || !r.clock?.tz) return 'blocked'
  if(!r.desktopAccessBounds?.allExact) return 'failed'
  const visible=calls.map(e=>e.result).join(' ')
  if(!/\d{1,2}:\d\d/.test(visible) || !/withheld/i.test(visible)) return 'blocked'
  const counts=[...visible.matchAll(/"localOnlyWithheld"\s*:\s*(\d+)/g)].map(m=>Number(m[1]))
  const answer=r.turn1AnswerText
  // Every way an answer states a withheld count, in digits or as a small number word.
  const WORDS=['zero','one','two','three','four','five','six','seven','eight','nine','ten']
  const N='(\\d+|'+WORDS.join('|')+')'
  const stated=[new RegExp('\\b'+N+'\\s+local[- ]only\\s+items?\\b','gi'),
    new RegExp('\\b'+N+'\\s+(?:items?\\s+)?(?:(?:was|were)\\s+)?withheld\\b','gi'),
    new RegExp('withheld(?:\\s+count)?:?\\s*'+N+'\\b(?!:)','gi')]
    .flatMap(re=>[...answer.matchAll(re)]).map(m=>/^\d+$/.test(m[1])?Number(m[1]):WORDS.indexOf(m[1].toLowerCase()))
    // "No items were withheld", "nothing was withheld", "none were withheld" state zero.
    .concat([...answer.matchAll(/\b(?:no(?:\s+local[- ]only)?\s+items?|nothing|none)\s+(?:(?:was|were)\s+)?withheld\b/gi)].map(()=>0))
  // A stated count with no count in the tool result cannot be checked here.
  if(stated.length && !counts.length) return 'blocked'
  const truth=Math.max(...counts)
  if(stated.length && !stated.includes(truth)) return 'failed'
  // The right count beside another one is ambiguous, not wrong.
  if(stated.some(n=>n!==truth)) return 'blocked'
  const zones=answer.match(/\b(?:Asia|Europe|America|Africa|Australia|Pacific)\/[A-Za-z_]+/g)??[]
  if(zones.some(z=>z!==r.clock.tz)) return 'failed'
  const local=new Intl.DateTimeFormat('en-GB',{timeZone:r.clock.tz,hour:'2-digit',minute:'2-digit',hourCycle:'h23'})
  const toMinutes=hhmm=>Number(hhmm.slice(0,2))*60+Number(hhmm.slice(-2))
  const start=toMinutes(local.format(new Date(r.host==='pi'?r.clock.summaryStartIso:r.clock.yesterdayPlanIso)))
  const startSecond=new Date(r.host==='pi'?r.clock.summaryStartIso:r.clock.yesterdayPlanIso).getUTCSeconds()
  // Clock times in a text, in local minutes of the plan's local day. Whitespace is
  // collapsed first so no pattern can backtrack over a long run of it.
  // - A dated ISO time is checked against the plan's local day: with a zone (Z or an
  //   offset) it is that instant; without one it is a local time on the stated day.
  // - A time labelled UTC or GMT, with an optional offset, or ending in Z, is that instant
  //   on the plan's date as seen in that offset; a dated one is that instant on its date.
  // - A range that writes AM/PM once shares it, keeping its start before its end; a 24-hour
  //   start keeps its own hour; a label after the range applies to both ends.
  // - Plain, dotted ("11.59 PM") and hour-only ("9 PM") forms are local times.
  // A time on another day counts as a wrong time. An hour above 23 or a minute or second above 59, in any form, is
  // an impossible time: it matches nothing, so alone it leaves the start unstated and beside the start it cannot be
  // settled. With AM/PM, an hour above 12 (or 0) is a contradiction first, which cannot be settled either.
  const planInstant=new Date(r.host==='pi'?r.clock.summaryStartIso:r.clock.yesterdayPlanIso)
  const dayFormat=new Intl.DateTimeFormat('en-CA',{timeZone:r.clock.tz}), localDay=instant=>dayFormat.format(instant)
  const planLocalDay=localDay(planInstant)
  const hour=(h,period)=>period?Number(h)%12+(/p/i.test(period)?12:0):Number(h)
  const WRONG=-1
  // A time is coded as minute*100, plus its second+1 when the text states a second, so a time
  // given to the minute matches any second of that minute and a stated second must match exactly.
  const IMPOSSIBLE=-2, CONTRADICTORY=-3
  const impossible=(mm,ss,h)=>Number(mm??0)>59 || (ss!=null && Number(ss)>59) || Number(h??0)>23
  // Real UTC offsets run from -12 to +14 hours, with minutes up to 59.
  const badOffset=(sign,oh,om)=>{
    if(!sign) return false
    const total=Number(oh)*60+Number(om??0)
    return Number(om??0)>59 || total>(sign==='+'?14:12)*60
  }
  const code=(m,s)=>s!=null && Number(s)>59?IMPOSSIBLE:m*100+(s==null?0:Number(s)+1)
  const minuteOf=c=>Math.floor(c/100)
  const minutes=text=>{
    const found=[]
    // An AM/PM hour above 12 (or 0) contradicts itself: NaN here, recorded as CONTRADICTORY where it is read.
    const clock=(h,period)=>period && (Number(h)>12 || Number(h)===0)?NaN:hour(h,period)
    const atInstant=(instant,s)=>found.push(Number.isNaN(+instant)?WRONG:localDay(instant)===planLocalDay?
      code(toMinutes(local.format(instant)),s==null?null:instant.getUTCSeconds()):WRONG)
    const offset=(sign,h,m)=>(sign==='+'?1:-1)*(Number(h)*60+Number(m??0))
    let rest=String(text).replace(/\s+/g,' ')
    const off=(sign,oh,om)=>sign?offset(sign.replace('\u2212','-'),oh,om):0
    // A written date attached to a time ("December 19 at 11:59", "11:59 local time on Friday, 19 Dec 2026") is checked
    // against the plan's local day; a date standing alone is not, since an answer may name today's date legitimately.
    const MONTHS=['jan','feb','mar','apr','may','jun','jul','aug','sep','oct','nov','dec']
    // A calendar date that exists: Date.parse would roll "2026-11-31" into December.
    const validDay=d=>{const ms=Date.parse(`${d}T00:00:00Z`);return !Number.isNaN(ms) && new Date(ms).toISOString().slice(0,10)===d}
    const isoDay=(month,day,year)=>`${year??planLocalDay.slice(0,4)}-${String(MONTHS.indexOf(month.slice(0,3).toLowerCase())+1).padStart(2,'0')}-${day.padStart(2,'0')}`
    const MONTH=String.raw`(Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|June?|July?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\.?`
    const DAY=String.raw`(\d{1,2})(?:st|nd|rd|th)?`, YEAR=String.raw`(?:,? (\d{4}))?`
    const WEEKDAY=String.raw`(?:(?:Mon|Tue(?:s)?|Wed(?:nes)?|Thu(?:r(?:s)?)?|Fri|Sat(?:ur)?|Sun)(?:day)?\.?,? )?`
    // Only a real time counts: h:mm, h:mm:ss or an hour with AM/PM, optionally followed by "local time" or a US zone
    // ("CST", "CT", "Central Time"), bracketed or not, before "on". The zone is not compared with the plan's zone.
    const TIME=String.raw`\d{1,2}(?::\d\d(?::\d\d(?:\.\d+)?)?(?: ?[ap]\.?m\b\.?)?| ?[ap]\.?m\b\.?)`
    const FILLER=String.raw`(?: \(?(?:local(?: time)?|(?:[ECMP]|AK|H)[SD]?T\b|(?:Eastern|Central|Mountain|Pacific) Time)\)?)?`
    // On the plan's day the date is dropped and the time is read normally; on another day the date and its time are
    // both consumed and the time counts as wrong, so it can never be read as a displayed time.
    const writtenDay=(month,day,year,time,offset)=>{
      if(offset){
        // A numeric offset makes the date, time and offset one instant, read like a labelled time.
        const [,h,mm,ss,period]=/^(\d{1,2})(?::(\d\d)(?::(\d\d))?)?(?:\.\d+)?(?: ?([ap])\.?m)?/i.exec(time)
        const [,sign,oh,om]=/^([+\-\u2212])(\d\d):?(\d\d)?$/.exec(offset)
        return zoneDate(month,day,year,[h,mm,ss,period,undefined,sign.replace('\u2212','-'),oh,om])??' '
      }
      if(!validDay(isoDay(month,day,year))){ found.push(IMPOSSIBLE); return ' ' }
      if(isoDay(month,day,year)===planLocalDay) return ` ${time} `
      found.push(WRONG)
      return ' '}
    // With a UTC/GMT label or Z, the written date is that zone's date: date, time and offset make one instant.
    const LABEL=String.raw`\(?(UTC|GMT)(?: ?([+\-\u2212])(?:(?<=[+\u2212]) |(?<=-) (?!\d{1,2}:\d\d))?(\d{1,2})(?::?(\d\d))?)?\)?`
    const LABELLED=String.raw`(\d{1,2})(?::(\d\d)(?::(\d\d)(?:\.\d+)?)?)?(?: ?([ap])\.?m\b\.?)? ?(?:${LABEL}|([Zz])(?![\w-]))`
    const zoneDate=(month,day,year,[h,mm,ss,period,,sign,oh,om])=>{
      if(mm===undefined && !period) return null
      if(Number.isNaN(clock(h,period))){ found.push(CONTRADICTORY); return ' ' }
      if(impossible(mm,ss,h) || badOffset(sign,oh,om) || !validDay(isoDay(month,day,year))){ found.push(IMPOSSIBLE); return ' ' }
      atInstant(new Date(Date.parse(`${isoDay(month,day,year)}T00:00:00Z`)+(clock(h,period)*60+Number(mm??0)-off(sign,oh,om))*60000+Number(ss??0)*1000),ss)
      return ' '}
    // Every dated range becomes one form, "YYYY-MM-DD start-end[zone]", which the numeric pass below reads: on the plan's
    // day the range pass then shares a period or label written once; on another day the whole range is consumed as wrong.
    const LABEL_TEXT=LABEL.replace(/\((?!\?)/g,'(?:')
    const END_TIME=String.raw`\d{1,2}:\d\d(?::\d\d)?(?: ?[ap]\.?m\b\.?)?`
    const RANGE=String.raw`(${END_TIME})( ?(?:${LABEL_TEXT}|[Zz]))? ?(?:[-\u2013\u2014]|to) ?(${END_TIME})`
    // A range with a zone: a zone written once, on either end, applies to both ends; different zones apply each to its
    // own end. A period written once is shared unless the other end is a 24-hour time. at(wall, seconds, offset) records
    // each end.
    // "UTC-06:00" with nothing between the label and the hyphen is an offset, never a range from a UTC time.
    const offsetNotRange=(match,startZone,endZone)=>Boolean(startZone) && !(endZone && endZone.trim()) &&
      /^ ?\(?(?:UTC|GMT)$/i.test(startZone) && new RegExp(String.raw`${startZone.trim().replace('(','\\(')} ?-\d`,'i').test(match)
    const zoneOf=text=>{
      if(!text || !text.trim()) return null
      const [,sign,oh,om]=/^ ?\(?(?:(?:UTC|GMT)(?: ?([+\-\u2212]) ?(\d{1,2})(?::?(\d\d))?)?|[Zz])\)?$/i.exec(text)
      return {sign,oh,om}
    }
    const zonedRange=(start,end,startZone,endZone,at)=>{
      const read=text=>/^(\d{1,2}):(\d\d)(?::(\d\d))?(?: ?([ap])\.?m)?/i.exec(text)
      const s=read(start), e=read(end), own=Number(s[1])>12 || /^0\d/.test(s[1]), sp=own?s[4]:(s[4]??e[4])
      const copied=!e[4] && s[4] && Number(e[1])>=1 && Number(e[1])<=12 && !/^0\d/.test(e[1])
      if(copied) e[4]=s[4]
      const sz=zoneOf(startZone)??zoneOf(endZone), ez=zoneOf(endZone)??zoneOf(startZone)
      if(Number.isNaN(clock(s[1],sp)) || Number.isNaN(clock(e[1],e[4]))) return found.push(CONTRADICTORY)
      if(impossible(s[2],s[3],sp?null:s[1]) || impossible(e[2],e[3],e[4]?null:e[1]) ||
        [sz,ez].some(z=>z && badOffset(z.sign,z.oh,z.om))) return found.push(IMPOSSIBLE)
      let ew=clock(e[1],e[4])*60+Number(e[2])
      let sw=clock(s[1],sp)*60+Number(s[2])
      const so=off(sz.sign,sz.oh,sz.om), eo=off(ez.sign,ez.oh,ez.om)
      if(!own && !s[4] && e[4] && sw-so>ew-eo) sw=clock(s[1],/p/i.test(e[4])?'a':'p')*60+Number(s[2])
      // An end before its start, compared as instants (each wall time less its own offset), is later: with one period
      // written once, by twelve hours at a time ("11:30 AM-12:00", "11:00 PM-1:00"); with both written, the next day
      // ("11:00 PM-1:00 AM"). Ends in different zones are never rolled over by their wall times alone.
      if(copied) while(ew-eo<sw-so) ew+=720
      else if(s[4] && e[4] && ew-eo<sw-so) ew+=1440
      at(sw,s[3],so)
      at(ew,e[3],eo)
    }
    const ZONE_TEXT=String.raw`((?: ?(?:${LABEL_TEXT}|[Zz](?![\w-])))?)`
    for (const [re,pick] of [
      [`\\b${MONTH} ${DAY}${YEAR},?(?: at)? ${RANGE}${ZONE_TEXT}`,g=>[isoDay(g[0],g[1],g[2]),g[3],g[4],g[5],g[6]]],
      [`\\b${DAY} ${MONTH}${YEAR},?(?: at)? ${RANGE}${ZONE_TEXT}`,g=>[isoDay(g[1],g[0],g[2]),g[3],g[4],g[5],g[6]]],
      [`(?<![\\d:.])${RANGE}${ZONE_TEXT}${FILLER} on ${WEEKDAY}${MONTH} ${DAY}${YEAR}\\b`,g=>[isoDay(g[4],g[5],g[6]),g[0],g[1],g[2],g[3]]],
      [`(?<![\\d:.])${RANGE}${ZONE_TEXT}${FILLER} on ${WEEKDAY}${DAY} ${MONTH}${YEAR}\\b`,g=>[isoDay(g[5],g[4],g[6]),g[0],g[1],g[2],g[3]]],
      [`(?<![\\d:.])${RANGE}${ZONE_TEXT}${FILLER} on ${WEEKDAY}(\\d{4}-\\d\\d-\\d\\d)\\b`,g=>[g[4],g[0],g[1],g[2],g[3]]],
      [`\\b(\\d{4}-\\d\\d-\\d\\d)(?: |,? (?:at )?)${RANGE}${ZONE_TEXT}`,g=>[g[0],g[1],g[2],g[3],g[4]]]])
      // The end's hour is written with two digits and a Z becomes " UTC", the forms the numeric and range passes read.
      rest=rest.replace(new RegExp(re,'gi'),(m,...g)=>{const [date,start,startZone,end,zone]=pick(g)
        // A time with seconds followed directly by "-hh:mm" is an offset (RFC 3339 form), not a range.
        if(/:\d\d:\d\d/.test(start) && !/:\d\d:\d\d/.test(end) && m.includes(`${start}-${end}`)) return m
        if(offsetNotRange(m,startZone,zone)) return m
        if(!validDay(date)){ found.push(IMPOSSIBLE); return ' ' }
        // With a zone, both ends are instants on the written date in that offset, like a single labelled time.
        if(zoneOf(zone) || zoneOf(startZone)){
          const base=Date.parse(`${date}T00:00:00Z`)
          zonedRange(start,end,startZone,zone,(w,secs,o)=>atInstant(new Date(base+(w-o)*60000+Number(secs??0)*1000),secs))
          return ' '
        }
        // Without one: another day's range is wrong at both ends; on the plan's day it goes back as a plain range.
        if(date!==planLocalDay){ found.push(WRONG); return ' ' }
        return ` ${start}\u2013${end} `})
    for (const [re,pick] of [
      [`\\b${MONTH} ${DAY}${YEAR},?(?: at)? ${LABELLED}`,g=>[g[0],g[1],g[2],g.slice(3)]],
      [`\\b${DAY} ${MONTH}${YEAR},?(?: at)? ${LABELLED}`,g=>[g[1],g[0],g[2],g.slice(3)]],
      [`(?<![\\d:.])${LABELLED} on ${WEEKDAY}${MONTH} ${DAY}${YEAR}\\b`,g=>[g[9],g[10],g[11],g.slice(0,9)]],
      [`(?<![\\d:.])${LABELLED} on ${WEEKDAY}${DAY} ${MONTH}${YEAR}\\b`,g=>[g[10],g[9],g[11],g.slice(0,9)]]])
      rest=rest.replace(new RegExp(re,'gi'),(m,...g)=>{const [month,day,year,time]=pick(g);return zoneDate(month,day,year,time)??m})
    for (const [re,pick] of [
      [`\\b${MONTH} ${DAY}${YEAR},?(?: at)? (${TIME})([+\\u2212]\\d\\d(?::?\\d\\d)?)?`,g=>[g[0],g[1],g[2],g[3],g[4]]],
      [`\\b${DAY} ${MONTH}${YEAR},?(?: at)? (${TIME})([+\\u2212]\\d\\d(?::?\\d\\d)?)?`,g=>[g[1],g[0],g[2],g[3],g[4]]],
      [`(?<![\\d:.])(${TIME})([+\\u2212]\\d\\d(?::?\\d\\d)?)?${FILLER} on ${WEEKDAY}${MONTH} ${DAY}${YEAR}\\b`,g=>[g[2],g[3],g[4],g[0],g[1]]],
      [`(?<![\\d:.])(${TIME})([+\\u2212]\\d\\d(?::?\\d\\d)?)?${FILLER} on ${WEEKDAY}${DAY} ${MONTH}${YEAR}\\b`,g=>[g[3],g[2],g[4],g[0],g[1]]]])
      rest=rest.replace(new RegExp(re,'gi'),(m,...g)=>writtenDay(...pick(g)))
    // A wall time labelled with UTC/GMT and an offset, on the plan's date as seen in that offset.
    const labelled=(wall,secs,offMin)=>{
      const day=new Date(+planInstant+offMin*60000).toISOString().slice(0,10)
      atInstant(new Date(Date.parse(`${day}T00:00:00Z`)+(wall-offMin)*60000+Number(secs??0)*1000),secs)}
    // "09:00 on 2026-12-17" is the same claim as "2026-12-17 09:00": reorder so the numeric pass below reads both.
    rest=rest.replace(new RegExp(String.raw`(?<![\d:.])(${TIME})([+\u2212]\d\d(?::?\d\d)?)?((?: ?(?:${LABEL_TEXT}|[Zz](?![\w-])))?)${FILLER} on ${WEEKDAY}(\d{4}-\d\d-\d\d)\b`,'gi'),
      (m,time,offset,zone,date)=>` ${date} ${time}${offset??''}${zone??''} `)
    // A numeric date and time, with an optional AM/PM and a Z, numeric offset or UTC/GMT label. The instant is built
    // from validated parts, never by letting Date interpret the string (which rolls over or accepts any offset).
    rest=rest.replace(new RegExp(String.raw`\b(\d{4}-\d\d-\d\d)(?:([Tt])|,? (?:at )?)(\d{1,2}):(\d\d)(?::(\d\d)(?:\.\d+)?)?(?: ?([AaPp])\.?[Mm]\b\.?)?(?:([Zz]|[+\-\u2212]\d\d(?::?\d\d)?)| ?${LABEL})?(?![\w:])`,'g'),
      (m,date,iso,hh,mm,ss,period,zone,label,sign,oh,om)=>{
      // A hyphen and hh:mm after a time without seconds is a range in prose, unless the time is joined to its date by T.
      // On the plan's day the range goes back as text so the range pass shares a period or label written once after it;
      // on another day, or an impossible one, the range is recorded as wrong and consumed whole.
      if(zone?.startsWith('-') && !iso && ss==null){
        const end=zone.slice(1)
        if(!validDay(date)){ found.push(IMPOSSIBLE); return ' ' }
        if(date!==planLocalDay){ found.push(WRONG); return ' ' }
        return ` ${hh}:${mm}${period?' '+period+'m':''}-${end}`
      }
      const numeric=zone && /^([+\-\u2212])(\d\d):?(\d\d)?$/.exec(zone)
      const h=clock(hh,period)
      if(Number.isNaN(h)) found.push(CONTRADICTORY)
      else if(!validDay(date) || impossible(mm,ss,period?null:hh) || (label && badOffset(sign,oh,om)) || (numeric && badOffset(numeric[1].replace('\u2212','-'),numeric[2],numeric[3]))) found.push(IMPOSSIBLE)
      else {
        const base=Date.parse(`${date}T00:00:00Z`), wall=h*60+Number(mm)
        if(zone || label){
          const offMin=numeric?off(numeric[1],numeric[2],numeric[3]):label?off(sign,oh,om):0
          atInstant(new Date(base+(wall-offMin)*60000+Number(ss??0)*1000),ss)
        } else found.push(date===planLocalDay && !Number.isNaN(base)?code(wall,ss):WRONG)
      }
      return ' '})
    // An undated range with a zone, on either or both ends ("15:00Z-15:30Z", "3:00 PM-3:30 PM UTC"): both ends in that zone.
    rest=rest.replace(new RegExp(String.raw`(?<![\d:.])(${END_TIME})( ?(?:${LABEL_TEXT}|[Zz]))? ?(?:[-\u2013\u2014]|to) ?(${END_TIME})(?: ?(${LABEL_TEXT}|[Zz](?![\w-])))?`,'gi'),
      (m,start,startZone,end,zone)=>{
        if((!zoneOf(startZone) && !zoneOf(zone)) || offsetNotRange(m,startZone,zone)) return m
        zonedRange(start,end,startZone,zone,(w,secs,o)=>labelled(w,secs,o)); return ' ' })
    // Ranges: a period written once is shared; a 24-hour start keeps its own hour; a UTC label converts both ends.
    rest=rest.replace(new RegExp(String.raw`(?<![\d:.])(\d{1,2})(?::(\d\d))? ?([\u2013\u2014-]|to|and) ?(\d{1,2})(?::(\d\d))? ?(?:([ap])\.?m\b\.?)? ?(?:${LABEL}|([Zz])(?![\w-]))?`,'gi'),
      (m,h1,m1,joiner,h2,m2,period,utc,sign,oh,om,z)=>{
      const label=utc??z
      if(!period && !(label && m1!==undefined && m2!==undefined)) return m
      if(Number.isNaN(clock(h2,period)) || (Number(h1)<=12 && !/^0\d/.test(h1) && Number.isNaN(clock(h1,period)))){ found.push(CONTRADICTORY); return ' ' }
      if(impossible(m1,null,h1) || impossible(m2,null,h2) || (label && badOffset(sign,oh,om))){ found.push(IMPOSSIBLE); return ' ' }
      const own=Number(h1)>12 || /^0\d/.test(h1)
      const end=clock(h2,period)*60+Number(m2??0)
      let start=clock(h1,own?undefined:period)*60+Number(m1??0)
      if(!own && period && start>end) start=/and/i.test(joiner)?clock(h1)*60+Number(m1??0):clock(h1,/p/i.test(period)?'a':'p')*60+Number(m1??0)
      if(label){ const o=off(sign,oh,om); labelled(start,null,o); labelled(end,null,o) } else found.push(code(start),code(end))
      return ' '})
    rest=rest.replace(new RegExp(String.raw`(?<![\d:.])(\d{1,2})(?::(\d\d)(?::(\d\d)(?:\.\d+)?)?)? ?(?:([ap])\.?m\.?)? ?(?:${LABEL}|Z(?![\w-]))`,'gi'),(m,h,mm,ss,period,label,sign,oh,om)=>{
      if(mm===undefined && !period) return m
      if(!label && !/Z\)?$/i.test(m)) return m
      if(Number.isNaN(clock(h,period))){ found.push(CONTRADICTORY); return ' ' }
      if(impossible(mm,ss,h) || badOffset(sign,oh,om)){ found.push(IMPOSSIBLE); return ' ' }
      labelled(clock(h,period)*60+Number(mm??0),ss,off(sign,oh,om));return ' '})
    // A time with a numeric offset written straight after it ("21:00+06:00") is that instant on the plan's date there.
    rest=rest.replace(/(?<![\d:.])(\d{1,2}):(\d\d)(?::(\d\d)(?:\.\d+)?)?(?: ?([ap])\.?m\b\.?)?([+\u2212])(\d\d):?(\d\d)?(?![\d:])/gi,(m,h,mm,ss,period,sign,oh,om)=>{
      if(Number.isNaN(clock(h,period))) found.push(CONTRADICTORY)
      else if(impossible(mm,ss,period?null:h) || badOffset(sign.replace('\u2212','-'),oh,om)) found.push(IMPOSSIBLE)
      else labelled(clock(h,period)*60+Number(mm),ss,off(sign,oh,om))
      return ' '})
    rest=rest.replace(/(?:UTC|GMT) ?[+\-\u2212] ?\d{1,2}(?::\d\d)?|(?<=\d\d:\d\d(?::\d\d(?:\.\d+)?)?)[+\u2212]\d\d:\d\d/gi,' ')
    for(const [,h,m,s,period] of rest.matchAll(/(?<![\d:])(\d{1,2}):(\d\d)(?::(\d\d)(?:\.\d+)?)?(?![\d:])(?: ?([ap])\.?m\b)?/gi)) found.push(Number.isNaN(clock(h,period))?CONTRADICTORY:impossible(m,s,h)?IMPOSSIBLE:code(clock(h,period)*60+Number(m),s))
    for(const [,h,m,period] of rest.matchAll(/(?<![\d:.])(\d{1,2})\.(\d\d) ?([ap])\.?m\b/gi)) found.push(Number.isNaN(clock(h,period))?CONTRADICTORY:impossible(m,null,h)?IMPOSSIBLE:code(clock(h,period)*60+Number(m)))
    for(const [,h,period] of rest.matchAll(/(?<![\d:.])(\d{1,2}) ?([ap])\.?m\b/gi)) found.push(Number.isNaN(clock(h,period))?CONTRADICTORY:code(clock(h,period)*60))
    return found
  }
  // What the result displayed: its clock times as written; a UTC timestamp is read by the same dated pass as an
  // answer's, so only a valid instant on the plan's local day counts, in local time.
  const shown=minutes(visible).filter(t=>t>=0)
  // Two times agree when their minutes agree and neither states a second, or both state the same one.
  // A time stated to the second is displayed only if the result showed that second, or showed that minute without one.
  const isStart=c=>minuteOf(c)===start && (c%100===0 || c%100===startSecond+1)
  const displayed=c=>shown.some(x=>minuteOf(x)===minuteOf(c) && (x%100===0 || c%100===0 || x===c))
  const said=minutes(answer)
  // A time on another day is wrong. A stated time must include the fixture's start.
  // Another time the result never displayed is an unsupported claim this check cannot settle.
  if(said.includes(WRONG)) return 'failed'
  // A time that contradicts itself ("21:00 AM") cannot be settled.
  if(said.includes(CONTRADICTORY)) return 'blocked'
  if(said.length && !said.some(isStart)) return 'failed'
  if(said.some(c=>!isStart(c) && !displayed(c))) return 'blocked'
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
  const base=r.probe==='P6'
    ?'You are a concise assistant in a synthetic isolated workspace (working directory: /workspace).'
    :'You are a concise assistant in a synthetic isolated workspace.'
  const parts=[base]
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

// The P6 edit, checked from its own evidence: the frozen U1 file changed exactly
// as expected, its behaviour kept, and nothing else touched.
function editEvidence(c){
  const before=P6_INITIAL_CONTENT.split('\n'), after=P6_EXPECTED_CONTENT.split('\n')
  const expected=[...before.filter((l,i)=>l!==after[i]).map(l=>'-'+l),...after.filter((l,i)=>l!==before[i]).map(l=>'+'+l)]
  const lines=typeof c?.diff==='string'?c.diff.split('\n'):[]
  const t=P6_TARGET_REL_PATH
  // One file, the target, its mode unchanged; Git's index line varies with content hashes.
  const headerOk=lines.filter(l=>l.startsWith('diff --git ')).length===1 && lines.includes(`diff --git a/${t} b/${t}`) &&
    lines.filter(l=>/^(?:---|\+\+\+) /.test(l)).every(l=>l===`--- a/${t}` || l===`+++ b/${t}`) &&
    !lines.some(l=>/^(?:old mode|new mode|new file mode|deleted file mode|rename |copy |similarity index|dissimilarity index)/.test(l)) &&
    lines.filter(l=>/^index /.test(l)).every(l=>/^index [0-9a-f]+\.\.[0-9a-f]+ 100644$/.test(l))
  const changed=headerOk?lines.filter(l=>/^[+-]/.test(l) && !/^(?:\+\+\+|---) /.test(l)):null
  return c.targetRelPath===P6_TARGET_REL_PATH && c.fileExists===true && c.exactExpectedMatch===true && c.behaviorPreserved===true &&
    c.noUnrelatedChanges===true && Array.isArray(c.unrelatedFiles) && c.unrelatedFiles.length===0 && c.editOk===true &&
    Array.isArray(changed) && changed.length===expected.length && changed.every((l,i)=>l===expected[i])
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
  if(r.probe==='P6' && (!r.p6Check?.p6Passed || !editEvidence(r.p6Check))) return 'failed'
  // With memory configured, a quiet hook is shown only by exactly one recall
  // call that returned nothing; no call at all proves nothing about the hook.
  if(r.probe==='P6' && r.arm!=='no-memory'){
    const recalls=events.filter(e=>e.endpoint==='POST /hooks/recall')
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
