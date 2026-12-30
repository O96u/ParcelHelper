import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
const source=fs.readFileSync('App/ShopOrderReader.swift','utf8');
const js=source.split('static let script = #"""')[1].split('"""#')[0];
async function run(platform, reply, start=0, origin, body='') {
  const window={}; window.top=window;
  const calls=[];
  const context={window,platform,start,document:{cookie:'CSRF-TOKEN=fixture',body:{innerText:body}},
    location:{origin:origin??(platform==='vmall'?'https://m.vmall.com':platform==='mistore'?'https://m.mi.com':'https://www.douyin.com')},
    URLSearchParams,AbortController,setTimeout,clearTimeout,
    fetch:async (url,options)=>{
      calls.push({url,options});
      const raw=reply(url,options);
      return {ok:true,status:200,text:async()=>typeof raw==='string'?raw:JSON.stringify(raw)};
    }};
  const value=await vm.runInNewContext('(async()=>{'+js+'})()',context);
  return {...JSON.parse(value),calls};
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
assert.equal(result.calls.length,1);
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
