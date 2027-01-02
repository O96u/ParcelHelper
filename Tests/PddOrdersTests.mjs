import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const source = readFileSync(new URL('../App/PddOrderSync.swift', import.meta.url), 'utf8');
async function read(name, window = {}, innerText = '', pathname = '/orders.html', attrs = [], request = async () => null, origin = 'https://mobile.yangkeduo.com', targetMail = '') {
  const script = source.split('private static let ' + name + ' = #"""')[1].split('"""#')[0];
  const document = { body: { innerText }, querySelectorAll: selector =>
    selector === '[data-order-sn]' ? attrs.map(row => ({getAttribute: key => row[key]})) : [] };
  const api=source.split('private static let webAPI = #"""')[1].split('"""#')[0];
  window.top=window;
  const context={window,document,targetMail,location:{origin,pathname,href:origin+pathname+'?order_sn=261229-123456'},
    URL,AbortController,setTimeout,clearTimeout,allowFallback:true,checkSplit:true,orderSn:'261229-123456',
    fetch:async (url,options)=>({ok:true,json:()=>request(url,options)})};
  return JSON.parse(await vm.runInNewContext('(async()=>{'+api+script+'})()',context));
}
const cabinetScript=source.split('static let script = #"""')[1].split('"""#')[0];
async function stationResponse(origin='https://mobile.yangkeduo.com'){
  const location={origin,pathname:'/mdkd/package',href:origin+'/mdkd/package'};
  const data={result:{combine_list:[{station_name:'兔喜',combine_track_list:[
    {order_sn:'261229-123456',tracking_number:'zt123456789',pick_code:'取件码：2-34-567'},
    {order_sn:'261229-123457',pick_code:'1-11-111',pickup_status:1},
    {pick_code:'1-11-112',pickup_status:'2'},
    {pick_code:'1-11-113',is_return:1},
    {pick_code:'1-11-114',status_desc:'退货待取件'}
  ]}]}};
  const window={fetch:async()=>({ok:true,clone:()=>({json:async()=>data})})};
  window.top=window;
  vm.runInNewContext(cabinetScript,{window,location,URL});
  await window.fetch('/proxy/api/api/express_trackbox/station/package');
  await new Promise(resolve=>setImmediate(resolve));
  return window.__phStationRows;
}
const hints=await stationResponse();
assert.equal(hints.length,1);
assert.equal(hints[0].code,'2-34-567');
assert.equal(hints[0].mail,'ZT123456789');
assert.equal(await stationResponse('https://example.org'),undefined);
async function cabinet(mail,sn,origin='https://mobile.yangkeduo.com'){
  const location={origin,pathname:'/goods_express.html',href:origin+'/goods_express.html?order_sn=261229-123456&tracking_number=SF123456789'};
  const window={fetch:async()=>({ok:true,clone:()=>({json:async()=>({result:{code:'9-23-45',tracking_number:mail,order_sn:sn}})})})};
  window.top=window;
  vm.runInNewContext(cabinetScript,{window,location,URL});
  await window.fetch('/proxy/api/express/cabinet/query');
  await new Promise(resolve=>setImmediate(resolve));
  return window.__phCabinet;
}
const matchingCabinet=await cabinet('SF123456789','261229-123456');
assert.equal(matchingCabinet.code,'9-23-45');
assert.equal(await cabinet('SF999999999','261229-123456'),undefined);
assert.equal(await cabinet('SF123456789','261229-123457'),undefined);
assert.equal(await cabinet('SF123456789','261229-123456','https://example.org'),undefined);
const list = 'orderListJS', detail = 'packageDetailsJS';
// Existing waybills use the original account's single detail page, never a sibling package.
const existing = (store,origin='https://mobile.yangkeduo.com') =>
  read(detail,{rawData:{store}},'运单号：SF123456789','/goods_express.html',[],async()=>null,origin,'SF123456789');
