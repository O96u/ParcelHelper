import assert from 'node:assert/strict';
import worker from './worker.mjs';
import {generateKeyPairSync,verify} from 'node:crypto';
const {publicKey,privateKey}=generateKeyPairSync('rsa',{modulusLength:2048});
const pkcs1=privateKey.export({type:'pkcs1',format:'pem'});
const pkcs8=privateKey.export({type:'pkcs8',format:'pem'});
const files=new Map(), sent=[];
const env={ENABLED:'true',GITHUB_APP_ID:'123',GITHUB_PRIVATE_KEY:pkcs1,
  FEEDBACK:{
    async put(key,data,options){if(options?.onlyIf){assert.equal(options.onlyIf.get('if-none-match'),'*');if(files.has(key))return null;}files.set(key,data);return {}},
    async get(key){return files.has(key)?{text:async()=>files.get(key),body:files.get(key)}:null},
    async delete(key){files.delete(key)}
  }};
const payload={id:crypto.randomUUID(),category:'同步异常',platform:'拼多多',version:'1.3.3',
  device:'iPhone16,1',system:'18.0',steps:'取件码：1234，电话：13812345678',
  actual:'取件码没有同步 @someone https://example.org',expected:'SF123456789'};
let status=201;
globalThis.fetch=async(url,options)=>{
  if(!url.endsWith('/issues')){
    const [head,claims,sig]=options.headers.Authorization.slice(7).split('.');
    assert.ok(verify('RSA-SHA256',Buffer.from(head+'.'+claims),publicKey,Buffer.from(sig,'base64url')));
    const jwt=JSON.parse(Buffer.from(claims,'base64url'));
    assert.equal(jwt.iss,'123');
    assert.ok(jwt.exp-jwt.iat<=600);
    if(url==='https://api.github.com/repos/O96u/ParcelHelper/installation')return Response.json({id:456});
    assert.equal(url,'https://api.github.com/app/installations/456/access_tokens');
    assert.deepEqual(JSON.parse(options.body),{repositories:['ParcelHelper'],permissions:{issues:'write'}});
    return Response.json({token:'fixture'},{status:201});
  }
  assert.equal(url,'https://api.github.com/repos/O96u/ParcelHelper/issues');
  assert.equal(options.headers.Authorization,'Bearer fixture');
  sent.push(JSON.parse(options.body));
  return Response.json({number:42},{status});
};
let ip='192.0.2.1';
const post=(extra={},overrides={})=>worker.fetch(new Request('https://feedback.example/feedback',{
  method:'POST',headers:{'content-type':'application/json','cf-connecting-ip':ip},
  body:JSON.stringify({...payload,...extra})}),{...env,...overrides});
assert.equal((await post({}, {ENABLED:'false'})).status,503);
assert.equal((await post({}, {GITHUB_PRIVATE_KEY:'invalid'})).status,503);
ip='192.0.2.2';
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
assert.equal((await post({id:crypto.randomUUID()})).status,429);
ip='192.0.2.3';
assert.equal((await post({id:crypto.randomUUID()},{GITHUB_PRIVATE_KEY:pkcs8.replaceAll('\n','\\n'),GITHUB_INSTALLATION_ID:'456'})).status,201);
assert.ok(![...files.keys()].some(k=>k.includes(ip)));
const count=()=>[...files.keys()].filter(k=>!k.startsWith('limits/')).length;
status=403;
const before=count();
assert.equal((await post({id:crypto.randomUUID(),screenshot})).status,502);
assert.equal(count(),before);
status=201;
ip='192.0.2.4';
const burst=await Promise.all(Array.from({length:6},()=>post({id:crypto.randomUUID()})));
assert.equal(burst.filter(x=>x.status===201).length,3);
assert.equal(burst.filter(x=>x.status===429).length,3);
console.log('PASS: GitHub App JWT, PKCS#1/PKCS#8, installation discovery and concurrent limits');
console.log('PASS: feedback validation, redaction, limits, duplicate handling, attachments and failures');
