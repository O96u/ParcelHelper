import SwiftUI
import WebKit
import Security

struct ShopSyncStatus: View {
    @AppStorage private var message: String

    init(platform: String, accountID: String) {
        _message = AppStorage(wrappedValue: "", "native.sync.result." + platform + "." + accountID)
    }

    var body: some View {
        if !message.isEmpty {
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
    }
}

enum DouyinMallSession {
    static func loginDomain(_ domain: String) -> Bool {
        let host = domain.lowercased()
        return host == "douyin.com" || host.hasSuffix(".douyin.com")
    }

    static func loginVerified(_ cookies: [HTTPCookie], excluding previous: Set<String>) -> Bool {
        let live = authorizedCookies(cookies, destination: listURL, consent: true)
        let ids = Set(live.filter { $0.name == "sessionid" }.map { $0.value })
        return ids.count == 1 && ids.isDisjoint(with: previous)
    }

    struct Snapshot: Codable {
        struct Field: Codable {
            let name, value, domain: String
            let expiry: Date
        }
        let account: String
        let fields: [Field]

        init(account: String, cookies: [HTTPCookie], now: Date = Date()) {
            self.account = account
            let limit = now.addingTimeInterval(7 * 86400)
            fields = cookies.map {
                Field(name: $0.name, value: $0.value, domain: $0.domain, expiry: min($0.expiresDate ?? limit, limit))
            }
        }

        func restore(account: String, destination: String, consent: Bool, now: Date = Date()) -> [HTTPCookie] {
            guard !account.isEmpty, self.account == account, consent else { return [] }
            let cookies = fields.compactMap { field -> HTTPCookie? in
                guard field.expiry > now else { return nil }
                return HTTPCookie(properties: [.domain: field.domain, .path: "/", .secure: "TRUE",
                    .name: field.name, .value: field.value, .expires: field.expiry])
            }
            return authorizedCookies(cookies, destination: destination, consent: consent)
        }
    }

    static func backup(live: [HTTPCookie], saved: [HTTPCookie]) -> [HTTPCookie] {
        guard !saved.isEmpty else { return [] }
        if live.isEmpty { return saved }
        // Different session identifiers can represent a different user.
        guard let id = live.first(where: { $0.name == "sessionid" })?.value,
              saved.first(where: { $0.name == "sessionid" })?.value == id else { return [] }
        let fields = Set(live.map { $0.name + "=" + $0.value })
        return fields == Set(saved.map { $0.name + "=" + $0.value }) ? [] : saved
    }

    static func rejected(_ status: Int, _ code: String?, _ message: String) -> Bool {
        guard status == 401 || status == 200, code != "403", code != "429",
              !["安全验证", "验证码", "滑块", "人机验证", "频繁"].contains(where: message.contains) else { return false }
        return status == 401 || ["401", "250000002", "10001010A"].contains(code ?? "") ||
            message.contains("未登录") || message.contains("请重新登录")
    }

    static func refreshed(_ original: [HTTPCookie], response: [HTTPCookie]) -> [HTTPCookie] {
        var result = original
        for cookie in response where ["sessionid", "sessionid_ss", "sid_tt", "sid_guard"].contains(cookie.name) && cookie.path == "/" {
            result.removeAll { $0.name == cookie.name }
            guard !cookie.value.isEmpty, (cookie.expiresDate ?? .distantFuture) > Date() else { continue }
            var props: [HTTPCookiePropertyKey: Any] = [.domain: ".douyin.com", .path: "/", .secure: "TRUE",
                .name: cookie.name, .value: cookie.value]
            if let expiry = cookie.expiresDate { props[.expires] = expiry }
            if let updated = HTTPCookie(properties: props) { result.append(updated) }
        }
        return authorizedCookies(result, destination: listURL, consent: true)
    }

    static let listURL = "https://ec.ecombdapi.com/order/yata/orderListQuery"
    static func preference(_ account: String) -> String { "native.douyin.mallConsent." + account }
    static func enabled(_ account: String) -> Bool {
        !account.isEmpty && UserDefaults.standard.bool(forKey: preference(account))
    }

    // No free-form URLs, tracking links, redirects or custom headers from the page.
    static func listing(_ address: String) -> Bool? {
        if address == "https://ec.ecombdapi.com/order/yata/orderListQuery" { return true }
        let legacy = #"^https://ec\.snssdk\.com/(?:order/page\?tab=(?:delivery|all)&page=0|logistics/ajaxindex\?id=[0-9]{16,20})&b_type_new=0&device_id=0&is_outside=1\z"#
        return address.range(of: legacy, options: .regularExpression) == nil ? nil : false
    }