const withBox=await read(detail,{__phCabinet:matchingCabinet,rawData:{store:{shipping:{trackingNumber:'SF123456789'}}}});
assert.equal(withBox.pickupCode,'9-23-45');
for(const code of ['2号柜123456','12号柜 123456','A区3号柜123456','1-2-3456','123456']){
  const row=await existing({shipping:{trackingNumber:'SF123456789'},cabinetData:{code}});
  assert.equal(row.pickupCode,code.replaceAll(' ',''));
}
const pcRoute=async traces=>existing({shipping:{trackingNumber:'SF123456789',traces}});
const older={timestamp:1799999000,info:'待取件',pc:'1号柜111111'};
const newer={timestamp:1800000000,info:'待取件',pc:'2号柜123456'};
assert.equal((await pcRoute([older,newer])).pickupCode,'2号柜123456');
assert.equal((await pcRoute([older,{...newer,info:'已取件'}])).pickupCode,'');
assert.equal((await pcRoute([{...newer,trackingNumber:'SF999999999'}])).pickupCode,'');
assert.equal((await pcRoute([{...newer,pc:'2号柜13800000000'}])).pickupCode,'');
// #37: a village transfer warehouse can have both a preallocated PIN and
// an older pickup scan. Neither is a customer-facing pickup.
const village = '您的快件已到达【武区拼多多进村中转仓】，仓库正在验收中，分拣完成后将为您送货进村，请耐心等待';
for (const info of [village, '已到达入村中转仓，待取件', '正在送货进村', '等待分拣', '正在送货入村']) {
  const scan = {...newer, info};
  for (const traces of [[older,scan],[scan,older]]) {
    const shipment = await existing({shipping:{trackingNumber:'SF123456789',traces,
      pick_code:'888888',cabinetData:{code:'777777'},timeForecast:{traceStatusDesc:'待取件'}}});
    assert.equal(shipment.pickupCode,'',info);
    assert.equal(shipment.tracks[0].text,info);
  }
}
const villageEnd = {...newer,timestamp:1800000300,info:'已到达村级服务站，请取件',pc:'987654'};
assert.equal((await pcRoute([{...newer,info:village},villageEnd])).pickupCode,'987654');
const sibling = {trackingNumber:'SF999999999',traces:[{info:'运输中'}]};
assert.equal((await existing({shipping:sibling})).mailNo,'');
assert.equal((await existing({shipping:{orderSn:'261229-123457',trackingNumber:'SF123456789'}})).mailNo,'');
assert.equal((await existing({shipping:{trackingNumber:'SF123456789'}},'https://example.org')).mailNo,'');
const matched = await existing({shipping:sibling, cabinetData:{code:'12-34'}, current:{orderSn:'261229-123456',
  shipping:{trackingNumber:'SF123456789',traces:[{timestamp:1799999000,info:'已由【门口】签收'}]}}});
assert.equal(matched.mailNo,'SF123456789');
assert.equal(matched.pickupCode,'');
assert.equal(matched.tracks[0].text,'已由【门口】签收');
const result = await read(list, {
  rawData: {store: {orders: [{orderSn:'261229-123456', orderStatusDesc:'待收货'}]}},
  __INITIAL_STATE__: {orders: [{order_sn:'261229-123457', status_desc:'运输中'}]}
}, '全部 3 已签收 1 运输中 2', '/orders.html', [
  {'data-order-sn':'261229-123458'}, {'data-order-sn':'261229-123456','data-tracking-number':'SF123456789'}
]);
assert.equal(result.orders.length,3);
assert.equal(result.orders[0].trackingNumber,'SF123456789');
assert.equal(result.orders[0].status,'待收货');
assert.equal((await read(list)).empty,false);
assert.equal((await read(list,{},'暂无订单')).empty,true);
for (const name of [list, detail]) {
  assert.equal((await read(name,{},'','/login.html')).login,true);
  assert.equal((await read(name,{},'安全验证')).blocked,true);
}
assert.equal((await read(detail,{rawData:{store:{trace_data:{shipping:{mail_no:'ST123456789'}}}}})).mailNo,'ST123456789');
assert.equal((await read(detail,{},'物流单号：ZT123456789')).mailNo,'ZT123456789');
const grouped = await read(list, {rawData:{orders:[{type:2,orders:[
  {order_sn:'261229-123456',order_status_prompt:'待收货',order_goods:[{goods_name:'方便面'}]},
  {orderSn:'261229-123457',orderStatusPrompt:'运输中',orderGoods:[{goodsName:'鼠标'}]}
]}]}});
assert.deepEqual(grouped.orders.map(o=>[o.title,o.status]),[['方便面','待收货'],['鼠标','运输中']]);
const dated = await read(list,{rawData:{orders:[
  {order_sn:'261229-123456',order_time:1680000000,shipping_time:1680001000,status_desc:'待评价'},
  {orderSn:'261229-123457',createTime:1690000000000}
]}});
assert.equal(dated.orders[0].orderTime,'1680001000');
assert.equal(dated.orders[1].orderTime,'1690000000000');
const returning = await read(detail,{rawData:{store:{shipping:{
  trackingNumber:'SF123456789',isReturnPackage:true,pickup_status_desc:'等待快递员上门取件'
}}}});
assert.ok(returning.shippingSignals.includes('RETURN'));
assert.ok(returning.shippingSignals.includes('等待快递员上门取件'));
const corrected = await read(list,{rawData:{orders:[
  {order_sn:'261229-123456',tracking_number:'--',order_status_prompt:'已取消'},
  {order_sn:'261229-123456',tracking_number:' SF123456789 '}
]}});
assert.equal(corrected.orders[0].trackingNumber,'SF123456789');
assert.equal(corrected.orders[0].status,'已取消');
const nested = await read(detail,{rawData:{store:{}},__INITIAL_STATE__:{page:{
  other:{orderSn:'261229-123457',shipping:{trackingNumber:'WRONG123456'}},
  current:{orderSn:'261229-123456',shipping:{trackingNumber:'ST123456789',traces:[{timestamp:1798500000,info:'运输中'}]}}
}}});
assert.equal(nested.mailNo,'ST123456789');
assert.equal(nested.tracks[0].time,'1798500000');
const doorstep = await read(detail,{rawData:{store:{shipping:{trackingNumber:'SF123456789',
  traces:[],traceList:[{timestamp:1799999000,displayTime:'今天 16:36',content:'已由【门口】签收'}]}}}});
