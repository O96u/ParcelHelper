import Foundation
import WebKit
import CryptoKit

@MainActor extension NativeParcelSync {
    static func mtop(_ api: String, data: [String: Any], accountID: String? = nil) async throws -> [String: Any] {
        let params = try JSONSerialization.data(withJSONObject: data, options: [.sortedKeys])
        guard let json = String(data: params, encoding: .utf8) else {
            throw NativeSyncError.badResponse("请求参数编码失败")
        }
        let selected = accountID ?? ParcelAccounts.activeID(for: "taobao")
        let generation = ParcelAccounts.syncGeneration(selected)
        let cooldown = ProviderCooldown("cainiao", selected)
        try cooldown.check()
        let gateway = URL(string: "https://h5api.m.taobao.com/h5/\(api.lowercased())/1.0/")!
        let traceIdentity = api.lowercased() == "mtop.cainiao.nbpickup.identitycode.get"
        func trace(_ event: String, level: String = "信息") {
            if traceIdentity { ParcelRunLog.record("菜鸟身份码", event, level: level) }
        }
        var cookies = await WebCookieRequest.mtopCookies(for: gateway, accountID: selected)
        if traceIdentity {
            let all = await WebCookieRequest.cookies(domain: "taobao.com", accountID: selected)
            let hasLogin = all.contains { ["unb", "tracknick"].contains($0.name) && !$0.value.isEmpty }
            trace("MTOP 会话：\(selected.hasPrefix("legacy:") ? "兼容账号" : "独立账号")，淘宝有效 Cookie \(all.count) 项，匹配网关 \(cookies.count) 项，登录标记\(hasLogin ? "存在" : "缺失")")
        }
        guard !cookies.isEmpty else {
            trace("网关无匹配 Cookie，未发起身份码请求", level: "警告")
            throw NativeSyncError.noLogin("未检测到当前账号的淘宝网页会话")
        }
        var lastFailure = "接口请求失败"
        // Session errors may mean a stale MTOP gateway token rather than a
        // revoked account login. Rotate the gateway token before asking the
        // user to visit account authorization. Bound total attempts to three.
        for attempt in 0..<3 {
            let token = cookies.first(where: { $0.name == "_m_h5_tk" })?.value
                .components(separatedBy: "_").first ?? ""
            if traceIdentity {
                let encryptedToken = cookies.contains { $0.name == "_m_h5_tk_enc" && !$0.value.isEmpty }
                let loginMarker = cookies.contains { ["unb", "tracknick"].contains($0.name) && !$0.value.isEmpty }
                trace("MTOP 第 \(attempt + 1)/3 次请求：签名令牌\(token.isEmpty ? "缺失" : "存在")，配套令牌\(encryptedToken ? "存在" : "缺失")，网关登录标记\(loginMarker ? "存在" : "缺失")")
            }
            let time = String(Int64(Date().timeIntervalSince1970 * 1000))
            let signed = "\(token)&\(time)&12574478&\(json)"
            let hash = Insecure.MD5.hash(data: Data(signed.utf8))
                .map { String(format: "%02x", $0) }.joined()
            var components = URLComponents(url: gateway, resolvingAgainstBaseURL: false)!
            components.queryItems = [
                .init(name: "jsv", value: "2.7.4"),
                .init(name: "appKey", value: "12574478"),
                .init(name: "t", value: time),
                .init(name: "sign", value: hash),
                .init(name: "api", value: api),
                .init(name: "v", value: "1.0"),
                .init(name: "type", value: "originaljson"),
                .init(name: "dataType", value: "json"),
                .init(name: "data", value: json)
            ]
            var headers = try WebCookieRequest.mtopHeaders(cookies: cookies)
            headers["Referer"] = "https://h5.m.taobao.com/"
            let (result, response) = try await WebCookieRequest.request(components.url!, headers: headers, cooldown: cooldown, identityDiagnostics: traceIdentity)
            let returned = (result["ret"] as? [String])?.first ?? ""
            if traceIdentity {
                // Fixed labels only. Never write the server's original error
                // message, response body, URL, signature or cookie values.
                let status = returned.uppercased()
                let known = ["TOKEN_EMPTY", "TOKEN_EXPIRED", "TOKEN_EXOIRED",
                             "SESSION_EXPIRED", "ILLEGAL_ACCESS", "TRAFFIC_LIMIT",
                             "USER_VALIDATE", "RGV587", "API_NOT_FOUND",
                             "API_NOT_EXIST", "API_UNAUTHORIZED", "ILLEGAL_SIGN",
                             "PARAM_ILLEGAL", "SYSTEM_ERROR", "SERVICE_UNAVAILABLE"]
                let category = status.hasPrefix("SUCCESS") ? "SUCCESS" :
                    (known.first { status.contains($0) } ?? (status.isEmpty ? "缺少返回状态" : "其他业务失败"))
                trace("MTOP 业务状态：\(category)，状态条数 \((result["ret"] as? [String])?.count ?? 0)，数据字段\(result["data"] == nil ? "缺失" : "存在")",
                      level: status.hasPrefix("SUCCESS") ? "信息" : "警告")
            }
            if returned.hasPrefix("SUCCESS") { return result }
            lastFailure = returned.isEmpty ? "MTOP 业务返回失败" : returned
            let failure = returned.uppercased()
            if failure.contains("TRAFFIC_LIMIT") { throw cooldown.limit() }
            if failure.contains("RGV587") || failure.contains("USER_VALIDATE") {
                throw NativeSyncError.verify("菜鸟需要安全验证，请在官方页面完成验证")
            }
            let recoverable = ["TOKEN_EMPTY", "TOKEN_EXPIRED", "TOKEN_EXOIRED",
                               "ILLEGAL_ACCESS", "SESSION_EXPIRED"]
                .contains(where: { failure.contains($0) })
            guard attempt < 2 && recoverable else {
                trace("MTOP 请求结束：\(recoverable ? "续期次数已用完" : "返回状态不属于自动续期范围")", level: "警告")
                break
            }
            trace("开始使用当前账号会话续期")

            // Persist gateway-issued replacement cookies back into the
            // SAME isolated WebKit store; URLSession has another cookie jar.
            let headerFields = response.allHeaderFields.reduce(into: [String: String]()) { out, item in
                out[String(describing: item.key)] = String(describing: item.value)
            }
            let rotated = HTTPCookie.cookies(withResponseHeaderFields: headerFields,
                                              for: gateway)
            for cookie in rotated {
                guard generation == ParcelAccounts.syncGeneration(selected), ParcelAccounts.canSync("taobao", accountID: selected) else { throw CancellationError() }
                let domain = cookie.domain.lowercased()
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                guard domain == "taobao.com" || domain.hasSuffix(".taobao.com") else { continue }
                await WebCookieRequest.cookieStore(accountID: selected).setCookie(cookie)
            }
            cookies = await WebCookieRequest.mtopCookies(for: gateway, accountID: selected)
            let newer = cookies.first(where: { $0.name == "_m_h5_tk" })?
                .value.components(separatedBy: "_").first ?? ""
            trace("网关续期响应：下发 Cookie \(rotated.count) 项，签名令牌\(newer.isEmpty ? "缺失" : newer == token ? "未变化" : "已更新")")
            if newer.isEmpty || newer == token {
                if backgroundDiscovery { break }
                trace("尝试现有 WebKit 网关续期")
                // Bootstrap a fresh H5 token without ever displaying a login
                // form. Never clear the user's persistent authorization data.
                await CainiaoMtopTokenRefresh(accountID: selected)
                    .run(gatewayURL: components.url!)
                cookies = await WebCookieRequest.mtopCookies(for: gateway, accountID: selected)
                let refreshed = cookies.first(where: { $0.name == "_m_h5_tk" })?
                    .value.components(separatedBy: "_").first ?? ""
                trace("WebKit 续期结束：匹配网关 \(cookies.count) 项，签名令牌\(refreshed.isEmpty ? "缺失" : refreshed == token ? "未变化" : "已更新")")
            }
        }
        if lastFailure.uppercased().contains("SESSION_EXPIRED") {
            throw NativeSyncError.unavailable(
                "菜鸟接口返回 SESSION_EXPIRED：网页 Cookie 仍在，但接口会话已过期且自动续期未成功。可在「账号授权 → 菜鸟」重新验证；原有包裹和 Cookie 已保留")
        }
        throw NativeSyncError.unavailable("菜鸟 MTOP 请求失败：\(lastFailure)")
    }