    static func authorizedCookies(_ cookies: [HTTPCookie], destination: String, consent: Bool) -> [HTTPCookie] {
        guard consent, listing(destination) != nil else { return [] }
        let allowed = ["sessionid", "sessionid_ss", "sid_tt", "sid_guard"]
        let selected = cookies.filter {
            allowed.contains($0.name) && ["douyin.com", ".douyin.com", "www.douyin.com"].contains($0.domain.lowercased()) &&
            $0.path == "/" && !$0.value.isEmpty && ($0.expiresDate ?? .distantFuture) > Date()
        }
        return selected.contains { $0.name == "sessionid" } ? selected : []
    }
}

@MainActor enum DouyinSessionVault {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.muxui.ParcelHelper.douyin.mall",
         kSecAttrAccount as String: account]
    }

    static func clear(_ account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }

    static func load(_ account: String, destination: String = DouyinMallSession.listURL) -> [HTTPCookie] {
        guard DouyinMallSession.enabled(account), DouyinMallSession.listing(destination) != nil else { return [] }
        var request = query(account)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let snapshot = try? JSONDecoder().decode(DouyinMallSession.Snapshot.self, from: data) else { return [] }
        let cookies = snapshot.restore(account: account, destination: destination, consent: true)
        if cookies.isEmpty { clear(account) }
        return cookies
    }

    static func save(_ account: String, cookies: [HTTPCookie]) {
        guard DouyinMallSession.enabled(account), !cookies.isEmpty,
              let data = try? JSONEncoder().encode(DouyinMallSession.Snapshot(account: account, cookies: cookies)) else { return }
        var request = query(account)
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            request.merge(attributes) { _, new in new }
            status = SecItemAdd(request as CFDictionary, nil)
        }
        if status != errSecSuccess { ParcelRunLog.record("抖音", "本机钥匙串未能保存授权会话", level: "警告") }
    }
}

final class ShopNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Only the isolated reader can request the three read-only mall endpoints.
struct ShopOrderReader: UIViewRepresentable {
    let platform: String
    let accountID: String
    let sequence: Int
    let completion: ([NativeSyncParcel], String?) -> Void

