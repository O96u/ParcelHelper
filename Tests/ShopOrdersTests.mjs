import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
const source=fs.readFileSync('App/ShopOrderReader.swift','utf8');
const js=source.split('static let script = #"""')[1].split('"""#')[0];
async function run(platform, reply, start=0, origin, body='', bridge=null,nativeFirst=false,settings={}) {
  const window={}; window.top=window;
  if(bridge)window.webkit={messageHandlers:{shopRead:{postMessage:bridge}}};
  const calls=[], checkpoints=[];
  window.webkit??={messageHandlers:{}};
  window.webkit.messageHandlers.shopProgress={postMessage:async raw=>checkpoints.push(JSON.parse(raw))};
  const context={...settings,window,platform,start,nativeFirst,document:{cookie:'CSRF-TOKEN=fixture',body:{innerText:body}},
    location:{origin:origin??(platform==='vmall'?'https://m.vmall.com':platform==='mistore'?'https://m.mi.com':'https://www.douyin.com')},
    URLSearchParams,AbortController,setTimeout,clearTimeout,
    fetch:async (url,options)=>{
      calls.push({url,options});
      const raw=reply(url,options);
      return {ok:true,status:200,text:async()=>typeof raw==='string'?raw:JSON.stringify(raw)};
    }};
  const value=await vm.runInNewContext('(async()=>{'+js+'})()',context);
  return {...JSON.parse(value),calls,checkpoints};
}
const orders=Array.from({length:8},(_,i)=>({order_id:String(120000+i),order_status_info:{info:'已发货'},product:[{product_name:'耳机'}]}));
const mi=(url,opts)=>{
  if(url.endsWith('order_list'))return {data:{list:orders}};
  const id=opts.body.get('order_id');
  return {data:{order_id:id,delivers:['SF','YT'].map(prefix=>({
    express_sn:prefix+id,express_name:prefix,express_trace:[{time:'2026-11-26 18:00',track:prefix+'运输中'}]
  }))}};
};
let result=await run('mistore',mi);
assert.equal(result.error,null);
assert.equal(result.cursor,6);
assert.equal(result.rows.length,12);
assert.equal(result.rows[0].title,'耳机');
assert.equal(result.rows[1].tracks[0].text,'YT运输中');
result=await run('mistore',mi,result.cursor);
assert.equal(result.rows[0].id,'120006');
assert.equal(result.rows[4].id,'120000');
assert.equal((await run('mistore',()=>({data:{list:[]}}))).error,null);
assert.ok((await run('mistore',()=>({data:{}}))).error);
assert.ok((await run('mistore',()=>({data:{list:[{}]}}))).error);
assert.equal((await run('mistore',()=>({data:{list:orders.map(o=>({...o,pickup_info:{is_pick_up:1}}))}}))).rows.length,0);
const id='1234567890123456789';
result=await run('douyin',url=>url.includes('orderListQuery')?
  '{"data":[{"shop_order_id":1234567890123456789,"order_status":3,"goods_name":"外套"}]}':
  {data:{order_id:id,trackingno:'ST123456789',name:'申通',pick_info:{pick_code:'1-2-345',pick_site:'测试站'},data:[{time:'2026-12-01 12:00',context:'<b>待取件</b>'}]}});
