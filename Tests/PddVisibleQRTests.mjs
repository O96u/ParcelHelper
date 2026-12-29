import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
const source = readFileSync(new URL('../App/PlatformAccounts.swift', import.meta.url), 'utf8');
function script(name) {
  const start = source.indexOf('private static let ' + name + ' = #"""');
  assert.ok(start >= 0);
  const content = source.indexOf('\n', start) + 1;
  return source.slice(content, source.indexOf('"""#', content));
}
const probe = script('pddHasVisibleQR'), open = script('pddOpenVisibleQR');
const buttonSelector = '#login .login-box .qrcode-login';
const modalSelector = '.qr-code-login-container';
function fixture({host='https://m.pinduoduo.net', path='/login.html', frame=false, button=null, modal=null}={}) {
  let clicks=0;
  const window={}; window.top=frame?{}:window;
  const make = style => style===null?null:{style, getClientRects:()=>style.display==='none'?[]:[{}],click:()=>{clicks++;}};
  const nodes = {[buttonSelector]:make(button),[modalSelector]:make(modal)};
  const ctx={window,location:{origin:host,pathname:path},document:{querySelector:s=>nodes[s]??null},getComputedStyle:e=>e.style};
  return {run:s=>vm.runInNewContext(s,ctx),clicks:()=>clicks};
}
const visible={display:'block',visibility:'visible',opacity:'1'};
for (const config of [{},{button:{...visible,display:'none'}},{button:{...visible,opacity:'0'}},{button:{...visible,visibility:'hidden'}},{button:visible,host:'https://other.example'},{button:visible,path:'/other'},{button:visible,frame:true}]) {
  const f=fixture(config);assert.equal(f.run(probe),false);assert.equal(f.run(open),false);assert.equal(f.clicks(),0);
}
let f=fixture({button:visible});assert.equal(f.run(probe),true);assert.equal(f.clicks(),0);assert.equal(f.run(open),true);assert.equal(f.clicks(),1);
f=fixture({modal:visible});assert.equal(f.run(probe),true);assert.equal(f.run(open),true);assert.equal(f.clicks(),0);
f=fixture({button:visible,host:'https://mobile.yangkeduo.com'});
assert.equal(f.run(probe),true);assert.equal(f.run(open),true);assert.equal(f.clicks(),1);
f=fixture({button:visible,host:'https://mobile.yangkeduo.com.example.org'});
assert.equal(f.run(probe),false);assert.equal(f.run(open),false);
console.log('PASS: PDD official visible QR entry detection');