    static func supports(_ id: String) -> Bool { id == "vmall" || id == "mistore" || id == "douyin" }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = ParcelAccounts.webStore(for: platform, accountID: accountID)
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .defaultClient, name: "shopProgress")
        if platform == "douyin" {
            config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .defaultClient, name: "shopRead")
        }
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        let address = platform == "vmall" ? "https://m.vmall.com/member/order" : platform == "mistore" ? "https://m.mi.com/order/list" : "https://www.douyin.com/"
        view.load(URLRequest(url: URL(string: address)!))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.finished = true
        view.configuration.userContentController.removeScriptMessageHandler(forName: "shopProgress", contentWorld: .defaultClient)
        view.configuration.userContentController.removeScriptMessageHandler(forName: "shopRead", contentWorld: .defaultClient)
        view.navigationDelegate = nil
        view.stopLoading()
    }

    private struct Shipment: Decodable {
        let id, mail, title, company, status, code, station: String
        let tracks: [TrackNode]
    }
    private struct Output: Decodable {
        let rows: [Shipment]
        let error: String?
        let cursor: Int
        let diagnostic: String?
        let renew: Bool
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
        let reader: ShopOrderReader
        var finished = false
        private var reading = false
        private var renewed = false
        private let generation: Int
        private var readCount = 0
        private var verifiedCookies: [HTTPCookie] = []
        private func savedCookiesForAccount(_ account: String, matching cookies: [HTTPCookie]) -> [HTTPCookie] {
            let saved = DouyinSessionVault.load(account)
            return Set(saved.map { $0.name + "=" + $0.value }) == Set(cookies.map { $0.name + "=" + $0.value }) ? saved : []
        }
        init(_ reader: ShopOrderReader) {
            self.reader = reader
            self.generation = ParcelAccounts.syncGeneration(reader.accountID)
        }

        private var current: Bool {
            !finished && NativeWebAutoSync.shared.sequence == reader.sequence &&
                NativeWebAutoSync.shared.activeAccountID == reader.accountID &&
                NativeWebAutoSync.shared.activePlatform == reader.platform &&
                ParcelAccounts.canSync(reader.platform, accountID: reader.accountID) &&
                ParcelAccounts.syncGeneration(reader.accountID) == generation
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            let origin = message.frameInfo.securityOrigin
            if message.name == "shopProgress" {
                let host = reader.platform == "vmall" ? "m.vmall.com" : reader.platform == "mistore" ? "m.mi.com" : "www.douyin.com"
                guard current, reading, message.frameInfo.isMainFrame, origin.protocol == "https",
                      origin.host == host, origin.port == 0 || origin.port == 443,
                      let text = message.body as? String, text.utf8.count <= 2_000_000,
                      let rows = try? JSONDecoder().decode([Shipment].self, from: Data(text.utf8)) else {
                    replyHandler(nil, "cancelled"); return
                }
                for row in parcels(rows) {
                    NativeWebAutoSync.shared.checkpoint(row, platform: reader.platform,
                        accountID: reader.accountID, generation: reader.sequence)
                }
                replyHandler(true, nil)
                return
            }
            guard current, reader.platform == "douyin", reading, readCount < (NativeWebAutoSync.shared.activeAutomatic ? 18 : 34),
                  message.frameInfo.isMainFrame, origin.protocol == "https", origin.host == "www.douyin.com",
                  origin.port == 0 || origin.port == 443,
                  let input = message.body as? [String: String], let address = input["url"],
                  let url = URL(string: address), url.scheme == "https", url.port == nil,
                  url.user == nil, url.password == nil, url.fragment == nil else {
                replyHandler(nil, "not available"); return
            }
            guard let listing = DouyinMallSession.listing(address) else {
                replyHandler(nil, "invalid endpoint"); return
            }
            readCount += 1
            Task { @MainActor in
                let account = reader.accountID
                let consent = DouyinMallSession.enabled(account)
                var cookies: [HTTPCookie]
                var backup: [HTTPCookie] = []
                if consent {
                    let page = URL(string: "https://www.douyin.com/")!
                    let saved = await WebCookieRequest.mtopCookies(for: page, accountID: account)
                    guard current, DouyinMallSession.enabled(account) else { replyHandler(nil, "cancelled"); return }
                    let live = DouyinMallSession.authorizedCookies(saved, destination: address, consent: consent)
                    let savedCookies = DouyinSessionVault.load(account, destination: address)
                    cookies = verifiedCookies.isEmpty ? live : verifiedCookies
                    backup = DouyinMallSession.backup(live: cookies, saved: savedCookies)
                    if cookies.isEmpty {
                        cookies = backup
                        backup = []
                    }
                    guard !cookies.isEmpty else { replyHandler(["status": 401, "raw": ""], nil); return }
                } else {
                    cookies = await WebCookieRequest.mtopCookies(for: url, accountID: account)
                }
                guard current else { replyHandler(nil, "cancelled"); return }
                if input["retryLogin"] == "yes" && cookies.isEmpty {
                    ParcelRunLog.record("抖音", "商城未认可网页登录，目标域无可用会话", level: "警告")
                    replyHandler(["status": 401, "raw": ""], nil)
                    return
                }
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
                request.httpShouldHandleCookies = false
                request.setValue(listing ? "https://www.douyin.com/" : "https://haohuo.jinritemai.com/", forHTTPHeaderField: "Referer")
                if !cookies.isEmpty {
                    request.setValue(HTTPCookie.requestHeaderFields(with: cookies)["Cookie"], forHTTPHeaderField: "Cookie")
                }
                if listing {
                    guard let body = input["body"], body.utf8.count <= 65536 else { replyHandler(nil, "invalid page"); return }
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.httpBody = Data(body.utf8)
                }
                do {
                    let configuration = URLSessionConfiguration.ephemeral
                    configuration.httpCookieStorage = nil
                    configuration.urlCredentialStorage = nil
                    configuration.urlCache = nil
                    let session = URLSession(configuration: configuration)
                    defer { session.invalidateAndCancel() }
                    for attempt in 0...1 {
                        let (data, response) = try await session.data(for: request, delegate: ShopNoRedirect())
                        guard current, consent == DouyinMallSession.enabled(account),
                              let http = response as? HTTPURLResponse, http.url == url, data.count <= 8_000_000,
                              let raw = String(data: data, encoding: .utf8) else { replyHandler(nil, "invalid response"); return }
                        if consent && listing {
                            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                            let code = (object?["status_code"] ?? object?["code"] ?? object?["st"]).map { String(describing: $0) }
                            let message = ["msg","status_msg","message"].compactMap { object?[$0] as? String }.joined()
                            if DouyinMallSession.rejected(http.statusCode, code, object == nil ? String(raw.prefix(1500)) : message) {
                                if attempt == 0 && !backup.isEmpty && !Task.isCancelled {
                                    cookies = backup
                                    request.setValue(HTTPCookie.requestHeaderFields(with: cookies)["Cookie"], forHTTPHeaderField: "Cookie")
                                    ParcelRunLog.record("抖音", "使用同账号已验证会话重试一次")
                                    continue
                                }
                                verifiedCookies = []
                                if !savedCookiesForAccount(account, matching: cookies).isEmpty { DouyinSessionVault.clear(account) }
                                AccountQueryState.expired.save("douyin", account)
                            } else if http.statusCode == 200, code == "0",
                                      let payload = object?["data"], !(payload is NSNull) {
                                let headers = http.allHeaderFields as? [String: String] ?? [:]
                                let updates = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
                                let fresh = DouyinMallSession.refreshed(cookies, response: updates)
                                if fresh.isEmpty { DouyinSessionVault.clear(account) }
                                else if verifiedCookies.isEmpty || !updates.isEmpty {
                                    DouyinSessionVault.save(account, cookies: fresh)
                                }
                                verifiedCookies = fresh
                            }
                        }
                        replyHandler(["status": http.statusCode, "raw": raw], nil)
                        return
                    }
                } catch { replyHandler(nil, "network error") }
            }
        }

        private func parcels(_ rows: [Shipment]) -> [NativeSyncParcel] {
            let platform = reader.platform
            return rows.compactMap { row -> NativeSyncParcel? in
                guard SyncJSON.isMail(row.mail), row.mail != row.id else { return nil }
                var p = NativeSyncParcel(source: platform)
                p.accountID = self.reader.accountID
                p.orderID = row.id
                p.orderStatus = row.status
                p.mailNo = row.mail
                p.title = row.title
                p.company = row.company
                p.tracks = TrackMerge.ordered(row.tracks)
                p.latest = p.tracks.first?.text ?? row.status
                p.code = SyncJSON.pickup(row.code)
                p.station = row.station
                let status = Parcel.trackingStatus(p.latest)
                if status == .picked || status == .delivered || status == .signed { p.code = "" }
                p.arrived = !p.code.isEmpty || (row.status == "待取件" && status != .picked && status != .delivered)
                if p.arrived { p.summaryStatus = .pending }
                return p
            }
        }

        private func end(_ rows: [NativeSyncParcel], _ error: String?) {
            guard !finished else { return }
            finished = true
            if reader.platform == "douyin", let error {
                ParcelRunLog.record("抖音", error, level: "警告")
            }
            reader.completion(rows, error)
        }

        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { end([], "商城网页加载失败，请稍后重试") }
        }
        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            webView(view, didFailProvisionalNavigation: navigation, withError: error)
        }
        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            guard !finished, !reading else { return }
            let platform = reader.platform
            let host = platform == "vmall" ? "m.vmall.com" : platform == "mistore" ? "m.mi.com" : "www.douyin.com"
            guard let url = view.url, url.scheme == "https", url.host == host,
                  url.port == nil || url.port == 443,
                  !url.path.contains("login") || (platform == "douyin" && !DouyinSessionVault.load(reader.accountID).isEmpty) else {
                end([], "请重新登录商城或完成安全验证")
                return
            }
            reading = true
            let key = "native.shop.cursor." + platform + "." + reader.accountID
            let lane = NativeWebAutoSync.shared
            let owner = reader.accountID
            let prefix = (owner == ParcelAccounts.legacyID(platform) ? platform : platform + ":" + owner) + ":"
            var priorities: [String: Int] = [:]
            for parcel in ParcelStore.shared.snapshot.parcels where parcel.isPending || parcel.isTransit {
                for key in parcel.allOrderIDs where key.hasPrefix(prefix) {
                    let id = String(key.dropFirst(prefix.count))
                    priorities[id] = min(priorities[id] ?? 2, parcel.isPending ? 0 : 1)
                }
            }
            let args: [String: Any] = ["manual": !lane.activeAutomatic, "priorities": priorities,
                                       "completed": Array(lane.completedBeforePause(platform, owner)),
                                       "nativeFirst": platform == "douyin" && DouyinMallSession.enabled(reader.accountID),
                                       "platform": platform, "start": max(0, UserDefaults.standard.integer(forKey: key))]
            view.callAsyncJavaScript(ShopOrderReader.script, arguments: args, in: nil, in: .defaultClient) { [weak self] result in
                guard let self, !self.finished else { return }
                guard case .success(let value) = result, let text = value as? String,
                      let output = try? JSONDecoder().decode(Output.self, from: Data(text.utf8)) else {
                    self.end([], "商城订单读取失败，请检查登录状态或稍后重试")
                    return
                }
                if platform == "douyin", let diagnostic = output.diagnostic {
                    ParcelRunLog.record("抖音", String(diagnostic.prefix(150)))
                }
                let parcels = self.parcels(output.rows)
                guard self.current else { return }
                if output.renew && !self.renewed && parcels.isEmpty && UIApplication.shared.applicationState == .active {
                    self.renewed = true
                    self.reading = false
                    ParcelRunLog.record(platform, "订单会话未获确认，刷新当前账号官方页面后重试一次")
                    if view.reloadFromOrigin() == nil { self.end([], output.error) }
                    return
                }
                UserDefaults.standard.set(output.cursor, forKey: key)
                self.end(parcels, output.error)
            }
        }
    }

    static let script = #"""
    const hw = platform === 'vmall';
    const mi = platform === 'mistore';
    const rows = [], orders = new Map(), seen = new Set();
    const full=typeof manual!=='undefined'&&manual;
    const ranks=typeof priorities==='undefined'?{}:priorities;
    const resumed=new Set(typeof completed==='undefined'?[]:completed);
    let cursor = start, error = null;
    const limited='平台限制访问，请等待十分钟后再试';
    const challenge='请在账号页完成平台安全验证';
    const failure=()=>reason==='访问受限'?limited:reason==='需要验证'?challenge:stop;
    let webCount=0,nativeCount=0,http='-',business='-',stage='页面校验',reason='正常';
    const output = () => JSON.stringify({rows, cursor,
      renew:error===stop&&rows.length===0&&['未获登录授权','订单接口未认可登录','会话过期'].includes(reason),
      error:error===stop?failure():error,diagnostic:platform==='douyin'?
      stage+'，HTTP '+http+'，业务码 '+business+'，网页请求 '+webCount+' 次，原生请求 '+nativeCount+' 次，识别订单 '+orders.size+' 笔，有效运单 '+rows.length+' 件，'+reason:undefined});
    const text = v => typeof v === 'string' ? v.trim() : typeof v === 'number' && Number.isSafeInteger(v) ? String(v) : '';
    const list = x => Array.isArray(x) ? x : [];
    const valid = (s,id) => /^[A-Za-z0-9-]{8,40}$/.test(s) && /[0-9]/.test(s) && s !== id && !/^1[3-9][0-9]{9}$/.test(s);
    const stop = platform==='douyin'?(typeof nativeFirst!=='undefined'&&nativeFirst?'抖音商城会话未获确认，请重新登录或完成安全验证':'请在抖音账号页开启「授权此账号查询抖音商城」，或重新登录并完成安全验证'):'请在账号页重新登录或完成商城安全验证';
    const unavailable = hw ? '华为商城未返回可读取的订单，请稍后重试' : mi ? '小米商城未返回可读取的订单，请稍后重试' : '抖音商城未返回可读取的订单，可手动导入物流';
    if (location.origin !== (hw ? 'https://m.vmall.com' : mi ? 'https://m.mi.com' : 'https://www.douyin.com') || window.top !== window)
      {reason="页面来源或登录验证未通过";error=stop;return output()}
    const banner=(document.body?.innerText||'').slice(0,1500);
    const nativeMall=platform==='douyin'&&typeof nativeFirst!=='undefined'&&nativeFirst===true&&window.webkit?.messageHandlers?.shopRead;
    if (/安全验证|滑块验证|人机验证|访问过于频繁/.test(banner)||(!nativeMall&&/请先登录/.test(banner)))
      {reason=/访问过于频繁/.test(banner)?'访问受限':/安全验证|滑块验证|人机验证/.test(banner)?'需要验证':'未获登录授权';error=stop;return output()}

    async function request(url, options={}) {
      const controller = new AbortController(), timer = setTimeout(()=>controller.abort(), 8000);
      try {
        const transport=platform==='douyin'&&window.webkit?.messageHandlers?.shopRead;
        if(platform==='douyin')stage=url.includes('orderListQuery')?'商城列表':url.includes('ajaxindex')?'物流详情':'备用列表';
        const direct=transport&&typeof nativeFirst!=='undefined'&&nativeFirst===true;
        let retryLogin=false;
        for(let attempt=0;attempt<2;attempt++){
          try{
            let response;
            if(!direct&&attempt===0){
              webCount++;
              response=await fetch(url,{...options, credentials:'include', redirect:'error', signal:controller.signal});
            }else{
              nativeCount++;
              const r=await transport.postMessage({url,body:options.body||'',retryLogin:retryLogin?'yes':'no'});
              response={ok:r.status===200,status:r.status,text:async()=>r.raw};
            }
            http=Number.isInteger(response.status)?String(response.status):'-';
            business='-';
            if(response.status===403||response.status===429){reason='访问受限';throw stop}
            if(response.status===401){retryLogin=true;reason='未获登录授权';throw unavailable}
            if(!response.ok){reason='HTTP 请求失败';throw unavailable}
            const raw=await response.text();
            if(/^\s*</.test(raw)&&/安全验证|验证码|人机验证|滑块验证/.test(raw)){reason='需要验证';throw stop}
            const data=JSON.parse(raw.replace(/("(?:order_id|shop_order_id|trackingno|express_sn|orderCode|logisticsRefId|logisticsNumbers)"\s*:\s*)(\d{16,20})(?=\s*[,}])/g,'$1"$2"'));
            const code=String(data.status_code??data.code??data.st??'0');
            business=/^[0-9]{1,10}$/.test(code)?code:'-';
            const msg=data.msg||data.status_msg||data.message||'';
            if(code==='429'||/访问频繁|访问过于频繁/.test(msg)){reason='访问受限';throw stop}
            if(code==='403'||/安全验证|验证码|人机验证|滑块验证/.test(msg)){reason='需要验证';throw stop}
            if(/^(250000002|10001010A|401)$/.test(code)||/未登录|请.*登录/.test(msg)){
              retryLogin=true;reason='订单接口未认可登录';throw unavailable;
            }
            if(!hw&&code!=='0'){reason='接口业务异常';throw unavailable}
            if(platform==='douyin'&&!Object.keys(data).some(key=>!['code','st','status_code','status_msg','msg','message'].includes(key)&&data[key]!=null)){reason='响应缺少订单数据';throw unavailable}
            reason=direct||attempt?'原生查询成功':'网页查询成功';
            return data;
          }catch(e){
            if(e===stop)throw stop;
            if(e!==unavailable)reason=e instanceof SyntaxError?'响应格式异常':'网络请求失败';
            if(direct||attempt||!transport||controller.signal.aborted)throw retryLogin?stop:unavailable;
          }
        }
      } finally {clearTimeout(timer)}
    }
    function miRequest(path, fields) {
      return request('/v1/miorder/'+path, {method:'POST',headers:{'X-User-Agent':'channel/mishop platform/mishop.m'},
        body:new URLSearchParams({client_id:'180100031051',channel_id:'',webp:'1',...fields})});
    }
    function emit(o, mail, company, tracks, code='', station='') {
      mail=text(mail).toUpperCase();
      if(!valid(mail,o.id)||seen.has(mail))return;
      seen.add(mail);
      rows.push({id:o.id,mail,company:text(company).slice(0,50),title:text(o.title).slice(0,120),
        status:o.status,code:/^[A-Za-z0-9-]{3,20}$/.test(code)?code:'',station:text(station).slice(0,100),
        tracks:tracks.filter(t=>t.text).slice(0,60)});
    }
    function step(time, content) {
      return {time:text(time).slice(0,40),text:text(content).replace(/<[^>]+>/g,'').slice(0,500)};
    }
    function csrfCookie(){
      return (document.cookie||'').match(/(?:^|;\s*)CSRF-TOKEN=([^;]+)/)?.[1]||'';
    }
    let csrf=hw?csrfCookie():'';
    async function vmall(path,params){
      const endpoint='https://openapi.vmall.com/';
      for(let attempt=0;attempt<2;attempt++){
        if(!csrf||attempt){
          const ctl=new AbortController(), timer=setTimeout(()=>ctl.abort(),8000);
          try{
            const res=await fetch(endpoint+'csrftoken.js',{credentials:'include',redirect:'error',signal:ctl.signal});
            if(res.status===429||res.status===403){reason='访问受限';throw stop}
            if(!res.ok)throw unavailable;
            const token=(await res.text()).match(/csrftoken\s*=\s*["']([a-zA-Z0-9_-]+)["']/i)?.[1];
            if(!token)throw unavailable;
            document.cookie='CSRF-TOKEN='+token+'; Domain=.vmall.com; Path=/; Secure; SameSite=Lax';
            csrf=token;
          }finally{clearTimeout(timer)}
        }
        const data=await request(endpoint+path,{method:'POST',
          headers:{'Content-Type':'application/json;charset=UTF-8','X-Requested-With':'XMLHttpRequest',CsrfToken:csrf},
          body:JSON.stringify({portal:2,country:'CN',lang:'zh_CN',...params})});
        const result=String(data.resultCode??data.code??'0');
        if(result==='200917'&&!attempt)continue;
        if(result==='200916'||result==='200917'){reason='会话过期';throw stop}
        if(!/^(0+|200)$/.test(result))throw unavailable;
        return data.data??data;
      }
    }
    async function hwOrders(){
      const states={'4':'正在出库','5':'等待发货','501':'部分出库','6':'待收货','601':'部分发货','7':'已完成'};
      const visited=new Set();
      for(let pageNo=1;pageNo<=(full?6:3);pageNo++){
        const data=await vmall('mcp/order/queryOrderListNoneCar',{pageNo,pageSize:10,live:1,queryHis:false,
          optionalDataForEopRtn:['shopBaseInfo'],optionalDataList:['skuCodeTopicDTO'],sortType:'DESC',fromRN:true});
        if(!Array.isArray(data.orderList))throw unavailable;
        const before=visited.size;
        for(const item of data.orderList){
          const id=text(item?.orderCode);
          if(!/^[a-zA-Z0-9-]{6,40}$/.test(id))continue;
          visited.add(id);
          if(String(item.ordBaseExt?.cancelFlag)==='1'||/^[26]$/.test(text(item.deliveryMode)))continue;
          const status=states[text(item.status)||text(item.orderStatus)];
          if(!status||status==='等待发货'||status==='正在出库')continue;
          const goods=list(item.ordItemList??item.orderItemList);
          orders.set(id,{id,status,title:goods[0]?.skuName});
        }
        if(data.orderList.length&&!visited.size)throw unavailable;
        if(visited.size===before||data.orderList.length<10)break;
      }
    }
    async function hwDetails(o){
      const data=await vmall('mcp/v2/order/queryOrderDetail',{orderCode:o.id,live:0,
        optionalDataList:['orderDetail','orderDelivery','orderShipmentList','orderLogisticsList','orderLogList','orderServiceLog'],
        optionalDataForEopRtn:['orderShipmentPackages','fromRN','shippingTimeMsg','storeFlashSendLogistics']});
      if(!data.orderDetail&&!data.orderDetails)throw unavailable;
      if(data.orderDetail?.orderCode!=null&&text(data.orderDetail.orderCode)!==o.id)throw unavailable;
      if(String(data.orderDetail?.ordBaseExt?.cancelFlag)==='1')return;
      const parcels=new Map(), loose=[];
      let budget=10000, ambiguous=false;
      function parse(node,pack,depth){
        if(!node||typeof node!=='object'||depth>14||--budget<0)return;
        if(Array.isArray(node)){for(const child of node)parse(child,pack,depth+1);return}
        if(node.orderCode!=null&&text(node.orderCode)!==o.id)return;
        if(String(node.ordBaseExt?.cancelFlag)==='1')return;
        const info=node.orderLogisticsInfo||node;
        const mail=(text(info.logisticsRefId)||text(info.logisticsNumbers)).toUpperCase();
        if(mail){
          if(!valid(mail,o.id)||(text(info.logisticsType)&&text(info.logisticsType)!=='0')){ambiguous=true;return}
          if(!parcels.has(mail))parcels.set(mail,{company:info.logisticsName||info.expressName,events:[]});
          pack=parcels.get(mail);
        }
        const msg=text(node.logDescription)||text(node.disposeInfo);
        if(msg&&text(node.logType)!=='1'){
          const event=step(node.disposeTimeInfo||node.disposeDate,msg);
          (pack?pack.events:loose).push(event);
        }
        for(const child of Object.values(node))parse(child,pack,depth+1);
      }
      parse(data,null,0);
      if(budget<0)throw unavailable;
      for(const [mail,pack] of parcels){
        const events=!ambiguous&&parcels.size===1&&!pack.events.length?loose:pack.events;
        emit(o,mail,pack.company,events);
      }
    }
    async function miOrders() {
      for(let page=1; page<=(full?6:3); page++){
        const r=await miRequest('order_list',page===1?{type:''}:{type:'',pageindex:page});
        const batch=r.data?.list;
        if(!Array.isArray(batch))throw unavailable;
        const before=orders.size;
        for(const o of batch){
          const id=text(o?.order_id), status=text(o?.order_status_info?.info);
          if(!/^\d{6,32}$/.test(id)||!status||o.pickup_info?.is_pick_up===true||String(o.pickup_info?.is_pick_up)==='1')continue;
          orders.set(id,{id,status,title:o.product?.[0]?.product_name});
        }
        if(batch.length && !orders.size && !batch.every(o=>o?.pickup_info?.is_pick_up))throw unavailable;
        if(orders.size===before||r.data.has_more===false||batch.length<10)break;
      }
    }
    function dyOrders(root) {
      let budget=18000;
      function walk(x,id,depth){
        if(depth>15||--budget<0)return;
        if(typeof x==='string' && /^[\[{]/.test(x) && x.length<500000){
          try{x=JSON.parse(x)}catch{return}
        }
        if(!x || typeof x!=='object')return;
        const own=text(x.shop_order_id)||text(x.order_id);
        if(/^\d{16,20}$/.test(own))id=own;
        if(id&&!orders.has(id))orders.set(id,{id,status:'',title:''});
        const o=orders.get(id);
        if(o){
          if(/^(已取消|已关闭|退款成功)$/.test(text(x.order_status_desc||x.status)))o.closed=true;
          o.title ||= text(x.product_name||x.goods_name||x.item_title||x.product_title);
          o.mail ||= text(x.trackingno||x.tracking_no||x.waybill_no||x.express_no||x.logistics_no);
          o.company ||= text(x.express_company||x.company_name||x.logistics_company);
          o.word ||= ({2:'待发货',3:'已发货',101:'部分发货',5:'交易成功'})[x.shop_order_status||x.order_status];
          if(x.logistics?.trackingno)o.way=x.logistics;
        }
        for(const [key,v] of Object.entries(x).slice(0,150)){
          if(o && /status|state|title|text|desc/i.test(key) && /^(已取消|已关闭|退款成功|待发货|部分发货|已发货|待收货|运输中|派送中|待取件|已签收|交易成功|已完成|已收货)$/.test(text(v)))o.status=text(v);
          if(typeof v==='object'||typeof v==='string'&&/^[\[{]/.test(v))
            walk(v,key.match(/(?:^|_)(\d{16,20})$/)?.[1]||id,depth+1);
        }
      }
      walk(root,'',0);
      for(const o of orders.values())o.status ||= o.word||'';
    }
    const legacy='https://ec.snssdk.com', suffix='&b_type_new=0&device_id=0&is_outside=1';
    function nextPage(root){
      let params,session,end=false,budget=2500;
      function visit(x,depth){
        if(depth>10||--budget<0)return;
        if(typeof x==='string'&&/^[\[{]/.test(x)){try{x=JSON.parse(x)}catch{return}}
        if(!x||typeof x!=='object'||x.order_id||x.shop_order_id)return;
        if(x.query_params)params??=x.query_params;
        if(x.yata_session)session??=x.yata_session;
        if(/^(false|0)$/.test(String(x.has_more)))end=true;
        for(const [k,v] of Object.entries(x)){
          if(!/(?:^|_)\d{16,20}$/.test(k)&&k!=='query_params')visit(v,depth+1);
        }
      }
      visit(root,0);
      return !end&&params?{params,session}:null;
    }
    async function douyinOrders(){
      let partial=false,emptyList=false;
      for(const tab of [3,2,0]){
        let next=null;
        const cursors=new Set();
        const maxPages=full?(tab?8:4):(tab?2:1);
        for(let page=0;page<maxPages;page++){
          const body={ex_params:{is_split:'0',is_in_applet:false,is_in_first_applet_page:false,page_type:'YATA_Android',
            query_type:1,order_list_params:{tab,is_first_enter:!next},hide_guess_you_like:true,
            yata_session_id:next?.session,custom_dynamic_params:{}},yata_version:'1.23.9',query_params:next?.params};
          try{
            const data=await request('https://ec.ecombdapi.com/order/yata/orderListQuery',
              {method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)});
            if(Array.isArray(data.data)&&data.data.length===0)emptyList=true;
            dyOrders(data);
            next=nextPage(data);
            if(!next)break;
            if(orders.size>=100||page+1===maxPages){partial=true;break}
            const token=JSON.stringify(next.params);
            if(cursors.has(token)){partial=true;break}
            cursors.add(token);
          }catch(e){if(e===stop)throw stop;partial=true;break}
        }
        if(orders.size>=100)break;
      }
      if(![...orders.values()].some(o=>o.status||o.mail)){
        for(const tab of ['delivery','all']){
          try{dyOrders(await request(legacy+'/order/page?tab='+tab+'&page=0'+suffix))}
          catch(e){if(e===stop)throw stop;partial=true}
        }
      }
      if(!orders.size&&emptyList&&!partial&&business==='0'){reason='商城未返回订单';return}
      if(!orders.size)throw unavailable;
      if(partial)error='抖音部分订单页未能读取，已保留取得的订单';
    }
    async function details(o){
      if(hw)return hwDetails(o);
      if(mi){
        const detail=(await miRequest('order_view',{order_id:o.id})).data;
        if(!detail||detail.order_id&&text(detail.order_id)!==o.id)throw unavailable;
        for(const d of list(detail.delivers)){
          emit(o,d.express_sn,d.express_name,list(d.express_trace).map(t=>step(t.time,t.track)));
        }
      }else{
        let way=o.way;
        if(!way){
          try{way=(await request(legacy+'/logistics/ajaxindex?id='+o.id+suffix)).data}
          catch(e){if(e===stop||!valid(o.mail||'',o.id))throw e}
        }
        if(way?.order_id&&text(way.order_id)!==o.id)throw unavailable;
        if(way?.shop_order_id&&text(way.shop_order_id)!==o.id)throw unavailable;
        const packs=list(way?.order_section_logistics_list).filter(p=>p.trackingno);
        for(const pack of packs.length?packs:[way||{}]){
          const pick=pack.pick_info||{};
          const events=list(pack.data).map(t=>step(t.ftime||t.time,t.context));
          if(!events.length&&!packs.length){
            for(const section of list(way?.order_section_logistics_list))
              events.push(...list(section.data).map(t=>step(t.ftime||t.time,t.context)));
          }
          emit(o,pack.trackingno||o.mail,pack.name||pack.express_company||o.company,
            events,text(pick.pick_code),pick.pick_site);
        }
      }
    }
    try {
      try{await (hw?hwOrders():mi?miOrders():douyinOrders())}
      catch(e){if(!orders.size||e===stop&&platform!=='douyin')throw e;error=e===stop?stop:'后续订单页未能读取'}
      const active=[...orders.values()].filter(o=>!o.closed&&o.status&&!/取消|关闭|已退款|退款成功|待付|未支付|待发货|等待发货|自提/.test(o.status));
      const done=o=>/已签收|已收货|交易成功|已完成/.test(o.status);
      const rank=o=>ranks[o.id]??(done(o)?3:2);
      active.sort((a,b)=>rank(a)-rank(b));
      if(!hw&&!mi&&active.some(o=>!done(o))) {
        for(let i=active.length-1;i>=0;i--)if(done(active[i])&&rank(active[i])===3)active.splice(i,1);
      }
      const todo=active.filter(o=>!resumed.has(o.id));
      const n=todo.length, budget=full?12:6;
      const groups=[0,1,2,3].map(k=>todo.filter(o=>rank(o)===k)).filter(g=>g.length);
      let spare=budget-groups.length;
      const batch=[];
      for(const group of groups){
        const take=Math.min(group.length,spare+1);
        spare-=take-1;
        const offset=groups.length===1?start:(start%group.length)*take;
        for(let i=0;i<take;i++)batch.push(group[(offset+i)%group.length]);
      }
      for(const order of batch){
        if(error===stop){
          if(platform==='douyin'&&valid(order.mail||'',order.id))emit(order,order.mail,order.company,[]);
          continue;
        }
        const before=rows.length;
        try{await details(order)}
        catch(e){if(e===stop)throw e;error='部分物流详情未能读取'}
        if(rows.length>before&&window.webkit?.messageHandlers?.shopProgress)
          await window.webkit.messageHandlers.shopProgress.postMessage(JSON.stringify(rows.slice(before)));
        cursor=groups.length===1?(cursor+1)%n:start+1;
      }
      if(error!==stop&&n&&!rows.length)error='已发现订单，但未读取到有效运单号';
      if(error!==stop&&!mi&&!hw&&orders.size&&![...orders.values()].some(o=>o.status))error='未识别到抖音订单状态';
    }catch(e){error=e===stop?stop:unavailable}
    return output();
    """#
}