assert.equal(result.error,null);
assert.equal(result.rows[0].id,id);
assert.equal(result.rows[0].code,'1-2-345');
assert.equal(result.rows[0].station,'测试站');
assert.equal(result.rows[0].tracks[0].text,'待取件');
assert.equal(result.rows[0].title,'外套');
assert.ok(result.calls.every(c=>!c.options.headers?.Cookie&&c.options.redirect==='error'));
result=await run('douyin',()=>({status_code:250000002}));
assert.equal(result.calls.length,1);
assert.match(result.error,/登录/);
result=await run('douyin',()=>({data:[{order_id:id,status:'运输中',trackingno:id}]}));
assert.equal(result.rows.length,0);
assert.ok(result.error);
result=await run('douyin',()=>({data:[{order_id:id,status:'已取消',trackingno:'BAD12345678'}]}));
assert.equal(result.rows.length,0);
assert.equal(result.calls.length,3);
assert.ok(result.calls.every(c=>c.url.includes('orderListQuery')));
const second='1234567890123456790';
result=await run('douyin',(url,opts)=>{
  if(!url.includes('orderListQuery'))return {};
  const body=JSON.parse(opts.body), tab=body.ex_params.order_list_params.tab;
  if(tab!==3)return {data:[]};
  if(!body.query_params)return {data:{has_more:true,query_params:{cursor:'next'},yata_session:'session',
     rows:[{order_id:id,status:'运输中',trackingno:'SF123456789'}]}};
  return {data:{has_more:false,rows:[{order_id:second,status:'运输中',trackingno:'SF987654321'}]}};
});
assert.deepEqual(result.rows.map(r=>r.mail),['SF123456789','SF987654321']);
const pages=result.calls.filter(c=>c.url.includes('orderListQuery')).map(c=>JSON.parse(c.options.body));
assert.deepEqual(pages.map(p=>p.ex_params.order_list_params.tab),[3,3,2,0]);
assert.equal(pages[1].query_params.cursor,'next');
assert.equal(pages[1].ex_params.yata_session_id,'session');
assert.equal(pages[1].ex_params.order_list_params.is_first_enter,false);
result=await run('douyin',url=>url.includes('tab=all')?{data:[{order_id:id,status:'待收货',trackingno:'ST123456789'}]}:{data:[]});
assert.equal(result.rows[0].mail,'ST123456789');
let recovery=0;
result=await run('douyin',()=>({status_code:250000002}),0,undefined,'',async msg=>{
  assert.equal(msg.retryLogin,'yes');
  recovery++;
  return {status:200,raw:JSON.stringify({data:[{order_id:id,status:'运输中',trackingno:'ST123456789'}]})};
});
assert.ok(recovery>=3);
assert.equal(result.rows[0].mail,'ST123456789');
assert.doesNotMatch(result.diagnostic,/ST123456789|1234567890123456789/);
let blockedCalls=0;
result=await run('douyin',()=>({status_code:403,msg:'安全验证'}),0,undefined,'',async()=>{blockedCalls++});
assert.equal(blockedCalls,0);
assert.match(result.diagnostic,/需要验证/);
result=await run('douyin',()=>({status_code:250000002}),0,undefined,'',async()=>({status:401,raw:''}));
assert.match(result.error,/登录/);
assert.match(result.diagnostic,/未获登录授权/);
result=await run('douyin',()=>({status_code:0,data:null}),0,undefined,'',async()=>({status:200,raw:'{"data":null}'}));
assert.match(result.diagnostic,/缺少订单数据/);
let bridgeCalls=0;
result=await run('douyin',()=>{throw Error('network')},0,undefined,'',async msg=>{
  bridgeCalls++;
  return {status:200,raw:JSON.stringify({data:[{order_id:id,status:'待收货',trackingno:'ST123456789'}]})};
});
assert.ok(bridgeCalls>=3);
assert.equal(result.rows[0].mail,'ST123456789');
for (const p of ['douyin','mistore']){
  assert.equal((await run(p,mi,0,'https://example.com')).calls.length,0);
  assert.equal((await run(p,mi,0,undefined,'安全验证')).calls.length,0);
}
result=await run('douyin',url=>url.includes('orderListQuery')?{data:[{order_id:id,status:'待收货'}]}:
  {data:{order_id:'1234567890123456788',trackingno:'ZT123456789'}});
