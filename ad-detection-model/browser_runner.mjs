// Supported browser actions only. Call one step per browser-tool invocation.
import {readSnapshotRows,inspectSnapshot} from './browser_adapter.mjs';
export async function step(tab,job,p={phase:'ready'}) {
  const url='https://www.youtube.com/watch?v='+job.video_id;
  if(await tab.url()!==url)throw new Error('navigation: unexpected URL');
  const s=await tab.playwright.domSnapshot();
  const block=inspectSnapshot(s);if(block)throw new Error(block);
  if(p.phase==='ready') {
    const heading=s.match(/heading "(.*?)" \[level=1\]/);
    const duration=s.match(/button "\d+ (?:Hours?|Minutes?) .*?":.*?\/\s*((?:\d+:)?\d+:\d{2})/);
    if(!heading||!duration)return {...p,waiting:true};
    const pause=s.match(/- button "(Pause[^"\n]*)"/);
    if(pause)await tab.playwright.getByRole('button',{name:pause[1],exact:true}).press('Enter');
    return {phase:'expand',observed_title:heading[1],observed_duration:duration[1].split(':').reverse().reduce((sum,v,i)=>sum+Number(v)*60**i,0)};
  }
  if(p.phase==='expand') {
    if(s.includes('button "Show transcript"'))return {...p,phase:'open'};
    if(s.includes('button "...more"')) {
      await tab.playwright.getByRole('button',{name:'...more',exact:true}).press('Enter');
      return {...p,phase:'description'};
    }
    return {...p,waiting:true};
  }
  if(p.phase==='description') {
    if(s.includes('button "Show transcript"'))return {...p,phase:'open'};
    return {...p,waiting:true};
  }
  if(p.phase==='open') {
    if(!s.includes('textbox "Search transcript"')) {
      await tab.playwright.getByRole('button',{name:'Show transcript',exact:true}).press('Enter');
    }
    return {...p,phase:'panel'};
  }
  if(p.phase==='panel') {
    const rows=readSnapshotRows(s);
    if(!rows.length)return {...p,waiting:true};
    if(await tab.url()!==url)throw new Error('navigation: video changed during read');
    return {...p,phase:'captured',capture:{video_id:job.video_id,url,
      observed_title:p.observed_title,observed_duration:p.observed_duration,
      adapter_version:'browser-snapshot-step-4',track_label:null,panel_complete:false,rows}};
  }
  throw new Error('schema_change: unknown checkpoint');
}