    static func cainiaoPackages(accountID: String, manual: Bool, warnings: inout [String], listOnly: Bool = false) async throws -> [NativeSyncParcel] {
        var out: [NativeSyncParcel] = []
        let api = "mtop.cainiao.lpc.packageservice.queryPdsPackageDataList"
        var seen = Set<String>()
        var positions: [String: Int] = [:]
        for page in 1...10 {
            try Task.checkCancellation()
            let json: [String: Any]
            do {
                json = try await mtop(api, data: [
                "pageSize": 50, "currentPage": page,
                "needTemporality": false,
                "needDynInfo": "{'needFindTemporality':true,'needAppointment':true}"
                ], accountID: accountID)
            } catch {
                guard !out.isEmpty, !Task.isCancelled else { throw error }
                warnings.append("后续分页未完成，已保留本轮结果")
                ParcelRunLog.record("菜鸟", "后续分页未完成，保留已获取的包裹", level: "警告")
                break
            }
            let outer = SyncJSON.dict(json["data"])
            let body = SyncJSON.dict(outer["data"]).isEmpty ? outer : SyncJSON.dict(outer["data"])
            guard let entries = body["packages"] as? [[String: Any]] else {
                if out.isEmpty { throw NativeSyncError.badResponse("菜鸟未返回可识别的包裹列表") }
                warnings.append("后续包裹列表格式异常")
                break
            }
            let previousCount = seen.count
            for pkg in entries {
                let mail = SyncJSON.first(pkg, ["mailNo", "mail_no"])
                guard SyncJSON.isMail(mail) else { continue }
                let station = SyncJSON.dict(pkg["packageStation"] ?? pkg["package_station"] ?? pkg["station"] ?? pkg["pkgStation"])
                let feature = SyncJSON.dict(pkg["feature"])
                let items = SyncJSON.list(pkg["packageItem"])
                let firstItem = items.first ?? [:]
                var parcel = NativeSyncParcel(source: "cainiao")
                parcel.accountID = accountID
                parcel.mailNo = mail
                parcel.emptyCainiaoDetail = SyncJSON.emptyCainiaoDetail(pkg)
                let carrier = SyncJSON.dict(pkg["cpInfo"])
                let logistics = SyncJSON.dict(pkg["logisticsCompany"])
                parcel.company = SyncJSON.first(pkg, ["cpName", "cp_name", "companyName",
                    "cpCode", "logisticsCompanyName", "expressCompanyName", "expressName"])
                if parcel.company.isEmpty {
                    parcel.company = SyncJSON.first(carrier, ["cpName", "companyName", "name", "cpCode"])
                }
                if parcel.company.isEmpty {
                    parcel.company = SyncJSON.first(logistics, ["name", "companyName", "cpName"])
                }
                parcel.title = SyncJSON.first(feature, ["recommendPackageTitle", "recommend_package_title"])
                if parcel.title.isEmpty { parcel.title = SyncJSON.first(firstItem, ["itemTitle", "item_title"]) }
                parcel.station = SyncJSON.first(station, ["pointName", "point_name", "stationName", "station_name", "name"])
                parcel.code = SyncJSON.cainiaoPickup(station: station, feature: feature)
                let raw = SyncJSON.first(pkg, ["logisticsStatus", "logistics_status", "packageStatus", "status"]).uppercased()
                parcel.providerEvent = TrackMerge.date(SyncJSON.first(pkg, ["lastLogisticTime", "last_logistic_time", "statusTime"]))
                seen.insert(mail.uppercased())
                let nestedCancellation = ["waybillInfo", "logisticsInfo", "packageInfo"].contains { key in
                    let info = SyncJSON.dict(pkg[key])
                    let number = SyncJSON.first(info, ["mailNo", "mail_no", "waybillNo"])
                    return (number.isEmpty || Parcel.waybill(number) == Parcel.waybill(mail)) && cainiaoCancelled(info)
                }
                if cainiaoCancelled(pkg) || cainiaoCancelled(feature) || nestedCancellation {
                    // A later page can carry a cancellation for an earlier active row.
                    parcel.latest = "已取消"
                    out.append(parcel)
                    continue
                }
                if let terminal = ["REJECT": "已拒收", "RETURN": "已退回", "LOST": "已丢失"][raw] {
                    parcel.latest = terminal
                    parcel.code = ""
                    out.append(parcel)
                    continue
                }
                let label = SyncJSON.first(pkg, ["logisticsStatusDesc", "logistics_status_desc", "packageStatusDesc", "package_status_desc", "statusDesc", "status_desc",
                                                   "lastLogisticDetail", "last_logistic_detail"])
                let status = label.isEmpty ? raw : label
                let signed = TrackMerge.date(SyncJSON.first(pkg, ["signedDate", "signed_date", "signTime"]))
                let arrival = TrackMerge.date(SyncJSON.first(pkg, ["arrivalTime", "arriveTime", "inTime", "inStationTime"]))
                    ?? TrackMerge.date(SyncJSON.first(station, ["arrivalTime", "inTime"]))
                let atStation = !SyncJSON.first(station, ["stationId", "station_id"]).isEmpty
                parcel.summaryStatus = ShipmentImport.cainiaoState(raw: raw, label: status, station: atStation,
                                                                  signed: signed) ?? cainiaoStatus(pkg)
                parcel.providerEvent = parcel.providerEvent ?? arrival ?? signed
                parcel.latest = raw == "AGENT_SIGN" && parcel.summaryStatus == .signed ? "已签收" : (cainiaoStatusLabel(status) ?? status)
                // A code can survive delivery or be allocated before arrival.
                let detailText = SyncJSON.first(pkg, ["lastLogisticDetail", "last_logistic_detail"])
                if let transfer = [detailText, status].first(where: { Parcel.intermediateStage($0) != nil }) {
                    parcel.latest = transfer
                    parcel.summaryStatus = Parcel.trackingStatus(transfer, summary: parcel.summaryStatus)
                } else if parcel.summaryStatus == nil && atStation && arrival != nil {
                    parcel.summaryStatus = .pending
                }
                parcel.arrived = parcel.summaryStatus == .pending
                if parcel.arrived {
                    parcel.arrivalTime = arrival.map { $0.timeIntervalSince1970 * 1000 }
                } else {
                    parcel.code = ""
                }
                if let index = positions[mail.uppercased()] {
                    let old = out[index]
                    if parcel.summaryStatus == .picked || parcel.summaryStatus == .signed ||
                        (old.code.isEmpty && !parcel.code.isEmpty && old.summaryStatus != .signed &&
                         old.summaryStatus != .picked && (old.station.isEmpty || parcel.station.isEmpty || old.station == parcel.station)) {
                        if parcel.title.isEmpty { parcel.title = old.title }
                        if parcel.company.isEmpty { parcel.company = old.company }
                        if parcel.station.isEmpty { parcel.station = old.station }
                        out[index] = parcel
                    }
                } else {
                    positions[mail.uppercased()] = out.count
                    out.append(parcel)
                }
            }
            if listOnly { break }
            let total = Int(SyncJSON.str(body["totalPage"])) ?? 1
            if !entries.isEmpty && seen.count == previousCount && !entries.contains(where: { cainiaoCancelled($0) }) {
                if out.isEmpty { throw NativeSyncError.badResponse("菜鸟列表未识别到运单号") }
                warnings.append("分页重复或运单格式异常")
                break
            }
            if page >= total || entries.isEmpty { break }
            if page == 10 { warnings.append("包裹列表超过本轮查询上限") }
        }
        if listOnly { return out }
        let completeList = warnings.isEmpty
        let existing = ParcelStore.shared.snapshot.parcels.filter { parcel in
            let accounts = parcel.linkedAccounts ?? []
            let source = parcel.source ?? parcel.srcApp?.id
            return (parcel.isTransit || parcel.isPending || parcel.lifecycle == .unknown) &&
                (accounts.contains(accountID) || (accounts.isEmpty && (source == "cainiao" || source == "taobao")
                    && accountID == ParcelAccounts.legacyID("taobao")))
        }
        let active = Set(existing.map { ($0.mailNo ?? "").uppercased() })
        let pending = Set(existing.filter { $0.isPending }.map { ($0.mailNo ?? "").uppercased() })
        let candidates = out.indices.filter { index in
            let status = out[index].latest.uppercased()
            if ["已取消", "已拒收", "已退回", "已丢失"].contains(status) { return false }
            let reported = out[index].summaryStatus
            return ((reported == nil || reported == .pending) && !["已签收", "已取件"].contains(status)) ||
                active.contains(out[index].mailNo.uppercased())
        }
        let key = "native.cainiao.trackCursor." + accountID
        if !candidates.isEmpty {
            var failedDetails = 0
            let round = UserDefaults.standard.integer(forKey: key)
            let batch = SyncBatch.select(candidates, limit: manual ? 12 : 4, round: round) { index in
                let mail = out[index].mailNo.uppercased()
                if pending.contains(mail) || out[index].summaryStatus == .pending { return 0 }
                return active.contains(mail) ? 1 : 2
            }
            for index in batch {
                try Task.checkCancellation()
                if let detail = await cainiaoTrack(out[index].mailNo, accountID: accountID) {
                    if !detail.company.isEmpty { out[index].company = detail.company }
                    let listedStatus = out[index].summaryStatus
                    let useDetail = detail.status == "已取消" || (listedStatus != .picked && (listedStatus != .signed || detail.summaryStatus == .picked))
                    if useDetail {
                        if out[index].code.isEmpty && !detail.pickup.isEmpty { out[index].code = detail.pickup }
                        out[index].summaryStatus = detail.summaryStatus ?? out[index].summaryStatus
                    }
                    if let top = TrackMerge.latest(detail.nodes), Parcel.intermediateStage(top.text) != nil {
                        out[index].code = ""
                        out[index].arrived = false
                        out[index].arrivalTime = nil
                        out[index].summaryStatus = detail.summaryStatus
                    }
                    out[index].tracks = detail.nodes
                    out[index].emptyCainiaoDetail = detail.empty || (out[index].emptyCainiaoDetail && detail.status.isEmpty && detail.nodes.isEmpty)
                    if useDetail, !detail.status.isEmpty {
                        out[index].latest = detail.status
                    } else if out[index].latest.isEmpty {
                        out[index].latest = TrackMerge.latest(detail.nodes)?.text ?? ""
                    }
                } else {
                    failedDetails += 1
                }
            }
            if failedDetails > 0 { warnings.append("\(failedDetails) 件未取得详情，保留已有物流") }
            try Task.checkCancellation()
            UserDefaults.standard.set(SyncBatch.next(round), forKey: key)
        }
        // One account-scoped queue for disappeared shipments, including merged Taobao orders.
        let missing = existing.sorted { $0.uuid < $1.uuid }.filter { parcel in
            guard let mail = parcel.mailNo, SyncJSON.isMail(mail) else { return false }
            return seen.insert(mail.uppercased()).inserted
        }
        if !missing.isEmpty && completeList {
            let missingKey = "native.cainiao.missingCursor." + accountID
            let round = UserDefaults.standard.integer(forKey: missingKey)
            let batch = SyncBatch.select(missing, limit: manual ? 8 : 3, round: round) {
                $0.isPending ? 0 : ($0.isTransit ? 1 : 2)
            }
            for parcel in batch {
                try Task.checkCancellation()
                guard let mail = parcel.mailNo, let detail = await cainiaoTrack(mail, accountID: accountID),
                      !detail.status.isEmpty || detail.summaryStatus != nil || !detail.nodes.isEmpty || detail.empty else { continue }
                var row = NativeSyncParcel(source: "cainiao")
                row.accountID = accountID
                row.mailNo = mail
                row.emptyCainiaoDetail = detail.empty
                row.company = detail.company
                row.code = detail.pickup
                row.latest = detail.status.isEmpty ? (detail.nodes.first?.text ?? "") : detail.status
                row.summaryStatus = detail.summaryStatus
                row.tracks = detail.nodes
                out.append(row)
            }
            try Task.checkCancellation()
            UserDefaults.standard.set(SyncBatch.next(round), forKey: missingKey)
        }
        return out
    }

