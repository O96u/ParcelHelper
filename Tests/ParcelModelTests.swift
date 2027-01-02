import Foundation

/// Run with: swiftc -parse-as-library Shared/Models.swift
/// Tests/ParcelModelTests.swift -o /tmp/parcel-model-tests && /tmp/parcel-model-tests
@main
struct ParcelModelTests {
    static func testVillageTransfer() {
        let warehouse = "您的快件已到达【武区拼多多进村中转仓】，仓库正在验收中，分拣完成后将为您送货进村，请耐心等待"
        let transfer = TrackNode(time: "1800000100", text: warehouse, status: .pending)
        let old = TrackNode(time: "1800000000", text: "【甲驿站】待取件，取件码：123456")
        for source in ["pdd", "cainiao", "taobao", "jd", "jdexpress", "sf", "douyin", "vmall", "mistore"] {
            var p = Parcel()
            p.source = source
            p.mailNo = "ZT1234567890"
            p.trackNodes = [old, transfer]
            p.trackLatest = "已到达驿站，待取件"
            p.trackSummaryStatus = .signed
            p.arrivedAt = 1
            p.code = "123456"
            p.codes = [p.code]
            precondition(p.isTransit && !p.isPending && p.displayCode.isEmpty && p.displayStatus == "运输中")
            precondition(p.currentTrackingText == warehouse)
            TrackMerge.apply(to: &p, nodes: [old], summary: old.text, summaryStatus: .pending)
            precondition(p.code.isEmpty && p.codes.isEmpty && p.arrivedAt == nil && p.isTransit)
            TrackMerge.apply(to: &p, nodes: [], summary: "待取件", summaryStatus: .pending)
            precondition(p.isTransit && TrackMerge.pickupInRoute(p.trackNodes) == nil)
            let dispatch = TrackNode(time: "1800000200", text: "正在送货进村")
            TrackMerge.apply(to: &p, nodes: [dispatch], summary: "已到站", summaryStatus: .pending)
            precondition(p.displayStatus == "派送中" && p.isTransit && p.displayCode.isEmpty)
            let arrival = TrackNode(time: "1800000300", text: "已到达村级服务站，请取件")
            TrackMerge.apply(to: &p, nodes: [arrival], summary: arrival.text)
            precondition(p.isPending && p.displayCode.isEmpty)
            let pin = TrackNode(time: "1800000400", text: "【乙驿站】待取件，取件码：654321")
            TrackMerge.apply(to: &p, nodes: [pin], summary: pin.text)
            precondition(p.isPending && p.displayCode == "654321")
            TrackMerge.apply(to: &p, nodes: [transfer], summary: warehouse)
            precondition(p.isPending && p.displayCode == "654321")
            let end = TrackNode(time: "1800000500", text: "您已取走")
            TrackMerge.apply(to: &p, nodes: [end], summary: end.text)
            precondition(p.isDone && p.displayCode.isEmpty)
        }
        precondition(ShipmentImport.cainiaoState(raw: "AGENT_SIGN", label: warehouse, station: true, signed: Date()) == nil)
        precondition(Parcel.trackingStatus(warehouse, reported: .pending, summary: .returned) == .returned)
        precondition(Parcel.trackingStatus("已到达进村中转仓，待取件", reported: .signed) == nil)
        let village = TrackNode(time: "1800000300", text: "【甲驿站】待取件")
        let other = TrackNode(time: "1800000400", text: "【乙驿站】待取件")
        precondition(!TrackMerge.samePickupLeg(from: old, through: [village, transfer, old]))
        precondition(!TrackMerge.samePickupLeg(from: village, through: [other, village]))
        precondition(TrackMerge.samePickupLeg(from: old, through: [village, old]))
        let unnamed = TrackNode(time: village.time, text: "已到驿站，待取件")
        let described = TrackNode(time: village.time, text: "快件已到驿站，待取件")
        precondition(TrackMerge.samePickupLeg(from: unnamed, through: [described, unnamed]))
        var replay = Parcel()
        TrackMerge.apply(to: &replay, nodes: [old], summary: old.text)
        precondition(replay.displayCode == "123456")
        TrackMerge.apply(to: &replay, nodes: [transfer, village, old], summary: village.text)
        precondition(replay.isPending && replay.displayCode.isEmpty && replay.codes.isEmpty)
        var simple = Parcel()
        simple.code = "123456"
        precondition(simple.isPending && simple.displayCode == "123456")
        simple.source = "pdd"
        simple.mailNo = "ZT1234567890"
        precondition(simple.isTransit && simple.displayCode.isEmpty)
        simple.trackLatest = "已到达配送中心"
        precondition(simple.displayStatus == "运输中")
        simple.trackLatest = "已揽收"
        precondition(simple.displayStatus == "已揽收")
        simple.trackLatest = "正在打包"
        precondition(simple.displayStatus == "待发货")
    }

