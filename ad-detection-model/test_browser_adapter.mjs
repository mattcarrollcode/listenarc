import {test} from 'node:test';
import assert from 'node:assert/strict';
import {mergeWindows,inspectSnapshot,classifyError,advanceTranscript,advanceWithRetry,createNavigationGate,readSnapshotRows} from './browser_adapter.mjs';
test('overlap preserves repeated speech',()=>{
 const a={timestamp:'0:00',text:'hello'},b={timestamp:'0:01',text:'hello'};
 assert.deepEqual(mergeWindows([a,b],[b,b]),[a,b,b]);
 assert.deepEqual(mergeWindows([a,b],[a,b]),[a,b]);
});
test('discontinuous windows fail closed',()=>{
 assert.throws(()=>mergeWindows([{timestamp:'0:00',text:'a'}],[{timestamp:'9:00',text:'b'}]));
});
test('blocks are distinguished from missing captions',()=>{
 assert.equal(inspectSnapshot('Sign in to confirm you’re not a bot'),'access_block');
 assert.equal(inspectSnapshot('Video unavailable'),'video_unavailable');
 assert.equal(inspectSnapshot('Show transcript'),null);
});
test('timeouts and disconnects are not missing transcripts',()=>{
 assert.equal(classifyError(new Error('Playwright selector deadline exceeded')),'timeout');
 assert.equal(classifyError(new Error('browser disconnected')),'browser_disconnected');
 assert.equal(classifyError(new Error('unfamiliar failure')),'unknown');
});
test('navigation drift fails before reading content',async()=>{
 await assert.rejects(advanceTranscript({url:async()=> 'https://www.youtube.com/'},{video_id:'abcdefghijk'},{phase:'panel'}),/navigation/);
});
test('one tab and a full minute between actual loads, not claims',async()=>{
 let clock=0,url='blank',loads=0;
 const gate=createNavigationGate(()=>clock);
 const tab={url:async()=>url,goto:async next=>{loads++;clock+=10000;url=next;}};
 await assert.rejects(gate(tab,'video1'),/cooldown/);
 clock=60000;await gate(tab,'video1');
 await gate(tab,'video1'); // No reload while processing this transcript.
 clock=129999;await assert.rejects(gate(tab,'video2'),/cooldown/);
 clock=130000;await gate(tab,'video2');
 assert.equal(loads,2);
 await assert.rejects(gate({...tab},'video3'),/reuse/);
});
test('failed loads still incur the full cooldown',async()=>{
 let clock=0;
 const gate=createNavigationGate(()=>clock);
 const tab={url:async()=> 'blank',goto:async()=>{throw new Error('timeout');}};
 clock=60000;await assert.rejects(gate(tab,'video1'),/timeout/);
 clock=119999;await assert.rejects(gate(tab,'video2'),/cooldown/);
});
test('visible transcript parser separates chapter headings and preserves repeated speech',()=>{
 const row='    - generic: 1:02:03\n    - generic: 1 hour, 2 minutes, 3 seconds\n    - text: "hello"\n';
 const snapshot='textbox "Search transcript"\n  - heading "Chapter 1"\n'+row+row;
 assert.deepEqual(readSnapshotRows(snapshot),[{timestamp:'1:02:03',text:'hello'},{timestamp:'1:02:03',text:'hello'}]);
 assert.deepEqual(readSnapshotRows(row),[]);
});
test('visible transcript parser accepts current timestamped transcript buttons',()=>{
 const snapshot='combobox "Search in video"\n  - button "Intro":\n    - heading "Intro" [level=2]\n  - button "0 seconds hello":\n    - generic: 0:00\n    - generic: hello\n  - button "5 seconds world":\n    - generic: 0:05\n    - generic: world\n';
 assert.deepEqual(readSnapshotRows(snapshot),[{timestamp:'0:00',text:'hello'},{timestamp:'0:05',text:'world'}]);
});
test('loading panel never falls back to the failing locator evaluation',async()=>{
 const tab={url:async()=> 'https://www.youtube.com/watch?v=abcdefghijk',playwright:{domSnapshot:async()=> 'textbox "Search transcript"'}};
 const result=await advanceTranscript(tab,{video_id:'abcdefghijk'},{phase:'panel'});
 assert.equal(result.waiting,true);
 assert.equal(result.phase,'panel');
});
test('transient timeouts retry the current step at most twice without navigating',async()=>{
 const tab={url:async()=> 'https://www.youtube.com/watch?v=abcdefghijk',playwright:{domSnapshot:async()=>{throw new Error('Timed out waiting for CDP command Runtime.evaluate');}}};
 const job={video_id:'abcdefghijk'};
 let p=await advanceWithRetry(tab,job,{phase:'panel'});
 assert.equal(p.transient_retries,1);assert.equal(p.phase,'panel');
 p=await advanceWithRetry(tab,job,p);assert.equal(p.transient_retries,2);
 await assert.rejects(advanceWithRetry(tab,job,p),/Timed out/);
});
