import Foundation

enum PickupKeywords {
    static let pendingKey = "native.pickup.pendingKeywords"
    static let pickedKey = "native.pickup.pickedKeywords"

    static func parse(_ raw: String) -> [String] {
        raw.components(separatedBy: CharacterSet(charactersIn: ",，、\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func matches(_ text: String, key: String) -> Bool {
        guard !text.isEmpty, let terms = UserDefaults.standard.stringArray(forKey: key) else { return false }
        return terms.contains(where: text.contains)
    }
}

enum TrackingStatus: String, Codable, Hashable, Sendable {
    case picked, signed, delivered, pending, returned, exception

    init?(logisticsLabel: String) {
        switch logisticsLabel {
        case "已取件", "已自提", "已提货": self = .picked
        case "待取件", "待自提", "待提货", "已到站", "驿站代签收", "快递柜签收": self = .pending
        case "已签收", "已妥投", "已送达": self = .signed
        case "本人签收", "已送达收件人": self = .delivered
        default: return nil
        }
    }
}

enum ShipmentImport {
    // Only provider status fields or the newest event, never product names or past scans.
    static func cancelledWaybill(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if value.range(of: #"^(?:WAYBILL|PACKAGE|LOGISTICS|SHIPMENT|EXPRESS|ORDER)_?CANCEL(?:ED|LED|_SUCCESS)?$"#, options: .regularExpression) != nil { return true }
        if ["取消发货", "已取消揽收", "商家已取消发货", "物流已取消", "已取消该包裹"].contains(value) { return true }
        if ["CANCEL", "CANCELLED", "CANCELED", "ORDER_CANCEL", "ORDER_CANCELLED",
            "ORDER_CANCELED", "WAYBILL_CANCEL", "PACKAGE_CANCEL", "已取消", "已撤销", "已作废",
            "取消成功", "取消寄件", "已取消寄件", "已取消发货"].contains(value) { return true }
        guard value.contains("取消") || value.contains("撤销") || value.contains("作废") else { return false }
        return value.range(of: #"(?:快递单|快递|运单|寄件订单|包裹|物流订单|快件|寄件|发货|揽收|快递订单)(?:已被|已经|已|被)?(?:取消|撤销|作废)(?:成功)?(?:$|[，。！,：:；\s])|^(?:您的?|该|此)?订单已取消|^(?:您|寄件人|发件人|商家|卖家|用户)?已取消(?:该|此|本)?(?:运单|快递单|订单|寄件|发货)"#, options: .regularExpression) != nil
    }

    static func reverseShipment(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["RETURN", "RETURNING", "RETURNED", "RETURN_SHIPPING", "REVERSE",
            "退货", "退件", "退货中", "RETURN_PICKUP", "RETURN_TO_SELLER", "REVERSE_LOGISTICS", "退货待取件", "退货待揽收", "待寄回", "已寄回"].contains(value.uppercased()) { return true }
        if ["退货申请已取消", "退货已取消", "取消退货", "退货物流已取消", "退货取消"].contains(where: value.contains) { return false }
        if ["如需退货", "若需退货", "退货物流保障", "退货运费险", "申请退货", "退货须知"].contains(where: value.contains) { return false }
        if ["等待快递员上门取件", "待快递员取件", "等待快递员揽收", "退货待上门取件", "退货取件中", "退货待取件", "上门取退", "退货寄回"].contains(where: value.contains) { return true }
        return Parcel.isReturn(value) || ["退货物流", "退货运单", "退货快递", "退货包裹", "退货寄件",
            "退货运输中", "退货已发出", "退货已寄出", "退货已签收", "退货成功", "退回卖家",
            "寄回商家", "寄回卖家", "逆向物流", "商家已签收退货"].contains(where: value.contains)
    }

    static func pddCompleted(_ status: String) -> Bool {
        let label = status.trimmingCharacters(in: .whitespacesAndNewlines)
        return finishedOrder(label) || ["已签收", "待评价", "已评价", "等待评价", "待晒单", "交易完成"].contains(label)
    }

    static func finishedOrder(_ status: String) -> Bool {
        let value = status.trimmingCharacters(in: .whitespacesAndNewlines)
        // 确认收货 is also an available action on a shipment in transit.
        return ["交易成功", "已完成", "已确认收货", "已收货", "已取件"].contains(where: value.contains)
            || ["accomplish", "completed"].contains(value.lowercased())
    }

    static func stale(events: [Date?], now: Date = Date()) -> Bool {
        // Only gate initial discovery. Missing dates are not evidence of age.
        guard let last = events.compactMap({ $0 }).max() else { return false }
        return now.timeIntervalSince(last) > 30 * 86400
    }

    static func genericTransit(_ text: String) -> Bool {
        ["运输中", "TRANSIT", "IN_TRANSIT", "TRANSPORT"].contains(
            text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
    }

    static func movingEvidence(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !["未发货", "未揽收", "等待揽收", "待揽收", "暂无物流", "取消", "作废"].contains(where: value.contains) else { return false }
        return Parcel.intermediateStage(value) != nil || ["ACCEPT", "GOT", "TRANSPORT", "TRANSIT", "IN_TRANSIT", "DELIVERING", "DELIVERY", "DISPATCH"].contains(value)
            || ["已揽收", "已揽件", "已收件", "运输中", "派送中", "派件中", "配送中", "已发往", "已到达", "已离开", "正在派送", "已装车", "已发车"].contains(where: value.contains)
    }

    static func cainiaoState(raw: String, label: String, station: Bool,
                             signed: Date?) -> TrackingStatus? {
        if Parcel.confirmsRecipientPickup(label) || label == "已取件" { return .picked }
        if Parcel.intermediateStage(label) != nil { return nil }
        if raw == "SIGN" || Parcel.confirmsPersonalSignature(label) { return .signed }
        if label.contains("待取") || Parcel.isStationArrival(label) { return .pending }
        if raw == "AGENT_SIGN" { return station ? .pending : .signed }
        if signed != nil { return .signed }
        return TrackingStatus(logisticsLabel: label)
    }
}

struct TrackNode: Codable, Hashable, Identifiable, Sendable {
    var time: String
    var text: String
    var status: TrackingStatus? = nil
    var id: String { "\(time)-\(text)" }
}

// One conservative merge policy for platform sync, details and storage.
enum TrackMerge {
    private final class CachedDate: NSObject {
        let value: Date?
        init(_ value: Date?) { self.value = value }
    }
    private static let cache: NSCache<NSString, CachedDate> = {
        let cache = NSCache<NSString, CachedDate>()
        cache.countLimit = 8192
        return cache
    }()
    static func date(_ value: String) -> Date? {
        if let cached = cache.object(forKey: value as NSString) { return cached.value }
        let parsed = parseDate(value)
        cache.setObject(CachedDate(parsed), forKey: value as NSString)
        return parsed
    }
    // Configure once instead of rebuilding formatters for every cold-cache event.
    private static let formatters: [DateFormatter] = [
        "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy/MM/dd HH:mm:ss",
        "yyyy/MM/dd HH:mm", "yyyy-MM-dd", "yyyy/MM/dd", "yyyy.MM.dd"
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = format
        return formatter
    }
    private static func parseDate(_ value: String) -> Date? {
        if let epoch = Double(value), epoch > 1_000_000_000 {
            return Date(timeIntervalSince1970: epoch > 1_000_000_000_000 ? epoch / 1000 : epoch)
        }
        if value.contains("T"), let date = ISO8601DateFormatter().date(from: value) { return date }
        for formatter in formatters {
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }
    static func latest(_ nodes: [TrackNode]) -> TrackNode? {
        guard var best = nodes.first else { return nil }
        var bestDate = date(best.time)
        for node in nodes.dropFirst() {
            guard let candidate = date(node.time) else { continue }
            if bestDate.map({ candidate > $0 }) ?? true {
                best = node
                bestDate = candidate
            }
        }
        return best
    }
    static func ordered(_ nodes: [TrackNode]) -> [TrackNode] {
        var indices: [TrackNode: Int] = [:]
        var unique: [TrackNode] = []
        for node in nodes {
            let key = TrackNode(time: node.time, text: node.text)
            if let index = indices[key] {
                if unique[index].status == nil { unique[index].status = node.status }
            } else {
                indices[key] = unique.count
                unique.append(node)
            }
        }
        let dated = unique.enumerated().map { (offset: $0.offset, element: $0.element, parsed: date($0.element.time)) }
        return dated.sorted { lhs, rhs in
            switch (lhs.parsed, rhs.parsed) {
            case let (a?, b?): return a == b ? lhs.offset < rhs.offset : a > b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }
    static func lockerCode(_ value: String) -> String? {
        let pattern = #"^(?:[A-Za-z0-9]{1,4}区[ \t]*)?[0-9]{1,4}号柜[ \t]*[0-9]{4,8}$"#
        guard value.count <= 24, value.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return value.filter { !$0.isWhitespace }
    }

    private static func pickupStation(_ text: String) -> String? {
        guard let name = text.range(of: #"[^【】\[\]，。,:：\s]{1,28}(?:驿站|代收点|快递柜|自提点|自提柜|快递超市|取件点|村级服务站)"#, options: .regularExpression) else { return nil }
        // “快件已到驿站” and “已到驿站” are descriptions, not station names.
        let value = String(text[name]).replacingOccurrences(
            of: #"^.*(?:已到达|已到|已送达|已放入|已存放至|已暂存至|已派送至|已存入|已进入)"#,
            with: "", options: .regularExpression)
        guard !["驿站", "代收点", "快递柜", "自提点", "自提柜", "快递超市", "取件点", "村级服务站"].contains(value) else { return nil }
        return value
    }

    // Events are ordered newest first. Never borrow a PIN from before a
    // transfer, or from another station on the same waybill.
    static func samePickupLeg(from origin: TrackNode?, through events: [TrackNode]) -> Bool {
        let start = origin.flatMap { date($0.time) }
        let station = origin.flatMap { pickupStation($0.text) }
        for event in events {
            if let start, let stamp = date(event.time), stamp < start { break }
            if Parcel.intermediateStage(event.text) != nil { return false }
            if let station, let name = pickupStation(event.text), name != station { return false }
            if event == origin { break }
        }
        return true
    }

    // Search only the latest uninterrupted pickup leg. An older station may reuse a code.
    static func pickupInRoute(_ nodes: [TrackNode]) -> String? {
        var station: String?
        for node in nodes.prefix(10) {
            let text = node.text
            guard Parcel.intermediateStage(text) == nil, !ShipmentImport.cancelledWaybill(text), !ShipmentImport.reverseShipment(text),
                  !Parcel.confirmsRecipientPickup(text), !Parcel.confirmsFinalDelivery(text),
                  Parcel.trackingStatus(text, reported: node.status) == .pending ||
                    (node.status == nil && text.contains("凭取件码")) else { break }
            if let current = pickupStation(text) {
                if let station, station != current { break }
                station = current
            }
            guard let marker = text.range(of: #"(?:取件码|提货码|取货码|自提码|取件密码|开箱码)(?:为|是)?[：:\s【\[（(]*"#, options: .regularExpression) else { continue }
            let rest = String(text[marker.upperBound...])
            if let range = rest.range(of: #"^(?:[A-Za-z0-9]{1,4}区[ \t]*)?[0-9]{1,4}号柜[ \t]*[0-9]{4,8}(?![A-Za-z0-9_-])"#, options: .regularExpression),
               let code = lockerCode(String(rest[range])) { return code }
            guard let match = rest.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{2,15}(?![A-Za-z0-9_-])"#, options: .regularExpression) else { continue }
            let code = String(rest[match])
            guard code.contains(where: { $0.isNumber }), !code.hasSuffix("-"),
                  !code.allSatisfy({ $0.isNumber }) || code.count <= 8 else { continue }
            return code
        }
        return nil
    }

    static func apply(to parcel: inout Parcel, nodes: [TrackNode], summary: String,
                      summaryStatus: TrackingStatus? = nil, preferIncomingOnTie: Bool = false) {
        // Discard stale pickup data before a later final arrival can reveal it.
        if parcel.inTransfer { parcel.clearPickup() }
        let old = ordered(parcel.trackNodes)
        let incoming = ordered(nodes)
        let oldDate = old.first.flatMap { date($0.time) }
        let newDate = incoming.first.flatMap { date($0.time) }
        let accept: Bool
        let movingScan = incoming.first.map { Parcel.intermediateStage($0.text) != nil } ?? false
        let sameTime = oldDate == newDate && !old.isEmpty && !incoming.isEmpty
        if sameTime, let candidate = incoming.first, movingScan != parcel.inTransfer {
            // At the same timestamp a concrete transfer beats an ambiguous station flag.
            let confirmed = Parcel.confirmsRecipientPickup(candidate.text) ||
                Parcel.confirmsFinalDelivery(candidate.text) || candidate.status == .picked || candidate.status == .delivered
            accept = confirmed || (movingScan && !parcel.isDone && !parcel.isSigned)
        } else if let oldDate {
            accept = newDate.map { $0 > oldDate || (preferIncomingOnTie && $0 == oldDate) } ?? false
        } else {
            accept = old.isEmpty || newDate != nil || (preferIncomingOnTie && !incoming.isEmpty)
        }
        if accept, !parcel.code.isEmpty || !parcel.codes.isEmpty || parcel.arrivedAt != nil,
           !samePickupLeg(from: old.first, through: incoming) {
            parcel.clearPickup()
        }
        parcel.trackNodes = Array(ordered(accept ? incoming + old : old + incoming).prefix(60))
        if accept {
            let latest = incoming.first?.text ?? summary
            if !latest.isEmpty { parcel.trackLatest = latest }
            parcel.trackSummaryStatus = summaryStatus
        } else if parcel.trackLatest?.isEmpty != false {
            parcel.trackLatest = old.first?.text ?? incoming.first?.text
        }
        if !accept, let summaryStatus, parcel.trackSummaryStatus != .picked {
            if let newest = incoming.first {
                if newest.time == old.first?.time && newest.text == old.first?.text {
                    parcel.trackSummaryStatus = summaryStatus
                }
            } else if !parcel.hasDeliveryException {
                parcel.trackSummaryStatus = summaryStatus
            }
        }
        if (oldDate == nil || newDate == nil || accept || newDate == oldDate),
           Parcel.isStationArrival(summary),
           parcel.canUseStationSummary(latest(parcel.trackNodes)) {
            parcel.trackLatest = summary
        }
        if parcel.inTransfer {
            parcel.clearPickup()
            return
        }
        if parcel.displayCode.isEmpty, parcel.isPending,
           let code = pickupInRoute(parcel.trackNodes), code != parcel.mailNo {
            parcel.code = code
            if !parcel.codes.contains(code) { parcel.codes = Array(([code] + parcel.codes).prefix(3)) }
        }
    }
}

// A station order is a lookup hint for one authorized account only.
// It is not proof that the account placed the shopping order.
struct PddStationReference: Codable, Hashable, Sendable {
    var orderSN: String
    var sourceType: String
    var hasPickupCode: Bool = true
}

struct Parcel: Codable, Identifiable, Hashable {
    var uuid: String = UUID().uuidString
    var code: String = ""
    var codes: [String] = []
    var companyName: Int = 0
    var address: String = ""
    var phone: String = ""
    var notes: String = ""
    var status: Int = 1
    var type: String = "delivery"
    var codeTime: String = ""
    var smsContent: String = ""
    var courierStationName: String = ""
    var courierStationUuid: String = ""
    var createdAt: Double = Date().timeIntervalSince1970 * 1000
    var mailNo: String? = nil
    var shipperCode: String? = nil
    var trackCompany: String? = nil
    var trackLatest: String? = nil
    var trackSummaryStatus: TrackingStatus? = nil
    var trackNodes: [TrackNode] = []
    var trackUpdatedAt: Double? = nil
    var source: String? = nil
    // A shipment may be visible to more than one authorized platform account.
    // Optional for compatibility with snapshots saved by older versions.
    var pddStations: [String: PddStationReference]? = nil
    var linkedAccounts: [String]? = nil
    var receiverCity: String? = nil
    var receiverAddress: String? = nil
    var receiverName: String? = nil
    var receiverPhone: String? = nil
    var orderId: String? = nil
    var linkedOrderIDs: [String]? = nil
    var retainedLocally: Bool? = nil
    var allOrderIDs: [String] {
        Array(Set((linkedOrderIDs ?? []) + [orderId ?? ""]).subtracting([""])).sorted()
    }
    static func waybill(_ value: String) -> String {
        let normalized = value.utf8.allSatisfy { $0 < 128 } ? value :
            (value.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? value)
        return normalized.filter { !$0.isWhitespace }.uppercased()
    }

    var hasPddOrder: Bool { allOrderIDs.contains { $0.hasPrefix("pdd:") } }
    func pddOrder(for account: String) -> String? {
        let prefix = account == "legacy:pdd" ? "pdd:" : "pdd:" + account + ":"
        let matches = allOrderIDs.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
            .filter { !$0.isEmpty && !$0.contains(":") }
        return matches.count == 1 ? matches.first : nil
    }
    var trackingAccountIDs: [String] {
        let accounts = linkedAccounts ?? []
        let owners = accounts.filter { pddOrder(for: $0) != nil }
        return owners + accounts.filter { !owners.contains($0) }
    }
    var pddLookups: [String: PddStationReference] {
        var result: [String: PddStationReference] = [:]
        for id in trackingAccountIDs {
            if let order = pddOrder(for: id) {
                let station = pddStations?[id]
                result[id] = PddStationReference(orderSN: order,
                    sourceType: station?.orderSN == order ? (station?.sourceType ?? "") : "")
            } else if let station = pddStations?[id] { result[id] = station }
        }
        return result
    }
    mutating func addStationReference(_ reference: PddStationReference, account: String) {
        guard !account.isEmpty else { return }
        var refs = pddStations ?? [:]
        refs[account] = reference
        pddStations = refs
    }
    var pickedByUser: Bool = false
    var eta: String? = nil
    var etaAt: Double? = nil
    var pickedAt: Double? = nil
    var userTitle: String? = nil
    var itemTitle: String? = nil
    var srcApp: SourceApp? = nil
    var arrivedAt: Double? = nil
    var closed: String? = nil
    var id: String { uuid }
    /// Compare all persisted parcel content, not a manually maintained subset
    /// of fields. The last-fetch timestamp alone is not a user-visible update.
    func hasSyncedContentChange(comparedTo previous: Parcel?) -> Bool {
        guard var previous else { return true }
        var updated = self
        updated.trackUpdatedAt = nil
        previous.trackUpdatedAt = nil
        return updated != previous
    }
    var title: String { [userTitle, itemTitle, trackCompany].compactMap { $0 }.first(where: { !$0.isEmpty }) ?? "快递包裹" }
    /// Confirm a recipient's completed collection, not a station's signature
    /// or a courier's pickup. The word order matters: delivery services use
    /// both "取件完成" and "完成取件" (e.g. 菜鸟驿站完成取件).
    static func confirmsRecipientPickup(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if text.trimmingCharacters(in: .whitespacesAndNewlines) == "已取件" { return true }
        let exclusions = ["快递员已取件", "快递员完成取件", "揽收取件",
                          "商家已取件", "商家完成取件", "驿站代签收",
                          "代为签收", "待取件", "请取件", "未取件",
                          "未完成取件", "尚未完成取件", "取件未完成",
                          "取件失败", "未成功取件", "取件取消"]
        guard !exclusions.contains(where: text.contains) else { return false }
        let terms = ["您已取件", "您已取走", "用户已取", "用户取件成功",
                     "取件成功", "取件完成", "完成取件", "已取走",
                     "包裹已取走", "已被取走", "已领取", "已被领取",
                     "收件人已取", "收件人取件", "已从驿站取出",
                     "已从代收点取出", "已从快递柜取出", "已从自提点取出",
                     "快件已取出签收", "包裹已取出签收", "取出并签收"]
        return terms.contains(where: text.contains) ||
            (!isReturn(text) && !["尚未领取", "未领取", "待领取", "请领取", "未取走", "未取出"].contains(where: text.contains) &&
             PickupKeywords.matches(text, key: PickupKeywords.pickedKey))
    }

    /// Prefer the most recent real tracking event to the platform's summary.
    /// This also corrects the status of parcels stored before an app update.
    var latestPickupConfirmed: Bool { currentTrackingStatus == .picked }

    var currentTrackingText: String { trackingText(for: TrackMerge.latest(trackNodes)) }

    private func trackingText(for node: TrackNode?) -> String {
        if let node, Self.intermediateStage(node.text) != nil { return node.text }
        if let summary = trackLatest, Self.isStationArrival(summary), canUseStationSummary(node) {
            return summary
        }
        return node?.text ?? trackLatest ?? ""
    }

    fileprivate func canUseStationSummary(_ node: TrackNode?) -> Bool {
        if let status = node?.status, status != .signed && status != .pending { return false }
        let text = node?.text ?? ""
        return Self.intermediateStage(text) == nil && !Self.confirmsStationSignature(text) && !Self.confirmsFinalDelivery(text) &&
            !Self.confirmsRecipientPickup(text) && !Self.isReturn(text)
    }

    // Rotate within each group so failed lookups cannot monopolize a short foreground session.
    static func prioritizedRoutes(_ parcels: [Parcel], lastAttempt: (Parcel) -> Double) -> [Parcel] {
        parcels.filter { $0.isTransit || $0.isPending }.sorted { a, b in
            if a.isTransit != b.isTransit { return a.isTransit }
            let first = lastAttempt(a), second = lastAttempt(b)
            if first != second { return first < second }
            return (a.trackUpdatedAt ?? 0) < (b.trackUpdatedAt ?? 0)
        }
    }

    func needsRouteRefresh(at now: Date = Date()) -> Bool {
        guard isTransit || isPending else { return false }
        guard let updated = trackUpdatedAt else { return true }
        let age = now.timeIntervalSince1970 - updated / 1000
        return age < 0 || age >= 15 * 60
    }

    var currentTrackingStatus: TrackingStatus? {
        let node = TrackMerge.latest(trackNodes)
        let text = trackingText(for: node)
        let status = Self.trackingStatus(text, reported: node?.status, summary: trackSummaryStatus)
        // A courier's generic signature can refer to the station, not the recipient.
        if status == .signed, pddStations?.values.contains(where: { $0.hasPickupCode }) == true, !code.isEmpty, code != mailNo,
           !Self.confirmsStationSignature(text), !Self.confirmsFinalDelivery(text),
           !Self.confirmsRecipientPickup(text) { return .pending }
        return status
    }
    var isDone: Bool { lifecycle == .picked }
    /// Some JD doorstep deliveries say "您的订单已送达" without "已签收".
    /// Arrival at a pickup location is not confirmation of recipient delivery.
    static func confirmsDropoff(_ text: String) -> Bool {
        guard text.contains("签收"), text.contains("由") else { return false }
        let value = text.filter { !$0.isWhitespace }
        guard !isReturn(value),
              !["未签收", "待签收", "签收失败", "拒收", "待取件", "请取件", "驿站", "快递柜", "代收点", "暂存", "自提点", "如需", "预计"].contains(where: value.contains) else { return false }
        return value.range(of: #"已由[【（(]?(?:门口|家门口|家人|家属|指定地点|指定位置)[】）)]?(?:代为|代)?签收"#, options: .regularExpression) != nil
    }

    static func confirmsFinalDelivery(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        // A station can deliver to the recipient; explicit signature method
        // is stronger than merely mentioning a station in the same sentence.
        if confirmsPersonalSignature(text) || confirmsDropoff(text) { return true }
        let station = ["驿站", "代收点", "快递柜", "自提柜", "自提点", "分拨中心",
                       "转运中心", "集散中心", "网点", "派送中", "正在派送",
                       "待取件", "请取件", "暂存", "代签收", "未送达", "未签收"]
        guard !station.contains(where: text.contains) else { return false }
        return ["您的订单已送达", "订单已送达", "已送达收件人",
                "已送达客户", "已送达本人", "已派送至本人", "已派送至收件人",
                 "已投递给本人", "已交付收件人"].contains(where: text.contains)
    }
    // The courier marked this package delivered, not necessarily picked up
    // personally. Do not conflate signature and user's pickup.
    private static func signedText(_ text: String) -> Bool {
        let excluded = ["待签收", "等待签收", "签收中", "未签收", "代签收",
                        "代为签收", "驿站签收", "网点签收", "快递柜签收", "暂存签收"]
        let signed = ["已签收", "已送达签收", "签收成功", "已妥投", "本人签收",
                      "收件人签收", "已完成签收", "已送达收件人"]
        if Self.confirmsPersonalSignature(text) { return !Self.isReturn(text) }
        return !Self.isStationArrival(text) && !Self.isReturn(text) &&
            !excluded.contains(where: text.contains) &&
            (text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "SIGN" ||
             signed.contains(where: text.contains) ||
             Self.confirmsFinalDelivery(text))
    }
    static func isReturn(_ text: String) -> Bool {
        ["包裹退回中", "快件退回中", "退回中", "退件中", "退回寄件人", "退回发件人", "退回商家", "已退回", "退回成功"].contains(where: text.contains)
    }
    static func confirmsPersonalSignature(_ text: String) -> Bool {
        let value = text.replacingOccurrences(of: " ", with: "")
        guard !["未签收", "待签收", "等待签收", "签收失败", "签收方式非本人"].contains(where: value.contains) else { return false }
        return ["签收方式【本人】", "签收方式[本人]", "签收方式：本人", "签收方式:本人", "签收方式为本人", "已由本人签收", "已派送至本人", "已派送至收件人"].contains(where: value.contains)
    }
    // A station name can survive in the final signature event. A generic
    // station handoff or an instruction to collect is not sufficient.
    static func confirmsStationSignature(_ text: String) -> Bool {
        guard text.contains("已签收") else { return false }
        let value = text.replacingOccurrences(of: " ", with: "")
        let codeSigned = value.contains("已签收签收人凭取货码签收") ||
            value.contains("已签收签收人凭取件码签收")
        let delivered = value.contains("包裹已签收") &&
            (value.contains("已经妥投") || value.contains("已妥投"))
        guard codeSigned || delivered else { return false }
        return !["代签收", "代为签收", "驿站已签收", "待取件", "待领取", "请取件",
                 "请凭", "请及时领取", "尚未领取", "未取件", "签收失败", "未妥投", "拒收", "物流异常", "派送异常", "配送异常"]
            .contains(where: value.contains) && !isReturn(value)
    }
    // A transfer scan is not a customer pickup, even if a provider has
    // preallocated a code or marked the intermediate warehouse as signed.
    enum ShippingStage: String {
        case preparing = "待发货", collected = "已揽收", moving = "运输中", dispatch = "派送中"
    }

    static func intermediateStage(_ text: String) -> ShippingStage? {
        guard !text.isEmpty else { return nil }
        let sorting = ["中转仓", "转运仓", "运转中心", "进村仓", "入村仓", "村级中转", "分拨中心", "转运中心", "中转中心", "集散中心",
                       "仓库正在验收", "仓库验收中", "等待分拣", "正在分拣", "分拣中",
                       "分拣完成后", "待送货进村", "待送货入村", "将为您送货进村", "将为您送货入村"]
        let dispatch = ["派送中", "正在派送", "开始派送", "派件中", "正在投递",
                        "正在配送", "正在派件", "送货进村中", "送货入村中", "正在送货进村",
                        "正在送货入村", "二次派送中", "重新派送中"]
        let outbound = dispatch.contains(where: text.contains) ||
            (text.contains("配送中") && !text.contains("配送中心"))
        let transfer = sorting.contains(where: text.contains)
        let departed = ["已离开", "已发往", "已发车", "已装车", "已从驿站发出", "转运中", "重新运输"].contains(where: text.contains)
        guard transfer || outbound || departed else { return nil }
        if confirmsRecipientPickup(text) || confirmsFinalDelivery(text) || isReturn(text) ||
           ["本人签收", "收件人签收", "拒收", "配送异常", "派送异常", "物流异常"].contains(where: text.contains) { return nil }
        // A final stop can mention the warehouse it came from.
        if !text.contains("验收中") && !text.contains("分拣完成后"),
           ["请取件", "请凭", "待取件", "已入柜"].contains(where: text.contains),
           text.range(of: #"已(?:送达|到达|放入|存入)[^，。]{0,28}(?:驿站|快递柜|自提点|代收点|取件点|村服务站)"#, options: .regularExpression) != nil {
            return nil
        }
        if outbound && !text.contains("分拣完成后") && !text.contains("验收中") { return .dispatch }
        return .moving
    }

    var shippingStage: ShippingStage {
        let text = currentTrackingText
        if let stage = Self.intermediateStage(text) { return stage }
        if ["已揽收", "已揽件", "已收寄", "揽收成功"].contains(where: text.contains) { return .collected }
        if ["待发货", "等待发货", "正在打包", "仓库处理", "正在备货", "待出库"].contains(where: text.contains) {
            return .preparing
        }
        return .moving
    }

    var inTransfer: Bool {
        Self.intermediateStage(TrackMerge.latest(trackNodes)?.text ?? trackLatest ?? "") != nil
    }

    mutating func clearPickup() {
        arrivedAt = nil
        code = ""
        codes = []
        if trackSummaryStatus == .pending || trackSummaryStatus == .signed { trackSummaryStatus = nil }
        if let refs = pddStations {
            for key in refs.keys { pddStations?[key]?.hasPickupCode = false }
        }
    }

    static func isStationArrival(_ text: String) -> Bool {
        if intermediateStage(text) != nil { return false }
        if confirmsStationSignature(text) { return false }
        let station = ["驿站", "代收点", "快递柜", "自提点", "自提柜", "取件点", "村服务站", "村级服务站"]
        let handoff = ["已派送至", "派送成功", "已签收", "代签收", "代为签收", "驿站签收", "快递柜签收", "已送达", "已到达", "已放入", "已存放", "已入库", "已暂存", "已代收", "待取件", "请取件", "送达代收点"]
        return !isReturn(text) && !confirmsRecipientPickup(text) && !confirmsPersonalSignature(text) &&
            !["正在派送", "派送途中", "即将送达", "将送达", "预计送达", "预计到达", "即将到达", "尚未到达", "尚未入库"].contains(where: text.contains) &&
            (["待取件", "已到站", "待自提", "待领取", "已入柜"].contains(where: text.contains) ||
             (station.contains(where: text.contains) && handoff.contains(where: text.contains)) ||
             PickupKeywords.matches(text, key: PickupKeywords.pendingKey))
    }
    static func trackingStatus(_ text: String, reported: TrackingStatus? = nil,
                               summary: TrackingStatus? = nil) -> TrackingStatus? {
        if intermediateStage(text) != nil {
            // Explicit terminal events still win over a route description.
            for case let terminal? in [reported, summary] {
                if terminal != .pending && terminal != .signed { return terminal }
            }
            return nil
        }
        let status: TrackingStatus?
        switch summary {
        case .signed: status = reported ?? summary
        case .pending: status = reported == .signed ? summary : reported
        default: status = summary ?? reported
        }
        // A generic signature code can include station handoffs. Use the
        // event details to distinguish them when no specific code is present.
        if let status, status != .signed {
            if status == .pending && confirmsDropoff(text) { return .signed }
            if status == .pending && confirmsStationSignature(text) { return .signed }
            return status
        }
        if isReturn(text) { return .returned }
        if confirmsDropoff(text) { return .signed }
        if ["拒收", "配送异常", "派送异常", "物流异常"].contains(where: text.contains) {
            return .exception
        }
        if confirmsRecipientPickup(text) { return .picked }
        if confirmsStationSignature(text) { return .signed }
        if isStationArrival(text) { return .pending }
        if confirmsFinalDelivery(text), signedText(text) { return .delivered }
        return status ?? summary ?? (signedText(text) ? .signed : nil)
    }

    enum Lifecycle { case picked, signed, pending, transit, returned, exception, closed, unknown }
    var lifecycle: Lifecycle {
        if pickedByUser || status == 2 { return .picked }
        if let closed, !closed.isEmpty { return .closed }
        switch currentTrackingStatus {
        case .picked: return .picked
        case .signed, .delivered: return .signed
        case .pending: return .pending
        case .returned: return .returned
        case .exception: return .exception
        case nil: break
        }
        if inTransfer { return .transit }
        if arrivedAt != nil { return .pending }
        // A standalone SMS or manual record may consist solely of a code.
        if (mailNo ?? "").isEmpty || (source == nil && srcApp == nil && trackNodes.isEmpty && trackLatest == nil) {
            if ([code] + codes).contains(where: {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                $0.caseInsensitiveCompare(mailNo ?? "") != .orderedSame
            }) { return .pending }
        }
        // Older snapshots could contain a waybill with no evidence of movement.
        // Keep it available for a later refresh without inflating transit totals.
        if (source ?? srcApp?.id) == "cainiao", trackNodes.isEmpty,
           !ShipmentImport.movingEvidence(trackLatest ?? "") { return .unknown }
        return .transit
    }
    enum ListGroup: Int { case transit = 1, pending, completed, other }
    var listGroup: ListGroup {
        switch lifecycle {
        case .transit: return .transit
        case .pending: return .pending
        case .picked, .signed: return .completed
        case .closed, .returned, .exception, .unknown: return .other
        }
    }
    var isSigned: Bool { lifecycle == .signed }
    var hasDeliveryException: Bool { lifecycle == .returned || lifecycle == .exception }
    var displayStatus: String {
        switch lifecycle {
        case .picked: return "已取件"
        case .unknown: return "暂无物流"
        case .closed: return closed ?? "已关闭"
        case .returned: return "退回中"
        case .exception: return "物流异常"
        case .signed: return currentTrackingStatus == .delivered ? "已送达" : "已签收"
        case .pending: return "待取件"
        case .transit: return shippingStage.rawValue
        }
    }
    var isPending: Bool { lifecycle == .pending }
    var isTransit: Bool { lifecycle == .transit }
    var isOtherStatus: Bool {
        switch lifecycle {
        case .closed, .returned, .exception, .unknown: return true
        default: return false
        }
    }
    var carrierDisplayName: String {
        if let name = trackCompany?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty && !["其他快递", "快递包裹", "未知", "未知快递"].contains(name) { return name }
        let mail = (mailNo ?? "").uppercased()
        if mail.range(of: #"^JT\d{10,}$"#, options: .regularExpression) != nil { return "极兔速递" }
        if mail.range(of: #"^SF\d{10,}$"#, options: .regularExpression) != nil { return "顺丰速运" }
        if mail.range(of: #"^[A-Z]{2}\d{9}CN$"#, options: .regularExpression) != nil { return "EMS" }
        return "快递包裹"
    }
    // Routes may be unordered. Classify each dated event once and keep
    // possible endpoints until the earliest collection is known.
    fileprivate struct EventKind {
        let collection: Bool
        let status: TrackingStatus?
    }
    fileprivate func routeTiming(using kinds: inout [TrackNode: EventKind]) -> (arrival: Date?, shipping: TimeInterval?) {
        var start: Date?, arrival: Date?
        var ends: [Date] = []
        for node in trackNodes {
            guard let date = TrackMerge.date(node.time) else { continue }
            // The same carrier wording often appears in many shipments.
            // Classifications depend on text and reported state, not time.
            let key = TrackNode(time: "", text: node.text, status: node.status)
            let kind: EventKind
            if let cached = kinds[key] {
                kind = cached
            } else {
                kind = EventKind(collection: ["已揽收", "揽收成功", "已收寄"].contains(where: node.text.contains),
                                 status: Self.trackingStatus(node.text, reported: node.status))
                if kinds.count < 1024 { kinds[key] = kind }
            }
            if kind.collection { start = min(start ?? date, date) }
            switch kind.status {
            case .pending:
                arrival = min(arrival ?? date, date)
                ends.append(date)
            case .picked, .signed, .delivered: ends.append(date)
            default: break
            }
        }
        guard let start, let end = ends.lazy.filter({ $0 >= start }).min() else { return (arrival, nil) }
        return (arrival, end.timeIntervalSince(start))
    }
    private var routeTiming: (arrival: Date?, shipping: TimeInterval?) {
        var kinds: [TrackNode: EventKind] = [:]
        return routeTiming(using: &kinds)
    }
    var firstStationArrival: Date? { routeTiming.arrival }
    var pickupDuration: TimeInterval? {
        guard isDone, let pickedAt, let arrival = firstStationArrival,
              pickedAt / 1000 >= arrival.timeIntervalSince1970 else { return nil }
        return pickedAt / 1000 - arrival.timeIntervalSince1970
    }
    var shippingDuration: TimeInterval? { isOtherStatus ? nil : routeTiming.shipping }
    var stationText: String { !courierStationName.isEmpty ? courierStationName : (!address.isEmpty ? address : "其他驿站") }
    var displayCode: String { !code.isEmpty && code != mailNo && isPending ? code : "" }
}
enum ParcelStatistics {
    struct Report: Sendable {
        var total = 0, signed = 0, pending = 0, inTransit = 0, picked = 0
        var months: [(String, Int)] = []
        var monthCount: Int { months.last?.1 ?? 0 }
        var ranking: [(String, Int)] = []
        var shipping = DurationSummary(), pickup = DurationSummary()
        var arrivalCount = 0
        var averageArrivalMinute: Int?
    }

    struct DurationSummary: Sendable {
        var count = 0
        var seconds: TimeInterval = 0
        mutating func add(_ duration: TimeInterval) {
            count += 1
            seconds += duration
        }
    }

    // Nonisolated async work runs on the cooperative executor. The view's
    // task owns cancellation, so obsolete reports stop on range/data changes.
    nonisolated static func report(parcels: [Parcel], stations: [Station], range: String,
                                   now: Date = Date(), calendar: Calendar = .current) async throws -> Report {
        let start: Date?
        switch range {
        case "month": start = calendar.dateInterval(of: .month, for: now)?.start
        case "quarter": start = calendar.date(byAdding: .month, value: -3, to: now)
        case "year": start = calendar.dateInterval(of: .year, for: now)?.start
        default: start = nil
        }
        let lower = start ?? .distantPast
        var clock = Calendar(identifier: .gregorian)
        clock.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        let names = Dictionary(stations.map { ($0.id, $0.courierStationName) },
                               uniquingKeysWith: { first, _ in first })
        var counts: [String: Int] = [:]
        var samples: [Int] = []
        // Scope this cache to one report so custom keywords never go stale.
        var kinds: [TrackNode: Parcel.EventKind] = [:]
        var result = Report()
        let monthStarts = (0..<5).reversed().compactMap { offset -> Date? in
            guard let date = calendar.date(byAdding: .month, value: -offset, to: now) else { return nil }
            return calendar.dateInterval(of: .month, for: date)?.start
        }
        result.months = monthStarts.map { ("\(calendar.component(.month, from: $0))月", 0) }
        for parcel in parcels where parcel.type == "delivery" {
            try Task.checkCancellation()
            let state = parcel.lifecycle
            let included = parcel.createdAt >= lower.timeIntervalSince1970 * 1000
            if included {
                result.total += 1
                switch state {
                case .picked: result.picked += 1
                case .signed: result.signed += 1
                case .pending: result.pending += 1
                case .transit: result.inTransit += 1
                default: break
                }
            }
            switch state {
            case .closed, .returned, .exception, .unknown: continue
            default: break
            }
            let timing = parcel.routeTiming(using: &kinds)
            if included, let duration = timing.shipping { result.shipping.add(duration) }
            if let arrival = timing.arrival, arrival >= lower, arrival <= now {
                let parts = clock.dateComponents([.hour, .minute], from: arrival)
                if let hour = parts.hour, let minute = parts.minute { samples.append(hour * 60 + minute) }
            }
            // Pickups and arrivals use event dates even for older orders.
            guard state == .picked, let timestamp = parcel.pickedAt else { continue }
            let date = Date(timeIntervalSince1970: timestamp / 1000)
            guard date >= lower, date <= now else { continue }
            if let arrival = timing.arrival, date >= arrival { result.pickup.add(date.timeIntervalSince(arrival)) }
            if let i = monthStarts.lastIndex(where: { $0 <= date }) { result.months[i].1 += 1 }
            if parcel.stationText != "其他驿站" || !parcel.courierStationUuid.isEmpty {
                counts[names[parcel.courierStationUuid] ?? parcel.stationText, default: 0] += 1
            }
        }
        result.ranking = counts.sorted { a, b in
            a.value == b.value ? a.key < b.key : a.value > b.value
        }.prefix(3).map { ($0.key, $0.value) }
        result.arrivalCount = samples.count
        result.averageArrivalMinute = circularMeanMinute(samples)
        return result
    }

    static func circularMeanMinute(_ values: [Int]) -> Int? {
        let valid = values.filter { (0..<1440).contains($0) }
        guard !valid.isEmpty else { return nil }
        let angles = valid.map { Double($0) * 2 * Double.pi / 1440 }
        let x = angles.reduce(0.0) { $0 + cos($1) } / Double(valid.count)
        let y = angles.reduce(0.0) { $0 + sin($1) } / Double(valid.count)
        guard hypot(x, y) > 0.01 else { return nil }
        let angle = atan2(y, x)
        return (Int((angle * 1440 / (2 * Double.pi)).rounded()) + 1440) % 1440
    }
}
struct SourceApp: Codable, Hashable { var id: String?; var name: String? }
struct Station: Codable, Identifiable, Hashable {
    var courierStationUuid: String = UUID().uuidString
    var courierStationName: String = ""
    var phone: String = ""
    var address: String = ""
    var businessHours: String = ""
    var notes: String = ""
    var keywords: [String] = []
    var phones: [String] = []
    var id: String { courierStationUuid }
}
struct Preferences: Codable {
    var reminderEnabled = true
    var reminderAfterHours = 24
    var appearanceMode = "system"
    var simpleMode = false
    var liveActivityEnabled = true
    var widgetShowTransit = true
    var nickName = "包裹助手"
    var kdBusinessID = ""
    var kdAPIKey = ""
}
struct Snapshot: Codable {
    var parcels: [Parcel] = []
    var stations: [Station] = []
    var preferences = Preferences()
    var updatedAt = Date()
}

enum StationMatcher {
    static func match(_ stations: [Station], text: String) -> Station? {
        var best: (Station, Int)?
        for s in stations {
            var score = 0
            for raw in s.keywords where raw.count >= 2 && text.contains(raw) { score = max(score, 100 + raw.count) }
            if s.courierStationName.count >= 2 && text.contains(s.courierStationName) { score = max(score, 50 + s.courierStationName.count) }
            if s.address.count >= 4 && text.contains(s.address) { score = max(score, 20 + s.address.count) }
            if score > (best?.1 ?? 0) { best = (s, score) }
        }
        return best?.0
    }
}

// Reserve a slot per nonempty class before filling the remaining slots in priority order.
// Rotating inside each class avoids starving new orders behind a full active queue.
enum SyncBatch {
    static func select<T>(_ items: [T], limit: Int, round: Int, rank: (T) -> Int) -> [T] {
        guard limit > 0, !items.isEmpty else { return [] }
        let groups = Dictionary(grouping: items, by: rank)
        let keys = groups.keys.sorted()
        let turn = max(0, round)
        if keys.count > limit {
            return (0..<limit).map { i in
                let group = groups[keys[(turn % keys.count + i) % keys.count]]!
                return group[(turn / keys.count) % group.count]
            }
        }
        var spare = limit - keys.count
        var result: [T] = []
        for key in keys {
            guard let group = groups[key] else { continue }
            let size = min(group.count, spare + 1)
            spare -= size - 1
            let start = (turn % group.count) * size % group.count
            for i in 0..<size { result.append(group[(start + i) % group.count]) }
        }
        return result
    }

    static func next(_ round: Int) -> Int {
        round < 0 || round == Int.max ? 0 : round + 1
    }
}

enum AccountQueryState: String {
    case waiting = "已登录，尚未验证查询"
    case verified = "最近一次查询成功"
    case partial = "查询未完成，已保留有效结果"
    case limited = "平台限制访问，请稍后再试"
    case challenge = "需要完成平台安全验证"
    case expired = "登录已失效，请重新登录"
    case unavailable = "查询暂不可用，已保留登录信息"

    static func web(failure: String?, captured: Bool) -> Self {
        guard let failure else { return .verified }
        if failure.contains("平台限制访问") { return .limited }
        if ["需要安全验证", "要求官方安全验证", "完成平台安全验证", "需要官方安全验证"].contains(where: failure.contains) { return .challenge }
        if ["会话已失效", "登录已过期", "需要重新登录", "请先登录"].contains(where: failure.contains) { return .expired }
        return captured ? .partial : .unavailable
    }

    static func key(_ platform: String, _ account: String) -> String {
        "native.query.state." + platform + "." + account
    }

    func save(_ platform: String, _ account: String) {
        UserDefaults.standard.set(rawValue, forKey: Self.key(platform, account))
    }
}