    private static func cainiaoCancelled(_ record: [String: Any]) -> Bool {
        if ["isCancelled", "isCanceled", "is_cancelled", "is_canceled", "waybillCancelled", "packageCanceled"]
            .contains(where: { ["true", "1"].contains(SyncJSON.str(record[$0]).lowercased()) }) { return true }
        let fields = ["waybillStatus", "waybillStatusDesc", "mailStatus", "mailStatusDesc",
                      "orderStatus", "orderStatusDesc", "logisticsStatus", "logistics_status", "packageStatus", "package_status",
                      "status", "latestStatus", "action", "logisticsStatusDesc", "logistics_status_desc",
                      "packageStatusDesc", "package_status_desc", "statusDesc", "status_desc",
                      "standardDesc", "standerdDesc", "lastLogisticDetail", "last_logistic_detail"]
        return fields.contains { ShipmentImport.cancelledWaybill(SyncJSON.str(record[$0])) }
    }

    private static func cainiaoStatus(_ record: [String: Any], trace: Bool = false) -> TrackingStatus? {
        let fields = trace ? ["action", "status", "statusDesc"] :
            ["packageStatus", "status", "latestStatus", "logisticsStatus", "statusDesc"]
        let values = fields.map { SyncJSON.str(record[$0]).uppercased() }
        if values.contains("已取件") { return .picked }
        if values.contains("AGENT_SIGN") { return .pending }
        if values.contains("SIGN") || values.contains("已签收") { return .signed }
        if values.contains("待取件") { return .pending }
        if !trace, Parcel.confirmsRecipientPickup(SyncJSON.str(record["statusDesc"])) { return .picked }
        return nil
    }

