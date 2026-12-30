import Foundation

// Offline collaborators for the real sync, lookup and persistence methods
// extracted by run-regression-tests.sh. Never use a live account or network.
@MainActor final class ParcelStore {
    static let shared = ParcelStore()
    var snapshot = Snapshot()
}
enum ParcelAccounts {
    static func canSync(_ platform: String, accountID: String) -> Bool {
        platform == "pdd" ? ["buyer", "friend"].contains(accountID) : accountID == "shop"
    }
    static func activeID(for platform: String) -> String { "unlinked" }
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
    static func cainiaoTrack(_ mail: String, accountID: String) async ->
        (company: String, nodes: [TrackNode], status: String, summaryStatus: TrackingStatus?)? {
        calls.append(accountID)
        return nil
    }
}

@main struct ShipmentMergeTests {
    @MainActor static func main() async throws {
        typealias Sync = NativeParcelSync
        let store = ParcelStore.shared
        let now = String(Int(Date().timeIntervalSince1970))
        let mail = "SF123456789"
        Sync.item = ["jump_url": "https://example.invalid/?order_sn=station1&source_type=3",
                     "tracking_number": mail.lowercased(), "pick_code": "取件码：12-34",
                     "package_alias_line1": "驿站包裹"]
        Sync.response = ["data": ["shipping": ["trackingNumber": mail, "traceList": [
            ["timestamp": now, "content": "已签收"]
        ]]]]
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
            precondition(Sync.calls == (owner.source == "taobao" ? ["shop", "friend:station1"] : ["buyer:order2"]))
        }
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
        print("PASS: cross-platform merge, buyer priority, station references and waybill isolation")
    }
}
