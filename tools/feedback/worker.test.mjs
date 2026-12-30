import assert from 'node:assert/strict';
import worker from './worker.mjs';
const files=new Map(), sent=[];
const env={ENABLED:'true',GITHUB_TOKEN:'fixture',LIMIT:{limit:async()=>({success:true})},
  FEEDBACK:{
    async put(key,data,options){if(options?.onlyIf&&files.has(key))return null;files.set(key,data);return {}},
    async get(key){return files.has(key)?{text:async()=>files.get(key),body:files.get(key)}:null},
    async delete(key){files.delete(key)}
  }};
const payload={id:crypto.randomUUID(),category:'同步异常',platform:'拼多多',version:'1.3.3',
  device:'iPhone16,1',system:'18.0',steps:'取件码：1234，电话：13812345678',
  actual:'取件码没有同步 @someone https://example.org',expected:'SF123456789'};
let status=201;
globalThis.fetch=async(url,options)=>{
  assert.equal(url,'https://api.github.com/repos/O96u/ParcelHelper/issues');
  assert.equal(options.headers.Authorization,'Bearer fixture');
  sent.push(JSON.parse(options.body));
  return Response.json({number:42},{status});
};
const post=(extra={},overrides={})=>worker.fetch(new Request('https://feedback.example/feedback',{
  method:'POST',headers:{'content-type':'application/json','cf-connecting-ip':'192.0.2.1'},
  body:JSON.stringify({...payload,...extra})}),{...env,...overrides});
assert.equal((await post({}, {ENABLED:'false'})).status,503);
assert.equal((await post({}, {LIMIT:{limit:async()=>({success:false})}})).status,429);
for(const bad of [{actual:''},{steps:'x'.repeat(1201)},{id:'x'},{category:'@a'},{screenshot:'abc'}]){
  assert.equal((await post(bad)).status,400);
}
assert.equal(sent.length,0);
const result=await post();
assert.equal(result.status,201);
assert.equal((await result.json()).number,42);
assert.equal((await post()).status,201);
assert.equal(sent.length,1);
assert.match(sent[0].title,/取件码没有同步/);
assert.doesNotMatch(JSON.stringify(sent),/1234|@someone|example.org|fixture/);
const screenshot=Buffer.from([255,216,255,...new Array(100).fill(0),255,217]).toString('base64');
assert.equal((await post({id:crypto.randomUUID(),screenshot})).status,201);
const url=sent.at(-1).body.match(/https:\/\/feedback.example\/images\/[\w-]+\.jpg/)[0];
const read=await worker.fetch(new Request(url),env);
assert.equal(read.headers.get('content-type'),'image/jpeg');
assert.equal((await worker.fetch(new Request('https://feedback.example/requests/'+payload.id),env)).status,404);
status=403;
const before=files.size;
assert.equal((await post({id:crypto.randomUUID(),screenshot})).status,502);
assert.equal(files.size,before);
console.log('PASS: feedback validation, redaction, limits, duplicate handling, attachments and failures');
