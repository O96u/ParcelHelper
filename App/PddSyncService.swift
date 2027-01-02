import Foundation
import WebKit

@MainActor extension NativeParcelSync {
    struct PddMobile: Identifiable {
        let id: String
        let masked: String
        let alias: String
        let commonlyUsed: Bool
    }
    static func maskedPddMobile(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.filter(\.isNumber)
        if digits.count == 11, digits.hasPrefix("1") {
            return String(digits.prefix(3)) + "****" + String(digits.suffix(4))
        }
        // The official API sometimes supplies an already-masked mobile.
        if trimmed.contains("*") || trimmed.contains("＊") {
            return String(trimmed.prefix(32))
        }
        return "已绑定手机号"
    }

    static func pddBoundMobiles(accountID: String? = nil) async throws -> [PddMobile] {
        // Read-only account detail endpoint. Binding/unbinding and SMS
        // verification take place exclusively in the official H5 screen.
        let response = try await pddJSON(
            "/api/apoc/express/detail", body: ["entry_source": 17],
            accountID: accountID)
        let result = SyncJSON.dict(response["result"])
        let data = SyncJSON.dict(response["data"])
        let layers = [response, result, data,
                      SyncJSON.dict(result["data"]),
                      SyncJSON.dict(data["data"])]
        let keys = ["new_binding_list", "newBindingList", "binding_list",
                    "bindingList", "mobile_list", "mobileList"]
        var records: [[String: Any]]?
        for layer in layers {
            for key in keys {
                if let list = layer[key] as? [[String: Any]] {
                    records = list
                    break
                }
            }
            if records != nil { break }
        }
        guard let records else {
            throw NativeSyncError.badResponse("拼多多未返回可识别的手机号列表")
        }
        return records.compactMap { record -> PddMobile? in
            let id = SyncJSON.first(record, ["mobile_id", "mobileId", "id"])
            let rawPhone = SyncJSON.first(record, ["mock_mobile", "mobile_des",
                                                   "mobile_desc", "masked_mobile", "mobile"])
            guard !id.isEmpty || !rawPhone.isEmpty else { return nil }
            let status = SyncJSON.first(record, ["commonly_used", "commonlyUsed",
                                                  "is_default", "isDefault"]).lowercased()
            return PddMobile(id: id.isEmpty ? rawPhone : id,
                             masked: maskedPddMobile(rawPhone),
                             alias: SyncJSON.first(record, ["alias", "remark", "note"]),
                             commonlyUsed: status == "true" || status == "1")
        }
    }

    static func pddJSON(_ path: String, body: [String: Any]? = nil, referer: String? = nil, accountID: String? = nil) async throws -> [String: Any] {
        guard PddAccountProtection.webAccessAllowed else {
            throw NativeSyncError.unavailable("拼多多包裹同步已暂停，可在账号授权页开启。")
        }
        let selected = accountID ?? ParcelAccounts.activeID(for: "pdd")
        let generation = ParcelAccounts.syncGeneration(selected)
        let cooldown = ProviderCooldown("pdd", selected)
        try cooldown.check()
        // Pinduoduo serves its H5 on both yangkeduo.com and pinduoduo.net.
        // A newly authorized small account may only have cookies from the
        // latter. Keep cookies strictly within the selected WebKit profile.
        let oldCookies: [HTTPCookie] = backgroundDiscovery ? [] : await WebCookieRequest.cookies(domain: "yangkeduo.com",
                                                         accountID: selected)
        let modernCookies: [HTTPCookie] = backgroundDiscovery ? [] : await WebCookieRequest.cookies(domain: "pinduoduo.net",
                                                            accountID: selected)
        var cookieNames = Set<String>()
        let cookies = (modernCookies + oldCookies).filter {
            cookieNames.insert($0.name).inserted
        }
        var headers: [String: String] = [
            "Referer": referer ?? "https://m.pinduoduo.net/mdkd/package?pr_page_from=scheme",
            "Content-Type": "application/json;charset=UTF-8",
            "Accept": "application/json",
            "User-Agent": "Mozilla/5.0 (iPad; CPU OS 17_5 like Mac OS X) AppleWebKit/605.1.15 Version/17.5 Mobile/15E148 Safari/604.1"
        ]
        if !cookies.isEmpty {
            headers["Cookie"] = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        }
        let token = cookies.first(where: { $0.name == "PDDAccessToken" })?.value ??
                    PddSessionVault.token(for: selected)
        guard !token.isEmpty || !cookies.isEmpty else {
            throw NativeSyncError.noLogin("未找到拼多多有效网页登录会话")
        }
        if !token.isEmpty { headers["AccessToken"] = token }
        let requestBody = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        let url = URL(string: "https://api.pinduoduo.com" + path)!
        let (json, _) = try await WebCookieRequest.request(url, method: body == nil ? "GET" : "POST",
                                                          headers: headers, body: requestBody, cooldown: cooldown)
        let code = SyncJSON.str(json["error_code"])
        if code == "429" { throw cooldown.limit() }
        if code == "40001" { throw NativeSyncError.noLogin("拼多多登录已失效，请重新授权") }
        if code == "54001" { throw NativeSyncError.verify("拼多多要求安全验证，请在官方 App 中完成验证后重试") }
        if !code.isEmpty && code != "0" && code != "1000000" {
            throw NativeSyncError.unavailable(SyncJSON.str(json["error_msg"]).isEmpty ?
                "拼多多接口错误 \(code)" : SyncJSON.str(json["error_msg"]))
        }
        guard generation == ParcelAccounts.syncGeneration(selected), ParcelAccounts.canSync("pdd", accountID: selected),
              PddAccountProtection.webAccessAllowed else { throw CancellationError() }
        if !backgroundDiscovery, !token.isEmpty, token != PddSessionVault.token(for: selected),
           json["success"] as? Bool == true {
            PddSessionVault.save(token, for: selected)
        }
        return json
    }

