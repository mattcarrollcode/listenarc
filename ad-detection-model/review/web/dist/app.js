const $ = id => document.getElementById(id);
let record = null, verifiedAudio = false, audioURL = null, editing = null, history = [], stopAt = null, selectionVersion = 0;
const audio = $('audio');
const message = text => { $('status').textContent = text; };
const time = s => `${Math.floor(s/60)}:${String(Math.floor(s%60)).padStart(2,'0')}`;
const copy = x => structuredClone(x);
function snapshot(){history.push(copy(record.review)); if(history.length>100)history.shift();}
function invalidate(){record.review.status='draft';record.review.reviewers=[];record.review.complete=false;record.review.reviewed_ranges=[];$('complete').checked=false;}
function requireRecord(){if(!record)throw Error('Open an episode record first.');}
function safe(fn){return async (...args)=>{try{await fn(...args);}catch(e){message(e.message);}};}
function seek(t){if(!verifiedAudio)throw Error('Select and verify matching audio first.'); audio.currentTime=Math.max(0,Math.min(record.audio.duration,t));}
function render(){
 $('title').textContent=`${record.show} · ${record.id}`;
 $('transcript').replaceChildren(...record.rows.map((r,i)=>{const b=document.createElement('button');b.className='line';b.dataset.index=i;const t=document.createElement('time');t.textContent=time(r.start);const text=document.createElement('span');text.textContent=r.text;b.append(t,text);b.onclick=safe(()=>{seek(r.start);audio.play();});return b;}));
 renderSpans();
}
function renderSpans(){
 $('spans').replaceChildren(...record.review.spans.map(s=>{const d=document.createElement('div');d.className='span';const title=document.createElement('div');title.textContent=`${time(s.start)}–${time(s.end)} · ${s.category.replaceAll('_',' ')}`;const edit=document.createElement('button');edit.textContent='Edit';edit.onclick=()=>{editing=s.id;$('start').value=s.start;$('end').value=s.end;$('category').value=s.category;$('breakId').value=s.break_id||'';$('note').value=s.note||'';$('startUncertainty').value=s.start-(s.start_uncertainty?.[0]??s.start);$('endUncertainty').value=(s.end_uncertainty?.[1]??s.end)-s.end;};const remove=document.createElement('button');remove.textContent='Remove';remove.onclick=()=>{snapshot();record.review.spans=record.review.spans.filter(x=>x.id!==s.id);invalidate();renderSpans();};d.append(title,edit,remove);return d;}));
}
function saveSpan(value){
 requireRecord(); const {start,end,category}=value;
 if(!Number.isFinite(start)||!Number.isFinite(end)||start<0||end<=start||end>record.audio.duration)throw Error('Start and end must be inside the audio, with end after start.');
 const categories=['host_read','produced','sponsorship','self_promo','network_promo','editorial','quoted_ad','ambiguous'];
 if(!categories.includes(category))throw Error('Unknown annotation type.');
 if(record.review.spans.some(s=>s.id!==editing&&Math.max(start,s.start)<Math.min(end,s.end)))throw Error('Spans cannot overlap. Edit the existing span first.');
 const su=Number(value.startUncertainty||0),eu=Number(value.endUncertainty||0);
 if(!Number.isFinite(su)||!Number.isFinite(eu)||su<0||eu<0)throw Error('Uncertainty must be a nonnegative number.');
 snapshot();const id=editing||crypto.randomUUID();
 const span={id,start,end,category,break_id:value.breakId||id,note:value.note||'',
 start_uncertainty:[Math.max(0,start-su),Math.min(record.audio.duration,start+su)],end_uncertainty:[Math.max(0,end-eu),Math.min(record.audio.duration,end+eu)]};
 record.review.spans=record.review.spans.filter(s=>s.id!==id).concat([span]).sort((a,b)=>a.start-b.start);
 invalidate(); editing=null;renderSpans();message('Span saved in this page. Export JSON to keep your work.');return {id,start,end};
}
function clearAudio(){verifiedAudio=false;audio.pause();audio.removeAttribute('src');stopAt=null;if(audioURL)URL.revokeObjectURL(audioURL);audioURL=null;}
$('record').onchange=safe(async e=>{const file=e.target.files[0];if(!file)return;const version=++selectionVersion;clearAudio();const candidate=JSON.parse(await file.text());if(version!==selectionVersion)return;if(candidate.schema!==1||!candidate.audio?.sha256||!Array.isArray(candidate.rows)||!candidate.review)throw Error('Use a quality dataset episode record.');record=candidate;history=[];editing=null;$('complete').checked=false;render();message('Episode opened. Select the exact audio file to enable playback and review signing.');});
$('audioFile').onchange=safe(async e=>{requireRecord();const file=e.target.files[0];if(!file)return;const version=++selectionVersion;clearAudio();const selected=record;message('Checking audio identity…');const hash=Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256',await file.arrayBuffer())),b=>b.toString(16).padStart(2,'0')).join('');if(version!==selectionVersion||record!==selected)return;if(hash!==record.audio.sha256)throw Error('This audio does not match the episode hash. Choose the original file.');audioURL=URL.createObjectURL(file);audio.src=audioURL;verifiedAudio=true;message('Audio identity verified. Review labels against this recording.');});
$('back').onclick=safe(()=>seek(audio.currentTime-5));$('forward').onclick=safe(()=>seek(audio.currentTime+5));
$('markStart').onclick=safe(()=>{requireRecord();$('start').value=audio.currentTime.toFixed(2);});$('markEnd').onclick=safe(()=>{requireRecord();$('end').value=audio.currentTime.toFixed(2);});
$('form').onsubmit=safe(e=>{e.preventDefault();saveSpan({start:Number($('start').value),end:Number($('end').value),category:$('category').value,breakId:$('breakId').value,note:$('note').value,startUncertainty:$('startUncertainty').value,endUncertainty:$('endUncertainty').value});});
$('cancel').onclick=()=>{editing=null;$('form').reset();};
for(const [button,field] of [['preview','start'],['previewEnd','end']])$(button).onclick=safe(()=>{const t=Number($(field).value);seek(t-4);stopAt=t+4;audio.play();});
$('undo').onclick=()=>{if(!history.length)return;record.review=history.pop();editing=null;renderSpans();message('Last annotation change undone.');};
$('sign').onclick=safe(()=>{requireRecord();if(!verifiedAudio||!$('complete').checked||!$('reviewer').value.trim())throw Error('Verify the audio, provide a reviewer ID, and confirm full review.');if(record.review.spans.some(s=>s.category==='ambiguous'))throw Error('Resolve ambiguous spans before completing a review.');snapshot();record.review.reviewers=[...new Set([...record.review.reviewers,$('reviewer').value.trim()])];record.review.complete=true;record.review.audio_reviewed=true;record.review.reviewed_ranges=[[0,record.audio.duration]];record.review.status=record.review.reviewers.length>=2?'adjudicated':'reviewed';record.review.signed_at=new Date().toISOString();message(`Review recorded (${record.review.reviewers.length} reviewer(s)). Export the JSON.`);});
$('download').onclick=safe(()=>{requireRecord();const url=URL.createObjectURL(new Blob([JSON.stringify(record,null,2)+'\n'],{type:'application/json'}));const a=document.createElement('a');a.href=url;a.download=record.id+'.json';a.click();setTimeout(()=>URL.revokeObjectURL(url),1000);});
audio.ontimeupdate=()=>{$('progress').textContent=time(audio.currentTime);if(stopAt!==null&&audio.currentTime>=stopAt){audio.pause();stopAt=null;}document.querySelectorAll('.line.active').forEach(e=>e.classList.remove('active'));const i=record?.rows.findIndex(r=>r.start<=audio.currentTime&&r.end>audio.currentTime);if(i>=0)document.querySelector(`[data-index="${i}"]`)?.classList.add('active');};
document.addEventListener('keydown',e=>{if(['INPUT','TEXTAREA','SELECT'].includes(e.target.tagName))return;if(e.key==='[')$('markStart').click();if(e.key===']')$('markEnd').click();});
window.addEventListener('beforeunload',e=>{if(history.length){e.preventDefault();e.returnValue='';}});
if(document.modelContext?.registerTool){
 document.modelContext.registerTool({name:'read_ad_review',description:'Read the currently loaded local episode and annotations.',inputSchema:{type:'object',properties:{},additionalProperties:false},annotations:{readOnlyHint:true,untrustedContentHint:true},execute:()=>{requireRecord();return {id:record.id,audioVerified:verifiedAudio,review:copy(record.review)};}});
 document.modelContext.registerTool({name:'save_ad_span',description:'Save a draft annotation locally in this page; does not sign a human review or export a file.',inputSchema:{type:'object',properties:{start:{type:'number'},end:{type:'number'},category:{type:'string'},breakId:{type:'string'},note:{type:'string'}},required:['start','end','category'],additionalProperties:false},annotations:{readOnlyHint:false},execute:input=>saveSpan(input)});
}
