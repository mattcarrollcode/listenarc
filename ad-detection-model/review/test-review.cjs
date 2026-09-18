// Contract tests for local review state, including overlapping file selections.
const {test}=require('node:test');
const assert=require('node:assert/strict');
const vm=require('node:vm');
const fs=require('node:fs');
const {webcrypto}=require('node:crypto');
function page(){
 const elements=new Map();
 const element=()=>({value:'',checked:false,dataset:{},classList:{add(){},remove(){}},append(){},replaceChildren(){},pause(){},removeAttribute(k){delete this[k];},reset(){}});
 const document={getElementById(id){if(!elements.has(id))elements.set(id,element());return elements.get(id);},createElement:element,addEventListener(){},querySelectorAll(){return [];}};
 const context=vm.createContext({document,window:{addEventListener(){}},crypto:webcrypto,structuredClone,URL:{createObjectURL(){return 'blob:test';},revokeObjectURL(){}},setTimeout,Blob});
 vm.runInContext(fs.readFileSync(__dirname+'/web/dist/app.js','utf8'),context);
 return {get:id=>document.getElementById(id),run:s=>vm.runInContext(s,context)};
}
const record={schema:1,id:'synthetic',show:'Synthetic contract fixture',audio:{sha256:'',duration:60},rows:[],review:{status:'draft',spans:[],reviewers:[]}};
async function load(p){const r=structuredClone(record);r.audio.sha256=Buffer.from(await webcrypto.subtle.digest('SHA-256',new Uint8Array([1]))).toString('hex');await p.get('record').onchange({target:{files:[{text:async()=>JSON.stringify(r)}]}});}
test('older asynchronous audio validation cannot authorize the newer selection',async()=>{
 const p=page();await load(p);let finish;
 const old=p.get('audioFile').onchange({target:{files:[{arrayBuffer:()=>new Promise(resolve=>finish=resolve)}]}});
 await p.get('audioFile').onchange({target:{files:[{arrayBuffer:async()=>new Uint8Array([2])}]}});
 finish(new Uint8Array([1]));await old;
 assert.equal(p.run('verifiedAudio'),false);assert.equal(p.get('audio').src,undefined);
});
test('draft edits invalidate signatures; undo restores the prior review',async()=>{
 const p=page();await load(p);
 await p.get('audioFile').onchange({target:{files:[{arrayBuffer:async()=>new Uint8Array([1])}]}});
 p.get('complete').checked=true;p.get('reviewer').value='synthetic-test-reviewer';await p.get('sign').onclick();
 assert.equal(p.run('record.review.status'),'reviewed');
 p.run("saveSpan({start:10,end:20,category:'host_read'})");
 assert.equal(p.run('record.review.status'),'draft');assert.equal(p.run('record.review.reviewers.length'),0);
 assert.throws(()=>p.run("saveSpan({start:15,end:25,category:'editorial'})"),/overlap/);
 p.get('undo').onclick();assert.equal(p.run('record.review.status'),'reviewed');assert.equal(p.run('record.review.spans.length'),0);
});