    static func pddPackages(accountID: String, manual: Bool = false, listOnly: Bool = false) async throws -> [NativeSyncParcel] {
        let json = try await pddJSON("/api/express_trackbox/station/package",
                                     body: ["entry_source": "9", "dynamic_qrcode": false,
                                            "install_token": "", "dp_source": "", "redirect_app": false], accountID: accountID)
        let root = SyncJSON.dict(json["result"])
        let data = SyncJSON.dict(json["data"])
        let inner = SyncJSON.dict(data["result"])
        let lists = [root, data, inner, json].compactMap {
            ($0["combine_list"] ?? $0["combineList"]) as? [[String: Any]]
        }
        guard let groups = lists.first(where: { !$0.isEmpty }) ?? lists.first else {
            throw NativeSyncError.badResponse("拼多多未返回可识别的驿站列表")
        }
        var output: [NativeSyncParcel] = []
        let cursorKey = "native.pdd.stationCursor." + accountID
        func activeItems(_ group: [String: Any]) -> [[String: Any]] {
            let combined = SyncJSON.list(group["combine_track_list"] ?? group["combineTrackList"])
            let rows = combined.isEmpty ? SyncJSON.list(group["list"]) : combined
            return rows.filter { !["1", "2"].contains(SyncJSON.first($0, ["pickup_status", "pickupStatus"])) }
        }
        let candidates = groups.flatMap(activeItems)
        let count = candidates.count
        let limit = listOnly ? 0 : (manual ? 12 : 6)
        var index = 0
        let byOrder = Dictionary(grouping: candidates) { SyncJSON.first($0, ["order_sn", "orderSn"]) }
        let existing = ParcelStore.shared.snapshot.parcels
        let start = max(0, UserDefaults.standard.integer(forKey: cursorKey)) % max(count, 1)
        for group in groups {
            let station = SyncJSON.first(group, ["station_name", "company_name"])
            for item in activeItems(group) {
                try Task.checkCancellation()
                defer { index += 1 }
                var p = NativeSyncParcel(source: "pdd")
                p.accountID = accountID
                let embedded = SyncJSON.dict(item["shipping"] ?? item["shipping_info"] ?? item["shippingInfo"])
                let mailKeys = ["tracking_number", "mail_no", "trackingNumber", "mailNo"]
                let itemMail = Parcel.waybill(SyncJSON.first(item, mailKeys))
                let embeddedMail = Parcel.waybill(SyncJSON.first(embedded, mailKeys))
                let shipping = !itemMail.isEmpty && !embeddedMail.isEmpty && itemMail != embeddedMail ? [:] : embedded
                let params = URLComponents(string: SyncJSON.first(item, ["jump_url", "jumpUrl"]))?.queryItems ?? []
                func field(_ keys: [String]) -> String {
                    for record in [item, shipping] {
                        let value = SyncJSON.first(record, keys)
                        if !value.isEmpty { return value }
                    }
                    return params.first(where: { keys.contains($0.name) })?.value ?? ""
                }
                p.mailNo = Parcel.waybill(field(mailKeys))
                let order = field(["order_sn", "orderSn"])
                let sourceType = field(["source_type", "sourceType"])
                p.title = field(["package_alias_line1", "goods_name", "goodsName"])
                p.company = SyncJSON.first(item, ["ship_name", "shipping_name", "shipping_company",
                                                   "shipping_company_name", "express_company_name"])
                if p.company.isEmpty {
                    p.company = SyncJSON.first(shipping,
                                                ["shipping_name", "shipping_company_name", "name"])
                }
                p.station = station
                p.code = normalizedCode(field(["pick_code", "pickCode", "pickup_code", "pickupCode"]))
                if p.code.isEmpty { p.code = pddPickup(shipping) }
                if p.code.isEmpty { p.code = pddPickup(item) }
                p.arrived = !p.code.isEmpty
                if pddReverse(item) || pddReverse(shipping) { p.orderStatus = "退货物流" }
                let status = pddStatus(item)
                p.latest = status.label
                p.summaryStatus = status.value
                if p.arrived || !order.isEmpty {
                    p.pddStation = PddStationReference(orderSN: order, sourceType: sourceType, hasPickupCode: p.arrived)
                }
                p.tracks = pddNodes(shipping)
                if p.tracks.isEmpty { p.tracks = pddNodes(item) }
                if SyncJSON.isMail(p.mailNo) || (p.mailNo.isEmpty && !order.isEmpty) {
                    // Detailed route is fetched only for a small, bounded batch.
                    if (index + count - start) % max(1, count) < limit {
                        do {
                            let detail = try await pddTrack(p.mailNo, accountID: accountID, orderSN: order, sourceType: sourceType)
                            if !detail.company.isEmpty { p.company = detail.company }
                            if p.mailNo.isEmpty { p.mailNo = detail.mail }
                            if p.code.isEmpty && !detail.code.isEmpty {
                                p.code = detail.code
                                p.arrived = true
                                p.pddStation = PddStationReference(orderSN: order, sourceType: sourceType, hasPickupCode: p.arrived)
                            }
                            p.tracks = TrackMerge.ordered(detail.nodes + p.tracks)
                            if !detail.latest.isEmpty { p.latest = detail.latest }
                            if p.summaryStatus != .picked { p.summaryStatus = detail.status ?? p.summaryStatus }
                            p.eta = detail.eta
                        } catch {
                            // An individual shipment must not abort other packages.
                            ParcelRunLog.record("拼多多", "单件物流查询未完成，保留驿站包裹", level: "警告")
                        }
                    }
                }
                if Parcel.intermediateStage(TrackMerge.latest(p.tracks)?.text ?? p.latest) != nil {
                    p.code = ""
                    p.arrived = false
                    p.pddStation?.hasPickupCode = false
                    if p.summaryStatus == .pending || p.summaryStatus == .signed { p.summaryStatus = nil }
                }
                if p.mailNo.isEmpty, p.arrived, p.orderStatus.isEmpty, !order.isEmpty {
                    guard byOrder[order]?.count == 1 else { continue }
                    let matches = existing.filter { $0.pddOrder(for: accountID) == order }
                    if matches.count == 1, let parcel = matches.first, parcel.isPending,
                       let number = parcel.mailNo, SyncJSON.isMail(number) {
                        p.mailNo = Parcel.waybill(number)
                    } else if !matches.isEmpty {
                        ParcelRunLog.record("拼多多", "驿站码缺少运单且订单不能唯一关联，跳过", level: "警告")
                        continue
                    }
                }
                if p.arrived {
                    let node = TrackMerge.latest(p.tracks)
                    let text = node?.text ?? p.latest
                    if p.summaryStatus == .picked || p.summaryStatus == .delivered ||
                        Parcel.confirmsRecipientPickup(text) || Parcel.confirmsFinalDelivery(text) ||
                        Parcel.confirmsStationSignature(text) || Parcel.isReturn(text) {
                        p.pddStation = nil
                    } else if p.summaryStatus == nil || p.summaryStatus == .signed {
                        p.summaryStatus = .pending
                    }
                }
                output.append(p)
            }
        }
        let coded = output.filter { !$0.code.isEmpty }.count
        ParcelRunLog.record("拼多多", "原生驿站列表 \(count) 件，有码 \(coded) 件")
        if listOnly { return output }
        if count > limit { UserDefaults.standard.set((start + limit) % count, forKey: cursorKey) }
        // Collected parcels may drop out of the station list. Recheck their
        // waybills through the same authorized account and keep the work bounded.
        let seen = Set(output.map { $0.mailNo.uppercased() })
        let missing = ParcelStore.shared.snapshot.parcels.filter { parcel in
            let mail = parcel.mailNo ?? ""
            let accounts = parcel.linkedAccounts ?? []
            let source = parcel.source ?? parcel.srcApp?.id
            let belongs = accounts.contains(accountID) ||
                (accounts.isEmpty && source == "pdd" && accountID == ParcelAccounts.legacyID("pdd"))
            return belongs &&
                (parcel.isPending || parcel.isTransit) && SyncJSON.isMail(mail) && !seen.contains(mail.uppercased())
        }.sorted { $0.uuid < $1.uuid }
        if !missing.isEmpty {
            let key = "native.pdd.missingTrackCursor." + accountID
            let round = UserDefaults.standard.integer(forKey: key)
            let batch = SyncBatch.select(missing, limit: manual ? 8 : 3, round: round) {
                $0.isPending ? 0 : 1
            }
            for parcel in batch {
                try Task.checkCancellation()
                let ref = parcel.pddLookups[accountID]
                guard let mail = parcel.mailNo, let detail = try? await pddTrack(mail, accountID: accountID,
                    orderSN: ref?.orderSN ?? "", sourceType: ref?.sourceType ?? ""),
                      !detail.nodes.isEmpty || detail.status != nil || !detail.code.isEmpty else { continue }
                var row = NativeSyncParcel(source: "pdd")
                row.accountID = accountID
                row.mailNo = mail
                row.company = detail.company
                row.code = detail.code
                row.arrived = !detail.code.isEmpty || detail.status == .pending
                row.latest = detail.latest
                row.summaryStatus = detail.status
                row.tracks = detail.nodes
                output.append(row)
            }
            try Task.checkCancellation()
            UserDefaults.standard.set(SyncBatch.next(round), forKey: key)
        }
        return output
    }

