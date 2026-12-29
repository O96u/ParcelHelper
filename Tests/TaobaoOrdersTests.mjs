import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const swift = readFileSync(new URL('../App/NativeWebOrders.swift', import.meta.url), 'utf8');
function read(name, window, outerHTML = '') {
  const script = swift.split('private static let ' + name + ' = #"""')[1].split('"""#')[0];
  const document = {body:{innerText:''}, documentElement:{outerHTML}, querySelectorAll:()=>[]};
  return JSON.parse(vm.runInNewContext(script, {window,document}));
}
const id = '1234567890123456789';
const list = read('taobaoOrdersJS', {
  currentUltronData:{bizOrderId:id},
  rawData:{list:[{biz_order_id:id,item_title:'测试商品',status_desc:'运输中'}]}
});
assert.equal(list.orders.length,1);
assert.equal(list.orders[0].id,id);
assert.equal(list.orders[0].title,'测试商品');
assert.equal(list.orders[0].status,'运输中');
const route = read('taobaoTrackingJS', {}, JSON.stringify({
  mail_no:'YT123456789',logistic_company:{name:'圆通'},statusDesc:'运输中'
}));
assert.equal(route.mail,'YT123456789');
assert.equal(route.company,'圆通');
console.log('PASS: Taobao order enrichment and shipment fields');