assert.equal(result.rows.length,0);
assert.ok(result.error);
result=await run('douyin',url=>url.includes('orderListQuery')?{data:[{order_id:id,status:'待收货'}]}:
  {data:{order_section_logistics_list:[
    {trackingno:'SF12345678',pick_info:{pick_code:'1-234'}},
    {trackingno:'YT12345678',pick_info:{pick_code:'5-678'}}
  ]}});
assert.deepEqual(result.rows.map(x=>x.code),['1-234','5-678']);
const hwOrder={orderCode:'1234567890123456789',status:601,ordItemList:[{skuName:'耳机'}]};
const hwList={orderList:[hwOrder,{orderCode:'1234567',status:6,deliveryMode:2},
  {orderCode:'1234568',status:6,ordBaseExt:{cancelFlag:1}},{orderCode:'1234569',status:5}]};
result=await run('vmall',(url,opt)=>{
  assert.equal(opt.headers.CsrfToken,'fixture');
  assert.equal(opt.credentials,'include');
  if(url.endsWith('queryOrderListNoneCar'))return hwList;
  assert.equal(JSON.parse(opt.body).orderCode,hwOrder.orderCode);
  return {orderDetail:{orderCode:hwOrder.orderCode},orderShipmentList:[
    {orderLogisticsInfo:{logisticsRefId:'SF12345678',logisticsType:0,logisticsName:'顺丰'},
      logs:[{logType:1,logDescription:'订单处理'},{disposeInfo:'派送中',disposeDate:1798500000}]},
    {logisticsNumbers:'YT12345678',expressName:'圆通',logDescription:'运输中'},
    {logisticsNumbers:'FP12345678',logisticsType:1},
    {orderCode:'999999999',logisticsNumbers:'WRONG123456'}]};
});
assert.equal(result.error,null);
assert.equal(result.calls.length,2);
assert.deepEqual(result.rows.map(r=>[r.mail,r.company,r.title,r.tracks.map(t=>t.text)]),
  [['SF12345678','顺丰','耳机',['派送中']],['YT12345678','圆通','耳机',['运输中']]]);
assert.equal((await run('vmall',()=>({orderList:[]}))).error,null);
assert.match((await run('vmall',()=>({resultCode:200916}))).error,/登录/);
assert.equal((await run('vmall',()=>({}),0,'https://m.vmall.com.example.org')).calls.length,0);
let expired=true;
result=await run('vmall',(url,opt)=>{
  if(url.endsWith('csrftoken.js'))return 'var csrftoken="renewed"';
  if(expired){expired=false;return {resultCode:200917}}
  assert.equal(opt.headers.CsrfToken,'renewed');
  return {orderList:[]};
});
assert.equal(result.error,null);
assert.equal(result.calls.length,3);
const hwPaged=(url,opts)=>{
  const body=JSON.parse(opts.body);
  if(body.pageNo)return {orderList:Array.from({length:body.pageNo===1?10:1},(_,i)=>({
    orderCode:String(100000+10*body.pageNo+i),orderStatus:'6'}))};
  return {orderDetails:[{orderCode:body.orderCode,logisticsNumbers:'SF'+body.orderCode}]};
};
result=await run('vmall',hwPaged);
assert.equal(result.rows.length,6);
assert.equal(result.calls.length,8);
assert.equal((await run('vmall',hwPaged,result.cursor)).rows[0].id,'100016');
result=await run('vmall',url=>url.endsWith('NoneCar')?hwList:{
  orderDetail:{orderCode:'98765432'},orderShipmentList:[{logisticsRefId:'SF12345678'}]});
assert.equal(result.rows.length,0);
assert.ok(result.error);
console.log('PASS: Huawei split shipments, exclusions, account expiry and origin checks');
console.log('PASS: Xiaomi Store and Douyin orders, rotation, split shipments, origin and auth failures');