    private static func pddReverse(_ row: [String: Any]) -> Bool {
        let flags = ["is_return_order", "isReturnOrder", "is_return_package", "isReturnPackage", "is_return", "isReturn", "is_return_shipping", "isReturnShipping", "is_reverse", "isReverse"]
        if flags.contains(where: { ["true", "1"].contains(SyncJSON.str(row[$0]).lowercased()) }) { return true }
        let fields = ["shipping_status_desc", "shippingStatusDesc", "status_desc", "statusDesc",
                      "package_status_desc", "packageStatusDesc", "status", "shipping_status",
                      "pickupStatusDesc", "pickup_status_desc", "bizType", "biz_type", "deliveryType", "delivery_type",
                      "shipping_type", "shippingType", "package_type", "packageType", "logistics_type", "logisticsType"]
        let forecast = SyncJSON.dict(row["time_forecast"] ?? row["timeForecast"])
        let route = SyncJSON.list(row["traces"] ?? row["traceList"] ?? row["trace_list"])
        if route.contains(where: { event in
            ShipmentImport.reverseShipment(SyncJSON.first(event, ["info", "description", "desc", "text", "content"]))
        }) { return true }
        return fields.contains { ShipmentImport.reverseShipment(SyncJSON.str(row[$0])) } ||
            ["traceStatusDesc", "trace_status_desc", "orderDetailStatusDesc", "order_detail_status_desc"]
                .contains { ShipmentImport.reverseShipment(SyncJSON.str(forecast[$0])) }
    }