assert.deepEqual(doorstep.tracks,[{time:'1799999000',text:'已由【门口】签收'}]);
const page = Array.from({length:20},(_,i)=>({order_sn:'261229-'+(200000+i),offset:'cursor'+i}));
let calls=0;
const paged=await read(list,{__NEXT_DATA__:{props:{pageProps:{initialState:{orders:page}}}}},'','/orders.html',[],(url,opts)=>{
  calls++;
  const args=JSON.parse(opts.body);
  assert.equal(args.page,2);
  assert.equal(args.offset,'cursor19');
  return {orders:[page[0],{order_sn:'261229-999999',order_status_prompt:'运输中'}]};
});
assert.equal(calls,1);
assert.equal(paged.orders.length,21);
const cut=await read(list,{rawData:{orders:page}});
assert.equal(cut.partial,true);
assert.equal(cut.orders.length,20);
const fallback=await read(list,{},'','/orders.html',[],()=>({orders:[page[0]]}));
assert.equal(fallback.orders.length,1);
const blocked=await read(list,{},'','/orders.html',[],()=>({error_code:54001}));
assert.equal(blocked.blocked,true);
const split=await read(detail,{rawData:{store:{traceData:{shipping:{trackingNumber:'SF123456789'},
  packageInfoJumpUrl:'https://example.org/?shipping_id=12'}}}},'','/goods_express.html',[],(url)=>{
  assert.equal(url.origin,'https://mobile.yangkeduo.com');
  assert.equal(url.searchParams.get('shipping_id'),'12');
  return {result:{list:[{tracking_number:'SF123456789'},{tracking_number:'JD123456789'},
    {tracking_number:'JD123456789'},{tracking_number:'BAD123456',order_sn:'261229-999999'}]}};
});
assert.deepEqual(split.extraMails,['JD123456789']);
const reverse=await read(detail,{rawData:{store:{shipping:{trackingNumber:'SF123456789',is_return:1,
  timeForecast:{traceStatusDesc:'待取件',orderDetailStatusDesc:'退货物流'}},cabinetData:{code:'12-34'}}}});
assert.ok(reverse.shippingSignals.includes('RETURN'));
assert.ok(reverse.shippingSignals.includes('退货物流'));
const forward=await read(detail,{rawData:{store:{shipping:{trackingNumber:'SF123456789',is_return:false},
  goodsName:'退货物流保障'}}},'申请退货 退货物流');
assert.deepEqual(forward.shippingSignals,[]);
let external=0;
await read(list,{},'','/orders.html',[],()=>{external++},'https://example.org');
assert.equal(external,0);
console.log('PASS: PDD orders and logistics');
