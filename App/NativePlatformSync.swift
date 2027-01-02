import Foundation
import CoreFoundation
import SwiftUI
import WebKit
import CryptoKit

// Native iOS adaptation of the Scripting source modules:
// utils/pddExpress.ts, utils/cainiao.ts, utils/mtop.ts and utils/model.ts.
// These are H5 endpoints used by the original project, NOT contracted public
// third-party APIs. No captcha bypass; failure must never be called success.

struct NativeSyncDeferred: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

enum NativeSyncError: LocalizedError {
    case noLogin(String), verify(String), unavailable(String), badResponse(String)
    var errorDescription: String? {
        switch self {
        case .noLogin(let x), .verify(let x), .unavailable(let x), .badResponse(let x): return x
        }
    }
}
// A detail endpoint can refuse a request after the list succeeded. Stop further
// transport calls for the same account, even when an optional lookup catches the error.
struct ProviderCooldown {
    let key: String

    init(_ platform: String, _ account: String) {
        key = "native.provider.limited." + platform + "|" + account
    }

    var active: Bool { UserDefaults.standard.double(forKey: key) > Date().timeIntervalSince1970 }

    func check() throws {
        try Task.checkCancellation()
        if active { throw NativeSyncError.unavailable(AccountQueryState.limited.rawValue) }
    }

    func limit() -> NativeSyncError {
        UserDefaults.standard.set(Date().timeIntervalSince1970 + 600, forKey: key)
        return .unavailable(AccountQueryState.limited.rawValue)
    }

    func checkHTTP(_ status: Int) throws {
        if status == 429 || status == 403 { throw limit() }
        if status == 401 { throw NativeSyncError.noLogin("账号登录已过期，请重新登录") }
    }
}

struct NativeSyncParcel: Sendable {
    var source: String
    var accountID: String = ""
    var orderID: String = ""
    var orderStatus: String = ""
    var pddStation: PddStationReference? = nil
    // Only an official, structured JD logistics response may create an
    // order-linked progress card before a courier waybill is assigned.
    var verifiedJDOrderLogistics: Bool = false
    var mailNo: String = ""
    var title: String = ""
    var company: String = ""
    var code: String = ""
    var station: String = ""
    var latest: String = ""
    var summaryStatus: TrackingStatus? = nil
    var tracks: [TrackNode] = []
    var arrived: Bool = false
    var emptyCainiaoDetail = false
    var providerEvent: Date? = nil
    var orderDate: Date? = nil
    var arrivalTime: Double? = nil
    var eta: String = ""
}
struct NativeSyncResult {
    let name: String
    let found: Int
    let imported: Int
    let errors: [String]
    var description: String {
        if !errors.isEmpty { return "\(name)：部分完成，导入 \(imported) 件；" + errors.joined(separator: "；") }
        if found == 0 { return "\(name)：查询完成，本次无可导入包裹" }
        return "\(name)：发现 \(found) 件，新增或更新 \(imported) 件"
    }
}
enum SyncJSON {
    static func dict(_ v: Any?) -> [String: Any] { v as? [String: Any] ?? [:] }
    static func list(_ v: Any?) -> [[String: Any]] { v as? [[String: Any]] ?? [] }
    static func str(_ v: Any?) -> String {
        if let s = v as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }
    static func first(_ d: [String: Any], _ keys: [String]) -> String {
        for key in keys {
            let s = str(d[key])
            if !s.isEmpty { return s }
        }
        return ""
    }
    static func isMail(_ value: String) -> Bool {
        let s = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return (8...40).contains(s.count) &&
               s.range(of: #"^[A-Za-z0-9-]+$"#, options: .regularExpression) != nil
    }
    // Distinguish a successful, explicitly empty payload from a failed request.
    static func emptyCainiaoDetail(_ item: [String: Any]) -> Bool {
        guard let rows = item["detailList"] as? [Any], rows.isEmpty else { return false }
        return first(item, ["status", "packageStatus", "latestStatus", "logisticsStatus"]).isEmpty
    }
    static func cainiaoPickup(station: [String: Any], feature: [String: Any]) -> String {
        for key in ["authCode", "auth_code", "showPickupCode", "show_pickup_code", "pickUpCode", "pickupCode"] {
            let code = pickup(str(station[key]))
            if !code.isEmpty { return code }
        }
        for key in ["stationOrderPickUpCode", "station_order_pick_up_code"] {
            let code = pickup(str(feature[key]))
            if !code.isEmpty { return code }
        }
        return ""
    }
    static func pickup(_ raw: String) -> String {
        let t = raw.replacingOccurrences(of: "取件码", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let blocked = ["", "0", "-1", "needsms", "need_sms", "null", "none", "true", "false"]
        return blocked.contains(t.lowercased()) ? "" : String(t.prefix(50))
    }
}

// Receiving lists and single-waybill responses have different schemas.
// Keep parsing independent of WebKit so all three refresh paths use the same checks.
enum CarrierFeed {
    typealias Object = [String: Any]
    static func service(_ number: String, hint: String = "") -> String? {
        let mail = Parcel.waybill(number)
        guard SyncJSON.isMail(mail), mail.contains(where: { $0.isNumber }) else { return nil }
        if mail.hasPrefix("SF") { return "sf" }
        if mail.hasPrefix("JD") { return "jdexpress" }
        if hint.uppercased() == "JD" { return "jdexpress" }
        if hint.uppercased() == "SF" { return "sf" }
        return nil
    }

    static func label(_ platform: String) -> String { platform == "sf" ? "顺丰速运" : "京东快递" }

    static func acceptRotation(_ cookie: HTTPCookie, sent: [HTTPCookie], current: [HTTPCookie], platform: String) -> Bool {
        let sf = platform == "sf"
        guard sf || platform == "jdexpress", cookie.path == "/", !cookie.value.isEmpty,
              (cookie.expiresDate ?? .distantFuture) > Date() else { return false }
        let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let names = sf ? ["loginUser", "remember-me"] : ["pt_key"]
        guard (sf ? ["www.sf-express.com","sf-express.com"] : ["lop-proxy.jd.com","jd.com"]).contains(domain),
              names.contains(cookie.name) else { return false }
        func value(_ list: [HTTPCookie], _ name: String) -> String? { list.first { $0.name == name }?.value }
        // Never overwrite cookies rotated by a more recent request or a new login.
        return names.contains { value(sent, $0) != nil } && names.allSatisfy { value(sent, $0) == value(current, $0) }
    }

    static func records(_ root: Object, platform: String) throws -> [Object] {
        let raw: Any?
        if platform == "sf" {
            let code = SyncJSON.str(root["code"])
            if code == "121" { throw NativeSyncError.noLogin("顺丰登录已过期，请重新登录") }
            guard code == "0" else { throw NativeSyncError.unavailable("顺丰未返回有效结果") }
            raw = SyncJSON.dict(root["result"])["data"]
        } else {
            raw = SyncJSON.dict(root["packageReceiveData"])["orderInfos"]
        }
        guard let rows = raw as? [Object] else { throw NativeSyncError.badResponse("未识别到收件列表") }
        return rows
    }

    static func row(_ object: Object, platform: String, account: String) -> NativeSyncParcel? {
        let sf = platform == "sf"
        let base = SyncJSON.dict(object["baseOrderInfo"])
        let info = SyncJSON.dict(base["cusBaseInfo"])
        let ship = SyncJSON.dict(object["shipmentInfo"])
        let mail = Parcel.waybill(SyncJSON.str(sf ? object["waybillno"] : base["customOrderNo"]))
        guard SyncJSON.isMail(mail), mail.contains(where: { $0.isNumber }) else { return nil }
        let status = SyncJSON.str(sf ? object["waybillStatus"] : info["orderStatus"])
        let states = sf ? ["2":"运输中","3":"派送中","4":"已签收","8":"已退回","9":"已转寄","10":"已取件","11":"待取件","12":"异常","13":"待派送"] :
            ["1":"待揽件","2":"运输中","3":"派送中","4":"已签收","5":"已拒收","7":"异常","8":"已揽件","9":"待取件"]
        guard let state = states[status] else { return nil }
        var item = NativeSyncParcel(source: platform)
        item.company = label(platform)
        item.mailNo = mail
        item.accountID = account
        item.latest = state
        item.arrived = state == "待取件"
        item.summaryStatus = item.arrived ? .pending : Parcel.trackingStatus(state)
        if ["已拒收","已退回"].contains(state) { item.summaryStatus = .returned }
        if item.arrived && !sf {
            item.code = SyncJSON.pickup(SyncJSON.str(ship["receiveCode"]))
            item.station = SyncJSON.str(SyncJSON.dict(ship["endStation"])["stationName"])
        }
        item.providerEvent = TrackMerge.date(SyncJSON.first(sf ? object : info,
            ["updateTime","lastOperateTime","endTime","deliveryEndTime","createTime"]))
        return item
    }

    static func traces(_ root: Object, platform: String, mail: String) throws -> [TrackNode] {
        let sf = platform == "sf"
        let payload = SyncJSON.dict(root[sf ? "result" : "data"])
        func matches(_ obj: Object) -> Bool {
            let reported = Parcel.waybill(SyncJSON.first(obj, ["waybillCode","waybillNo","waybillno","mailNo"]))
            return reported.isEmpty || reported == Parcel.waybill(mail)
        }
        guard matches(payload), matches(root) else { throw NativeSyncError.badResponse("返回运单号不匹配") }
        var events: [Object] = []
        if sf {
            if SyncJSON.str(root["code"]) == "121" { throw NativeSyncError.noLogin("顺丰登录已过期") }
            guard SyncJSON.str(root["code"]) == "0" else { throw NativeSyncError.unavailable("顺丰详情暂不可用") }
            if let group = SyncJSON.list(payload["waybillRoutes"]).first(where: {
                Parcel.waybill(SyncJSON.str($0["id"])) == Parcel.waybill(mail)
            }) {
                events = SyncJSON.list(group["routes"])
            } else {
                events = SyncJSON.list(payload["routes"] ?? payload["routeList"])
            }
        } else {
            for group in SyncJSON.list(payload["waybillTraceDtos"]) where matches(group) {
                events += SyncJSON.list(group["waybillTraceList"])
            }
        }
        let nodes = events.compactMap { event -> TrackNode? in
            guard matches(event), SyncJSON.str(event["hideStatus"]) != "1" else { return nil }
            let text = SyncJSON.first(event, ["remark","descr","description","cxPackageMessage"])
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            guard !text.isEmpty else { return nil }
            return TrackNode(time: SyncJSON.first(event, ["scanDateTime","operateTime","time"]), text: text)
        }
        return TrackMerge.ordered(nodes)
    }
}

@MainActor enum WebCookieRequest {
    static let store = WKWebsiteDataStore.default().httpCookieStore
    static func cookieStore(accountID: String? = nil) -> WKHTTPCookieStore {
        ParcelAccounts.websiteDataStore(for: accountID ?? "legacy:taobao").httpCookieStore
    }
    static func cookies(domain: String, accountID: String? = nil) async -> [HTTPCookie] {
        await cookieStore(accountID: accountID).allCookies().filter {
            ($0.domain == domain || $0.domain.hasSuffix("." + domain)) &&
            ($0.expiresDate == nil || ($0.expiresDate ?? .distantPast) > Date())
        }
    }
    /// Match the cookies WKWebView would send to the exact MTOP host and
    /// path, not every unrelated Taobao subdomain. Keep only one cookie per
    /// name so the signed _m_h5_tk matches the Cookie request header.
    static func mtopCookies(for url: URL, accountID: String) async -> [HTTPCookie] {
        guard let host = url.host?.lowercased() else { return [] }
        let path = url.path.isEmpty ? "/" : url.path
        let saved = await cookieStore(accountID: accountID).allCookies()
        let matching = saved.filter { cookie in
            let domain = cookie.domain.lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            return (host == domain || host.hasSuffix("." + domain)) &&
                (path == cookiePath || path.hasPrefix(
                    cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/")) &&
                (cookie.expiresDate == nil || cookie.expiresDate! > Date()) &&
                !cookie.value.isEmpty
        }.sorted { left, right in
            // RFC-style precedence: the most specific path/domain first.
            if left.path.count != right.path.count {
                return left.path.count > right.path.count
            }
            return left.domain.count > right.domain.count
        }
        var names = Set<String>()
        return matching.filter { names.insert($0.name).inserted }
    }

    static func applyRotation(_ updates: [HTTPCookie], sent: [HTTPCookie], url: URL,
                              account: String, platform: String, generation: Int) async throws {
        guard !updates.isEmpty else { return }
        let store = cookieStore(accountID: account)
        let current = await mtopCookies(for: url, accountID: account)
        for update in updates {
            guard !Task.isCancelled, ParcelAccounts.canSync(platform, accountID: account),
                  ParcelAccounts.syncGeneration(account) == generation else { throw CancellationError() }
            guard CarrierFeed.acceptRotation(update, sent: sent, current: current, platform: platform) else { continue }
            await store.setCookie(update)
        }
    }

    static func mtopHeaders(cookies: [HTTPCookie]) throws -> [String: String] {
        guard !cookies.isEmpty else {
            throw NativeSyncError.noLogin("未检测到当前账号的淘宝网页会话")
        }
        return [
            "Cookie": cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "),
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 Version/17.5 Mobile/15E148 Safari/604.1",
            "Accept": "application/json"
        ]
    }

    static func headers(domain: String, accountID: String? = nil) async throws -> [String: String] {
        let cookies = await cookies(domain: domain, accountID: accountID)
        guard !cookies.isEmpty else {
            throw NativeSyncError.noLogin("尚未检测到\(domain)网页会话，请先网页登录")
        }
        return [
            "Cookie": cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "),
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 Version/17.5 Mobile/15E148 Safari/604.1",
            "Accept": "application/json"
        ]
    }
    static func request(_ url: URL, method: String = "GET", headers: [String: String], body: Data? = nil,
                        cooldown: ProviderCooldown, identityDiagnostics: Bool = false) async throws -> ([String: Any], HTTPURLResponse) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 18)
        req.httpMethod = method
        req.httpBody = body
        // Explicit cookies come from the selected WebKit account. Do not mix
        // them with URLSession.shared's unrelated system cookie jar.
        req.httpShouldHandleCookies = false
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let started = Date()
        let data: Data
        let response: URLResponse
        do {
            try cooldown.check()
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            if identityDiagnostics {
                let description: String
                if let error = error as? URLError {
                    description = "网络错误编号 \(error.code.rawValue)"
                } else if error is CancellationError {
                    description = "请求已取消"
                } else {
                    description = "网络请求失败"
                }
                ParcelRunLog.record("菜鸟身份码", description, level: "警告", elapsed: Date().timeIntervalSince(started))
            }
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            if identityDiagnostics { ParcelRunLog.record("菜鸟身份码", "未返回 HTTP 响应", level: "警告") }
            throw NativeSyncError.badResponse("服务器未返回 HTTP 响应")
        }
        if identityDiagnostics {
            ParcelRunLog.record("菜鸟身份码", "MTOP HTTP \(http.statusCode)，响应体 \(data.count) 字节",
                                elapsed: Date().timeIntervalSince(started))
        }
        try cooldown.checkHTTP(http.statusCode)
        guard (200..<300).contains(http.statusCode) else {
            throw NativeSyncError.unavailable("请求失败（HTTP \(http.statusCode)）")
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return (json, http)
        }
        if identityDiagnostics {
            ParcelRunLog.record("菜鸟身份码", "HTTP 响应不是 JSON 对象", level: "警告")
        }
        // The original Scripting/pddExpress.ts also accepts the H5Response
        // wrappers returned by some PDD mdkd endpoints.
        if url.host == "api.pinduoduo.com", let source = String(data: data, encoding: .utf8) {
            let tags = ["RESULT", "result", "DATA", "data", "DATA_JSON", "body"]
            for tag in tags {
                let escaped = NSRegularExpression.escapedPattern(for: tag)
                guard let regex = try? NSRegularExpression(
                    pattern: "<" + escaped + ">([\\s\\S]*?)</" + escaped + ">",
                    options: [.caseInsensitive]),
                    let match = regex.firstMatch(in: source,
                        range: NSRange(source.startIndex..., in: source)),
                    let range = Range(match.range(at: 1), in: source) else { continue }
                let nested = String(source[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "&quot;", with: "\"")
                    .replacingOccurrences(of: "&amp;", with: "&")
                if let blob = nested.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(with: blob) as? [String: Any] {
                    return (object, http)
                }
            }
            let fields = ["identification_code", "expire_mills", "mobile_info_desc",
                          "error_code", "error_msg"]
            var extracted: [String: Any] = [:]
            for field in fields {
                let escaped = NSRegularExpression.escapedPattern(for: field)
                guard let regex = try? NSRegularExpression(
                    pattern: "<" + escaped + ">([^<]+)</" + escaped + ">",
                    options: [.caseInsensitive]),
                    let match = regex.firstMatch(in: source,
                        range: NSRange(source.startIndex..., in: source)),
                    let range = Range(match.range(at: 1), in: source) else { continue }
                extracted[field] = String(source[range])
            }
            if extracted["identification_code"] != nil {
                return (["result": extracted], http)
            }
            let summary = source.replacingOccurrences(of: "<[^>]*>", with: " ",
                options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if summary.localizedCaseInsensitiveContains("登录") ||
               summary.localizedCaseInsensitiveContains("验证") {
                throw NativeSyncError.noLogin("拼多多会话失效或需要官方 App 安全验证")
            }
        }
        throw NativeSyncError.badResponse("接口返回非 JSON，可能需要在平台内完成验证")
    }
}

/// Refreshes the MTOP token through the SAME gateway host that issued
/// the failed request, inside the selected account's persistent WebKit store.
/// Loading h5.m.taobao.com is insufficient when the API host uses a different
/// scoped token cookie. This WebView never appears in the UI and does not
/// inspect webpage contents, passwords, or identity codes.
@MainActor final class CainiaoMtopTokenRefresh: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private var continuation: CheckedContinuation<Void, Never>?

    init(accountID: String) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = ParcelAccounts.websiteDataStore(for: accountID)
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
    }

    func run(gatewayURL: URL) async {
        // No third-party URLs or login pages. Revisit the MTOP gateway URL
        // so WebKit can accept host-scoped Set-Cookie for this account.
        guard gatewayURL.scheme == "https",
              gatewayURL.host == "h5api.m.taobao.com" else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.continuation = continuation
            webView.load(URLRequest(url: gatewayURL,
                cachePolicy: .reloadIgnoringLocalCacheData))
            // Retain the refresh owner until its continuation is resumed.
            // WKNavigationDelegate is weak; a weak timeout can otherwise
            // leave this async refresh suspended indefinitely.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(8))
                self.finish()
            }
        }
    }