    private static func pddStatus(_ row: [String: Any]) -> (value: TrackingStatus?, label: String) {
        if pddReverse(row) { return (.returned, "退货物流") }
        let fields = ["shipping_status_desc", "status_desc", "package_status_desc", "shippingStatusDesc", "statusDesc", "packageStatusDesc", "status", "shipping_status"]
        for field in fields {
            let label = SyncJSON.str(row[field])
            if Parcel.intermediateStage(label) != nil { return (nil, label) }
            if Parcel.confirmsDropoff(label) { return (.signed, label) }
            if let value = TrackingStatus(logisticsLabel: label) { return (value, label) }
        }
        return (nil, "")
    }

    private static func pddPickup(_ shipping: [String: Any]) -> String {
        guard !pddReverse(shipping) else { return "" }
        let rows = ["traces", "trace_list", "traceList"].lazy.map { SyncJSON.list(shipping[$0]) }
            .first(where: { !$0.isEmpty }) ?? []
        func timestamp(_ row: [String: Any]) -> Date {
            TrackMerge.date(SyncJSON.first(row, ["timestamp", "time", "display_time", "displayTime"])) ?? .distantPast
        }
        let newest = rows.max { timestamp($0) < timestamp($1) } ?? [:]
        let text = SyncJSON.first(newest, ["info", "desc", "content", "description"])
        guard Parcel.intermediateStage(text.isEmpty ? pddStatus(shipping).label : text) == nil else { return "" }
        let state = Parcel.trackingStatus(text, reported: pddStatus(newest).value)
        if let state, state != .pending { return "" }
        if let summary = pddStatus(shipping).value, summary != .pending,
           !(summary == .signed && state == .pending) { return "" }
        if state == nil && ShipmentImport.movingEvidence(text) { return "" }
        let cabinet = SyncJSON.dict(shipping["cabinetData"] ?? shipping["cabinet_data"])
        let mail = Parcel.waybill(SyncJSON.first(shipping, ["tracking_number", "trackingNumber", "mail_no", "mailNo"]))
        for (row, keys) in [(newest, ["pc"]), (cabinet, ["code"]),
                            (shipping, ["pick_code", "pickCode", "pickup_code", "pickupCode"])] {
            let number = Parcel.waybill(SyncJSON.first(row, ["tracking_number", "trackingNumber", "mail_no", "mailNo"]))
            if !number.isEmpty && number != mail { continue }
            for key in keys {
                let value = normalizedCode(SyncJSON.str(row[key]))
                if value.contains(where: { $0.isNumber }) && Parcel.waybill(value) != mail { return value }
            }
        }
        return ""
    }