    static func testPickupKeywords() {
        let defaults = UserDefaults.standard
        let pending = defaults.object(forKey: PickupKeywords.pendingKey)
        let picked = defaults.object(forKey: PickupKeywords.pickedKey)
        defer {
            defaults.set(pending, forKey: PickupKeywords.pendingKey)
            defaults.set(picked, forKey: PickupKeywords.pickedKey)
        }
        let terms = PickupKeywords.parse(" 已存至邻里服务站，,待核销、 自助领取中 ")
        precondition(terms.count == 3)
        defaults.set(terms, forKey: PickupKeywords.pendingKey)
        defaults.set(["核销出库"], forKey: PickupKeywords.pickedKey)
        precondition(Parcel.trackingStatus("包裹已存至邻里服务站") == .pending)
        precondition(Parcel.trackingStatus("本人已核销出库") == .picked)
        precondition(Parcel.trackingStatus("核销出库失败，未取件") != .picked)
        precondition(Parcel.trackingStatus("核销出库", reported: .returned) == .returned)
    }

    static func main() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = now.addingTimeInterval(-90 * 86400)
        precondition(ShipmentImport.stale(events: [nil, old], now: now))
        precondition(!ShipmentImport.stale(events: [old, now], now: now))
        precondition(!ShipmentImport.stale(events: [nil], now: now))
        precondition(!ShipmentImport.stale(events: [now.addingTimeInterval(-30 * 86400)], now: now))
        for label in ["待确认收货", "等待买家确认收货", "确认收货", "运输中"] {
            precondition(!ShipmentImport.finishedOrder(label))
        }
        precondition(ShipmentImport.finishedOrder("买家已确认收货"))
        precondition(ShipmentImport.cainiaoState(raw: "TRANSIT", label: "运输中", station: false, signed: nil) == nil)
        precondition(ShipmentImport.cainiaoState(raw: "TRANSIT", label: "运输中", station: false, signed: old) == .signed)
        precondition(ShipmentImport.cainiaoState(raw: "AGENT_SIGN", label: "代签收", station: false, signed: old) == .signed)
        precondition(ShipmentImport.cainiaoState(raw: "AGENT_SIGN", label: "待取件", station: true, signed: now) == .pending)
        precondition(TrackMerge.date("2025-01-03") != nil)
        testPickupKeywords()
        testVillageTransfer()
        var delegated = Parcel()
        delegated.source = "pdd"
        delegated.linkedAccounts = ["friend", "buyer"]
        delegated.orderId = "pdd:buyer:123"
        precondition(delegated.trackingAccountIDs == ["buyer", "friend"])
        delegated.code = "23-45"
        let station = TrackNode(time: "1800000000", text: "驿站信息")
        let order = TrackNode(time: station.time, text: "订单详情")
        delegated.trackNodes = [station]
        TrackMerge.apply(to: &delegated, nodes: [order], summary: "", preferIncomingOnTie: true)
        TrackMerge.apply(to: &delegated, nodes: [station], summary: "")
        precondition(delegated.trackNodes.first == order && delegated.code == "23-45")
        TrackMerge.apply(to: &delegated, nodes: [TrackNode(time: "1799999999", text: "旧订单")],
                         summary: "", preferIncomingOnTie: true)
        precondition(delegated.trackNodes.first == order)
        var shipment = Parcel()
        shipment.trackNodes = [TrackNode(time: "12-19 17:01", text: "您的包裹已送达签收，签收地：某超市")]
        precondition(shipment.isSigned && shipment.listGroup == .completed && !shipment.isDone)
        precondition(Parcel.trackingStatus("已送达签收，签收地：菜鸟驿站") == .pending)
        precondition(Parcel.trackingStatus("未签收") == nil)
        let stationSignatures = [
            "【驿站】包裹已签收！如有问题请联系：测试超市，您的快递已经妥投",
            "【代收点】您的快件已投递，收件人凭取件码在【测试门店 (已签收签收人凭取货码签收)】领取"
        ]
        for text in stationSignatures {
            var stored = Parcel()
            stored.code = "1-2-345"
            stored.arrivedAt = 123
            stored.trackLatest = "包裹已暂存至菜鸟驿站，请取件"
            stored.trackSummaryStatus = .pending
            stored.trackNodes = [
                TrackNode(time: "2026-10-20 15:00:00", text: "已存放至驿站"),
                TrackNode(time: "2026-10-20 18:00:00", text: text, status: .pending)
            ]
            precondition(stored.isSigned && !stored.isPending && !stored.isDone)
            precondition(stored.listGroup == .completed && stored.displayStatus == "已签收")
            precondition(!Parcel.isStationArrival(text))
            precondition(Parcel.trackingStatus(text) == .signed)
            precondition(Parcel.trackingStatus(text, summary: .pending) == .signed)
            precondition(Parcel.trackingStatus(text, reported: .picked) == .picked)
            precondition(Parcel.trackingStatus(text, summary: .returned) == .returned)
        }
        for text in ["【驿站】包裹已签收，请凭码取件", "【驿站】包裹已签收，已妥投，请及时领取",
                     "【代收点】您的快件已暂存，请凭取货码签收"] {
            precondition(Parcel.trackingStatus(text) == .pending)
        }
        var incoming = Parcel()
        precondition(incoming.hasSyncedContentChange(comparedTo: nil),
                     "First import must write")
        let initial = incoming
        precondition(!incoming.hasSyncedContentChange(comparedTo: initial),
                     "Unchanged parcel should not rewrite")
        incoming.trackUpdatedAt = 12345
        precondition(!incoming.hasSyncedContentChange(comparedTo: initial),
                     "Fetch timestamp alone must not rewrite")
        incoming.itemTitle = "新增商品名称"
        precondition(incoming.hasSyncedContentChange(comparedTo: initial),
                     "Item title change must persist")
        incoming = initial
        incoming.eta = "明日送达"
        precondition(incoming.hasSyncedContentChange(comparedTo: initial),
                     "ETA change must persist")
        incoming = initial
        incoming.orderId = "taobao:order123"
        precondition(incoming.hasSyncedContentChange(comparedTo: initial),
                     "Order association must persist")
        incoming = initial
        incoming.srcApp = SourceApp(id: "douyin", name: "抖音")
        precondition(incoming.hasSyncedContentChange(comparedTo: initial),
                     "Platform source icon must persist")
        incoming = initial
        incoming.arrivedAt = 42
        incoming.code = "8-8-22054"
        precondition(incoming.isPending, "Arrived parcel must remain pending")
        incoming.trackLatest = "驿站代签收"
        precondition(!incoming.isDone && !incoming.isSigned,
                     "Station signature is not personal collection")
        incoming.trackLatest = "您已取走"
        precondition(incoming.isDone && !incoming.isPending,
                     "Confirmed collection closes the pickup item")
        incoming = initial
        incoming.trackLatest = "您的订单已送达，如有疑问您可以联系配送员确认。"
        precondition(incoming.isSigned && !incoming.isTransit && incoming.displayStatus == "已送达",
                     "JD delivered order must not appear in transit")
        incoming.trackLatest = "您的订单已送达菜鸟驿站，请凭码取件"
        precondition(!incoming.isSigned,
                     "Station arrival must not be mistaken for final delivery")
        incoming.trackLatest = "订单已送达收件人"
        precondition(incoming.isSigned, "Recipient delivery should be completed")
        incoming.trackLatest = "快递员正在派送中，预计今日送达"
        precondition(!incoming.isSigned, "Out for delivery is not delivered")
        incoming = initial
        let newest = TrackNode(time: "2026-11-24 13:50:00", text: "运输中，最新位置")
        let older = TrackNode(time: "2026-11-24 07:50:00", text: "运输中，旧位置")
        TrackMerge.apply(to: &incoming, nodes: [newest], summary: newest.text)
        TrackMerge.apply(to: &incoming, nodes: [older, older], summary: older.text)
        precondition(incoming.trackLatest == newest.text && incoming.trackNodes == [newest, older])
        let signed = TrackNode(time: "2026-11-23 09:00:00", text: "已签收")
        TrackMerge.apply(to: &incoming, nodes: [signed], summary: signed.text)
        precondition(!incoming.isSigned, "Historical signature must not override current transit")
        TrackMerge.apply(to: &incoming, nodes: [signed], summary: signed.text, summaryStatus: .signed)
        precondition(incoming.isTransit, "Historical routes must not apply their reported status")

