import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import vm from 'node:vm'

const source = readFileSync('App/NativePlatformSync.swift', 'utf8').split('enum SFRoutePage {')[1]
const input = { waybillNos: ['SF123456789'], mobileLastFourDigits: '0123' }
const script = source.split('#"""')[1].split('"""#')[0].replace('PARCEL_INPUT', JSON.stringify(input))
const location = new URL('https://www.sf-express.com/chn/sc/waybill/list')
const window = {}
const poll = () => vm.runInNewContext(script, {window, location})
assert.equal(poll(), '')
let calls = 0
const result = {waybillRoutes: [{id: input.waybillNos[0], routes: [{remark:'已揽收'}]}]}
const api = {
  queryRPDetail() {},
  async queryRoutesSearch(body) {
    calls++
    assert.deepEqual(JSON.parse(JSON.stringify(body)), input)
    return {code:0, result}
  }
}
window.webpackJsonp = []
window.webpackJsonp.push = ([, modules]) => modules.parcelSF({}, {}, {c:{a:{exports:{api}}}})
location.hostname = 'example.org'
assert.equal(poll(), '')
assert.equal(window.__parcelRequire, undefined)
location.hostname = 'www.sf-express.com'
assert.equal(poll(), '')
assert.equal(poll(), '')
await new Promise(resolve => setImmediate(resolve))
assert.deepEqual(JSON.parse(poll()).result.waybillRoutes, result.waybillRoutes)
assert.equal(calls, 1)
console.log('PASS: SF official page route client, origin guard, phone suffix and single dispatch')