    private func finish() {
        guard let continuation else { return }
        self.continuation = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        continuation.resume()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish()
    }
    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        finish()
    }
    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!, withError error: Error) {
        finish()
    }
}

@MainActor enum NativeParcelSync {
    static let platforms = ["pdd", "cainiao", "fengchao", "mi", "jdexpress", "sf"]
    @TaskLocal static var backgroundDiscovery = false

    @discardableResult
    static func discover(_ platform: String, account: String) async throws -> Bool {
        let kind = platform == "cainiao" ? "taobao" : platform
        let generation = ParcelAccounts.syncGeneration(account)
        let key = platform + "|" + account
        func allowed() -> Bool {
            guard ParcelBackgroundRefresh.enabled, ParcelAccounts.canSync(kind, accountID: account),
                  generation == ParcelAccounts.syncGeneration(account) else { return false }
            if platform == "jdexpress" || platform == "sf" { return true }
            if platform == "pdd" { return PddAccountProtection.webAccessAllowed && !PddSessionVault.token(for: account).isEmpty }
            return platform == "cainiao" && (UserDefaults.standard.object(forKey: "native.platform.enabled.cainiao") as? Bool) != false
        }
        guard allowed(), activeJobs.insert(key).inserted else { throw NativeSyncDeferred(reason: "跳过后台查询") }
        defer { activeJobs.remove(key) }
        var warnings: [String] = []
        let rows = try await $backgroundDiscovery.withValue(true) {
            if platform == "pdd" { return try await pddPackages(accountID: account, listOnly: true) }
            if platform == "jdexpress" || platform == "sf" {
                return try await CarrierTransport.receive(platform, account: account, pages: 1, warnings: &warnings, listOnly: true)
            }
            return try await cainiaoPackages(accountID: account, manual: false, warnings: &warnings, listOnly: true)
        }
        try Task.checkCancellation()
        guard allowed() else { throw CancellationError() }
        let baseline = UserDefaults.standard.bool(forKey: "native.sync.baseline." + platform + "." + account)
        _ = merge(rows, notifyNewArrival: baseline)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "native.bg.list." + key)
        ParcelRunLog.record(platform, "后台列表取得 \(rows.count) 件，未完成项 \(warnings.count)")
        return warnings.isEmpty
    }

    static let minGap: TimeInterval = 30
    private static var activeJobs = Set<String>()

    static func run(_ id: String, force: Bool = false,
                    accountID: String? = nil) async throws -> NativeSyncResult {
        guard platforms.contains(id) else {
            throw NativeSyncError.unavailable("该平台尚未完成 Swift 原生查询适配")
        }
        if id == "pdd" && !PddAccountProtection.webAccessAllowed {
            throw NativeSyncError.unavailable("拼多多包裹同步已暂停，可在账号授权页开启。")
        }
        if id == "cainiao" && !PlatformSession.isEnabled("cainiao") {
            throw NativeSyncDeferred(reason: "菜鸟查询已关闭")
        }
        let selected = accountID ?? ParcelAccounts.activeID(for: id)
        let generation = ParcelAccounts.syncGeneration(selected)
        guard id == "mi" || ParcelAccounts.canSync(id, accountID: selected) else { throw CancellationError() }
        let cooldown = ProviderCooldown(id, selected)
        if cooldown.active { throw NativeSyncDeferred(reason: AccountQueryState.limited.rawValue) }
        let job = id + "|" + selected
        guard activeJobs.insert(job).inserted else {
            throw NativeSyncDeferred(reason: "该账号已有同步任务")
        }
        defer { activeJobs.remove(job) }
        let key = "native.sync.at." + id + "." + selected
        let retryKey = "native.sync.retryAfter." + id + "." + selected
        let failuresKey = "native.sync.failures." + id + "." + selected
        let now = Date().timeIntervalSince1970
        if !force && now < UserDefaults.standard.double(forKey: retryKey) {
            throw NativeSyncDeferred(reason: "账号处于重试等待期，稍后会自动再试")
        }
        let last = UserDefaults.standard.double(forKey: key)
        // Force bypasses retry backoff, not endpoint rate limiting. The old
        // condition unintentionally let a rapid manual tap burst the API.
        if now >= last && now - last < minGap {
            let remaining = max(1, Int(ceil(minGap - max(0, now - last))))
            throw NativeSyncDeferred(reason: "30 秒内已有请求，约 \(remaining) 秒后可重试")
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        do {
            let incoming: [NativeSyncParcel]
            var warnings: [String] = []
            if id == "pdd" { incoming = try await pddPackages(accountID: selected, manual: force) }
            else if id == "cainiao" {
                incoming = try await cainiaoPackages(accountID: selected, manual: force, warnings: &warnings)
            }
            else if id == "jdexpress" || id == "sf" {
                incoming = try await CarrierTransport.receive(id, account: selected, pages: 3, warnings: &warnings, coverActive: !force)
            }
            else if id == "fengchao" { incoming = try await NativeFengchao.packages(accountID: selected) }
            else { incoming = try await NativeMiExpress.packages(manual: force) }
            let prepared = await Task.detached(priority: .utility) {
                incoming.map { value in
                    var row = value
                    row.tracks = TrackMerge.ordered(value.tracks)
                    return row
                }
            }.value
            // A background expiration must not merge stale results or update
            // sync-success state after its parent task was cancelled.
            try Task.checkCancellation()
            if id != "mi" {
                let kind = id == "cainiao" ? "taobao" : id
                guard ParcelAccounts.canSync(kind, accountID: selected),
                      ParcelAccounts.syncGeneration(selected) == generation,
                      id != "pdd" || PddAccountProtection.webAccessAllowed,
                      id != "cainiao" || (UserDefaults.standard.object(forKey: "native.platform.enabled.cainiao") as? Bool) != false else {
                    // A removed account can finish an in-flight network
                    // request; never restore its deleted parcels afterward.
                    throw CancellationError()
                }
            }
            if cooldown.active { warnings.append(AccountQueryState.limited.rawValue) }
            let baselineKey = "native.sync.baseline." + id + "." + selected
            let hadBaseline = UserDefaults.standard.bool(forKey: baselineKey)
            let syncedAt = Date().timeIntervalSince1970
            if warnings.isEmpty { UserDefaults.standard.set(syncedAt, forKey: "native.home.lastRefresh") }
            let count = merge(prepared, notifyNewArrival: hadBaseline)
            if warnings.isEmpty && count == 0 { ParcelStore.shared.publishWidgetTimestamp() }
            if warnings.isEmpty { UserDefaults.standard.set(true, forKey: baselineKey) }
            let result = NativeSyncResult(
                name: ["jdexpress","sf"].contains(id) ? CarrierFeed.label(id) : id == "pdd" ? "拼多多驿站包裹" : (id == "cainiao" ? "菜鸟" : (id == "fengchao" ? "丰巢" : "小米")),
                found: incoming.count, imported: count, errors: warnings)
            UserDefaults.standard.set(result.description, forKey: "native.sync.result." + id)
            UserDefaults.standard.set(result.description, forKey: "native.sync.result." + id + "." + selected)
            let needsVerification = warnings.contains { $0.contains("验证") }
            let state: AccountQueryState = cooldown.active ? .limited :
                (needsVerification ? .challenge : (warnings.isEmpty ? .verified : .partial))
            state.save(id == "pdd" ? "pddStation" : id, selected)
            ParcelRunLog.record(id, "列表 \(incoming.count) 件，更新 \(count) 件，缺项 \(warnings.count)，耗时 \(Int((syncedAt - now) * 1000)) 毫秒")
            guard warnings.isEmpty else {
                UserDefaults.standard.set(syncedAt + 300, forKey: retryKey)
                return result
            }
            UserDefaults.standard.set(syncedAt, forKey: "native.sync.success." + id)
            UserDefaults.standard.set(syncedAt, forKey: "native.sync.success." + id + "." + selected)
            UserDefaults.standard.removeObject(forKey: retryKey)
            UserDefaults.standard.removeObject(forKey: failuresKey)
            return result
        } catch {
            // Cancellation is a scheduler decision, not a provider failure.
            // Propagate it so the background task can stop without poisoning
            // the account's exponential backoff.
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            if id != "mi" && (!ParcelAccounts.canSync(id, accountID: selected) ||
                ParcelAccounts.syncGeneration(selected) != generation) { throw CancellationError() }
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain &&
               nsError.code == NSURLErrorCancelled { throw error }
            // Account-scoped exponential backoff prevents a failing platform
            // from blocking unrelated accounts. Manual force bypasses it.
            let failures = min(7, UserDefaults.standard.integer(forKey: failuresKey) + 1)
            UserDefaults.standard.set(failures, forKey: failuresKey)
            let isAuthFailure: Bool
            var state: AccountQueryState = cooldown.active ? .limited : .unavailable
            if let nativeError = error as? NativeSyncError {
                switch nativeError {
                case .noLogin:
                    isAuthFailure = true
                    state = .expired
                case .verify:
                    isAuthFailure = true
                    state = .challenge
                default: isAuthFailure = false
                }
            } else {
                isAuthFailure = false
            }
            state.save(id == "pdd" ? "pddStation" : id, selected)
            ParcelRunLog.record(id, state.rawValue + "，连续失败 \(failures) 次", level: "警告")
            let base = min(21_600.0, 300.0 * pow(2.0, Double(failures - 1)))
            let delay = isAuthFailure ? 24 * 3600.0 :
                base * Double.random(in: 0.8...1.2)
            UserDefaults.standard.set(Date().timeIntervalSince1970 + delay,
                                      forKey: retryKey)
            let detail = error.localizedDescription
            UserDefaults.standard.set(detail, forKey: "native.sync.result." + id)
            UserDefaults.standard.set(detail, forKey: "native.sync.result." + id + "." + selected)
            Task { await ParcelNotifications.notifySyncFailure(platform: id, accountID: selected, scope: id == "pdd" ? "驿站包裹" : "") }
            throw error
        }
    }

    // Scripting utils/platformSync.ts and utils/codes.ts compatibility.
    static func codeKey(_ raw: String) -> String {
        let half = raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
        return half.filter { !$0.isWhitespace && !"-－—_".contains($0) }.uppercased()
    }
    static func normalizedCode(_ raw: String) -> String {
        let prefix = #"^(取件码|提货码|取货码|自提码|凭码)[:：\s]*"#
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: prefix, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let locker = TrackMerge.lockerCode(trimmed) { return locker }
        let garbage = ["needsms", "need sms", "none", "null", "undefined",
                       "待出码", "待生成", "暂无", "无", "--", "—", "/", "0"]
        guard !garbage.contains(trimmed.lowercased()),
              trimmed.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{1,19}$"#, options: .regularExpression) != nil
        else { return "" }
        return trimmed
    }
    static func isAggregator(_ source: String?) -> Bool {
        ["cainiao", "fengchao", "mi", "jdexpress", "sf"].contains(source ?? "")
    }
    static func arrivalKind(_ text: String) -> String {
        if Parcel.intermediateStage(text) != nil { return "transit" }
        // "已签收" can mean an express station signed on behalf of the user.
        // Only unequivocal pickup wording should mark an item as collected.
        if Parcel.confirmsRecipientPickup(text) { return "picked" }
        if Parcel.confirmsStationSignature(text) { return "signed" }
        if text.contains("揽收") { return "transit" }
        if Parcel.isStationArrival(text) || ["凭取件码", "请及时领取"].contains(where: text.contains) { return "arrived" }
        return "transit"
    }

    // Updates should supplement, not overwrite user decisions. Source loyalty,
    // code merging, deduplication, transit history and pickup statuses follow
    // the supplied original platformSync.ts and codes.ts design.
    @discardableResult static func merge(
        _ rows: [NativeSyncParcel], notifyNewArrival: Bool = false
    ) -> Int {
        let store = ParcelStore.shared
        var changed = 0
        var newArrivalNotifications = 0
        // A later duplicate from the same batch must not recreate a rejected waybill.
        var excludedWaybills = Set<String>()
        var notificationChanges: [(Parcel?, Parcel)] = []
        var pendingWrites: [Parcel] = []
        guard !rows.isEmpty else { return 0 }
        var working = store.snapshot.parcels
        // Keep indices stable by appending new working rows. Persist in the original batch order.
        var mailIndex: [String: Int] = [:]
        for (index, parcel) in working.enumerated() {
            guard let mail = parcel.mailNo, !mail.isEmpty else { continue }
            let key = Parcel.waybill(mail)
            if mailIndex[key] == nil { mailIndex[key] = index }
        }
        var inserted = 0
        var updated = 0
        var historicalSkipped = 0
        let cutoff = Date().timeIntervalSince1970 * 1000 - 14 * 24 * 3600 * 1000
        // A cancellation supersedes earlier checkpoints even without a waybill.
        func cancelledJD(_ row: NativeSyncParcel) -> Bool {
            row.source == "jd" && !row.orderID.isEmpty &&
                [row.orderStatus, row.latest, TrackMerge.latest(row.tracks)?.text ?? ""]
                    .contains(where: ShipmentImport.cancelledWaybill)
        }
        let cancelledOrders = Set(rows.filter(cancelledJD).map { $0.accountID + ":" + $0.orderID })
        for row in rows {
            if !row.accountID.isEmpty && row.source != "mi",
               !ParcelAccounts.canSync(row.source, accountID: row.accountID) { continue }
            let mail = Parcel.waybill(row.mailNo)
            let newestNode = TrackMerge.latest(row.tracks)
            let routeText = newestNode?.text ?? (row.latest.isEmpty ? row.orderStatus : row.latest)
            let intermediate = Parcel.intermediateStage(routeText) != nil
            let code = intermediate ? "" : normalizedCode(row.code)
            let jdCancellation = cancelledJD(row)
            if row.source == "jd", !jdCancellation,
               cancelledOrders.contains(row.accountID + ":" + row.orderID) { continue }
            let verifiedOrderProgress = row.source == "jd" &&
                row.verifiedJDOrderLogistics &&
                row.orderID.range(of: #"^\d{8,}$"#, options: .regularExpression) != nil &&
                !row.latest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard SyncJSON.isMail(mail) || (row.arrived && !code.isEmpty) ||
                verifiedOrderProgress || jdCancellation else { continue }
            let scopedAccount = row.accountID
            let orderPrefix = scopedAccount.isEmpty ||
                scopedAccount == ParcelAccounts.legacyID(row.source) ?
                row.source : row.source + ":" + scopedAccount
            let orderKey = row.orderID.isEmpty ? "" : orderPrefix + ":" + row.orderID
            // Manual delete is a user decision: never silently re-import this
            // shipment on the next platform refresh.
            guard !store.isDeletedShipment(source: row.source, order: orderKey,
                                           mail: mail, code: code, station: row.station)
            else { continue }
            // Latest provider state takes precedence over old route events.
            let currentStatus = row.latest.isEmpty ? (row.tracks.first?.text ?? "") : row.latest
            let newestTrack = newestNode?.text ?? ""
            let trackingStatus = Parcel.trackingStatus(newestNode?.text ?? currentStatus,
                                                       reported: newestNode?.status, summary: row.summaryStatus)
            let trackKind = arrivalKind(newestTrack)
            let kind = trackKind == "picked" ? "picked" : (trackKind == "arrived" ? "arrived" : arrivalKind(currentStatus))
            let stationFeed = row.pddStation?.hasPickupCode == true || row.source == "fengchao"
            let wasArrived = !intermediate && (trackingStatus == .pending || kind == "arrived" ||
                (row.arrived && (stationFeed || !ShipmentImport.movingEvidence(routeText))))
            let signals = [row.latest, newestTrack, row.orderStatus]
            let cancelled = signals.contains(where: ShipmentImport.cancelledWaybill)
            let reverse = row.source == "pdd" && (row.summaryStatus == .returned ||
                newestNode?.status == .returned || signals.contains(where: ShipmentImport.reverseShipment) ||
                row.tracks.contains { ShipmentImport.reverseShipment($0.text) })
            let completedPdd = row.source == "pdd" && ShipmentImport.pddCompleted(row.orderStatus)
            let inactiveCN = row.source == "cainiao" && ["已拒收", "已退回", "已丢失"].contains(row.latest)
            let closure: String?
            if inactiveCN { closure = row.latest }
            else if cancelled { closure = "已取消" }
            else if reverse { closure = "退货物流" }
            else if completedPdd && !wasArrived && row.tracks.isEmpty { closure = "订单已完成" }
            else {
                closure = ["已取消", "退款成功", "已关闭", "退货成功"].first { marker in
                    [row.latest, row.orderStatus].contains { text in
                        if marker == "已取消" { return false }
                        return text.contains(marker)
                    }
                }
            }
            let normalizedMail = SyncJSON.isMail(mail) ? mail : ""
            if excludedWaybills.contains(normalizedMail) { continue }
            let byMail = normalizedMail.isEmpty ? nil : mailIndex[normalizedMail].map { working[$0] }
            let byOrder = byMail != nil || orderKey.isEmpty ? nil : working.first {
                $0.allOrderIDs.contains(orderKey) &&
                    (mail.isEmpty || ($0.mailNo ?? "").isEmpty ||
                     Parcel.waybill($0.mailNo ?? "") == normalizedMail)
            }
            let byCode = (byMail == nil && byOrder == nil && wasArrived && !code.isEmpty && !row.station.isEmpty &&
                row.station != "其他驿站") ? working.first {
                    ($0.mailNo ?? "").isEmpty && $0.isPending && $0.createdAt >= cutoff &&
                    codeKey($0.code) == codeKey(code) && $0.stationText == row.station &&
                    ($0.pddStations?[scopedAccount]?.orderSN.isEmpty != false ||
                        $0.pddStations?[scopedAccount]?.orderSN == row.pddStation?.orderSN) &&
                    (($0.linkedAccounts ?? []).isEmpty || $0.linkedAccounts?.contains(scopedAccount) == true)
            } : nil
            let priorStation = (byMail == nil && byOrder == nil && row.source == "pdd" && !scopedAccount.isEmpty) ? working.first {
                guard ($0.mailNo ?? "").isEmpty, let ref = $0.pddStations?[scopedAccount],
                      !ref.orderSN.isEmpty else { return false }
                return ref.orderSN == row.pddStation?.orderSN && codeKey($0.code) == codeKey(code)
            } : nil
            let previous = byMail ?? byOrder ?? priorStation ?? byCode
            if let closure {
                if jdCancellation {
                    guard let old = previous, old.allOrderIDs.contains(orderKey),
                          old.retainedLocally != true, old.allOrderIDs.count == 1,
                          old.trackingAccountIDs.count <= 1 else { continue }
                    if normalizedMail.isEmpty && working.filter({ $0.allOrderIDs.contains(orderKey) }).count != 1 {
                        continue // A single order may have several independent shipments.
                    }
                }
                // A completed purchase is not proof of station pickup or delivery of a split shipment.
                if closure == "订单已完成" {
                    guard let old = byMail, old.isTransit, old.allOrderIDs.contains(orderKey),
                          old.allOrderIDs.count == 1, old.pddStations?.isEmpty != false,
                          old.trackingAccountIDs.count <= 1,
                          old.retainedLocally != true else { continue }
                }
                if closure != "订单已完成" {
                    // Compare real event times, never the local refresh time.
                    if let existing = byMail ?? byOrder ?? priorStation,
                       let known = TrackMerge.latest(existing.trackNodes).flatMap({ TrackMerge.date($0.time) }),
                       let incoming = row.providerEvent ?? newestNode.flatMap({ TrackMerge.date($0.time) }),
                       incoming < known { continue }
                    if !normalizedMail.isEmpty { excludedWaybills.insert(normalizedMail) }
                }
                // Pickup codes are reused. Never close a parcel solely on a code match.
                if var existing = byMail ?? byOrder ?? priorStation, !existing.isDone, !existing.isSigned, existing.closed != closure {
                    existing.closed = closure
                    notificationChanges.removeAll { $0.1.uuid == existing.uuid }
                    SyncProgress.shared.changed(existing.uuid, new: false)
                    pendingWrites.append(existing)
                    if let index = working.firstIndex(where: { $0.uuid == existing.uuid }) { working[index] = existing }
                    ParcelNotifications.cancel(existing.uuid)
                    changed += 1
                    updated += 1
                }
                continue
            }
            // A stale active snapshot should not restore a pickup alert for a closed parcel.
            if let reason = previous?.closed, !reason.isEmpty { continue }
            // Do not create records from completed historical orders.
            // Existing records still receive completed/signed tracking updates.
            let finishedOrder = ShipmentImport.finishedOrder(row.orderStatus)
                || (row.orderStatus.contains("已签收") && !wasArrived)
            if let old = previous, let known = TrackMerge.latest(old.trackNodes).flatMap({ TrackMerge.date($0.time) }),
               let event = row.providerEvent ?? newestNode.flatMap({ TrackMerge.date($0.time) }),
               event < known, (newestNode.flatMap({ TrackMerge.date($0.time) }) ?? .distantPast) < known,
               !wasArrived && row.title.isEmpty { continue }
            if row.source == "cainiao", !wasArrived, row.tracks.isEmpty, trackingStatus == nil {
                let generic = ShipmentImport.genericTransit(row.latest)
                if row.emptyCainiaoDetail && (generic || !ShipmentImport.movingEvidence(row.latest)) {
                    // Reclassify only an uncorroborated Cainiao placeholder.
                    // Do not erase a real scan, a terminal state or another platform's data.
                    if var old = byMail, old.source == "cainiao", old.isTransit,
                       old.trackNodes.isEmpty, old.allOrderIDs.isEmpty, old.retainedLocally != true,
                       ShipmentImport.genericTransit(old.trackLatest ?? ""),
                       let index = mailIndex[normalizedMail] {
                        old.trackLatest = nil
                        working[index] = old
                        pendingWrites.append(old)
                        SyncProgress.shared.changed(old.uuid, new: false)
                        changed += 1
                        updated += 1
                    }
                    continue
                }
                if generic, previous?.lifecycle == .unknown { continue }
                if previous != nil && !ShipmentImport.movingEvidence(row.latest) { continue }
            }
            if previous == nil && row.source == "cainiao" && !wasArrived {
                let hasMovement = ShipmentImport.movingEvidence(row.latest) || ShipmentImport.movingEvidence(newestTrack)
                let genericOnly = row.tracks.isEmpty && row.providerEvent == nil && row.company.isEmpty &&
                    ["运输中", "TRANSIT", "IN_TRANSIT", "TRANSPORT"].contains(row.latest.uppercased())
                if !hasMovement || genericOnly {
                    historicalSkipped += 1
                    continue
                }
            }
            if previous == nil && row.source == "pdd" && !wasArrived {
                let active = ["已发货", "待收货", "运输中", "派送中", "配送中", "在途", "已揽收", "已揽件"]
                let evidence = [row.orderStatus, row.latest, newestTrack].contains { label in
                    active.contains(where: label.contains)
                }
                if completedPdd || (!evidence && newestNode.flatMap({ TrackMerge.date($0.time) }) == nil) {
                    historicalSkipped += 1
                    continue
                }
            }
            if previous == nil && !wasArrived && row.tracks.isEmpty && row.providerEvent == nil &&
                row.orderDate == nil && !row.verifiedJDOrderLogistics && !["sf","jdexpress"].contains(row.source) &&
                (ShipmentImport.genericTransit(row.latest) || ["已发货", "待收货"].contains(row.latest)) {
                historicalSkipped += 1
                continue
            }
            if previous == nil && ShipmentImport.stale(events: [
                newestNode.flatMap { TrackMerge.date($0.time) }, row.providerEvent, row.orderDate,
                row.arrivalTime.map { Date(timeIntervalSince1970: $0 / 1000) }
            ]) {
                historicalSkipped += 1
                continue
            }
            let finishedDelivery = trackingStatus == .picked || trackingStatus == .delivered ||
                (trackingStatus == .signed && (row.pddStation == nil || code.isEmpty))
            if previous == nil && (kind == "picked" || finishedOrder || finishedDelivery ||
                                  Parcel.confirmsPersonalSignature(currentStatus) ||
                                  trackingStatus == .returned || Parcel.isReturn(currentStatus) || Parcel.isReturn(newestTrack)) {
                historicalSkipped += 1
                continue
            }
            // An old order with no actual route detail should not become a
            // new fake in-transit shipment.
            if previous == nil && !wasArrived && row.latest.isEmpty && row.tracks.isEmpty {
                guard ["已发货", "待收货", "等待收货", "待确认收货", "等待买家确认收货", "运输中", "派送中", "配送中", "在途"]
                    .contains(where: row.orderStatus.contains) else { continue }
            }
            var p = previous ?? Parcel()
            let priorSource = p.source
            if let previous, (previous.linkedAccounts ?? []).isEmpty,
               previous.orderId == nil,
               !["jd", "taobao", "pdd", "cainiao", "fengchao", "mi"].contains(previous.source ?? "") {
                p.retainedLocally = true
            }
            if !orderKey.isEmpty {
                if p.orderId == nil || p.orderId?.isEmpty == true { p.orderId = orderKey }
                p.linkedOrderIDs = Array(Set(p.allOrderIDs + [orderKey])).sorted()
            }
            if !scopedAccount.isEmpty {
                var owners = Set(p.linkedAccounts ?? [])
                owners.insert(scopedAccount)
                p.linkedAccounts = owners.sorted()
            }
            if (p.mailNo ?? "").isEmpty && !normalizedMail.isEmpty { p.mailNo = mail }
            if let ref = row.pddStation { p.addStationReference(ref, account: scopedAccount) }

            let orderFeed = row.source == "pdd" && !orderKey.isEmpty
            let stationOnly = priorSource == "pdd" && previous?.hasPddOrder == false
            let shoppingOrder = !orderKey.isEmpty && !isAggregator(row.source)
            if priorSource == nil || priorSource?.isEmpty == true ||
                (shoppingOrder && (isAggregator(priorSource) || stationOnly || orderFeed)) {
                p.source = row.source
                let names = ["douyin": "抖音商城", "vmall": "华为商城", "mistore": "小米商城", "pdd": "拼多多", "cainiao": "菜鸟", "taobao": "淘宝",
                             "jdexpress": "京东快递", "sf": "顺丰速运", "jd": "京东", "fengchao": "丰巢", "mi": "小米"]
                p.srcApp = SourceApp(id: row.source, name: names[row.source] ?? row.source)
            }
            let preferOrder = orderFeed || (shoppingOrder && stationOnly)
            if !row.title.isEmpty && (p.itemTitle?.isEmpty != false || p.itemTitle == "拼多多订单" ||
                (preferOrder && row.title != "拼多多订单")) { p.itemTitle = row.title }
            if (p.trackCompany == nil || p.trackCompany?.isEmpty == true ||
                ["其他快递", "快递包裹", "未知", "未知快递"].contains(p.trackCompany ?? "")), !row.company.isEmpty {
                p.trackCompany = row.company
            }
            if !row.station.isEmpty && row.station != "其他驿站" {
                p.courierStationName = row.station
                if let station = StationMatcher.match(store.snapshot.stations,
                    text: [row.station, row.latest].joined(separator: " ")) {
                    p.courierStationName = station.courierStationName
                    p.courierStationUuid = station.id
                }
            }
            let incomingDate = newestNode.flatMap { TrackMerge.date($0.time) } ?? row.providerEvent
            let existingDate = TrackMerge.latest(p.trackNodes).flatMap { TrackMerge.date($0.time) }
            let stale = incomingDate.map { $0 < (existingDate ?? .distantPast) } ?? false
            var scans = row.tracks
            if scans.isEmpty, let event = row.providerEvent, !routeText.isEmpty, intermediate || wasArrived {
                scans = [TrackNode(time: String(Int(event.timeIntervalSince1970)), text: routeText,
                                   status: intermediate ? nil : row.summaryStatus)]
            }
            TrackMerge.apply(to: &p, nodes: scans,
                             summary: row.latest.isEmpty ? row.orderStatus : row.latest, summaryStatus: row.summaryStatus,
                             preferIncomingOnTie: preferOrder)
            // A second source may supply the missing code for the same pickup leg.
            let supplementsPickup = p.isPending && p.displayCode.isEmpty && row.tracks.isEmpty &&
                !p.trackNodes.contains { Parcel.intermediateStage($0.text) != nil }
            let acceptArrival = wasArrived && (!stale || supplementsPickup) && !p.inTransfer
            let shouldStoreCode = acceptArrival && !code.isEmpty && codeKey(code) != codeKey(mail)
            if shouldStoreCode {
                if p.code.isEmpty || p.code == p.mailNo || row.pddStation != nil {
                    if !p.displayCode.isEmpty && !p.codes.contains(p.code) { p.codes.append(p.code) }
                    p.code = code
                }
                if !p.codes.contains(where: { codeKey($0) == codeKey(code) }) { p.codes.append(code) }
                p.codes = Array(p.codes.prefix(3))
            }
            if !row.tracks.isEmpty || verifiedOrderProgress {
                p.trackUpdatedAt = Date().timeIntervalSince1970 * 1000
            }
            if !row.eta.isEmpty && !wasArrived { p.eta = row.eta }

            if !p.pickedByUser {
                if p.latestPickupConfirmed {
                    p.status = 2
                    if p.pickedAt == nil, let node = TrackMerge.latest(p.trackNodes),
                       Parcel.trackingStatus(node.text, reported: node.status) == .picked,
                       let date = TrackMerge.date(node.time) { p.pickedAt = date.timeIntervalSince1970 * 1000 }
                } else if !p.isDone && !p.isSigned && acceptArrival && p.arrivedAt == nil {
                    p.arrivedAt = row.arrivalTime ?? Date().timeIntervalSince1970 * 1000
                }
            }
            if acceptArrival { p.eta = nil; p.etaAt = nil }
            if p.pickedByUser { p.status = 2 }
            // Missing title, ETA, source app, order ID or receiver changes
            // here previously caused genuine server updates to be discarded.
            let contentChanged = p.hasSyncedContentChange(comparedTo: previous)
            if contentChanged || p.trackUpdatedAt != previous?.trackUpdatedAt {
                pendingWrites.append(p)
                let index = working.firstIndex(where: { $0.uuid == p.uuid }) ?? working.count
                if index == working.count { working.append(p) } else { working[index] = p }
                if !normalizedMail.isEmpty { mailIndex[normalizedMail] = index }
                guard contentChanged else { continue }
                SyncProgress.shared.changed(p.uuid, new: previous == nil)
                if previous != nil {
                    notificationChanges.append((previous, p))
                } else if notifyNewArrival && p.isPending && newArrivalNotifications < 3 {
                    // Do not flood the user with old deliveries on a first
                    // account import. Only alert after a successful baseline.
                    newArrivalNotifications += 1
                    notificationChanges.append((nil, p))
                }
                changed += 1
                if previous == nil { inserted += 1 } else { updated += 1 }
            }
        }
        if !pendingWrites.isEmpty { store.applySyncBatch(pendingWrites) }
        if !notificationChanges.isEmpty {
            let changes = notificationChanges
            Task { await ParcelNotifications.notifyBatch(changes) }
        }
        if let source = rows.first?.source, ["jd", "pdd", "cainiao", "taobao"].contains(source), rows.allSatisfy({ $0.source == source }) {
            ParcelRunLog.record(source, "物流合并结果：新增 \(inserted) 件，更新 \(updated) 件，跳过历史或已完成物流 \(historicalSkipped) 件")
        }
        return changed
    }

    // Native port of the exact three identity-code endpoints in
    // 包裹助手(1).scripting/utils/identity.ts and utils/pddExpress.ts.
    // These are private H5 interfaces: valid authorization is required and
    // endpoint availability can change. Never fabricate a platform identity.
    struct IdentityResult {
        var code: String
        var expiresAt: Date
        var certified: Bool?
        var name: String?
        var maskedID: String?
        var mobile: String?
    }
    // Accept identity codes in verified Cainiao fields across nested H5 shapes.
    // Do not substitute an order number, pickup code, or fabricated barcode.
    private static func cainiaoIdentityCode(_ value: Any?, depth: Int = 0) -> String? {
        guard depth < 8 else { return nil }
        if let dict = value as? [String: Any] {
            let fields = ["identityCode", "identity_code", "identityCodeValue",
                          "realNameIdentityCode", "realnameIdentityCode",
                          "barCode", "barcode", "qrCode", "qrcode"]
            for field in fields {
                guard let raw = dict[field] else { continue }
                let code = SyncJSON.str(raw)
                // Identity codes may contain characters outside [A-Z0-9_]
                // and can exceed 64 characters. Do not reject real codes by
                // imposing an invented format.
                if !code.hasPrefix("{"), !code.hasPrefix("["),
                   (4...1024).contains(code.count),
                   !["unknown", "invalid", "null", "undefined", "false", "true"]
                        .contains(code.lowercased()) {
                    return code
                }
                if let result = cainiaoIdentityCode(raw, depth: depth + 1) {
                    return result
                }
            }
            for field in ["model", "data", "result", "identityInfo",
                          "identity", "identityCodeInfo", "body", "value"] {
                if let result = cainiaoIdentityCode(dict[field], depth: depth + 1) {
                    return result
                }
            }
        } else if let list = value as? [Any] {
            for item in list {
                if let result = cainiaoIdentityCode(item, depth: depth + 1) {
                    return result
                }
            }
        } else if let raw = value as? String,
                  (raw.hasPrefix("{") || raw.hasPrefix("[")),
                  let data = raw.data(using: .utf8),
                  let decoded = try? JSONSerialization.jsonObject(with: data) {
            return cainiaoIdentityCode(decoded, depth: depth + 1)
        }
        return nil
    }

    private static func identityData(_ value: Any?) -> [String: Any] {
        let direct = SyncJSON.dict(value)
        let nested = SyncJSON.dict(direct["data"])
        return nested.isEmpty ? direct : nested
    }
    private static func identityCodeIn(_ value: Any?, depth: Int = 0) -> String? {
        guard depth <= 6 else { return nil }
        if let raw = value as? String {
            return raw.range(of: #"^[A-Z]{2}[0-9A-Z]{8,26}$"#,
                             options: .regularExpression) != nil ? raw : nil
        }
        if let rows = value as? [Any] {
            for row in rows {
                if let found = identityCodeIn(row, depth: depth + 1) { return found }
            }
        }
        if let dict = value as? [String: Any] {
            for key in dict.keys.sorted(by: { a, b in
                let ap = a.lowercased().contains("code") || a.lowercased().contains("identity")
                let bp = b.lowercased().contains("code") || b.lowercased().contains("identity")
                return ap && !bp
            }) {
                if let found = identityCodeIn(dict[key], depth: depth + 1) { return found }
            }
        }
        return nil
    }
    private static func identityExpiry(_ value: Any?, depth: Int = 0) -> TimeInterval? {
        guard depth <= 6 else { return nil }
        if let dict = value as? [String: Any] {
            for (key, raw) in dict where key.lowercased().contains("expir") {
                let n = (raw as? NSNumber)?.doubleValue ??
                        Double(SyncJSON.str(raw)) ?? 0
                if n > 0 {
                    // Original Scripting handles second and millisecond durations.
                    let now = Date().timeIntervalSince1970
                    if n > 1_000_000_000_000 { return max(0, n / 1000 - now) }
                    if n > 1_000_000_000 { return max(0, n - now) }
                    return n > 1_000_000 ? n / 1000 : n
                }
            }
            for entry in dict.values {
                if let n = identityExpiry(entry, depth: depth + 1) { return n }
            }
        } else if let rows = value as? [Any] {
            for entry in rows {
                if let n = identityExpiry(entry, depth: depth + 1) { return n }
            }
        }
        return nil
    }
    private static func hasTaobaoCookie() async -> Bool {
        // Scripting tbHasLogin() checks for the presence of stored Taobao
        // cookies; their names vary between Taobao login methods. The signed
        // MTOP response, not a hardcoded cookie-name list, decides validity.
        let cookies = await WebCookieRequest.cookies(
            domain: "taobao.com", accountID: ParcelAccounts.activeID(for: "taobao"))
        return cookies.contains { !$0.name.isEmpty && !$0.value.isEmpty }
    }
    static func hasIdentitySession(_ platform: String) async -> Bool {
        if platform == "pdd" {
            // Use the same account-scoped authorization rule as the settings:
            // small-account H5 credentials may be on pinduoduo.net.
            return await ParcelAccounts.hasSession(
                "pdd", accountID: ParcelAccounts.activeID(for: "pdd"))
        }
        // Scripting checks saved Taobao cookies, while the MTOP response
        // itself verifies whether the actual identity code is available.
        if platform == "cainiao" { return await hasTaobaoCookie() }
        return await ParcelAccounts.hasSession(
            "taobao", accountID: ParcelAccounts.activeID(for: "taobao"))
    }
    static func identityCode(_ platform: String) async throws -> IdentityResult {
        guard ["taobao", "cainiao", "pdd"].contains(platform) else {
            throw NativeSyncError.unavailable("暂不支持该平台身份码")
        }
        guard await hasIdentitySession(platform) else {
            throw NativeSyncError.noLogin(platform == "pdd" ?
                "请先在「账号授权」登录拼多多" : "请先在「账号授权」登录淘宝")
        }
        if platform == "pdd" {
            let result = try await pddJSON(
                "/api/express_trackbox/generate_identification_code",
                body: ["entry_source": "APP"],
                referer: "https://m.pinduoduo.net/mdkd/package?pr_page_from=scheme&tab=ID_CODE",
                accountID: ParcelAccounts.activeID(for: "pdd"))
            let body = SyncJSON.dict(result["result"])
            let code = SyncJSON.str(body["identification_code"])
            guard !code.isEmpty else {
                throw NativeSyncError.badResponse("拼多多接口没有返回身份码，可能需要官方 App 安全验证")
            }
            let raw = (body["expire_mills"] as? NSNumber)?.doubleValue ??
                Double(SyncJSON.str(body["expire_mills"])) ?? 0
            let millis = raw > 0 ? raw : 5 * 60 * 1000
            let mobileInfo = SyncJSON.dict(body["mobile_info"])
            let mobile = SyncJSON.first(mobileInfo,
                ["mobile_desc", "mobile", "mobile_info_desc"])
            let mobileText = mobile.isEmpty ?
                SyncJSON.str(body["mobile_info_desc"]) : mobile
            return IdentityResult(code: code,
                expiresAt: Date().addingTimeInterval(millis / 1000),
                certified: nil, name: nil, maskedID: nil,
                mobile: mobileText.isEmpty ? nil : mobileText)
        }
        if platform == "cainiao" {
            // Matches the uploaded Scripting utils/identity.ts exactly:
            // the genuine code comes from Taobao-cookie MTOP, NOT an H5 page.
            let response = try await mtop(
                "mtop.cainiao.nbpickup.identitycode.get",
                data: ["appName": "GUOGUO", "verifyVersion": "V2"],
                accountID: ParcelAccounts.activeID(for: "taobao"))
            let outer = identityData(response["data"])
            let rawModel = outer["model"]
            // Describe known fields and types only, never their contents.
            func shape(_ value: Any?) -> String {
                guard let value else { return "缺失" }
                if value is NSNull { return "空值" }
                if value is [String: Any] { return "对象" }
                if value is [Any] { return "数组" }
                if value is String { return "字符串" }
                if value is NSNumber { return "数字或布尔值" }
                return "其他类型"
            }
            let direct = SyncJSON.dict(response["data"])
            ParcelRunLog.record("菜鸟身份码", "响应结构：data \(shape(response["data"]))，内层 data \(shape(direct["data"]))，model \(shape(rawModel))")
            let model: [String: Any]
            if let raw = rawModel as? String, let bytes = raw.data(using: .utf8),
               let decoded = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] {
                model = decoded
            } else {
                model = SyncJSON.dict(rawModel)
            }
            let code = SyncJSON.str(model["identityCode"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let hasOtherKnownField = cainiaoIdentityCode(outer) != nil
            let knownFields = ["success", "isSuccess", "resultCode", "errorCode", "errorMsg",
                               "message", "msg", "code", "status", "needLogin", "needAuth",
                               "needVerify", "needBindPhone", "certified", "isCertified",
                               "identityCode", "expireTime", "identityCodeInfo", "identityInfo",
                               "certificated", "weakCertificated", "xnCertificated"]
            let present = knownFields.filter { model[$0] != nil }
            let booleanFields = ["success", "isSuccess", "needLogin", "needAuth", "needVerify",
                                 "needBindPhone", "certified", "isCertified"]
            let flags = booleanFields.compactMap { field -> String? in
                guard let raw = model[field] as? NSNumber,
                      CFGetTypeID(raw) == CFBooleanGetTypeID() else { return nil }
                return field + "=" + (raw.boolValue ? "true" : "false")
            }
            // The previous allowlist hid every field in an actual successful
            // response. Report bounded, schema-like identifiers and types,
            // never field values, arbitrary map keys, URLs or full JSON.
            func schema(_ object: [String: Any]) -> String {
                let keys = object.keys.sorted().prefix(24)
                var hidden = max(0, object.count - keys.count)
                var fields: [String] = []
                for key in keys {
                    guard key.range(of: #"^[A-Za-z][A-Za-z_]{0,39}$"#, options: .regularExpression) != nil else {
                        hidden += 1
                        continue
                    }
                    // Avoid logging opaque identifiers disguised as keys.
                    let lower = key.lowercased()
                    let schemaWords = ["code", "id", "status", "result", "data", "model", "error", "msg",
                                       "message", "success", "auth", "login", "bind", "phone", "mobile",
                                       "cert", "verify", "name", "time", "type", "url", "info", "flag",
                                       "need", "valid", "pickup", "user", "real", "expire", "sign",
                                       "enable", "allow", "support", "scene", "token", "reason", "action"]
                    guard schemaWords.contains(where: { lower.contains($0) }) else {
                        hidden += 1
                        continue
                    }
                    fields.append(key + ":" + shape(object[key]))
                }
                return (fields.isEmpty ? "无可记录字段" : fields.joined(separator: "、")) +
                    (hidden > 0 ? "；其余字段 \(hidden) 项" : "")
            }
            ParcelRunLog.record("菜鸟身份码", "响应字段结构：data[" + schema(outer) + "]，model[" + schema(model) + "]")
            ParcelRunLog.record("菜鸟身份码", "业务已知字段：" + (present.isEmpty ? "无" : present.joined(separator: "、")) +
                "；其他字段 \(max(0, model.count - present.count)) 项；布尔状态：" + (flags.isEmpty ? "无" : flags.joined(separator: "、")))
            let certificationFields = ["certificated", "weakCertificated", "xnCertificated"]
            let certification = certificationFields.compactMap { field -> String? in
                guard let number = model[field] as? NSNumber,
                      number.doubleValue == 0 || number.doubleValue == 1 else { return nil }
                return field + "=" + (number.boolValue ? "true" : "false")
            }
            if !certification.isEmpty {
                ParcelRunLog.record("菜鸟身份码", "认证状态：" + certification.joined(separator: "、"))
            }
            ParcelRunLog.record("菜鸟身份码", "解析检查：model 字段 \(model.count) 项，标准码字段\(shape(model["identityCode"]))，长度 \(code.count)，其他可识别码结构\(hasOtherKnownField ? "存在" : "未识别")，有效期字段\(shape(model["expireTime"]))")
            guard (4...1024).contains(code.count),
                  !code.hasPrefix("{"), !code.hasPrefix("["),
                  !["null", "undefined", "true", "false", "invalid"].contains(code.lowercased()) else {
                if certificationFields.allSatisfy({ field in
                    guard let value = model[field] as? NSNumber else { return false }
                    return value.doubleValue == 0
                }) {
                    throw NativeSyncError.badResponse("菜鸟网页接口认证状态均未通过，未返回有效身份码")
                }
                if certificationFields.contains(where: { model[$0] != nil }) {
                    throw NativeSyncError.badResponse("菜鸟接口仅返回认证状态，未返回有效身份码")
                }
                throw NativeSyncError.badResponse(
                    "菜鸟接口未返回有效身份码，请稍后重试或检查当前授权账号")
            }
            // The reference implementation treats expireTime as seconds.
            let ttl = Double(SyncJSON.str(model["expireTime"])) ?? 600
            guard ttl.isFinite, ttl > 0, ttl <= 86400 else {
                ParcelRunLog.record("菜鸟身份码", "有效期校验未通过：\(!ttl.isFinite ? "非有限数值" : ttl <= 0 ? "非正数" : "超出允许范围")", level: "警告")
                throw NativeSyncError.badResponse("菜鸟身份码有效期异常")
            }
            ParcelRunLog.record("菜鸟身份码", "原生码值与有效期校验通过，有效期来源：\(Double(SyncJSON.str(model["expireTime"])) == nil ? "默认值" : "接口")")
            return IdentityResult(
                code: code,
                expiresAt: Date().addingTimeInterval(ttl),
                certified: nil, name: nil, maskedID: nil, mobile: nil)
        }
        let response = try await mtop(
            "mtop.cainiao.pickup.identity.getIdentityMessage", data: [:],
            accountID: ParcelAccounts.activeID(for: "taobao"))
        let content = identityData(response["data"])
        guard let code = identityCodeIn(content) else {
            throw NativeSyncError.badResponse("淘宝接口没有返回有效身份码")
        }
        let seconds = max(60, identityExpiry(content) ?? 300)
        return IdentityResult(code: code,
            expiresAt: Date().addingTimeInterval(seconds),
            certified: nil, name: nil, maskedID: nil, mobile: nil)
    }

    // The manual search and details screen share the same track endpoints.
    // Returning nil means this source had no verified shipment data.
    static func lookupShipment(_ mail: String, source: String? = nil,
                               accountIDs: [String] = [],
                               pddLookups: [String: PddStationReference] = [:],
                               newerThan: Date? = nil,
                               onPddFailure: ((String, NativeSyncError) -> Void)? = nil) async -> NativeTrackLookup? {
        // A linked station may be the only source of the code, while a
        // different account or platform holds the complete route.
        let manual = ["", "manual", "clipboard", "public", "publictracking", "kdniao", "kuaidi100"].contains(source ?? "")
        func candidates(_ platform: String, allowed: Bool) -> [String] {
            if accountIDs.isEmpty { return allowed ? [ParcelAccounts.activeID(for: platform)] : [] }
            return accountIDs.filter { ParcelAccounts.canSync(platform, accountID: $0) }
        }
        let pdd = candidates("pdd", allowed: source == "pdd")
        let taobao = candidates("taobao", allowed: manual || source == "taobao" || source == "cainiao")
        let firstPdd = !manual && source != "taobao" && source != "cainiao"
        var best: NativeTrackLookup?
        var bestDate: Date?
        var pickup = ""
        var pickupEvent: TrackNode?
        var scans: [TrackNode] = []
        var contributors: [(String, String, Int)] = []
        for platform in (firstPdd ? ["pdd", "taobao"] : ["taobao", "pdd"]) {
            for id in (platform == "pdd" ? pdd : taobao).prefix(3) {
                guard !Task.isCancelled else { return nil }
                if platform == "taobao" && UserDefaults.standard.object(forKey: "native.platform.enabled.cainiao") as? Bool == false { continue }
                let generation = ParcelAccounts.syncGeneration(id)
                let result: NativeTrackLookup
                if platform == "pdd" {
                    let ref = pddLookups[id]
                    do {
                        let detail = try await pddTrack(mail, accountID: id,
                            orderSN: ref?.orderSN ?? "", sourceType: ref?.sourceType ?? "")
                        guard !detail.nodes.isEmpty || detail.status != nil || !detail.code.isEmpty else {
                            throw NativeSyncError.badResponse("未返回可用轨迹")
                        }
                        result = NativeTrackLookup(mailNo: mail, company: detail.company,
                            shipperCode: "", latest: detail.latest, nodes: detail.nodes,
                            summaryStatus: detail.status ?? (detail.code.isEmpty ? nil : .pending), provider: "拼多多", pickupCode: detail.code)
                    } catch {
                        if Task.isCancelled { return nil }
                        let failure = error as? NativeSyncError ?? .unavailable("请求失败")
                        let phase: String
                        switch failure {
                        case .verify: phase = "需要官方验证"
                        case .noLogin: phase = "登录会话无效"
                        case .badResponse: phase = "返回为空、运单不匹配或解析失败"
                        case .unavailable: phase = "请求失败或服务不可用"
                        }
                        ParcelRunLog.record("拼多多", "单件接口：" + phase, level: "警告")
                        onPddFailure?(id, failure)
                        continue
                    }
                } else {
                    guard let detail = await cainiaoTrack(mail, accountID: id),
                          !detail.nodes.isEmpty || !detail.status.isEmpty else { continue }
                    result = NativeTrackLookup(mailNo: mail, company: detail.company, shipperCode: "",
                        latest: detail.status.isEmpty ? (detail.nodes.first?.text ?? "") : detail.status,
                        nodes: detail.nodes, summaryStatus: detail.summaryStatus, provider: "菜鸟",
                        pickupCode: detail.pickup)
                }
                guard ParcelAccounts.canSync(platform, accountID: id), generation == ParcelAccounts.syncGeneration(id) else { continue }
                contributors.append((platform, id, generation))
                let date = TrackMerge.latest(result.nodes).flatMap { TrackMerge.date($0.time) }
                if !result.pickupCode.isEmpty && pickup.isEmpty {
                    pickup = result.pickupCode
                    pickupEvent = TrackMerge.latest(result.nodes)
                }
                scans.append(contentsOf: result.nodes)
                // An unscoped manual search must not fan out after a useful hit.
                if accountIDs.isEmpty && !result.nodes.isEmpty && (date ?? .distantPast) >= (newerThan ?? .distantPast) { return result }
                if best == nil || (best?.nodes.isEmpty == true && !result.nodes.isEmpty) ||
                    (date ?? .distantPast) > (bestDate ?? .distantPast) {
                    best = result
                    bestDate = date
                }
            }
        }
        guard var combined = best, !Task.isCancelled,
              contributors.allSatisfy({ ParcelAccounts.canSync($0.0, accountID: $0.1) &&
                  ParcelAccounts.syncGeneration($0.1) == $0.2 }) else { return nil }
        combined.nodes = TrackMerge.ordered(scans)
        let latest = combined.nodes.first
        let state = Parcel.trackingStatus(latest?.text ?? combined.latest, reported: latest?.status, summary: combined.summaryStatus)
        if Parcel.intermediateStage(latest?.text ?? combined.latest) != nil {
            combined.pickupCode = ""
            combined.summaryStatus = state
            combined.latest = latest?.text ?? combined.latest
        } else if state == .picked || state == .signed || state == .delivered {
            combined.pickupCode = ""
        } else if combined.pickupCode.isEmpty && state == .pending {
            combined.pickupCode = TrackMerge.pickupInRoute(combined.nodes) ??
                (TrackMerge.samePickupLeg(from: pickupEvent, through: combined.nodes) ? pickup : "")
        }
        return combined
    }
}

@MainActor enum CarrierTransport {
    // A single offscreen route page at a time, with short-lived, account-scoped
    // reuse when list enrichment overlaps an individual subscription.
    private struct RouteKey: Hashable {
        let account: String
        let generation: Int
        let number: String
        let tail: String
    }
    private static var routeBusy = false
    private static var recent: [RouteKey: (Date, CarrierFeed.Object)] = [:]
    static func invalidate(_ account: String) {
        recent = recent.filter { $0.key.account != account }
    }

    static func sfRoutes(account: String, numbers: [String], tail: String = "", background: Bool = false) async throws -> CarrierFeed.Object {
        let cooldown = ProviderCooldown("sf", account)
        try cooldown.check()
        let generation = ParcelAccounts.syncGeneration(account)
        guard ParcelAccounts.canSync("sf", accountID: account), !numbers.isEmpty,
              numbers.allSatisfy(SyncJSON.isMail) else { throw CancellationError() }
        var body: [String: Any] = ["waybillNos": numbers, "language":"zh_CN", "mediaCode":"PC.OWF"]
        if numbers.count == 1, tail.range(of: "^[0-9]{4}$", options: .regularExpression) != nil {
            body["mobileLastFourDigits"] = tail
        }
        let signed = SFRouteAuthorization.configured(account)
        let suffix = body["mobileLastFourDigits"] as? String ?? ""
        let keys = numbers.map { RouteKey(account: account, generation: generation, number: $0, tail: suffix) }
        let end = Date().addingTimeInterval(background ? 0.3 : 9)
        while routeBusy {
            guard Date() < end else { throw NativeSyncError.unavailable("顺丰轨迹查询排队超时") }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard generation == ParcelAccounts.syncGeneration(account), ParcelAccounts.canSync("sf", accountID: account) else {
            throw CancellationError()
        }
        try cooldown.check()
        routeBusy = true
        defer { routeBusy = false }
        recent = recent.filter { $0.value.0 > Date() }
        let hits = keys.compactMap { recent[$0]?.1 }
        if hits.count == keys.count { return ["code":0, "result":["waybillRoutes":hits]] }
        let missing = keys.filter { recent[$0] == nil }.map { $0.number }
        body["waybillNos"] = missing
        var root: CarrierFeed.Object
        if signed {
            root = try await fetch("sf", account: account, background: background, routeBody: body)
        } else {
            guard !background else { throw NativeSyncError.unavailable("后台跳过网页查询") }
            root = try await SFRoutePage.query(account: account, body: body)
        }
        try Task.checkCancellation()
        guard ParcelAccounts.canSync("sf", accountID: account),
              generation == ParcelAccounts.syncGeneration(account) else { throw CancellationError() }
        let payload = SyncJSON.dict(root["result"])
        if let restricted = payload["restrictedWaybillNos"] as? [Any], !restricted.isEmpty {
            let error = cooldown.limit()
            if numbers.count == 1 { throw error }
        }
        if SyncJSON.str(root["code"]) == "121" { throw NativeSyncError.noLogin("顺丰登录已过期") }
        guard SyncJSON.str(root["code"]) == "0" else { throw NativeSyncError.unavailable("顺丰轨迹暂不可用") }
        var result = payload
        let groups = SyncJSON.list(payload["waybillRoutes"])
        for group in groups where !SyncJSON.list(group["routes"]).isEmpty {
            let number = Parcel.waybill(SyncJSON.str(group["id"]))
            if let key = keys.first(where: { $0.number == number }) {
                recent[key] = (Date().addingTimeInterval(15), group)
            }
        }
        result["waybillRoutes"] = hits + groups
        root["result"] = result
        if numbers.count == 1, let number = numbers.first, hits.isEmpty {
            if (payload["unauthorizedWaybillNos"] as? [String])?.contains(number) == true {
                throw NativeSyncError.verify(suffix.isEmpty ? "顺丰需要验证收件手机号，请输入后四位" : "顺丰手机号验证未通过，请核对后四位")
            }
            if (payload["invalidWaybillNos"] as? [String])?.contains(number) == true {
                throw NativeSyncError.badResponse("顺丰未识别该运单号")
            }
        }
        return root
    }

    static func fetch(_ platform: String, account: String, page: Int = 1, mail: String? = nil, tail: String = "", background: Bool = false, routeBody: CarrierFeed.Object? = nil) async throws -> CarrierFeed.Object {
        let sf = platform == "sf"
        guard sf || platform == "jdexpress", mail.map(SyncJSON.isMail) ?? true else {
            throw NativeSyncError.badResponse("运单格式错误")
        }
        let generation = ParcelAccounts.syncGeneration(account)
        func current() -> Bool {
            ParcelAccounts.canSync(platform, accountID: account) && ParcelAccounts.syncGeneration(account) == generation
        }
        let cooldown = ProviderCooldown(platform, account)
        try cooldown.check()
        guard current() else { throw CancellationError() }
        let address: String
        var body: Any?
        if sf {
            let path = routeBody != nil ? "waybillRoute/search" : mail.map { "waybill/\($0)/detail" } ?? "waybillList/getPaginatedWaybillList"
            address = "https://www.sf-express.com/sf-service-core-web/service/" + path + "?lang=sc&region=cn&translate=sc"
            if let routeBody { body = routeBody }
            else if mail == nil {
                body = ["pageNo": page, "pageSize": 20, "condition": ["dataType": 1, "supportWaybillStatusNew": true]] as [String: Any]
            }
        } else {
            address = "https://lop-proxy.jd.com/order/" + (mail == nil ? "searchOrderNew" : "queryExpressTraceGroupPublicNew")
            let params: [String: Any]
            if let mail {
                let digits = tail.range(of: "^[0-9]{4}$", options: .regularExpression) != nil ? tail : ""
                params = ["entrance":"JDAPP","client":"2","apiVersion":"1.0.0","source":4,"productType":10,
                          "waybillCode":mail,"phoneLast4":digits,"pin":""]
            } else {
                params = ["operator":"","channelInfo":["versionRequest":0,"orderMedium":"JD-H5","businessEntry":"800"] as [String:Any],
                          "baseCondition":["searchTypeList":[1]],"pageInfo":["pageSize":20,"pageNum":page],
                          "extendProps":["volumeUnit":"M3","version":1] as [String:Any]]
            }
            body = [params]
        }
        guard let url = URL(string: address) else { throw NativeSyncError.badResponse("查询地址无效") }
        let cookies = await WebCookieRequest.mtopCookies(for: url, accountID: account)
        guard current() else { throw CancellationError() }
        guard cookies.contains(where: { sf ? ["loginUser", "remember-me"].contains($0.name) : $0.name == "pt_key" }) else {
            throw NativeSyncError.noLogin(CarrierFeed.label(platform) + "需要重新登录")
        }
        if sf, let mail, !background || SFRouteAuthorization.configured(account) {
            do {
                let root = try await sfRoutes(account: account, numbers: [mail], tail: tail, background: background)
                if !(try CarrierFeed.traces(root, platform: platform, mail: mail)).isEmpty { return root }
            } catch is CancellationError { throw CancellationError() }
            catch NativeSyncError.verify(let message) { throw NativeSyncError.verify(message) }
            catch NativeSyncError.badResponse(let message) { throw NativeSyncError.badResponse(message) }
            catch NativeSyncError.noLogin(let message) { throw NativeSyncError.noLogin(message) }
            catch { /* The independent detail endpoint can still provide status. */ }
            try cooldown.check()
            guard current() else { throw CancellationError() }
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.httpShouldHandleCookies = false
        req.allHTTPHeaderFields = HTTPCookie.requestHeaderFields(with: cookies)
        req.setValue(sf ? "https://www.sf-express.com/chn/sc/waybill/list" : "https://logistics-mrd.jd.com/", forHTTPHeaderField: "Referer")
        if !sf {
            req.setValue("https://logistics-mrd.jd.com", forHTTPHeaderField: "Origin")
            req.setValue("logistics-mrd.jd.com", forHTTPHeaderField: "LOP-DN")
            req.setValue(#"{"appid":158,"ticket_type":"m","biz":"express"}"#, forHTTPHeaderField: "AppParams")
            req.setValue(#"{"appName":"c2c","client":"m"}"#, forHTTPHeaderField: "ClientInfo")
        }
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        if routeBody != nil { try SFRouteAuthorization.sign(&req, account: account) }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: req, delegate: ShopNoRedirect())
        try Task.checkCancellation()
        guard current() else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse, http.url == url else { throw NativeSyncError.badResponse("请求已跳转") }
        try cooldown.checkHTTP(http.statusCode)
        guard http.statusCode == 200, data.count < 8_000_000,
              let root = try JSONSerialization.jsonObject(with: data) as? CarrierFeed.Object else {
            throw NativeSyncError.badResponse("快递服务未返回有效数据")
        }
        let accepted = sf ? SyncJSON.str(root["code"]) == "0" :
            (root["packageReceiveData"] != nil || root["data"] is CarrierFeed.Object)
        if accepted, let headers = http.allHeaderFields as? [String: String] {
            let updates = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
            try await WebCookieRequest.applyRotation(updates, sent: cookies, url: url, account: account,
                                                     platform: platform, generation: generation)
            guard current() else { throw CancellationError() }
        }
        return root
    }

    static func receive(_ platform: String, account: String, pages: Int, warnings: inout [String], listOnly: Bool = false,
                        coverActive: Bool = false) async throws -> [NativeSyncParcel] {
        let generation = ParcelAccounts.syncGeneration(account)
        let active = Set(ParcelStore.shared.snapshot.parcels.compactMap { parcel -> String? in
            guard coverActive, parcel.isPending || parcel.isTransit, parcel.trackingAccountIDs.contains(account),
                  let mail = parcel.mailNo, parcel.source == platform ||
                    CarrierFeed.service(mail, hint: parcel.shipperCode ?? "") == platform else { return nil }
            return Parcel.waybill(mail)
        })
        var seen = Set<String>()
        var results: [NativeSyncParcel] = []
        for page in 1...pages {
            do {
                if page > 1 { try await Task.sleep(for: .milliseconds(500)) }
                guard ParcelAccounts.syncGeneration(account) == generation else { throw CancellationError() }
                let root = try await fetch(platform, account: account, page: page)
                let rows = try CarrierFeed.records(root, platform: platform)
                let before = results.count
                var unrecognized = 0
                for object in rows {
                    guard let item = CarrierFeed.row(object, platform: platform, account: account) else {
                        unrecognized += 1
                        continue
                    }
                    if seen.insert(item.mailNo).inserted { results.append(item) }
                }
                if unrecognized > 0 { warnings.append("第 \(page) 页有 \(unrecognized) 条未识别的收件记录") }
                let total = Int(SyncJSON.str(SyncJSON.dict(root["result"])["totalPage"]))
                let more = platform == "sf" ? total.map { page < $0 } ?? (rows.count == 20) : rows.count == 20
                if !more || listOnly { break }
                if coverActive && !active.isEmpty && active.isSubset(of: seen) { break }
                if page == pages || (before == results.count && !rows.isEmpty && unrecognized == 0) {
                    warnings.append("收件分页未读完，已保留已读包裹")
                    break
                }
            } catch {
                try Task.checkCancellation()
                if results.isEmpty || error is CancellationError { throw error }
                warnings.append("后续收件列表未完整读取")
                break
            }
        }
        if listOnly { return results }
        if platform == "sf" {
            let numbers = results.filter { !["已签收","已退回","已取件"].contains($0.latest) }.map(\.mailNo)
            for start in stride(from: 0, to: numbers.count, by: 20) {
                guard ParcelAccounts.syncGeneration(account) == generation else { throw CancellationError() }
                let batch = Array(numbers.dropFirst(start).prefix(20))
                do {
                    let root = try await sfRoutes(account: account, numbers: batch)
                    let routeResult = SyncJSON.dict(root["result"])
                    if let invalid = routeResult["invalidWaybillNos"] as? [String], !invalid.isEmpty {
                        warnings.append("顺丰未识别 \(invalid.count) 件运单")
                    }
                    if let locked = routeResult["unauthorizedWaybillNos"] as? [String], !locked.isEmpty {
                        warnings.append("顺丰有 \(locked.count) 件需要验证收件手机号后四位")
                    }
                    var missing = 0
                    for index in results.indices where batch.contains(results[index].mailNo) {
                        let nodes = try CarrierFeed.traces(root, platform: platform, mail: results[index].mailNo)
                        results[index].tracks = nodes
                        if let latest = nodes.first { results[index].latest = latest.text }
                        else { missing += 1 }
                    }
                    if missing > 0 { warnings.append("顺丰有 \(missing) 件暂缺轨迹，保留已有记录") }
                } catch NativeSyncError.verify(let message) {
                    warnings.append(message)
                } catch is CancellationError { throw CancellationError() }
                catch {
                    warnings.append("顺丰轨迹未完整读取，已保留收件列表")
                    break
                }
            }
        }
        return results
    }
}

// Use the site's own route client in the account's isolated store. Never export
// web signing credentials or send the phone suffix to another origin.
@MainActor enum SFRoutePage {
    static let script = #"""
    (() => {
      if (location.origin !== 'https://www.sf-express.com' || location.pathname !== '/chn/sc/waybill/list') return ''
      if (window.__parcelSF) return window.__parcelSF.value
      const loader = Object.keys(window).find(k => /webpackJsonp/i.test(k) && Array.isArray(window[k]))
      if (!loader) return ''
      if (!window.__parcelRequire) {
        window[loader].push([['parcelSF'], {parcelSF: (_, exports, require) => { window.__parcelRequire = require }}, [['parcelSF']]])
      }
      const cache = window.__parcelRequire?.c
      if (!cache) return ''
      for (const mod of Object.values(cache)) {
        let api
        try {
          api = Object.values(mod.exports || {}).find(v => typeof v?.queryRoutesSearch === 'function' && typeof v.queryRPDetail === 'function')
        } catch { continue }
        if (!api) continue
        const state = window.__parcelSF = {value:''}
        Promise.resolve().then(() => api.queryRoutesSearch(PARCEL_INPUT)).then(response => {
          const result = response?.result || {}
          state.value = JSON.stringify({code:response?.code, result:{
            waybillRoutes:result.waybillRoutes || [],
            invalidWaybillNos:result.invalidWaybillNos || [],
            restrictedWaybillNos:result.restrictedWaybillNos || [],
            unauthorizedWaybillNos:result.unauthorizedWaybillNos || []
          }})
        }).catch(() => { state.value = '{}' })
        break
      }
      return ''
    })()
    """#

    static func query(account: String, body: [String: Any]) async throws -> CarrierFeed.Object {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = ParcelAccounts.websiteDataStore(for: account)
        let web = WKWebView(frame: .zero, configuration: configuration)
        defer { web.stopLoading() }
        let json = try JSONSerialization.data(withJSONObject: body)
        let code = script.replacingOccurrences(of: "PARCEL_INPUT", with: String(decoding: json, as: UTF8.self))
        web.load(URLRequest(url: URL(string: "https://www.sf-express.com/chn/sc/waybill/list")!, timeoutInterval: 7))
        // A suspended WebKit process may never complete an evaluation.
        // Poll the callback state so task expiration still cancels promptly.
        let generation = ParcelAccounts.syncGeneration(account)
        let deadline = Date().addingTimeInterval(8)
        var pending = false
        var value = ""
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(250))
            guard ParcelAccounts.canSync("sf", accountID: account),
                  generation == ParcelAccounts.syncGeneration(account) else { throw CancellationError() }
            if !value.isEmpty {
                if let root = try JSONSerialization.jsonObject(with: Data(value.utf8)) as? CarrierFeed.Object { return root }
                break
            }
            guard !pending, web.url?.host == "www.sf-express.com", web.url?.scheme == "https" else { continue }
            pending = true
            web.evaluateJavaScript(code) { result, _ in
                pending = false
                value = result as? String ?? ""
            }
        }
        throw NativeSyncError.unavailable("顺丰轨迹页暂不可用")
    }
}

// Optional credentials explicitly supplied for this endpoint. Sign exactly the
// bytes sent to the carrier. No shared web-client secret is shipped in the app.
@MainActor enum SFRouteAuthorization {
    static func configured(_ account: String) -> Bool {
        !NativeTracking.get("sf.id." + account).isEmpty && !NativeTracking.get("sf.secret." + account).isEmpty
    }
    static func clear(_ account: String) {
        NativeTracking.save("sf.id." + account, value: "")
        NativeTracking.save("sf.secret." + account, value: "")
        CarrierTransport.invalidate(account)
    }
    static func sign(_ request: inout URLRequest, account: String) throws {
        let id = NativeTracking.get("sf.id." + account)
        let secret = NativeTracking.get("sf.secret." + account)
        guard request.url?.host == "www.sf-express.com", request.url?.scheme == "https",
              request.url?.path == "/sf-service-core-web/service/waybillRoute/search",
              !id.isEmpty, !secret.isEmpty, let data = request.httpBody else {
            throw NativeSyncError.unavailable("顺丰轨迹授权不可用")
        }
        let nonce = String((0..<6).map { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement()! })
        let timestamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        let body = String(decoding: data, as: UTF8.self)
        let input = "appId=\(id)&appSecret=\(secret)&body=\(body)&nonce=\(nonce)&timestamp=\(timestamp)"
        let signature = Insecure.MD5.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
        for (name, value) in ["appId":id, "nonce":nonce, "timestamp":timestamp, "sign":signature] {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }
}