        let codedArrival = TrackNode(time: newest.time, text: newest.text, status: .pending)
        TrackMerge.apply(to: &incoming, nodes: [codedArrival], summary: codedArrival.text)
        precondition(incoming.isPending && incoming.trackNodes == [codedArrival, older, signed],
                     "An existing event should gain its status code without duplicating the timeline")
        TrackMerge.apply(to: &incoming, nodes: [], summary: "已签收", summaryStatus: .signed)
        precondition(incoming.isPending, "A generic signature must preserve a confirmed station arrival")
        let collected = TrackNode(time: "2026-11-24 15:00:00", text: "记录已更新", status: .picked)
        TrackMerge.apply(to: &incoming, nodes: [collected], summary: "已到站")
        precondition(incoming.isDone && incoming.latestPickupConfirmed && incoming.currentTrackingText == collected.text,
                     "A confirmed pickup code must win over an outdated arrival summary")
        let codedRoundTrip = try! JSONDecoder().decode(Parcel.self, from: JSONEncoder().encode(incoming))
        precondition(codedRoundTrip.isDone && codedRoundTrip.trackNodes.first?.status == .picked)

        incoming = initial
        TrackMerge.apply(to: &incoming, nodes: [newest], summary: newest.text)
        TrackMerge.apply(to: &incoming, nodes: [], summary: "已签收", summaryStatus: .signed)
        precondition(incoming.isSigned && !incoming.isDone, "A returned package-level SIGN must update an incomplete route")
        let returned = TrackNode(time: "2026-11-24 18:00:00", text: "记录已更新", status: .returned)
        TrackMerge.apply(to: &incoming, nodes: [returned], summary: returned.text)
        precondition(incoming.isOtherStatus && incoming.trackSummaryStatus == nil,
                     "A newer event must clear the older package-level status")
        TrackMerge.apply(to: &incoming, nodes: [], summary: "已取件", summaryStatus: .picked)
        precondition(incoming.isOtherStatus, "An undated summary must not override a return event")
        incoming = initial
        TrackMerge.apply(to: &incoming, nodes: [codedArrival], summary: "已取件", summaryStatus: .picked)
        precondition(incoming.isDone, "The current pickup status can be newer than the last station event")
        TrackMerge.apply(to: &incoming, nodes: [], summary: "已签收", summaryStatus: .signed)
        precondition(incoming.isDone, "An undated summary must not discard a confirmed pickup")