    private static func cainiaoStatusLabel(_ raw: String) -> String? {
        switch raw.uppercased() {
        case "AGENT_SIGN": return "待取件"
        case "SIGN": return "已签收"
        default: return nil
        }
    }

    // Original utils/cainiao.ts: trackMailNo() with a PID query first, falling
    // back to carrier detection + queryalltrace. A failed trace lookup does not
    // invalidate the rest of the order-list import.
    static func cainiaoTrack(
        _ mail: String, accountID: String? = nil
    ) async -> (company: String, nodes: [TrackNode], status: String, summaryStatus: TrackingStatus?, empty: Bool, pickup: String)? {
        func parse(_ result: [String: Any]) -> (company: String, nodes: [TrackNode], status: String, summaryStatus: TrackingStatus?, empty: Bool, pickup: String) {
            let data = SyncJSON.dict(result["data"])
            let payload = SyncJSON.dict(data["data"]).isEmpty ? data : SyncJSON.dict(data["data"])
            var containers: [[String: Any]] = []
            let entries = SyncJSON.list(payload["result"])
            if !entries.isEmpty {
                let matching = entries.first { entry in
                    let number = SyncJSON.first(entry, ["mailNo", "mail_no", "waybillNo"])
                    return Parcel.waybill(number) == Parcel.waybill(mail) || (number.isEmpty && entries.count == 1)
                }
                guard let matching else { return ("", [], "", nil, false, "") }
                containers.append(matching)
            }
            let resultObject = SyncJSON.dict(payload["result"])
            if !resultObject.isEmpty {
                let number = SyncJSON.first(resultObject, ["mailNo", "mail_no", "waybillNo"])
                guard number.isEmpty || Parcel.waybill(number) == Parcel.waybill(mail) else { return ("", [], "", nil, false, "") }
                containers.append(resultObject)
            }
            containers.append(payload)
            containers.append(data)
            for container in Array(containers) {
                for key in ["feature", "packageInfo", "waybillInfo", "logisticsInfo"] {
                    let child = SyncJSON.dict(container[key])
                    let number = SyncJSON.first(child, ["mailNo", "mail_no", "waybillNo"])
                    if !child.isEmpty && (number.isEmpty || Parcel.waybill(number) == Parcel.waybill(mail)) {
                        containers.append(child)
                    }
                }
            }
            let company = containers.lazy.map {
                SyncJSON.first($0, ["cpName", "cp_name", "companyName",
                                    "logisticsCompanyName", "cpCode"])
            }.first(where: { !$0.isEmpty }) ?? ""
            var nodes: [TrackNode] = []
            for container in containers {
                for key in ["detailList", "traceList", "transitList", "traces", "routeList"] {
                    let list = SyncJSON.list(container[key])
                    let found = list.compactMap { item -> TrackNode? in
                        let raw = SyncJSON.first(item, ["standerdDesc", "standardDesc",
                            "statusDesc", "desc", "content", "description", "action", "status"])
                        // The generic status can read “待取件” while the actual scan describes a warehouse.
                        let detail = SyncJSON.first(item, ["desc", "content", "description"])
                        let scan = Parcel.intermediateStage(detail) != nil ? detail : raw
                        let text = cainiaoCancelled(item) ? "已取消" : (cainiaoStatusLabel(scan) ?? scan)
                        guard !text.isEmpty else { return nil }
                        return TrackNode(time: SyncJSON.first(item,
                            ["time", "ocurrTimeStr", "occurTimeStr", "gmtCreate", "statusTime"]),
                            text: text, status: cainiaoStatus(item, trace: true))
                    }
                    if !found.isEmpty {
                        nodes = Array(found.prefix(60))
                        break
                    }
                }
                if !nodes.isEmpty { break }
            }
            if containers.contains(where: cainiaoCancelled) {
                return (company, nodes, "已取消", nil, false, "")
            }
            // SIGN from the official Cainiao package-detail response means
            // signed/delivered, not necessarily collected by the recipient.
            let raw = containers.lazy.map {
                SyncJSON.first($0, ["statusDesc", "packageStatus", "status",
                                    "latestStatus", "logisticsStatus"])
            }.first(where: { !$0.isEmpty }) ?? ""
            let summaryStatus = containers.lazy.compactMap { cainiaoStatus($0) }.first
            let status: String
            if let label = cainiaoStatusLabel(raw) { status = label }
            else if Parcel.confirmsRecipientPickup(raw) ||
                    ["已签收", "签收成功", "待取件", "到站", "已妥投"]
                        .contains(where: { raw.contains($0) }) {
                status = raw
            } else {
                switch summaryStatus {
                case .picked: status = "已取件"
                case .pending: status = "待取件"
                case .signed: status = "已签收"
                default: status = ""
                }
            }
            let empty = nodes.isEmpty && summaryStatus == nil &&
                (raw.isEmpty || ShipmentImport.genericTransit(raw)) &&
                containers.contains(where: SyncJSON.emptyCainiaoDetail)
            let sorted = TrackMerge.ordered(nodes)
            let state = Parcel.trackingStatus(sorted.first?.text ?? status, reported: sorted.first?.status, summary: summaryStatus)
            var pickup = ""
            if state == .pending {
                for container in containers {
                    let station = SyncJSON.dict(container["packageStation"] ?? container["package_station"] ?? container["station"] ?? container["pkgStation"])
                    let no = SyncJSON.first(station, ["mailNo", "mail_no", "waybillNo"])
                    guard no.isEmpty || Parcel.waybill(no) == Parcel.waybill(mail) else { continue }
                    let feature = SyncJSON.dict(container["feature"])
                    let featureNo = SyncJSON.first(feature, ["mailNo", "mail_no", "waybillNo"])
                    pickup = SyncJSON.cainiaoPickup(station: station, feature: featureNo.isEmpty || Parcel.waybill(featureNo) == Parcel.waybill(mail) ? feature : [:])
                    if !pickup.isEmpty { break }
                }
                if pickup.isEmpty { pickup = TrackMerge.pickupInRoute(sorted) ?? "" }
            }
            if let top = sorted.first, Parcel.intermediateStage(top.text) != nil {
                return (company, sorted, top.text, state, empty, "")
            }
            return (company, sorted, status, summaryStatus, empty, pickup)
        }

        // A package status still has value without a timeline. Try to fill in
        // the missing events from the receiver trace API before returning it.
        let primary = try? await mtop(
            "mtop.cainiao.logisticsdetail.packages.pid.orderCode.mailNo.get",
            data: ["mailNo": mail], accountID: accountID)
        let first = primary.map(parse)
        if let first, first.status == "已取消" || !first.nodes.isEmpty { return first }

        var companyCode = ""
        if let cp = try? await mtop("mtop.taobao.logisticsDetailTraceQueryService.queryCpByMailNo",
                                      data: ["mailNo": mail], accountID: accountID) {
            let data = SyncJSON.dict(cp["data"])
            let list = SyncJSON.list(data["result"])
            companyCode = SyncJSON.first(list.first ?? [:], ["tpCode", "cpCode"])
        }
        let alternate = try? await mtop(
            "mtop.taobao.logisticstracedetailservice.queryalltrace",
            data: [
                "mailNo": mail, "cpCode": companyCode, "actor": "RECEIVER",
                "isShowAllDetail": true, "isShowExceptionDetail": true,
                "isShowExpressMan": true, "isShowConsignDetail": true,
                "isShowDeliveryProgress": true, "isShowStationProxyOrder": true,
                "isShowServiceProvider": true, "isStandard": true,
                "isUnique": true, "ignoreInvalidNode": true
            ], accountID: accountID)
        if let alternate {
            let second = parse(alternate)
            if second.empty && first?.status.isEmpty != false { return second }
            if !second.nodes.isEmpty || !second.status.isEmpty {
                return (second.company.isEmpty ? first?.company ?? "" : second.company,
                        second.nodes, second.status.isEmpty ? first?.status ?? "" : second.status,
                        second.summaryStatus ?? first?.summaryStatus, false,
                        second.pickup.isEmpty && second.status.isEmpty ? first?.pickup ?? "" : second.pickup)
            }
        }
        if let first, first.empty || !first.status.isEmpty || !first.company.isEmpty { return first }
        return nil
    }

}
