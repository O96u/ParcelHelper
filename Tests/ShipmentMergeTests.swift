import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Offline collaborators for the real sync, lookup and persistence methods
// extracted by run-regression-tests.sh. Never use a live account or network.
@MainActor final class ParcelStore {
    static let shared = ParcelStore()
    var snapshot = Snapshot()
}
enum ParcelAccounts {
    static func syncGeneration(_ id: String) -> Int { 0 }
    static func canSync(_ platform: String, accountID: String) -> Bool {
        if platform == "jdexpress" { return accountID == "jd-owner" }
        if platform == "sf" { return accountID == "sf-owner" }
        return platform == "pdd" ? ["buyer", "friend"].contains(accountID) : accountID == "shop"
    }
    static func activeID(for platform: String) -> String { platform == "taobao" ? "shop" : "unlinked" }
    static func hasSession(_ platform: String, accountID: String) async -> Bool { canSync(platform, accountID: accountID) }
    static func legacyID(_ platform: String) -> String { "legacy:" + platform }
}
enum ParcelNotifications {
    static func cancel(_ id: String) {}
    static func notifyBatch(_ changes: [(Parcel?, Parcel)]) async {}
}
struct SyncProgress {
    static let shared = SyncProgress()
    func changed(_ id: String, new: Bool) {}
}
enum ParcelRunLog {
    static func record(_ source: String, _ text: String, level: String = "") {}
}
@MainActor enum NativeParcelSync {
    static var calls: [String] = []
    static var item: [String: Any] = [:]
    static var response: [String: Any] = [:]
    static func pddJSON(_ path: String, body: [String: Any]? = nil, accountID: String?) async throws -> [String: Any] {
        if path.hasSuffix("/station/package") {
            return ["result": ["combine_list": [["station_name": "东门", "combine_track_list": [item]]]]]
        }
        calls.append((accountID ?? "") + ":" + (body?["order_sn"] as? String ?? "mail"))
        return body == nil ? [:] : response
    }
    static var pages: [[String: Any]] = []
    static var primary: [String: Any] = [:]
    static var alternate: [String: Any] = [:]
    static func mtop(_ api: String, data: [String: Any], accountID: String?) async throws -> [String: Any] {
        if api.contains("queryPdsPackageDataList") {
            guard !pages.isEmpty else { throw NativeSyncError.unavailable("offline") }
            return ["data": pages.removeFirst()]
        }
        if api.contains("packages.pid") {
            calls.append(accountID ?? "")
            return primary
        }
        return api.contains("queryalltrace") ? alternate : [:]
    }
}

