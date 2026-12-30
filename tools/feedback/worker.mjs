const api = 'https://api.github.com/repos/O96u/ParcelHelper/issues';
const categories = new Set(['同步异常','物流状态','取件码','登录授权','卡顿或崩溃','功能建议','其他']);
const platforms = new Set(['通用','淘宝','菜鸟','京东','拼多多','丰巢','小米快递聚合','华为商城','小米商城','抖音商城','快递鸟','快递100','免费物流查询','其他']);
const reply = (status, number) => Response.json(number ? {number} : {}, {status});
function clean(s) {
  return s.replace(/(?:(?:验证码|取件码|提货码|运单号|订单号)\s*[:：=为]?\s*(?=[A-Za-z0-9])|(?:cookie|authorization|bearer|token|密码|收件人|收货人|姓名|电话|手机号码?|地址))\s*[:：=为]?\s*[^\n，。；]+/gi,'[已隐藏]')
    .replace(/https?:\/\/\S+|[\w.+-]+@[\w.-]+\.\w+|[a-z0-9_-]*\d{7,}[a-z0-9_-]*|\d{1,4}[-－]\d{2,6}(?:[-－]\d{1,6})?|\b1[3-9]\d[ -]?\d{4}[ -]?\d{4}\b/gi,'[已隐藏]')
    .replace(/@/g,'＠').replace(/\r/g,'').trim();
}
function block(value) {
  return (clean(value) || '未填写').split('\n').map(line=>'    '+line).join('\n');
}
// Standalone module for the Cloudflare dashboard. No npm or nodejs_compat required.
const utf8 = new TextEncoder();
const base64url = bytes => btoa(String.fromCharCode(...new Uint8Array(bytes)))
  .replace(/\+/g,'-').replace(/\//g,'_').replace(/=+$/,'');
const segment = value => base64url(utf8.encode(JSON.stringify(value)));
const githubHeaders = token => ({
  'User-Agent':'ParcelHelper-Feedback', Accept:'application/vnd.github+json',
  Authorization:'Bearer '+token, 'Content-Type':'application/json'
});

function privateKeyBytes(secret) {
  const pem=secret.replace(/\\n/g,'\n').trim();
  const match=pem.match(/^-----BEGIN (RSA )?PRIVATE KEY-----\s*([A-Za-z0-9+/=\s]+?)\s*-----END (RSA )?PRIVATE KEY-----$/);
  if(!match || match[1]!==match[3])throw Error('Invalid PEM format');
  const der=Uint8Array.from(atob(match[2].replace(/\s/g,'')),c=>c.charCodeAt(0));
  if(!match[1])return der;
  // GitHub downloads PKCS#1. Web Crypto imports the same key wrapped in PKCS#8.
  function wrap(tag, bytes) {
    const n=bytes.length;
    if(n<256||n>65535)throw Error('Unexpected RSA key size');
    return new Uint8Array([tag,0x82,n>>8,n&255,...bytes]);
  }
  return wrap(0x30,[2,1,0, 0x30,13,6,9,42,134,72,134,247,13,1,1,1,5,0, ...wrap(4,der)]);
}

async function installationToken(env) {
  const key=await crypto.subtle.importKey('pkcs8',privateKeyBytes(env.GITHUB_PRIVATE_KEY),
    {name:'RSASSA-PKCS1-v1_5',hash:'SHA-256'},false,['sign']);
  const now=Math.floor(Date.now()/1000);
  const payload=segment({alg:'RS256',typ:'JWT'})+'.'+segment({
    iss:String(env.GITHUB_APP_ID).trim(),iat:now-60,exp:now+480
  });
  const sig=await crypto.subtle.sign('RSASSA-PKCS1-v1_5',key,utf8.encode(payload));
  const headers=githubHeaders(payload+'.'+base64url(sig));
  let id=String(env.GITHUB_INSTALLATION_ID||'').trim();
  if(!id){
    const installation=await fetch('https://api.github.com/repos/O96u/ParcelHelper/installation',
      {headers,redirect:'error'});
    if(!installation.ok)throw Error('App installation unavailable');
    id=String((await installation.json()).id);
  }
  if(!/^[1-9]\d*$/.test(id))throw Error('Invalid installation ID');
  const res=await fetch('https://api.github.com/app/installations/'+id+'/access_tokens',{
    method:'POST',redirect:'error',headers,
    body:JSON.stringify({repositories:['ParcelHelper'],permissions:{issues:'write'}})
  });
  if(res.status!==201)throw Error('Cannot obtain installation token');
  const {token}=await res.json();
  if(!token)throw Error('Empty installation token');
  return token;
}

// Three atomic slots per IP and UTC minute. R2 stores no raw IP addresses.
const createOnly=()=>({onlyIf:new Headers({'If-None-Match':'*'})});
async function allowed(bucket, ip) {
  const minute=Math.floor(Date.now()/60000);
  const hash=base64url(await crypto.subtle.digest('SHA-256',utf8.encode(minute+':'+ip)));
  for(let slot=0;slot<3;slot++){
    const claim=await bucket.put('limits/'+minute+'/'+hash+'/'+slot,'1',createOnly());
    if(claim!==null)return true;
  }
  return false;
}

async function submit(request, env, origin) {
  if(env.ENABLED !== 'true' || !env.FEEDBACK || !env.GITHUB_PRIVATE_KEY || !/^[1-9]\d*$/.test(String(env.GITHUB_APP_ID||'').trim())) return reply(503);
  if(!/^application\/json\b/i.test(request.headers.get('content-type')||'')) return reply(415);
  const ip=request.headers.get('cf-connecting-ip');
  if(!ip)return reply(429);
  const max=1250000;
  if(Number(request.headers.get('content-length'))>max) return reply(413);
  let r;
  try {
    const reader=request.body.getReader(), decoder=new TextDecoder();
    let raw='', size=0;
    while(true) {
      const {done,value}=await reader.read();
      if(done) break;
      size+=value.byteLength;
      if(size>max){await reader.cancel();return reply(413)}
      raw+=decoder.decode(value,{stream:true});
    }
    r=JSON.parse(raw+decoder.decode());
  } catch {return reply(400)}
  if(!r || !categories.has(r.category) || !platforms.has(r.platform) ||
    typeof r.id!=='string' || !/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(r.id) ||
    ![r.actual,r.expected,r.steps].every(s=>typeof s==='string' && s.length<=1200) || !r.actual.trim() ||
    ![r.device,r.version,r.system].every(s=>typeof s==='string' && /^[\w.,+-]{1,50}$/.test(s))) return reply(400);
  let image;
  if(r.screenshot!=null) {
    if(typeof r.screenshot!=='string'||r.screenshot.length>1200000) return reply(413);
    try {image=Uint8Array.from(atob(r.screenshot),c=>c.charCodeAt(0))} catch {return reply(400)}
    if(image.length<100 || image[0]!==255 || image[1]!==216 || image[2]!==255 ||
       image.at(-2)!==255 || image.at(-1)!==217) return reply(400);
  }
  const key='requests/'+r.id.toLowerCase();
  const bucket=env.FEEDBACK;
  if(!await allowed(bucket,ip))return reply(429);
  const lock=await bucket.put(key,'pending',createOnly());
  if(!lock) {
    const previous=await bucket.get(key);
    const number=Number(await previous?.text());
    return Number.isSafeInteger(number)&&number>0?reply(201,number):reply(409);
  }
  let token;
  try {token=await installationToken(env)}
  catch {await bucket.delete(key);return reply(503)}
  const title='['+r.category+'] '+r.platform+' · '+clean(r.actual).replace(/\s+/g,' ').slice(0,36);
  let body='### 平台与环境\n\n'+r.platform+' · v'+r.version+' · '+r.device+' · iOS '+r.system+
    '\n\n### 复现步骤\n\n'+block(r.steps)+'\n\n### 实际情况\n\n'+block(r.actual)+'\n\n### 期望结果\n\n'+block(r.expected);
  const photo='images/'+crypto.randomUUID()+'.jpg';
  if(image) {
    try {await bucket.put(photo,image)} catch {await bucket.delete(key);return reply(502)}
    body+='\n\n![反馈截图]('+origin+'/'+photo+')';
  }
  const response=await fetch(api,{method:'POST',redirect:'error',
    headers:githubHeaders(token),
    body:JSON.stringify({title,body})});
  if(response.status!==201) {
    if(image) await bucket.delete(photo);
    if(response.status>=400&&response.status<500) await bucket.delete(key);
    return reply(response.status===429?429:502);
  }
  const {number}=await response.json();
  if(!Number.isSafeInteger(number)||number<=0)return reply(502);
  await bucket.put(key,String(number));
  return reply(201,number);
}
export default {
  async fetch(request,env) {
    try {
      const {origin,pathname}=new URL(request.url);
      if(request.method==='GET'&&/^\/images\/[a-f0-9-]{36}\.jpg$/.test(pathname)){
        const obj=await env.FEEDBACK.get(pathname.slice(1));
        if(!obj)return reply(404);
        return new Response(obj.body,{headers:{'Content-Type':'image/jpeg','X-Content-Type-Options':'nosniff',
          'Cache-Control':'no-store','Content-Security-Policy':"default-src 'none'; sandbox",'X-Robots-Tag':'noindex'}});
      }
      if(request.method==='GET' && pathname==='/'){
        return Response.json({service:'ParcelHelper Feedback',auth:'GitHub App',enabled:env.ENABLED==='true'});
      }
      if(pathname!=='/feedback'||request.method!=='POST')return reply(404);
      return await submit(request,env,origin);
    } catch {return reply(502)}
  }
};
