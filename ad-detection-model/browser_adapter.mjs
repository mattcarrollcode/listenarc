// Import through the browser skill's JavaScript tool. Receives an existing,
// documented Tab handle; no browser connection, filesystem or network backdoor.
export const ADAPTER_VERSION = 'browser-snapshot-step-3';

// All adapter entry points share one tab and navigation gate. A fresh runtime
// waits a full minute too: losing runtime state must not bypass the cooldown.
export function createNavigationGate(now=()=>Date.now()) {
  let boundTab=null, busy=false, nextLoad=now()+60000;
  return async (tab,url)=>{
    if(boundTab && boundTab!==tab) throw new Error('navigation: reuse the task-owned tab');
    boundTab=tab;
    if(busy) throw new Error('navigation: another video load is active');
    busy=true;
    try {
      if(await tab.url()===url) return;
      if(now()<nextLoad) throw new Error(`cooldown: wait ${Math.ceil((nextLoad-now())/1000)} seconds before loading a video`);
      try { await tab.goto(url); }
      finally {
        // Completion (including failed navigation) is later than first loading,
        // so this conservatively guarantees at least a minute between starts.
        nextLoad=now()+60000;
      }
    } finally { busy=false; }
  };
}
const loadVideo=createNavigationGate();

// Retry the same checkpoint on a later tool invocation, never by reloading or
// repeating an entire transcript attempt. The queue's lease is the time budget.
export async function advanceWithRetry(tab,job,progress={phase:'navigate'}) {
  try {
    const result=await advanceTranscript(tab,job,progress);
    return {...result,transient_retries:0};
  } catch(error) {
    const kind=classifyError(error);
    if(kind==='timeout' && (progress.transient_retries||0)<2) {
      return {...progress,waiting:true,transient_retries:(progress.transient_retries||0)+1,last_error:kind};
    }
    throw error;
  }
}

// Call once per browser-tool invocation. Persist the returned progress between
// calls: the extension can time out when a long chain spans navigation/layout.
export async function advanceTranscript(tab,job,progress={phase:'navigate'}) {
  const url='https://www.youtube.com/watch?v='+job.video_id;
  if(progress.phase==='navigate') {
    await loadVideo(tab,url);
    return {phase:'ready'};
  }
  if(await tab.url()!==url) throw new Error('navigation: unexpected URL');
  const snapshot=await tab.playwright.domSnapshot();
  const blocker=inspectSnapshot(snapshot);
  if(blocker) throw new Error(blocker);
  if(progress.phase==='ready') {
    const heading=snapshot.match(/heading "(.*?)" \[level=1\]/);
    const duration=snapshot.match(/button "\d+ (?:Hours?|Minutes?) .*?":.*?\/\s*((?:\d+:)?\d+:\d{2})/);
    if(!heading||!duration) return {...progress,waiting:true};
    const pause=snapshot.match(/- button "(Pause[^"\n]*)"/);
    if(pause) await tab.playwright.getByRole('button',{name:pause[1],exact:true}).press('k');
    return {phase:'expand',observed_title:heading[1],observed_duration:timeValue(duration[1])};
  }
  if(progress.phase==='expand') {
    if(snapshot.includes('Show transcript')) return {...progress,phase:'find_button'};
    if(!snapshot.includes('button "...more"')) return {...progress,waiting:true};
    await tab.playwright.getByRole('button',{name:'...more',exact:true}).press('Enter');
    return {...progress,phase:'expand_wait'};
  }
  if(progress.phase==='expand_wait') {
    if(snapshot.includes('Show transcript')) return {...progress,phase:'find_button'};
    if(snapshot.includes('button "...more"')) {
      if(progress.expand_retry) throw new Error('navigation: description did not expand');
      const visible=String(await tab.dom_cua.get_visible_dom());
      const node=visible.match(/<[^>]*node_id=(\d+)[^>]*>\.\.\.more</);
      if(node) await tab.dom_cua.click({node_id:node[1]});
      else await tab.dom_cua.scroll({x:0,y:-700});
      return {...progress,expand_retry:!!node};
    }
    return {...progress,waiting:true};
  }
  if(progress.phase==='find_button') {
    const visible=String(await tab.dom_cua.get_visible_dom());
    const node=visible.match(/<button node_id=(\d+)[^>]*aria-label="Show transcript"/);
    if(node) {
      await tab.dom_cua.click({node_id:node[1]});
      return {...progress,phase:'panel'};
    }
    if((progress.scrolls||0)>=12) throw new Error('navigation: transcript button not reached');
    await tab.dom_cua.scroll({x:0,y:700});
    return {...progress,scrolls:(progress.scrolls||0)+1};
  }
  if(progress.phase==='panel') {
    const snapshotRows=readSnapshotRows(snapshot);
    if(snapshotRows.length) {
      if(await tab.url()!==url) throw new Error('navigation: active video changed');
      return {...progress,phase:'captured',capture:{video_id:job.video_id,url,
        observed_title:progress.observed_title,observed_duration:progress.observed_duration,
        adapter_version:ADAPTER_VERSION,track_label:null,panel_complete:false,rows:snapshotRows}};
    }
    // Empty snapshot means loading, not absent captions. Never fall back to
    // locator evaluation: that operation repeatedly hit the CDP deadline.
    return {...progress,waiting:true};
  }
  throw new Error('schema_change: invalid adapter checkpoint');
}