// Route the production lookup and carrier request builder through an offline responder.
enum PlatformSession { static func isEnabled(_ platform: String) -> Bool { true } }
enum PddAccountProtection { static let webAccessAllowed = false }
enum PddSingleOrderReader {
    static func lookup(account: String, order: String, mail: String) async throws -> NativeTrackLookup {
        fatalError("Unexpected WebView lookup")
    }
}
@MainActor enum NativeTracking {
    static var history: [String] = []
    static func remember(_ mail: String) { history.append(mail) }
    static let isConfigured = false
    static let isKuaidi100Configured = false
    static func kdniaoLookup(_ mail: String, shipperCode: String, phone: String) async throws -> NativeTrackLookup {
        fatalError("Unexpected third-party lookup")
    }
    static func kuaidi100Lookup(_ mail: String, shipperCode: String, phone: String, bypassCache: Bool) async throws -> NativeTrackLookup {
        fatalError("Unexpected third-party lookup")
    }
}
@MainActor enum WebCookieRequest {
    static func applyRotation(_ updates: [HTTPCookie], sent: [HTTPCookie], url: URL, account: String,
                              platform: String, generation: Int) async throws { precondition(updates.isEmpty) }
    static func mtopCookies(for url: URL, accountID: String) async -> [HTTPCookie] {
        let jd = url.host == "lop-proxy.jd.com"
        precondition(accountID == (jd ? "jd-owner" : "sf-owner"))
        return [HTTPCookie(properties: [.name: jd ? "pt_key" : "loginUser", .value: "fixture",
                                        .domain: url.host!, .path: "/"])!]
    }
}
@MainActor enum SFRouteAuthorization {
    static var enabled = false
    static func configured(_ account: String) -> Bool { enabled }
    static func sign(_ req: inout URLRequest, account: String) throws {
        precondition(account == "sf-owner" && enabled)
        req.setValue("fixture", forHTTPHeaderField:"sign")
    }
}
@MainActor enum SFRoutePage {
    static var count = 0
    static var delay = false
    static var input: [String: Any] = [:]
    static var output: [String: Any] = [:]
    static func query(account: String, body: [String: Any]) async throws -> CarrierFeed.Object {
        precondition(account == "sf-owner")
        count += 1
        if delay { try await Task.sleep(for: .milliseconds(80)) }
        input = body
        return output
    }
}
@MainActor enum FixtureTransport {
    static var requests: [URLRequest] = []
    static var pages: [[String: Any]] = []
    static var response: [String: Any] = [:]
    static func data(for request: URLRequest) throws -> (Data, URLResponse) {
        requests.append(request)
        return (try JSONSerialization.data(withJSONObject: pages.isEmpty ? response : pages.removeFirst()),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

@main struct ShipmentMergeTests {
    @MainActor static func main() async throws {
        precondition(CarrierFeed.service("sf123456789", hint: "JD") == "sf")
        precondition(CarrierFeed.service("JD123456789") == "jdexpress")
        precondition(CarrierFeed.service("YT12345678") == nil)
        precondition(CarrierFeed.service("SF../../test") == nil)
        let jdItem: [String: Any] = ["baseOrderInfo": ["customOrderNo": "JD123456789", "cusBaseInfo": ["orderStatus": 9]],
            "shipmentInfo": ["receiveCode": "12-345", "pickupCode": "SEND123"]]
        let jdRows = try CarrierFeed.records(["packageReceiveData": ["orderInfos": [jdItem]]], platform: "jdexpress")
        let received = CarrierFeed.row(jdRows[0], platform: "jdexpress", account: "owner")
        precondition(received?.code == "12-345" && received?.arrived == true && received?.accountID == "owner")
        let sfItem: [String: Any] = ["waybillno":"SF123456789","waybillStatus":3]
        let sfRows = try CarrierFeed.records(["code":0,"result":["data":[sfItem]]], platform: "sf")
        precondition(CarrierFeed.row(sfRows[0], platform: "sf", account: "sf1")?.latest == "派送中")
        precondition(CarrierFeed.row(["waybillno":"SF123456789","waybillStatus":1], platform:"sf",account:"sf1") == nil)
        do {
            _ = try CarrierFeed.records(["code":121], platform:"sf")
            preconditionFailure("expired SF account")
        } catch NativeSyncError.noLogin { }
        let jdTrace: [String:Any] = ["data":["waybillTraceDtos":[["waybillTraceList":[
            ["descr":"派送中","operateTime":"2026-01-02"],["descr":"隐藏","hideStatus":1],
            ["waybillCode":"JD999999999","descr":"串单"]]]]]]
        let directJD = try CarrierFeed.traces(jdTrace, platform:"jdexpress",mail:"JD123456789")
        precondition(directJD.map(\.text) == ["派送中"])
        let sfTrace: [String:Any] = ["code":0,"result":["waybillRoutes":[
            ["id":"SF999999999","routes":[["remark":"串单"]]],
            ["id":"SF123456789","routes":[["remark":"<b>已揽收</b>","scanDateTime":"2026-01-02"]]]]]]
        let directSF = try CarrierFeed.traces(sfTrace, platform:"sf",mail:"SF123456789")
        precondition(directSF.map(\.text) == ["已揽收"])
        func sfCookie(_ token: String, host: String = "www.sf-express.com") -> HTTPCookie {
            HTTPCookie(properties:[.domain:host,.name:"remember-me",.path:"/",.value:token])!
        }
        let original = [sfCookie("old")]
        precondition(CarrierFeed.acceptRotation(sfCookie("new"), sent:original, current:original, platform:"sf"))
        precondition(!CarrierFeed.acceptRotation(sfCookie("new"), sent:original, current:[sfCookie("newer")], platform:"sf"))
        precondition(!CarrierFeed.acceptRotation(sfCookie("new",host:"example.org"), sent:original, current:original, platform:"sf"))
        print("PASS: JD Express and SF account lists, routing, hidden scans and waybill isolation")
        typealias Sync = NativeParcelSync
        FixtureTransport.response = jdTrace
        let jdHit = try await NativeTracking.lookup("JD123456789", phone: "1234", accountIDs: ["jd-owner"])
        precondition(jdHit.provider == "京东快递" && jdHit.owner == "jd-owner")
        let jdRequest = FixtureTransport.requests.last!
        precondition(jdRequest.url?.host == "lop-proxy.jd.com" && jdRequest.httpMethod == "POST")
        let args = try JSONSerialization.jsonObject(with: jdRequest.httpBody!) as! [[String: Any]]
        precondition(args.first?["phoneLast4"] as? String == "1234")
        SFRoutePage.output = sfTrace
        let sfHit = try await NativeTracking.lookup("SF123456789", source: "sf", phone: "6789", accountIDs: ["sf-owner"], recordHistory: false)
        precondition(sfHit.provider == "顺丰速运" && sfHit.owner == "sf-owner")
        precondition(SFRoutePage.input["mobileLastFourDigits"] as? String == "6789")
        precondition(SFRoutePage.input["waybillNos"] as? [String] == ["SF123456789"])
        precondition(FixtureTransport.requests.count == 1)
        FixtureTransport.response = ["code":0,"result":["data":[["waybillno":"SF123456789","waybillStatus":2],["waybillno":"SF111111111","waybillStatus":3]]]]
        var sfWarnings: [String] = []
        let batch = try await CarrierTransport.receive("sf", account:"sf-owner", pages:1, warnings:&sfWarnings)
        precondition(batch.first?.tracks.first?.text == "已揽收" && batch.last?.tracks.isEmpty == true)
        precondition(SFRoutePage.input["mobileLastFourDigits"] == nil)
        precondition(!sfWarnings.isEmpty)
        let callsBefore = SFRoutePage.count
        _ = try await CarrierTransport.sfRoutes(account:"sf-owner", numbers:["SF123456789"])
        precondition(SFRoutePage.count == callsBefore)
        CarrierTransport.invalidate("sf-owner")
        SFRoutePage.output = ["code":0,"result":["unauthorizedWaybillNos":["SF123456789"]]]
        do {
            _ = try await CarrierTransport.sfRoutes(account:"sf-owner", numbers:["SF123456789"])
            preconditionFailure("expected phone challenge")
        } catch NativeSyncError.verify(let reason) { precondition(reason.contains("后四位")) }
        precondition(NativeTracking.history == ["JD123456789"])
        FixtureTransport.response = ["code": 0, "result": [:]]
        Sync.primary = ["data":["result":["mailNo":"SF123456789","detailList":[["desc":"已发往上海","time":"2026-01-05"]]]]]
        let beforeBackground = SFRoutePage.count
        for background in [false,true] {
            let fallback = try await NativeTracking.lookup("SF123456789", source:"sf", accountIDs:["sf-owner"], backgroundOnly:background)
            precondition(fallback.provider == "菜鸟" && fallback.nodes.count == 1)
        }
        precondition(SFRoutePage.count == beforeBackground + 1)
        precondition(FixtureTransport.requests.last?.url?.path.hasSuffix("/waybill/SF123456789/detail") == true)
        SFRouteAuthorization.enabled = true
        FixtureTransport.response = sfTrace
        let signedHit = try await NativeTracking.lookup("SF123456789", accountIDs:["sf-owner"], backgroundOnly:true)
        let signedRequest = FixtureTransport.requests.last!
        precondition(signedHit.provider == "顺丰速运" && signedRequest.httpMethod == "POST")
        precondition(signedRequest.url?.path.hasSuffix("/waybillRoute/search") == true)
        precondition(signedRequest.value(forHTTPHeaderField:"sign") == "fixture")
        precondition(SFRoutePage.count == beforeBackground + 1)
        SFRouteAuthorization.enabled = false
        CarrierTransport.invalidate("sf-owner")
        Sync.calls = []
        Sync.primary = [:]
        FixtureTransport.response = ["code": 0, "result": ["waybillno":"SF123456789","waybillStatus":3]]
        let summary = try await NativeTracking.lookup("SF123456789", source:"sf", accountIDs:["sf-owner"], backgroundOnly:true)
        precondition(summary.latest == "派送中" && summary.nodes.isEmpty && summary.provider == "顺丰速运")
        Sync.calls = []
        let page1: [String:Any] = ["code":0,"result":["totalPage":2,"data":[["waybillno":"SF111111111","waybillStatus":4]]]]
        let page2: [String:Any] = ["code":0,"result":["totalPage":2,"data":[["waybillno":"SF123456789","waybillStatus":3]]]]
        FixtureTransport.pages = [page1, page2]
        var known = Parcel()
        known.mailNo = "SF123456789"
        known.source = "sf"
        known.linkedAccounts = ["sf-owner"]
        known.trackLatest = "派送中"
        ParcelStore.shared.snapshot.parcels = [known]
        SFRoutePage.output = sfTrace
        var pageWarnings: [String] = []
        let activeRows = try await CarrierTransport.receive("sf", account:"sf-owner", pages:3, warnings:&pageWarnings, coverActive:true)
        precondition(activeRows.count == 2 && activeRows.last?.mailNo == known.mailNo)
        precondition(pageWarnings.isEmpty && FixtureTransport.pages.isEmpty)
        FixtureTransport.pages = [page1,page2]
        let light = try await CarrierTransport.receive("sf", account:"sf-owner", pages:1, warnings:&pageWarnings, listOnly:true)
        precondition(light.count == 1 && FixtureTransport.pages.count == 1)
        FixtureTransport.pages = []
        ParcelStore.shared.snapshot = Snapshot()
        CarrierTransport.invalidate("sf-owner")
        SFRoutePage.output = ["code":0, "result":["waybillRoutes":[["id":"SF123456789","routes":[["remark":"快件已到驿站，待取件","scanDateTime":"2026-01-05"]]]]]]
        Sync.primary = ["data":["result":["mailNo":"SF123456789","status":"待取件","packageStation":["showPickupCode":"12-345"],"detailList":[["desc":"已到驿站，待取件","time":"2026-01-05"]]]]]
        let enriched = try await NativeTracking.lookup("SF123456789", accountIDs:["sf-owner","shop"], recordHistory:false)
        precondition(enriched.pickupCode == "12-345" && enriched.nodes.count == 2)
        Sync.primary = [:]
        Sync.calls = []
        CarrierTransport.invalidate("sf-owner")
        SFRoutePage.delay = true
        SFRoutePage.output = sfTrace
        let callCount = SFRoutePage.count
        let oldHistory = NativeTracking.history
        async let auto = NativeTracking.lookup("SF123456789", accountIDs:["sf-owner"], recordHistory:false)
        async let same = NativeTracking.lookup("SF123456789", accountIDs:["sf-owner"], recordHistory:false)
        let concurrent = try await (auto, same)
        precondition(concurrent.0.nodes == concurrent.1.nodes && SFRoutePage.count == callCount + 1)
        precondition(NativeTracking.history == oldHistory)
        SFRoutePage.delay = false
        do {
            _ = try await NativeTracking.lookup("SF123456789", accountIDs:["sf-owner"], newerThan:Date.distantFuture, recordHistory:false)
            preconditionFailure("older route marked fresh")
        } catch NativeSyncError.unavailable { }
        CarrierTransport.invalidate("sf-owner")
        SFRoutePage.output = ["code":0,"result":["restrictedWaybillNos":["SF123456789"]]]
        let throttle = ProviderCooldown("sf","sf-owner")
        defer { UserDefaults.standard.removeObject(forKey:throttle.key) }
        do {
            _ = try await CarrierTransport.sfRoutes(account:"sf-owner", numbers:["SF123456789"])
            preconditionFailure("restricted route accepted")
        } catch NativeSyncError.unavailable { precondition(throttle.active) }
        UserDefaults.standard.removeObject(forKey:throttle.key)
        print("PASS: SF batch reuse, challenge, signed transport selection, active pagination and lightweight background")
        print("PASS: manual, automatic and background carrier requests and Cainiao fallback without API keys")

        precondition(SyncJSON.cainiaoPickup(station: ["authCode": "need_sms", "show_pickup_code": "12-34"], feature: [:]) == "12-34")
        precondition(SyncJSON.cainiaoPickup(station: ["authCode": "0"], feature: ["stationOrderPickUpCode": "false", "station_order_pick_up_code": "56-78"]) == "56-78")
        precondition(SyncJSON.cainiaoPickup(station: ["auth_code": "-1"], feature: [:]).isEmpty)
        let store = ParcelStore.shared
        let now = String(Int(Date().timeIntervalSince1970))
        let mail = "SF123456789"
        precondition(AccountQueryState.web(failure: nil, captured: false) == .verified)
        precondition(AccountQueryState.web(failure: "网络超时", captured: false) == .unavailable)
        precondition(AccountQueryState.web(failure: "网络超时", captured: true) == .partial)
        precondition(AccountQueryState.web(failure: "平台限制访问", captured: true) == .limited)
        precondition(AccountQueryState.web(failure: "需要安全验证", captured: false) == .challenge)
        precondition(AccountQueryState.web(failure: "会话已失效", captured: false) == .expired)
        precondition(AccountQueryState.key("pdd", "a") != AccountQueryState.key("pddStation", "a"))
        let cooldown = ProviderCooldown("cainiao", UUID().uuidString)
        defer { UserDefaults.standard.removeObject(forKey: cooldown.key) }
        do {
            try cooldown.checkHTTP(401)
            preconditionFailure()
        } catch NativeSyncError.noLogin { }
        precondition(!cooldown.active)
        for status in [403, 429] {
            do {
                try cooldown.checkHTTP(status)
                preconditionFailure()
            } catch NativeSyncError.unavailable { }
            precondition(cooldown.active && !ProviderCooldown("pdd", UUID().uuidString).active)
            do {
                try cooldown.check()
                preconditionFailure()
            } catch NativeSyncError.unavailable { }
        }
        let pool = Array(0..<45)
        var covered = Set<Int>()
        for turn in 0..<15 {
            let batch = SyncBatch.select(pool, limit: 6, round: turn) { $0 / 15 }
            precondition(batch.count == 6 && Set(batch).count == 6 && batch[0] < 15)
            precondition(batch.contains { $0 >= 30 })
            covered.formUnion(batch)
        }
        precondition(covered.count == pool.count && SyncBatch.next(Int.max) == 0)
        var warnings: [String] = []
        Sync.pages = [[:]]
        do {
            _ = try await Sync.cainiaoPackages(accountID: "shop", manual: true, warnings: &warnings)
            preconditionFailure("missing packages accepted as an empty account")
        } catch NativeSyncError.badResponse { }
        let packages = (0..<9).map { ["mailNo": "SF12345678" + String($0)] }
        for manual in [false, true] {
            Sync.pages = [["packages": packages, "totalPage": 2]]
            warnings = []
            Sync.calls = []
            let rows = try await Sync.cainiaoPackages(accountID: "shop", manual: manual, warnings: &warnings)
            precondition(rows.count == 9 && warnings.count == 2)
            precondition(Sync.calls.count == (manual ? 9 : 4))
        }
        Sync.calls = []
        var disappeared = Parcel()
        disappeared.mailNo = mail
        disappeared.source = "taobao"
        disappeared.linkedAccounts = ["shop"]
        var foreign = disappeared
        foreign.linkedAccounts = ["other"]
        foreign.mailNo = "SF987654321"
        store.snapshot.parcels = [disappeared, disappeared, foreign]
        Sync.pages = [["packages": []]]
        warnings = []
        _ = try await Sync.cainiaoPackages(accountID: "shop", manual: true, warnings: &warnings)
        precondition(warnings.isEmpty && Sync.calls == ["shop"])
        store.snapshot = Snapshot()
        Sync.calls = []
        Sync.item = ["jump_url": "https://example.invalid/?order_sn=station1&source_type=3",
                     "tracking_number": mail.lowercased(), "pick_code": "取件码：12-34",
                     "package_alias_line1": "驿站包裹"]
        Sync.response = ["data": ["shipping": ["trackingNumber": mail, "traceList": [
            ["timestamp": now, "content": "已签收"]
        ]]]]
        Sync.calls = []
        let preview = try await Sync.pddPackages(accountID: "friend", listOnly: true)
        precondition(preview.first?.code == "12-34" && Sync.calls.isEmpty)
        Sync.pages = [["packages": packages, "totalPage": 2]]
        let listing = try await Sync.cainiaoPackages(accountID: "shop", manual: false, warnings: &warnings, listOnly: true)
        precondition(listing.count == packages.count && Sync.calls.isEmpty)
        let rows = try await Sync.pddPackages(accountID: "friend")
        let station = rows[0]
        precondition(station.code == "12-34" && station.tracks.count == 1)
        var shop = NativeSyncParcel(source: "taobao")
        shop.accountID = "shop"
        shop.orderID = "order1"
        shop.mailNo = mail
        shop.title = "耳机"
        shop.tracks = [TrackNode(time: now, text: "商品运输中")]
        var buyer = shop
        buyer.source = "pdd"
        buyer.accountID = "buyer"
        buyer.orderID = "order2"
        buyer.title = "下单商品"
        buyer.tracks = [TrackNode(time: now, text: "下单号轨迹")]
        for order in [[station, shop], [shop, station], [station, buyer], [buyer, station]] {
            store.snapshot = Snapshot()
            for row in order { Sync.merge([row]) }
            Sync.merge(order)
            precondition(store.snapshot.parcels.count == 1)
            let p = store.snapshot.parcels[0]
            let owner = order.first { !$0.orderID.isEmpty }!
            precondition(p.itemTitle == owner.title && p.source == owner.source)
            precondition(p.trackNodes.count == 2 && p.trackNodes.first == owner.tracks.first)
            precondition(p.code == "12-34" && p.isPending && p.stationText == "东门")
            let saved = try JSONDecoder().decode(Parcel.self, from: JSONEncoder().encode(p))
            precondition(saved.pddLookups["friend"]?.sourceType == "3")
            Sync.calls = []
            let detail = await Sync.lookupShipment(mail, source: saved.source, accountIDs: saved.trackingAccountIDs,
                                                   pddLookups: saved.pddLookups)
            precondition(detail?.nodes.count == 1)
            precondition(Sync.calls == (owner.source == "taobao" ? ["shop", "friend:station1"] : ["buyer:order2", "friend:station1"]))
        }
        Sync.primary = ["data": ["result": ["mailNo": mail, "detailList": [["desc": "快件已发往上海", "time": "2025-01-01 12:00:00"]]]]]
        Sync.calls = []
        _ = await Sync.lookupShipment(mail, source: "manual")
        precondition(Sync.calls == ["shop"])
        Sync.calls = []
        _ = await Sync.lookupShipment(mail)
        precondition(Sync.calls == ["shop"])
        let joined = await Sync.lookupShipment(mail, source: "pdd", accountIDs: ["buyer","shop"],
            pddLookups: ["buyer": PddStationReference(orderSN: "order2", sourceType: "", hasPickupCode: false)])
        precondition(joined?.nodes.count == 2 && joined?.nodes.first?.text == "已签收")
        Sync.primary = [:]
        var other = station
        other.mailNo = "SF999999999"
        Sync.merge([other])
        precondition(store.snapshot.parcels.count == 2)
        store.snapshot = Snapshot()
        Sync.response = ["shipping": ["tracking_number": "SF999999999", "traces": [["info": "其他包裹"]]]]
        let mismatch = try await Sync.pddPackages(accountID: "friend")
        precondition(mismatch[0].tracks.isEmpty && mismatch[0].code == "12-34")
        Sync.item.removeValue(forKey: "tracking_number")
        Sync.response = ["shipping": ["order_sn": "station1", "tracking_number": mail,
                                      "traces": [["info": "到达驿站", "time": now]]]]
        let resolved = try await Sync.pddPackages(accountID: "friend")
        precondition(resolved[0].mailNo == mail && resolved[0].tracks.count == 1)
        var codeOnly = station
        codeOnly.mailNo = ""
        codeOnly.tracks = []
        Sync.merge([codeOnly])
        Sync.merge([shop])
        precondition(store.snapshot.parcels.count == 2)
        Sync.merge(resolved)
        precondition(store.snapshot.parcels.count == 1)
        let merged = store.snapshot.parcels[0]
        precondition(merged.itemTitle == shop.title && merged.code == station.code && merged.mailNo == mail)
        var completed = buyer
        completed.tracks = [TrackNode(time: String(Int(now)! + 1), text: "已由本人签收")]
        Sync.merge([completed])
        precondition(store.snapshot.parcels[0].isSigned)
        store.snapshot = Snapshot()
        Sync.item = ["tracking_number": mail, "order_sn": "station1"]
        Sync.response = ["shipping": ["tracking_number": mail, "pickCode": "56-78"]]
        let detailCode = try await Sync.pddPackages(accountID: "friend")
        precondition(detailCode[0].code == "56-78" && detailCode[0].arrived)
        Sync.item["pickup_status"] = 1
        let inactive = try await Sync.pddPackages(accountID: "friend")
        precondition(inactive.isEmpty)
        store.snapshot = Snapshot()
        let failed = await Sync.cainiaoTrack(mail)
        precondition(failed == nil)
        Sync.primary = ["data": ["result": ["mailNo": mail, "status": "", "detailList": []]]]
        let emptyDetail = await Sync.cainiaoTrack(mail)
        precondition(emptyDetail?.empty == true)
        Sync.alternate = ["data": ["detailList": [["desc": "已发往上海", "time": now]]]]
        let alternateDetail = await Sync.cainiaoTrack(mail)
        precondition(alternateDetail?.nodes.count == 1 && alternateDetail?.empty == false)
        Sync.primary = [:]
        Sync.alternate = [:]
        var cn = NativeSyncParcel(source: "cainiao")
        cn.accountID = "shop"
        cn.mailNo = mail
        cn.latest = "等待揽收"
        Sync.merge([cn])
        precondition(store.snapshot.parcels.isEmpty)
        cn.latest = "运输中"
        Sync.merge([cn])
        precondition(store.snapshot.parcels.isEmpty)
        cn.company = "测试快递"
        Sync.merge([cn])
        precondition(store.snapshot.parcels.isEmpty)
        cn.providerEvent = Date()
        Sync.merge([cn])
        precondition(store.snapshot.parcels.first?.isTransit == true)
        precondition(!SyncJSON.emptyCainiaoDetail([:]))
        cn.emptyCainiaoDetail = SyncJSON.emptyCainiaoDetail(["status": "", "detailList": []])
        Sync.merge([cn])
        precondition(store.snapshot.parcels[0].lifecycle == .unknown)
        precondition(store.snapshot.parcels[0].listGroup == .other)
        cn.emptyCainiaoDetail = false
        Sync.merge([cn])
        precondition(store.snapshot.parcels[0].lifecycle == .unknown)
        cn.latest = "快件已发往上海"
        cn.emptyCainiaoDetail = false
        Sync.merge([cn])
        precondition(store.snapshot.parcels[0].isTransit)
        cn.latest = ""
        cn.emptyCainiaoDetail = true
        Sync.merge([cn])
        precondition(store.snapshot.parcels[0].trackLatest == "快件已发往上海")
        store.snapshot = Snapshot()
        cn.latest = "运输中"
        Sync.merge([cn])
        precondition(store.snapshot.parcels.isEmpty)
        cn.emptyCainiaoDetail = false
        Sync.merge([cn])
        cn.tracks = [TrackNode(time: now, text: "您的运单已取消")]
        Sync.merge([cn])
        precondition(store.snapshot.parcels.first?.closed == "已取消")
        store.snapshot = Snapshot()
        cn.latest = "CANCELLED"
        cn.tracks = []
        Sync.merge([cn])
        precondition(store.snapshot.parcels.isEmpty)
        // #35. Order-only corrections must survive checkpoint replay, without
        // inventing a waybill or closing shared/split parcels.
        var jdActive = NativeSyncParcel(source: "jd")
        jdActive.accountID = "shop"
        jdActive.orderID = "123456789012"
        jdActive.orderStatus = "待收货"
        jdActive.latest = "快件正在运输中"
        jdActive.verifiedJDOrderLogistics = true
        var jdCancelled = jdActive
        jdCancelled.verifiedJDOrderLogistics = false
        jdCancelled.latest = "已取消"
        jdCancelled.orderStatus = "已取消"
        Sync.merge([jdActive, jdCancelled])
        Sync.merge([jdCancelled, jdActive])
        precondition(store.snapshot.parcels.isEmpty)
        Sync.merge([jdActive])
        precondition(store.snapshot.parcels.count == 1)
        let jdOriginal = store.snapshot
        Sync.merge([jdCancelled])
        Sync.merge([jdActive])
        precondition(store.snapshot.parcels.count == 1 && store.snapshot.parcels.first?.closed == "已取消")
        store.snapshot = jdOriginal
        store.snapshot.parcels[0].linkedOrderIDs = ["taobao:shop:123456789012"]
        Sync.merge([jdCancelled])
        precondition(store.snapshot.parcels[0].closed == nil)
        store.snapshot = jdOriginal
        var jdSplit = store.snapshot.parcels[0]
        jdSplit.uuid = UUID().uuidString
        jdSplit.mailNo = "JD123456789012"
        store.snapshot.parcels.append(jdSplit)
        Sync.merge([jdCancelled])
        precondition(store.snapshot.parcels.allSatisfy { $0.closed == nil })
        store.snapshot = Snapshot()
        var cancelledOrder = cn
        cancelledOrder.source = "pdd"
        cancelledOrder.accountID = "buyer"
        cancelledOrder.orderID = "261229-123456"
        Sync.merge([cancelledOrder])
        precondition(store.snapshot.parcels.isEmpty)
        var active = cn
        active.latest = "运输中"
        active.tracks = [TrackNode(time: now, text: "运输中")]
        Sync.merge([cn, active])
        precondition(store.snapshot.parcels.isEmpty)
        Sync.merge([active, cn])
        precondition(store.snapshot.parcels.first?.closed == "已取消")
        Sync.merge([active])
        precondition(store.snapshot.parcels.first?.closed == "已取消")
        store.snapshot = Snapshot()
        Sync.merge([active])
        var staleCancellation = cn
        staleCancellation.providerEvent = Date(timeIntervalSince1970: Double(now)! - 3600)
        Sync.merge([staleCancellation])
        precondition(store.snapshot.parcels.first?.isTransit == true)
        store.snapshot = Snapshot()
        precondition(!ShipmentImport.cancelledWaybill("退货申请已取消"))
        precondition(!ShipmentImport.reverseShipment("七天无理由退货"))
        precondition(!ShipmentImport.reverseShipment("退货已取消"))
        Sync.item = ["tracking_number": mail, "pick_code": "12-34", "is_return": 1]
        Sync.response = [:]
        let reverseRows = try await Sync.pddPackages(accountID: "friend")
        precondition(reverseRows.count == 1)
        Sync.merge(reverseRows)
        precondition(store.snapshot.parcels.isEmpty)
        Sync.merge(detailCode)
        precondition(store.snapshot.parcels.first?.isPending == true)
        var otherWaybill = reverseRows[0]
        otherWaybill.mailNo = "SF9988776655"
        Sync.merge([otherWaybill])
        precondition(store.snapshot.parcels.first?.isPending == true)
        Sync.merge(reverseRows)
        precondition(store.snapshot.parcels.first?.closed == "退货物流")
        // #24: a fallback label cannot create a shipment. A fresh scan beats an old order date.
        store.snapshot = Snapshot()
        var history = buyer
        history.tracks = []
        history.latest = "查看详情"
        history.orderStatus = history.latest
        Sync.merge([history])
        precondition(store.snapshot.parcels.isEmpty)
        history.orderDate = Date().addingTimeInterval(-60 * 86400)
        history.latest = "已发货"
        history.orderStatus = history.latest
        Sync.merge([history])
        precondition(store.snapshot.parcels.isEmpty)
        history.tracks = [TrackNode(time: now, text: "运输中")]
        Sync.merge([history])
        precondition(store.snapshot.parcels.first?.isTransit == true)
        var done = history
        done.tracks = []
        done.orderStatus = "待评价"
        done.latest = done.orderStatus
        var split = done
        split.mailNo = "SF9988776655"
        Sync.merge([split])
        precondition(store.snapshot.parcels.first?.isTransit == true)
        Sync.merge([done, history])
        precondition(store.snapshot.parcels.first?.closed == "订单已完成")
        // #25: a later cancellation takes precedence over an active snapshot.
        store.snapshot = Snapshot()
        cn.latest = "WAYBILL_CANCELLED"
        Sync.merge([active, cn, active])
        precondition(store.snapshot.parcels.first?.closed == "已取消")
        precondition(!ShipmentImport.cancelledWaybill("取消退货申请"))
        // #26: carrier pickup and customer pickup share the same short summary.
        store.snapshot = Snapshot()
        Sync.item = ["tracking_number": mail, "pickupStatusDesc": "等待快递员上门取件", "status_desc": "待取件"]
        Sync.response = [:]
        let returns = try await Sync.pddPackages(accountID: "friend")
        precondition(returns.first?.orderStatus == "退货物流")
        Sync.merge(detailCode)
        Sync.merge(returns)
        Sync.merge(detailCode)
        precondition(store.snapshot.parcels.first?.closed == "退货物流")
        // A stale morning scan must yield to a later doorstep signature.
        var doorstep = Parcel()
        let instant = Date(timeIntervalSince1970: 1_800_000_000)
        doorstep.trackNodes = [TrackNode(time: "1799990000", text: "快件已发往下一站")]
        doorstep.trackUpdatedAt = (instant.timeIntervalSince1970 - 899) * 1000
        precondition(!doorstep.needsRouteRefresh(at: instant))
        precondition(doorstep.needsRouteRefresh(at: instant.addingTimeInterval(1)))
        let delivered = "您的快件已由【门口】签收，如有未收到请联系快递员"
        Sync.response = ["data": ["trackingNumber": mail, "traceList": [
            ["timestamp": "1799999000", "displayTime": "今天 16:36", "info": delivered]
        ]]]
        let result = try await Sync.pddTrack(mail, accountID: "buyer", orderSN: "order2")
        precondition(result.nodes.first?.time == "1799999000")
        TrackMerge.apply(to: &doorstep, nodes: result.nodes, summary: result.latest)
        precondition(doorstep.isSigned && !doorstep.isDone && !doorstep.needsRouteRefresh(at: instant))
        precondition(Parcel.trackingStatus("已由【家人】代签收") == .signed)
        precondition(Parcel.trackingStatus("已由指定地点签收") == .signed)
        precondition(!Parcel.confirmsDropoff("已由【门口】签收失败"))
        precondition(!Parcel.confirmsDropoff("已由【驿站】签收，请取件"))
        // The native lookup must report an empty response to the foreground fallback.
        Sync.response = [:]
        var missingAccounts: [String] = []
        let noRoute = await Sync.lookupShipment(mail, source: "pdd", accountIDs: ["buyer"],
            onPddFailure: { account, error in
                if case .badResponse = error { missingAccounts.append(account) }
            })
        precondition(noRoute == nil && missingAccounts == ["buyer"])
        var pendingParcel = Parcel()
        pendingParcel.arrivedAt = 1
        let attempted = Parcel()
        let waiting = Parcel()
        let prioritized = Parcel.prioritizedRoutes([pendingParcel, doorstep, attempted, waiting]) {
            $0.uuid == attempted.uuid ? 1 : 0
        }
        precondition(prioritized.map(\.uuid) == [waiting.uuid, attempted.uuid, pendingParcel.uuid])
        precondition(Sync.normalizedCode("A区3号柜 123456") == "A区3号柜123456")
        precondition(Sync.normalizedCode("2号柜13800000000").isEmpty)
        precondition(TrackMerge.pickupInRoute([TrackNode(time: now, text: "待取件，取件码：2号柜123456")]) == "2号柜123456")
        Sync.response = ["shipping": ["tracking_number": mail, "status_desc": "已签收", "traces": [
            ["timestamp": "1799999000", "info": "待取件", "pc": "1号柜111111"],
            ["timestamp": "1800000000", "info": "待取件", "pc": "2号柜123456"]
        ]]]
        let locker = try await Sync.pddTrack(mail, accountID: "buyer", orderSN: "order2")
        precondition(locker.code == "2号柜123456" && locker.status == .pending)
        Sync.response = ["shipping": ["tracking_number": mail, "traces": [
            ["timestamp": "1800000000", "info": "已取件", "pc": "2号柜123456"]
        ]]]
        let collected = try await Sync.pddTrack(mail, accountID: "buyer", orderSN: "order2")
        precondition(collected.code.isEmpty)
        let recent = TrackNode(time: "1800000000", text: "【甲驿站】待取件")
        let prior = TrackNode(time: "1799999000", text: "【甲驿站】待取件，取件码：1-23-456")
        precondition(TrackMerge.pickupInRoute([recent, prior]) == "1-23-456")
        precondition(TrackMerge.pickupInRoute([recent, TrackNode(time: "", text: "运输中"), prior]) == nil)
        precondition(TrackMerge.pickupInRoute([TrackNode(time: "", text: "【乙驿站】待取件"), prior]) == nil)
        precondition(TrackMerge.pickupInRoute([TrackNode(time: "", text: "待取件，取件码：13800000000")]) == nil)
        store.snapshot = Snapshot()
        var noCode = buyer
        noCode.tracks = [recent, prior]
        noCode.latest = recent.text
        noCode.providerEvent = Date()
        Sync.merge([noCode])
        precondition(store.snapshot.parcels.first?.displayCode == "1-23-456")
        store.snapshot = Snapshot()
        noCode.tracks = [recent]
        Sync.merge([noCode])
        precondition(store.snapshot.parcels.first?.displayCode.isEmpty == true)
        var supplement = cn
        supplement.latest = "待取件"
        supplement.summaryStatus = .pending
        supplement.code = "2-34-567"
        supplement.arrived = true
        supplement.providerEvent = Date()
        Sync.merge([supplement])
        precondition(store.snapshot.parcels.count == 1)
        precondition(store.snapshot.parcels.first?.displayCode == "2-34-567")
        store.snapshot = Snapshot()
        var lost = active
        lost.latest = "已丢失"
        lost.tracks = []
        Sync.merge([active, lost, active])
        precondition(store.snapshot.parcels.first?.closed == "已丢失")
        store.snapshot = Snapshot()
        Sync.merge([noCode])
        Sync.item = ["order_sn":"order2","pick_code":"取件码：1-23-789"]
        Sync.response = [:]
        let hints = try await Sync.pddPackages(accountID: "buyer")
        precondition(hints.first?.mailNo == mail && hints.first?.code == "1-23-789")
        Sync.merge(hints)
        precondition(store.snapshot.parcels.count == 1 && store.snapshot.parcels.first?.displayCode == "1-23-789")
        var sibling = noCode
        sibling.mailNo = "SF987654321"
        Sync.merge([sibling])
        let ambiguous = try await Sync.pddPackages(accountID: "buyer")
        precondition(!ambiguous.contains { !$0.code.isEmpty })
        // #37. Feed the same mail through the real offline PDD and Cainiao decoders.
        store.snapshot = Snapshot()
        let warehouse = "您的快件已到达【武区拼多多进村中转仓】，仓库正在验收中，分拣完成后将为您送货进村，请耐心等待"
        Sync.response = ["shipping": ["tracking_number": mail, "status_desc": "待取件",
            "cabinetData": ["code": "777777"], "traces": [
                ["timestamp": now, "info": warehouse, "pc": "888888"]
            ]]]
        Sync.item = ["order_sn": "order2", "tracking_number": mail, "pick_code": "123456"]
        let transferring = try await Sync.pddPackages(accountID: "buyer")
        precondition(transferring.first?.code == "" && transferring.first?.arrived == false)
        Sync.pages = [["packages": [["mailNo": mail, "logisticsStatus": "AGENT_SIGN",
            "logisticsStatusDesc": "待取件", "lastLogisticDetail": warehouse,
            "packageStation": ["stationId": "A", "authCode": "999999"]]]]]
        let transferringCN = try await Sync.cainiaoPackages(accountID: "shop", manual: false, warnings: &warnings, listOnly: true)
        precondition(transferringCN.first?.code == "" && transferringCN.first?.arrived == false)
        Sync.primary = ["data": ["result": ["mailNo": mail, "statusDesc": "待取件",
            "packageStation": ["authCode": "999999"], "detailList": [
                ["time": now, "statusDesc": "待取件", "desc": warehouse]
            ]]]]
        let transferDetail = await Sync.cainiaoTrack(mail)
        precondition(transferDetail?.status == warehouse && transferDetail?.pickup == "" && transferDetail?.summaryStatus == nil)
        var oldStation = station
        oldStation.tracks = [TrackNode(time: String(Int(now)! - 60), text: "待取件，取件码：123456")]
        oldStation.summaryStatus = .pending
        oldStation.latest = "待取件"
        for batch in [[oldStation] + transferring, transferring + [oldStation]] {
            store.snapshot = Snapshot()
            Sync.merge(batch)
            Sync.merge(transferringCN + [oldStation])
            precondition(store.snapshot.parcels.count == 1)
            let corrected = store.snapshot.parcels[0]
            precondition(corrected.isTransit && corrected.code.isEmpty && corrected.arrivedAt == nil)
            var finalStation = oldStation
            finalStation.tracks = [TrackNode(time: String(Int(now)! + 60), text: "已到达村级服务站，待取件")]
            finalStation.code = "654321"
            Sync.merge([finalStation])
            precondition(store.snapshot.parcels[0].displayCode == "654321")
        }
        print("PASS: cross-platform merge, buyer priority, station references and waybill isolation")
    }
}