    private static func pddNodes(_ shipping: [String: Any]) -> [TrackNode] {
        let rows = ["traces", "trace_list", "traceList"].lazy.map { SyncJSON.list(shipping[$0]) }.first(where: { !$0.isEmpty }) ?? []
        return rows.compactMap { o in
            let state = pddStatus(o)
            let description = SyncJSON.first(o, ["info", "desc", "content", "description"])
            let text = description.isEmpty ? state.label : description
            guard !text.isEmpty else { return nil }
            let times = ["timestamp", "time", "display_time", "displayTime"].map { SyncJSON.str(o[$0]) }
            let time = times.first { TrackMerge.date($0) != nil } ?? times.first { !$0.isEmpty } ?? ""
            return TrackNode(time: time, text: text, status: state.value)
        }
    }

    static func pddTrack(_ mail: String, accountID: String? = nil, orderSN: String = "", sourceType: String = "") async throws
        -> (company: String, nodes: [TrackNode], eta: String, latest: String, status: TrackingStatus?, mail: String, code: String) {
        guard var parts = URLComponents(string: "https://api.pinduoduo.com/api/express/shipping/track") else {
            throw NativeSyncError.badResponse("运单接口不可用")
        }
        parts.queryItems = [URLQueryItem(name: "tracking_number", value: mail),
                            URLQueryItem(name: "entry_source", value: "9")]
        // Same request error handling as station API, but query is GET.
        let path = "/api/express/shipping/track?" + (parts.percentEncodedQuery ?? "")
        func shippingData(_ json: [String: Any]) -> [String: Any] {
            for layer in [json, SyncJSON.dict(json["result"]), SyncJSON.dict(json["data"])] {
                let shipping = SyncJSON.dict(layer["shipping"] ?? layer["shipping_info"] ?? layer["shippingInfo"])
                if !shipping.isEmpty {
                    var parcel = shipping
                    if parcel["cabinetData"] == nil && parcel["cabinet_data"] == nil {
                        parcel["cabinetData"] = layer["cabinetData"] ?? layer["cabinet_data"]
                    }
                    return parcel
                }
                if layer["traces"] != nil || layer["traceList"] != nil || layer["trace_list"] != nil { return layer }
            }
            return [:]
        }
        var response: [String: Any]
        if !orderSN.isEmpty {
            var body: [String: Any] = ["order_sn": orderSN, "entry_source": NSNull(), "query_type": 1]
            if let type = Int(sourceType), type != 0 { body["source_type"] = type } else { body["source_type"] = NSNull() }
            do {
                response = try await pddJSON("/api/express/dsd/trackbox/shipping/track", body: body, accountID: accountID)
            } catch let error as NativeSyncError {
                switch error {
                case .noLogin, .verify: throw error
                default: response = [:]
                }
            }
            let shipping = shippingData(response)
            let reportedMail = SyncJSON.first(shipping, ["tracking_number", "mail_no", "trackingNumber", "mailNo"])
            let status = pddStatus(shipping).value
            let hasCode = !pddPickup(shipping).isEmpty
            if mail.isEmpty {
                // An order-only response must explicitly identify both the requested
                // order and its shipment. Never query the fallback with an empty ID.
                let sn = SyncJSON.first(shipping, ["order_sn", "orderSn"])
                guard sn == orderSN, SyncJSON.isMail(reportedMail) else {
                    throw NativeSyncError.badResponse("驿站订单缺少可核对的运单信息")
                }
            } else if Parcel.waybill(reportedMail) != Parcel.waybill(mail) ||
                (pddNodes(shipping).isEmpty && status == nil && !hasCode) {
                try Task.checkCancellation()
                response = try await pddJSON(path, accountID: accountID)
            } else if pddNodes(shipping).isEmpty {
                // Keep a verified order status if the waybill endpoint has no route.
                try Task.checkCancellation()
                do {
                    let fallback = try await pddJSON(path, accountID: accountID)
                    let route = shippingData(fallback)
                    let number = SyncJSON.first(route, ["tracking_number", "mail_no", "trackingNumber", "mailNo"])
                    if (number.isEmpty || number.caseInsensitiveCompare(mail) == .orderedSame),
                       !pddNodes(route).isEmpty {
                        var combined = shipping
                        combined["traces"] = route["traces"] ?? route["trace_list"] ?? route["traceList"]
                        response = ["shipping": combined]
                    }
                } catch let error as NativeSyncError {
                    switch error {
                    case .noLogin, .verify: throw error
                    default: break
                    }
                } catch {
                    try Task.checkCancellation()
                }
            }
        } else {
            response = try await pddJSON(path, accountID: accountID)
        }
        let shipping = shippingData(response)
        let reportedMail = SyncJSON.first(shipping, ["tracking_number", "mail_no", "trackingNumber", "mailNo"])
        guard mail.isEmpty || reportedMail.isEmpty || Parcel.waybill(reportedMail) == Parcel.waybill(mail) else {
            throw NativeSyncError.badResponse("拼多多返回的运单号不匹配")
        }
        var status = pddStatus(shipping)
        let nodes = pddNodes(shipping)
        if let latest = TrackMerge.latest(nodes), (status.value == nil || status.value == .signed),
           Parcel.trackingStatus(latest.text, reported: latest.status) == .pending {
            status = (.pending, latest.text)
        }
        if let top = TrackMerge.latest(nodes), Parcel.intermediateStage(top.text) != nil {
            status = (Parcel.trackingStatus(top.text, reported: top.status, summary: status.value), top.text)
        }
        let code = pddPickup(shipping)
        let forecast = SyncJSON.dict(shipping["time_forecast"])
        let latest = status.label.isEmpty ? (TrackMerge.latest(nodes)?.text ?? "") : status.label
        return (SyncJSON.str(shipping["shipping_name"]), nodes,
                SyncJSON.str(forecast["time_forecast_desc"]), latest, status.value, reportedMail.isEmpty ? mail : reportedMail, code)
    }

}