export function mergeWindows(previous, next) {
  // Longest suffix/prefix overlap preserves genuinely repeated adjacent dialogue.
  const same = (a,b) => a.timestamp === b.timestamp && a.text === b.text;
  for (let overlap=Math.min(previous.length,next.length); overlap>0; overlap--) {
    if (previous.slice(-overlap).every((r,i)=>same(r,next[i]))) {
      return [...previous,...next.slice(overlap)];
    }
  }
  if (!previous.length) return [...next];
  if (!next.length) return previous;
  throw new Error('schema_change: nonoverlapping transcript windows');
}

export function readSnapshotRows(snapshot) {
  const starts=[snapshot.indexOf('textbox "Search transcript"'),snapshot.indexOf('combobox "Search in video"')].filter(i=>i>=0);
  const start=starts.length?Math.min(...starts):-1;
  if(start<0) return [];
  const body=snapshot.slice(start);
  const oldRows=Array.from(body.matchAll(/    - generic: ((?:\d+:)?\d+:\d{2})\n    - generic: [^\n]+\n    - text: ([^\n]+)/g),m=>({
    timestamp:m[1],text:m[2].startsWith('"')?JSON.parse(m[2]):m[2]
  }));
  if(oldRows.length) return oldRows;
  // Current YouTube renders each cue as a button with timestamp and text
  // generic children. Keep this scoped to the transcript panel so unrelated
  // chapter links and comments cannot become transcript rows.
  return Array.from(body.matchAll(/  - button [^\n]*\n    - generic: ((?:\d+:)?\d+:\d{2})\n    - generic: ([^\n]+)/g),m=>({
    timestamp:m[1],text:m[2].startsWith('"')?JSON.parse(m[2]):m[2]
  }));
}

export function inspectSnapshot(snapshot) {
  if (/confirm you.re not a bot|unusual traffic|too many requests/i.test(snapshot)) return 'access_block';
  if (/captcha/i.test(snapshot)) return 'captcha';
  if (/sign in to confirm|sign in to view/i.test(snapshot)) return 'sign_in';
  if (/video unavailable|this video is private|video has been removed/i.test(snapshot)) return 'video_unavailable';
  return null;
}

export function classifyError(error) {
  const message=String(error);
  if(/disconnected|connection closed|extension.*unavailable/i.test(message)) return 'browser_disconnected';
  if(/timed? out|timeout|deadline/i.test(message)) return 'timeout';
  for(const kind of ['access_block','captcha','sign_in','account_warning','video_unavailable','navigation','partial_capture','schema_change']) {
    if(message.includes(kind)) return kind;
  }
  return 'unknown';
}

function timeValue(value) {
  return value.split(':').reverse().reduce((sum,n,i)=>sum+Number(n)*60**i,0);
}

// Legacy callers fail clearly instead of silently using the timeout-prone path.
export async function captureTranscript() {
  throw new Error('Use advanceTranscript once per browser invocation');
}