        incoming = initial
        TrackMerge.apply(to: &incoming, nodes: [], summary: "记录已更新", summaryStatus: .pending)
        precondition(incoming.isPending, "A station handoff code requires no delivery text or pickup code")
        TrackMerge.apply(to: &incoming, nodes: [collected], summary: "待取件", summaryStatus: .pending)
        precondition(incoming.isDone, "A dated pickup event takes precedence over a station summary")
        precondition(TrackingStatus(logisticsLabel: "驿站代签收") == .pending)
        precondition(TrackingStatus(logisticsLabel: "已签收") == .signed)
        precondition(TrackingStatus(logisticsLabel: "已自提") == .picked)
        precondition(TrackingStatus(logisticsLabel: "交易成功") == nil)
        precondition(TrackingStatus(logisticsLabel: "3") == nil, "Do not reuse another provider's numeric code")
        incoming = initial
        incoming.arrivedAt = 42
        incoming.trackLatest = "派送异常，退回寄件人"
        precondition(incoming.hasDeliveryException && !incoming.isPending && incoming.displayStatus == "退回中")
        incoming = initial
        incoming.arrivedAt = 1000
        incoming.pickedAt = 3601000
        precondition(incoming.pickupDuration == nil, "Import time is not a real station arrival")
        let arrival = TrackNode(time: "2026-11-24 10:00:00", text: "已到站")
        incoming.trackNodes = [arrival]
        incoming.pickedAt = (TrackMerge.date(arrival.time)!.timeIntervalSince1970 + 3600) * 1000
        incoming.status = 2
        precondition(incoming.pickupDuration == 3600)
        incoming.status = 1
        incoming.closed = "已取消"
        precondition(!incoming.isPending && !incoming.isTransit && incoming.displayStatus == "已取消")
        incoming = initial
        incoming.trackLatest = "快件已派送成功（14栋代收点）"
        precondition(incoming.isPending && !incoming.isSigned)
        incoming.trackLatest = "您的快件已派送至本人，如有疑问请联系快递员"
        precondition(incoming.isSigned && !incoming.isTransit)
        incoming.trackLatest = "包裹退回中"
        precondition(incoming.displayStatus == "退回中" && !incoming.isTransit)
        incoming = initial
        TrackMerge.apply(to: &incoming, nodes: [newest], summary: newest.text)
        TrackMerge.apply(to: &incoming, nodes: [], summary: "已派送成功（14栋代收点）")
        precondition(incoming.isPending && !incoming.isSigned)
        incoming = initial
        incoming.mailNo = "JT1234567890123"
        incoming.arrivedAt = 42
        incoming.trackLatest = "快件已签收，签收方式【本人】，已由【代收点】送达，如有问题请联系驿站"
        precondition(incoming.isSigned && !incoming.isPending && incoming.displayStatus == "已送达")
        precondition(incoming.carrierDisplayName == "极兔速递")
        incoming.trackLatest = "快件已派送成功（14栋代收点）"
        precondition(incoming.isPending && !incoming.isSigned)
        incoming.trackLatest = "包裹退回中"
        precondition(incoming.isOtherStatus && !incoming.isTransit)
        incoming = initial
        incoming.trackLatest = "派送异常"
        precondition(incoming.isOtherStatus && !incoming.isTransit && !incoming.isPending)
        incoming.trackLatest = "本人签收"
        precondition(incoming.isSigned && !incoming.isDone)
        incoming.closed = "已取消"
        precondition(incoming.isOtherStatus && !incoming.isSigned)
        incoming = initial
        incoming.mailNo = "SF123456789012"
        incoming.codes = ["sf123456789012"]
        precondition(incoming.isTransit)
        TrackMerge.apply(to: &incoming, nodes: [newest], summary: newest.text)
        let oldArrival = TrackNode(time: "2026-11-23 10:00:00", text: "已到站")
        TrackMerge.apply(to: &incoming, nodes: [oldArrival], summary: oldArrival.text)
        precondition(incoming.isTransit && !incoming.isPending)
        incoming.orderId = "jd:12345678"
        incoming.linkedOrderIDs = ["jd:12345678", "taobao:87654321"]
        precondition(incoming.allOrderIDs.count == 2)
        let roundTrip = try! JSONDecoder().decode(Parcel.self, from: JSONEncoder().encode(incoming))
        precondition(roundTrip == incoming)
        precondition(ParcelStatistics.circularMeanMinute([1430, 10]) == 0)
        precondition(ParcelStatistics.circularMeanMinute([0, 720]) == nil)
        precondition(ParcelStatistics.circularMeanMinute([600, 660]) == 630)
        var legacyJSON = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(initial)) as! [String: Any]
        legacyJSON.removeValue(forKey: "linkedOrderIDs")
        legacyJSON.removeValue(forKey: "retainedLocally")
        let decodedLegacy = try! JSONDecoder().decode(Parcel.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        precondition(decodedLegacy.linkedOrderIDs == nil && decodedLegacy.retainedLocally == nil &&
                     decodedLegacy.trackSummaryStatus == nil)
        for (text, expected) in [
            ("驿站代签收", "待取件"),
            ("快递柜签收", "待取件"),
            ("预计到达菜鸟驿站", "运输中"),
            ("已派送至本人", "已送达"),
            ("您已取走", "已取件"),
            ("已取件", "已取件"),
            ("包裹退回中", "退回中"),
            ("派送异常", "物流异常")
        ] {
            var parcel = Parcel()
            parcel.trackLatest = text
            precondition(parcel.displayStatus == expected, "Wrong status: \(text)")
            let groups = [parcel.isPending, parcel.isTransit, parcel.isSigned, parcel.isDone, parcel.isOtherStatus]
            precondition(groups.filter { $0 }.count == 1, "Status groups must be exclusive")
        }
        print("PASS: parcel content, pickup classification, exceptions, durations, statistics, legacy decoding and stale tracking merge")
    }
}