let restoredCalls=0;
const authorizedOrder=async()=>{restoredCalls++;return {status:200,raw:JSON.stringify({status_code:0,data:[{order_id:id,status:'运输中',trackingno:'SF123456789'}]})}};
const recoveredMall=await run('douyin',()=>assert.fail('unexpected web request'),0,undefined,'请先登录',authorizedOrder,true);
assert.equal(recoveredMall.rows[0].mail,'SF123456789');
const previousCalls=restoredCalls;
await run('douyin',()=>assert.fail(),0,undefined,'请先登录，完成安全验证',authorizedOrder,true);
await run('douyin',()=>assert.fail(),0,undefined,'请先登录',authorizedOrder,false);
assert.equal(restoredCalls,previousCalls);
let directCalls=0;
result=await run('douyin',()=>assert.fail('unexpected web request'),0,undefined,'',async ({url})=>{
  directCalls++;
  if(url.includes('orderListQuery'))return {status:200,raw:JSON.stringify({status_code:0,data:[{order_id:id,status:'待收货'}]})};
  return {status:200,raw:JSON.stringify({status_code:0,data:{order_id:id,trackingno:'ST123456789',data:[{context:'运输中'}]}})};
},true);
assert.ok(directCalls>1);
assert.equal(result.calls.length,0);
assert.equal(result.rows[0].mail,'ST123456789');
assert.match(result.diagnostic,/HTTP 200，业务码 0/);
assert.doesNotMatch(result.diagnostic,/ST123456789/);
for(const status of [401,403,429]){
  let attempts=0;
  const failed=await run('douyin',()=>null,0,undefined,'',async()=>{attempts++;return {status,raw:''}},true);
  assert.equal(attempts,1);
  assert.equal(failed.renew,status===401);
  assert.equal(failed.calls.length,0);
  assert.ok(failed.error);
  if(status!==401)assert.match(failed.error,/平台限制访问/);
}
console.log('PASS: Douyin authorized native-first list, details, login and rate limits');
const manualRun=(platform,reply,settings={})=>run(platform,reply,0,undefined,'',null,false,{manual:true,...settings});
result=await manualRun('mistore',mi,{priorities:{120006:0,120007:1},completed:['120001']});
assert.equal(result.checkpoints.length,7);
assert.deepEqual(result.checkpoints.slice(0,2).map(group=>group[0].id),['120006','120007']);
assert.ok(result.checkpoints.every(group=>group.length===2));
assert.ok(!result.rows.some(row=>row.id==='120001'));
result=await manualRun('mistore',(url,opts)=>url.endsWith('order_view')&&opts.body.get('order_id')==='120002'?
  {code:429}:mi(url,opts));
assert.equal(result.checkpoints.length,2);
assert.equal(result.rows.length,4);
assert.match(result.error,/平台限制访问/);
assert.equal(result.cursor,2);
const tabs=[];
result=await manualRun('douyin',(url,opts)=>{
  if(!url.includes('orderListQuery'))return {};
  const body=JSON.parse(opts.body),tab=body.ex_params.order_list_params.tab;
  tabs.push(tab);
  const page=body.query_params?.page??1;
  return {data:{rows:[{order_id:page===8?second:id,status:'运输中',trackingno:page===8?'SF987654321':'SF123456789'}],
    has_more:page<8,query_params:{page:page+1},yata_session:'fixture'}};
});
assert.deepEqual([3,2,0].map(tab=>tabs.filter(t=>t===tab).length),[8,8,4]);
assert.ok(result.rows.some(r=>r.id===second));
assert.match((await manualRun('douyin',()=>({code:403,msg:'安全验证'}))).error,/完成平台安全验证/);
console.log('PASS: manual pagination, account priorities, split checkpoints, resume and partial throttling');

assert.equal((await manualRun('vmall',()=>({resultCode:200916}))).renew,true);
assert.equal((await manualRun('douyin',()=>({code:403,msg:'安全验证'}))).renew,false);
assert.equal((await manualRun('mistore',()=>({data:{list:[]}}))).renew,false);
console.log('PASS: session recovery only for unconfirmed login, never on challenge or valid empty list');
