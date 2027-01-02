import SwiftUI
import WebKit

// Native adaptation of utils/pdd.ts:
// pddDiscoverOrders -> pddFetchPackage(goods_express.html) -> merge.
// Only physical shipments with real tracking numbers or pickup codes are saved.

// Observe the official page's own cabinet response. Never replay requests or store response bodies.
private enum PddCabinet {
    @MainActor static func install(_ configuration: WKWebViewConfiguration) {
        configuration.userContentController.addUserScript(WKUserScript(source: script,
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    static let script = #"""
    (function(){
      if(location.origin!=='https://mobile.yangkeduo.com'||window.top!==window)return;
      function pickup(value){
        const code=String(value||'').replace(/^取件码[:：\s]*/,'').trim();
        if(/^(?:[A-Za-z0-9]{1,4}区[ \t]*)?[0-9]{1,4}号柜[ \t]*[0-9]{4,8}$/.test(code))return code.replace(/\s/g,'');
        return /^[A-Za-z0-9][A-Za-z0-9_-]{1,19}$/.test(code)&&/\d/.test(code)?code:'';
      }
      const station=/^\/mdkd\/package\/?$/.test(location.pathname);
      if(!station&&location.pathname!=='/goods_express.html')return;
      const page=new URL(location.href), order=page.searchParams.get('order_sn');
      if(!order&&!station)return;
      function cabinet(url){
        try{
          const u=new URL(url,location.href);
          if(station){
            if(u.protocol==='https:'&&['mobile.yangkeduo.com','api.pinduoduo.com','m.pinduoduo.net'].includes(u.host)&&
               /\/station\/package\/?$/.test(u.pathname))return u;
          }else if(u.origin===location.origin&&u.pathname.includes('/express/cabinet/'))return u;
        }catch{}
      }
      function accept(u,json){
        if(station){
          const root=[json?.result,json?.data?.result,json?.data,json].find(x=>x&&'combine_list' in Object(x));
          if(!root)return;
          const rows=[];
          for(const group of (Array.isArray(root.combine_list)?root.combine_list:[])){
            for(const item of (Array.isArray(group?.combine_track_list)?group.combine_track_list:[])){
              if(!item||['1','2'].includes(String(item.pickup_status??item.pickupStatus)))continue;
              if([item.is_return,item.is_reverse,item.isReturn,item.is_return_shipping].some(v=>/^(1|true)$/i.test(String(v)))||
                 /退货|退回|寄回|逆向|上门取件|RETURN|REVERSE/i.test([item.shipping_type,item.package_type,item.status_desc,item.shipping_status_desc,item.pickup_status_desc].join(' ')))continue;
              const code=pickup(item.pick_code||item.pickCode||item.pickup_code||item.pickupCode);
              rows.push({mail:String(item.tracking_number||item.trackingNumber||'').trim().toUpperCase(),
                sn:String(item.order_sn||item.orderSn||''),station:String(group.station_name||'').slice(0,100),
                code});
              if(rows.length>=200)break;
            }
            if(rows.length>=200)break;
          }
          window.__phStationRows=rows;
          return;
        }
        const data=json?.result||json?.data?.result||json?.data;
        const code=pickup(data?.code);
        if(!code)return;
        const sn=String(data.order_sn||data.orderSn||u.searchParams.get('order_sn')||'');
        if(sn&&sn!==order)return;
        const mail=String(data.tracking_number||data.trackingNumber||data.mailNo||u.searchParams.get('tracking_number')||'').trim().toUpperCase();
        const target=String(page.searchParams.get('tracking_number')||'').trim().toUpperCase();
        if(mail&&target&&mail!==target)return;
        if(!mail&&(!target||sn!==order))return;
        window.__phCabinet={order,mail:mail||target,code};
      }
      if(window.fetch){
        const original=window.fetch;
        window.fetch=function(input,...args){
          const u=cabinet(input?.url||input), pending=original.call(this,input,...args);
          if(u)pending.then(r=>{if(r.ok&&!r.redirected)return r.clone().json().then(j=>accept(u,j))}).catch(()=>{});
          return pending;
        };
      }
      if(window.XMLHttpRequest){
        const open=XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open=function(method,url,...args){
          const result=open.call(this,method,url,...args), u=cabinet(url);
          if(u)this.addEventListener('load',function(){
            try{if(this.status===200&&this.responseURL===u.href)accept(u,this.responseType==='json'?this.response:JSON.parse(this.responseText))}catch{}
          },{once:true});
          return result;
        };
      }
    })();
    """#
}

fileprivate struct PddDetectedOrder: Codable {
    var shipped: Bool {
        ["待收货", "运输中", "已发货", "派送中", "待取件", "待自提", "配送中"].contains(where: status.contains)
    }
    var orderSn: String
    var trackingNumber: String
    var title: String
    var status: String
    var orderTime: String? = nil
    var company: String? = nil
    var pickupCode: String? = nil
    var station: String? = nil
    var latest: String? = nil
    var tracks: [TrackNode]? = nil
}

private enum PddSyncResult {
    case success([PddDetectedOrder], Int)
    case failure(String)
    case partial([PddDetectedOrder], String)
}

struct PddOrderSyncPage: View {
    var accountID: String? = nil
    @State private var message = "正在读取拼多多订单…"
    @State private var busy = true
    let onFinish: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.small) }
                Text(message).font(.footnote).lineLimit(3)
                Spacer()
            }.padding(12)
            PddOrdersWebView(accountID: accountID, checkpoint: { _ in }) { result in
                busy = false
                switch result {
                case .success(let orders, let discovered):
                    let changed = Self.save(orders, accountID: accountID)
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "native.sync.success.pdd")
                    message = "发现 \(discovered) 笔订单，核验 \(orders.count) 件包裹；保存 \(changed) 件有效物流包裹。"
                case .partial(let orders, let reason):
                    let changed = Self.save(orders, accountID: accountID)
                    message = reason + "。已保留本次读取结果，新增或更新 \(changed) 件。"
                case .failure(let reason):
                    message = reason
                }
            } onProgress: { text in
                message = text
            }
        }
        .navigationTitle("拼多多同步")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("完成") { onFinish(message) }
            }
        }
    }

    @MainActor fileprivate static func save(_ orders: [PddDetectedOrder],
                                            accountID: String? = nil) -> Int {
        let selected = accountID ?? ParcelAccounts.activeID(for: "pdd")
        guard ParcelAccounts.accounts(for: "pdd")
            .contains(where: { $0.id == selected }) else { return 0 }
        let incoming = orders.compactMap { shipment($0, selected: selected) }
        return NativeParcelSync.merge(incoming)
    }

    @MainActor fileprivate static func shipment(_ order: PddDetectedOrder, selected: String) -> NativeSyncParcel? {
        let mail = order.trackingNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = NativeParcelSync.normalizedCode(order.pickupCode ?? "")
        guard mail.range(of: #"^[A-Za-z0-9-]{8,40}$"#, options: .regularExpression) != nil ||
                (!code.isEmpty && !(order.station ?? "").isEmpty) else { return nil }
        var p = NativeSyncParcel(source: "pdd")
        p.accountID = selected
        p.orderID = order.orderSn
        p.orderStatus = order.status
        p.orderDate = order.orderTime.flatMap { TrackMerge.date($0) }
        p.mailNo = mail
        p.title = order.title
        p.company = order.company ?? ""
        p.station = order.station ?? ""
        p.code = code
        p.latest = order.latest ?? order.status
        p.tracks = order.tracks ?? []
        let scan = TrackMerge.latest(p.tracks)?.text ?? p.latest
        if Parcel.intermediateStage(scan) != nil { p.code = "" }
        p.arrived = !p.code.isEmpty
        return p
    }
}

// Reuse the full reader's origin checks, session store and route decoder.
// This reader never opens the order list or writes to the parcel store.
@MainActor enum PddSingleOrderReader {
    private static var busy = false

    static func lookup(account: String, order: String, mail: String) async throws -> NativeTrackLookup {
        let generation = ParcelAccounts.syncGeneration(account)
        func allowed() -> Bool {
            UIApplication.shared.applicationState == .active && PddAccountProtection.webAccessAllowed &&
            ParcelAccounts.canSync("pdd", accountID: account) && ParcelAccounts.syncGeneration(account) == generation
        }
        guard allowed(), SyncJSON.isMail(mail), order.range(of: #"^\d{6,}-?\d{6,}$"#, options: .regularExpression) != nil
        else { throw NativeSyncError.unavailable("无法核对原下单账号或订单信息") }
        guard !busy else { throw NativeSyncError.unavailable("拼多多单件网页查询进行中，请稍后重试") }
        busy = true
        var outcome: PddSyncResult?
        let reader = PddOrdersWebView.Coordinator(accountID: account, checkpoint: { _ in },
            onResult: { outcome = $0 }, onProgress: { _ in })
        let config = WKWebViewConfiguration()
        PddCabinet.install(config)
        config.websiteDataStore = ParcelAccounts.webStore(for: "pdd", accountID: account)
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 680), configuration: config)
        defer {
            reader.cancel()
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.stopLoading()
            busy = false
        }
        view.navigationDelegate = reader
        view.uiDelegate = reader
        ParcelRunLog.record("拼多多", "使用原下单账号补查单件物流网页")
        reader.startExisting(view, account: account, target: PddDetectedOrder(orderSn: order,
            trackingNumber: Parcel.waybill(mail), title: "", status: ""))
        for _ in 0..<85 {
            try Task.checkCancellation()
            guard allowed() else { throw CancellationError() }
            if let outcome {
                switch outcome {
                case .failure(let reason), .partial(_, let reason):
                    throw NativeSyncError.unavailable(reason)
                case .success(let rows, _):
                    guard let row = rows.first, row.orderSn == order,
                          Parcel.waybill(row.trackingNumber) == Parcel.waybill(mail) else {
                        throw NativeSyncError.badResponse("网页未取得匹配运单的物流详情")
                    }
                    let nodes = row.tracks ?? []
                    let label = row.latest ?? ""
                    let code = NativeParcelSync.normalizedCode(row.pickupCode ?? "")
                    let status: TrackingStatus? = ShipmentImport.reverseShipment(label) ? .returned :
                        (Parcel.trackingStatus(label) ?? (code.isEmpty ? nil : .pending))
                    guard !nodes.isEmpty || status != nil else {
                        throw NativeSyncError.badResponse("网页未返回有效物流节点")
                    }
                    ParcelRunLog.record("拼多多", "单件网页核验成功，轨迹 \(nodes.count) 条")
                    return NativeTrackLookup(mailNo: mail, company: row.company ?? "", shipperCode: "",
                        latest: label, nodes: nodes, summaryStatus: status, provider: "拼多多订单网页", pickupCode: code)
                }
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw NativeSyncError.unavailable("拼多多单件物流网页读取超时")
    }
}

// The same official order reader powers both the visible manual action and
// the foreground automatic sync. There are no separate parsing paths.
struct PddOrdersAutoSyncReader: View {
    var accountID: String? = nil
    var onParcel: (NativeSyncParcel) -> Void = { _ in }
    // A request may finish after the hidden reader timed out or another
    // account's reader replaced it. Ignore all such stale callbacks.
    var isStillCurrent: () -> Bool = { true }
    let onComplete: (String, Bool) -> Void

    var body: some View {
        PddOrdersWebView(accountID: accountID, checkpoint: { order in
            guard isStillCurrent(), let accountID,
                  let parcel = PddOrderSyncPage.shipment(order, selected: accountID) else { return }
            onParcel(parcel)
            if order.status.isEmpty && (!parcel.tracks.isEmpty || !parcel.code.isEmpty) {
                _ = NativeParcelSync.merge([parcel], notifyNewArrival: false)
            }
        }) { result in
            guard isStillCurrent() else { return }
            switch result {
            case .success(let orders, let discovered):
                let changed = PddOrderSyncPage.save(orders, accountID: accountID)
                let message = "拼多多购物订单：发现 \(discovered) 笔，核验 \(orders.count) 件包裹，新增或更新 \(changed) 件。"
                onComplete(message, true)
            case .partial(let orders, let reason):
                let changed = PddOrderSyncPage.save(orders, accountID: accountID)
                onComplete("拼多多购物订单：" + reason + "。已保留本次读取结果，新增或更新 \(changed) 件。", false)
            case .failure(let reason):
                onComplete("拼多多购物订单：" + reason, false)
            }
        } onProgress: { progress in
            guard isStillCurrent() else { return }
            ParcelRunLog.record("拼多多", progress)
        }
    }
}

private struct PddOrdersWebView: UIViewRepresentable {
    var accountID: String? = nil
    var checkpoint: (PddDetectedOrder) -> Void = { _ in }
    let onResult: (PddSyncResult) -> Void
    let onProgress: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(accountID: accountID ?? ParcelAccounts.activeID(for: "pdd"), checkpoint: checkpoint, onResult: onResult, onProgress: onProgress)
    }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        PddCabinet.install(config)
        config.websiteDataStore = ParcelAccounts.webStore(for: "pdd", accountID: accountID)
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        context.coordinator.startDeadline()
        context.coordinator.startExisting(view, account: accountID ?? ParcelAccounts.activeID(for: "pdd"))
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.cancel()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.stopLoading()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        // Never open PDD's custom-app schemes during an order refresh.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let scheme = action.request.url?.scheme?.lowercased()
            decisionHandler(scheme == "https" || scheme == "http" || scheme == "about" ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard action.targetFrame == nil,
                  let scheme = action.request.url?.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" else { return nil }
            webView.load(action.request)
            return nil
        }
        private let onResult: (PddSyncResult) -> Void
        private let onProgress: (String) -> Void
        private enum Stage { case list, detail, station }
        private var stage = Stage.list
        private var orders: [PddDetectedOrder] = []
        private var enriched: [PddDetectedOrder] = []
        private var cursor = 0
        private var discovered = 0
        private var emptyAttempts = 0
        private var requestID = 0
        private var splitChecked = Set<String>()
        private var finished = false

        private let account: String
        private var stationAttempted = false
        private let cursorKey: String
        private let checkpoint: (PddDetectedOrder) -> Void
        private var partialList = false
        private var checkingExisting = false
        private var onlyExisting = false
        private var verified = Set<String>()
        private var unresolved = Set<String>()
        private var attemptKeys: [String: String] = [:]

        func startExisting(_ view: WKWebView, account: String, target: PddDetectedOrder? = nil) {
            checkingExisting = true
            if let target {
                onlyExisting = true
                orders = [target]
            } else {
                verified = NativeWebAutoSync.pddLane.completedBeforePause("pdd", account)
                let defaults = UserDefaults.standard
                let key = "native.pdd.detailAttempt." + account + "."
                let candidates = ParcelStore.shared.snapshot.parcels.filter {
                    ($0.isTransit || $0.isPending) && $0.pddOrder(for: account) != nil &&
                    SyncJSON.isMail($0.mailNo ?? "") && !self.verified.contains(Parcel.waybill($0.mailNo ?? ""))
                }
                let active = Parcel.prioritizedRoutes(candidates) { defaults.double(forKey: key + $0.uuid) }
                let keyRound = "native.pdd.activeRound." + account
                let round = defaults.integer(forKey: keyRound)
                var batch = SyncBatch.select(active, limit: NativeWebAutoSync.pddLane.activeAutomatic ? 3 : 5, round: round) {
                    $0.isPending ? 0 : 1
                }
                defaults.set(SyncBatch.next(round), forKey: keyRound)
                if let missing = active.first(where: { $0.isPending && $0.displayCode.isEmpty }),
                   !batch.contains(where: { $0.uuid == missing.uuid }) {
                    batch.append(missing)
                }
                for parcel in batch {
                    guard let sn = parcel.pddOrder(for: account), let mail = parcel.mailNo else { continue }
                    let number = Parcel.waybill(mail)
                    unresolved.insert(number)
                    attemptKeys[number] = key + parcel.uuid
                    orders.append(PddDetectedOrder(orderSn: sn, trackingNumber: number,
                                                   title: parcel.itemTitle ?? "", status: ""))
                }
                if !orders.isEmpty { onProgress("优先核验已有包裹，共 \(orders.count) 件") }
            }
            stage = .detail
            next(view)
        }

        private func capture(_ order: PddDetectedOrder) {
            if checkingExisting {
                guard !(order.tracks ?? []).isEmpty || !(order.latest ?? "").isEmpty ||
                      !(order.pickupCode ?? "").isEmpty else { return }
                verified.insert(Parcel.waybill(order.trackingNumber))
            }
            if !(order.tracks ?? []).isEmpty || !(order.latest ?? "").isEmpty ||
                ShipmentImport.pddCompleted(order.status) || ShipmentImport.reverseShipment(order.status) ||
                ShipmentImport.cancelledWaybill(order.status) {
                unresolved.remove(Parcel.waybill(order.trackingNumber))
            }
            enriched.append(order)
            checkpoint(order)
        }

        init(accountID: String, checkpoint: @escaping (PddDetectedOrder) -> Void,
             onResult: @escaping (PddSyncResult) -> Void,
             onProgress: @escaping (String) -> Void) {
            account = accountID
            cursorKey = "native.pdd.orderCursor." + accountID
            self.checkpoint = checkpoint
            self.onResult = onResult
            self.onProgress = onProgress
        }

        func cancel() { finished = true }

        // Return partial results before the foreground queue's 60-second timeout.
        func startDeadline() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 55) { [weak self] in
                self?.conclude(.failure("网页读取超时，请稍后重试"))
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            self.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard !finished, (error as NSError).code != NSURLErrorCancelled else { return }
            requestID += 1
            if stage == .station { finishStation(webView, rows: nil); return }
            if stage == .detail {
                onProgress("购物订单详情加载失败，继续查询下一笔")
                if cursor < orders.count, SyncJSON.isMail(orders[cursor].trackingNumber) {
                    capture(orders[cursor])
                }
                cursor += 1
                next(webView)
            } else {
                conclude(.failure("订单页加载失败（错误码 \((error as NSError).code)）"))
            }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !finished else { return }
            if stage == .station, webView.url?.path != "/mdkd/package" && webView.url?.path != "/mdkd/package/" {
                finishStation(webView, rows: nil)
                return
            }
            if stage == .station && webView.url?.host != "mobile.yangkeduo.com" {
                finishStation(webView, rows: nil)
                return
            }
            guard let url = webView.url, url.scheme == "https",
                  url.host == "mobile.yangkeduo.com", url.port == nil || url.port == 443 else {
                conclude(.failure("订单网页跳转，请检查拼多多登录或安全验证"))
                return
            }
            requestID += 1
            let version = requestID
            if stage == .station {
                readStation(webView, version: version, remaining: 22)
                return
            }
            let delay = stage == .list ? 2.8 : 1.6
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak webView] in
                guard let self, let webView, version == self.requestID, !self.finished else { return }
                if self.stage == .list { self.readList(webView) }
                else { self.readDetails(webView) }
            }
        }

        private func readList(_ view: WKWebView) {
            let version = requestID
            view.callAsyncJavaScript(Self.webAPI + Self.orderListJS,
                arguments: ["allowFallback": emptyAttempts >= 2], in: nil, in: .page) { [weak self, weak view] result in
                guard let self, let view, !self.finished, self.requestID == version else { return }
                guard case .success(let value) = result, let json = value as? String,
                      let data = json.data(using: .utf8),
                      let decoded = try? JSONDecoder().decode(ListOutput.self, from: data) else {
                    self.conclude(.failure("拼多多订单页结构暂不可识别"))
                    return
                }
                if decoded.blocked {
                    self.conclude(.failure("拼多多需要安全验证，请先在官方 App 完成验证"))
                    return
                }
                if decoded.login {
                    self.conclude(.failure("拼多多网页登录可能失效，请重新授权"))
                    return
                }
                // Keep terminal rows with an exact waybill for reconciliation only.
                let terminal = decoded.orders.filter {
                    ShipmentImport.pddCompleted($0.status) || ShipmentImport.cancelledWaybill($0.status) || ShipmentImport.reverseShipment($0.status)
                }
                let excluded = Set(terminal.map { $0.orderSn })
                let filtered = decoded.orders.filter {
                    !self.verified.contains(Parcel.waybill($0.trackingNumber)) && !excluded.contains($0.orderSn) &&
                    !["待付款", "等待付款", "未支付", "待分享", "待成团", "拼团中", "待使用", "待发货", "售后中", "退款中"].contains($0.status) &&
                    !$0.orderSn.isEmpty &&
                    !$0.status.contains("已关闭") &&
                    !$0.status.contains("退款成功") && !$0.status.contains("已退款") &&
                    !$0.status.contains("已完成")
                }
                self.discovered = filtered.count
                self.onProgress("购物订单列表：识别 \(decoded.orders.count) 笔，筛选后 \(filtered.count) 笔，已发货或待收货 \(filtered.filter { $0.shipped }.count) 笔")
                if decoded.partial {
                    self.partialList = true
                    ParcelRunLog.record("拼多多", "后续订单页未读取完整，保留已发现的订单")
                }
                for order in terminal where SyncJSON.isMail(order.trackingNumber) {
                    self.capture(order)
                }
                if filtered.isEmpty && (!self.enriched.isEmpty || !self.verified.isEmpty) {
                    self.conclude(.success(self.enriched, decoded.orders.count))
                    return
                }
                if filtered.isEmpty {
                    // The H5 order list often renders after didFinish.
                    if self.emptyAttempts < 2 {
                        self.emptyAttempts += 1
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self, weak view] in
                            guard let self, let view, !self.finished, self.requestID == version else { return }
                            self.readList(view)
                        }
                        return
                    }
                    if decoded.orders.isEmpty && !decoded.empty {
                        self.conclude(.failure("未识别到订单列表，请检查拼多多网页登录状态"))
                    } else {
                        self.conclude(.success([], 0))
                    }
                    return
                }
                let round = UserDefaults.standard.integer(forKey: self.cursorKey)
                let limit = NativeWebAutoSync.pddLane.activeAutomatic ? 6 : 10
                self.orders = SyncBatch.select(filtered, limit: limit, round: round) {
                    $0.status.contains("待取") ? 0 : ($0.shipped ? 1 : 2)
                }
                UserDefaults.standard.set(SyncBatch.next(round), forKey: self.cursorKey)
                self.stage = .detail
                self.cursor = 0
                self.next(view)
            }
        }

        private struct StationHint: Decodable {
            let mail, sn, station, code: String
        }

        private func readStation(_ view: WKWebView, version: Int, remaining: Int) {
            guard !finished, stage == .station, version == requestID else { return }
            let script = "location.origin==='https://mobile.yangkeduo.com' && Array.isArray(window.__phStationRows) ? JSON.stringify(window.__phStationRows) : null"
            view.evaluateJavaScript(script) { [weak self, weak view] value, _ in
                guard let self, let view, !self.finished, self.stage == .station, self.requestID == version else { return }
                if let json = value as? String,
                   let rows = try? JSONDecoder().decode([StationHint].self, from: Data(json.utf8)) {
                    self.finishStation(view, rows: rows)
                } else if remaining > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak view] in
                        guard let self, let view else { return }
                        self.readStation(view, version: version, remaining: remaining - 1)
                    }
                } else { self.finishStation(view, rows: nil) }
            }
        }

        private func finishStation(_ view: WKWebView, rows: [StationHint]?) {
            guard !finished, stage == .station else { return }
            stage = .detail
            requestID += 1
            if let rows, ParcelAccounts.canSync("pdd", accountID: account), PddAccountProtection.webAccessAllowed {
                let known = ParcelStore.shared.snapshot.parcels
                var added = 0
                for order in orders {
                    let number = Parcel.waybill(order.trackingNumber)
                    guard let parcel = known.first(where: { Parcel.waybill($0.mailNo ?? "") == number &&
                        $0.pddOrder(for: account) == order.orderSn }), parcel.isPending, parcel.displayCode.isEmpty else { continue }
                    let exact = rows.filter { $0.mail == number && ($0.sn.isEmpty || $0.sn == order.orderSn) }
                    let candidates = exact.isEmpty ? rows.filter { $0.mail.isEmpty && $0.sn == order.orderSn } : exact
                    if exact.isEmpty {
                        guard !rows.contains(where: { $0.mail == number }), known.filter({ $0.pddOrder(for: account) == order.orderSn }).count == 1,
                              rows.filter({ $0.sn == order.orderSn }).count == 1 else { continue }
                    }
                    let coded = candidates.filter { !$0.code.isEmpty }
                    guard let hint = coded.first, Set(coded.map(\.code)).count == 1,
                          hint.code != number, !NativeParcelSync.normalizedCode(hint.code).isEmpty else { continue }
                    let index = enriched.firstIndex { Parcel.waybill($0.trackingNumber) == number }
                    var item = index.map { enriched[$0] } ?? order
                    let newest = TrackMerge.latest(item.tracks ?? [])
                    let status = Parcel.trackingStatus(newest?.text ?? item.latest ?? "", reported: newest?.status)
                    guard Parcel.intermediateStage(newest?.text ?? item.latest ?? "") == nil,
                          (item.pickupCode ?? "").isEmpty, status == nil || status == .pending,
                          !ShipmentImport.cancelledWaybill(item.latest ?? ""),
                          !ShipmentImport.reverseShipment(item.latest ?? "") else { continue }
                    item.pickupCode = hint.code
                    if !hint.station.isEmpty { item.station = hint.station }
                    if item.latest == nil { item.latest = "待取件" }
                    if let index { enriched[index] = item } else { enriched.append(item) }
                    unresolved.remove(number)
                    checkpoint(item)
                    added += 1
                }
                ParcelRunLog.record("拼多多", "驿站待取 \(rows.count) 件，有码 \(rows.filter { !$0.code.isEmpty }.count) 件，匹配补码 \(added) 件")
            } else {
                ParcelRunLog.record("拼多多", "驿站页未返回可核对的待取列表，保留订单物流", level: "警告")
            }
            next(view)
        }

        private func next(_ view: WKWebView) {
            guard !finished else { return }
            if cursor >= orders.count {
                if checkingExisting && !stationAttempted && !orders.isEmpty && PddAccountProtection.webAccessAllowed {
                    stationAttempted = true
                    let targets = Set(orders.map { Parcel.waybill($0.trackingNumber) })
                    let missing = ParcelStore.shared.snapshot.parcels.contains {
                        $0.isPending && $0.displayCode.isEmpty && targets.contains(Parcel.waybill($0.mailNo ?? "")) &&
                            $0.pddOrder(for: account) != nil
                    }
                    if missing {
                        stage = .station
                        requestID += 1
                        view.load(URLRequest(url: URL(string: "https://mobile.yangkeduo.com/mdkd/package")!))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak view] in
                            guard let self, let view, self.stage == .station, !self.finished else { return }
                            view.stopLoading()
                            self.finishStation(view, rows: nil)
                        }
                        return
                    }
                }
                if checkingExisting && !onlyExisting {
                    checkingExisting = false
                    stage = .list
                    orders = []
                    cursor = 0
                    requestID += 1
                    onProgress("已有包裹核验完成，取得有效数据 \(verified.count) 件，继续发现新订单")
                    view.load(URLRequest(url: URL(string: "https://mobile.yangkeduo.com/orders.html")!))
                    return
                }
                if enriched.isEmpty && orders.contains(where: { $0.shipped }) {
                    conclude(.failure("发现已发货订单，但未读取到有效运单，请检查网页登录状态"))
                } else {
                    conclude(.success(enriched, discovered))
                }
                return
            }
            let order = orders[cursor]
            if checkingExisting, let key = attemptKeys[order.trackingNumber] {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
            }
            onProgress("购物订单：正在查询 \(cursor + 1)/\(orders.count) 笔订单的物流详情")
            let sn = order.orderSn
            guard sn.range(of: #"^\d{6,}-?\d{6,}$"#, options: .regularExpression) != nil else {
                cursor += 1; next(view); return
            }
            var parts = URLComponents(string: "https://mobile.yangkeduo.com/goods_express.html")!
            parts.queryItems = [.init(name: "order_sn", value: sn)]
            if !order.trackingNumber.isEmpty {
                parts.queryItems?.append(.init(name: "tracking_number", value: order.trackingNumber))
            }
            guard let url = parts.url else { cursor += 1; next(view); return }
            view.load(URLRequest(url: url))
        }

        private func readDetails(_ view: WKWebView) {
            let version = requestID
            guard cursor < orders.count else { return }
            let index = cursor
            let sn = orders[index].orderSn
            view.callAsyncJavaScript(Self.webAPI + Self.packageDetailsJS,
                arguments: ["checkSplit": !checkingExisting && !splitChecked.contains(sn), "orderSn": sn,
                            "targetMail": checkingExisting ? orders[index].trackingNumber : ""],
                in: nil, in: .page) { [weak self, weak view] result in
                guard let self, let view, !self.finished, self.requestID == version,
                      self.cursor == index, index < self.orders.count else { return }
                var p = self.orders[index]
                if case .success(let value) = result, let json = value as? String, let data = json.data(using: .utf8),
                   let detail = try? JSONDecoder().decode(DetailOutput.self, from: data) {
                    if detail.login {
                        self.conclude(.failure("物流页需要重新登录拼多多"))
                        return
                    }
                    if detail.blocked {
                        self.conclude(.failure("拼多多物流详情需要官方安全验证，请先在拼多多 App 完成验证"))
                        return
                    }
                    if self.checkingExisting {
                        guard Parcel.waybill(detail.mailNo) == Parcel.waybill(p.trackingNumber) else {
                            self.onProgress("已有订单网页未返回匹配运单，跳过本条")
                            self.cursor += 1
                            self.next(view)
                            return
                        }
                    } else if self.splitChecked.insert(sn).inserted {
                        if !detail.mailNo.isEmpty { p.trackingNumber = detail.mailNo }
                        for mail in detail.extraMails where self.orders.count < 14 {
                            guard SyncJSON.isMail(mail), mail != p.trackingNumber,
                                  !self.orders.contains(where: { $0.trackingNumber == mail }) else { continue }
                            // Each parcel must get its own route and pickup code.
                            self.orders.append(PddDetectedOrder(orderSn: sn, trackingNumber: mail,
                                                                title: p.title, status: p.status, orderTime: p.orderTime))
                        }
                    } else if detail.mailNo.isEmpty || Parcel.waybill(detail.mailNo) != Parcel.waybill(p.trackingNumber) {
                        // Only retain the verified split number if the page showed another route.
                        self.capture(self.orders[index])
                        self.cursor += 1
                        self.next(view)
                        return
                    }
                    p.company = detail.company
                    p.pickupCode = detail.pickupCode
                    p.station = detail.station
                    if detail.shippingSignals.contains(where: ShipmentImport.reverseShipment) {
                        p.latest = "退货物流"
                    } else {
                        p.latest = detail.latest.isEmpty ? nil : detail.latest
                    }
                    p.tracks = detail.tracks
                } else if self.checkingExisting {
                    self.onProgress("已有包裹物流网页解析失败")
                }
                if p.trackingNumber.range(of: #"^[A-Za-z0-9-]{8,40}$"#, options: .regularExpression) != nil ||
                    (!(p.pickupCode ?? "").isEmpty && !(p.station ?? "").isEmpty) {
                    self.capture(p)
                }
                self.cursor += 1
                self.next(view)
            }
        }
        private func conclude(_ result: PddSyncResult) {
            guard !finished else { return }
            finished = true
            if case .success = result, partialList {
                let reason = "订单分页未完整读取，请稍后重试"
                onResult(enriched.isEmpty ? .failure(reason) : .partial(enriched, reason))
            } else if case .success = result, !unresolved.isEmpty {
                let reason = "仍有 \(unresolved.count) 件已有包裹未取得有效物流，可手动重试"
                onResult(enriched.isEmpty ? .failure(reason) : .partial(enriched, reason))
            } else if case .failure(let reason) = result, !enriched.isEmpty {
                onResult(.partial(enriched, reason))
            } else {
                onResult(result)
            }
        }
        private struct ListOutput: Decodable {
            let blocked: Bool
            let login: Bool
            let empty: Bool
            let partial: Bool
            let orders: [PddDetectedOrder]
        }
        private struct DetailOutput: Decodable {
            let login: Bool
            let blocked: Bool
            let extraMails: [String]
            let mailNo: String
            let company: String
            let pickupCode: String
            let station: String
            let latest: String
            let shippingSignals: [String]
            let tracks: [TrackNode]
        }

        // Only the current account's first-party web session participates.
        private static let webAPI = #"""
        async function query(path, params, get) {
          if(location.origin!=='https://mobile.yangkeduo.com'||window.top!==window)return null;
          var controller=new AbortController(),timer=setTimeout(()=>controller.abort(),3500);
          try {
            var url=new URL('/proxy/api/api/'+path,location.origin);
            var options={credentials:'same-origin',mode:'same-origin',redirect:'error',signal:controller.signal};
            if(get)Object.keys(params).forEach(k=>url.searchParams.set(k,params[k]));
            else {
              options.method='POST';
              options.headers={'Content-Type':'application/json'};
              options.body=JSON.stringify(params);
            }
            var response=await fetch(url,options);
            if(!response.ok)return null;
            return await response.json();
          }catch(e){return null}
          finally{clearTimeout(timer)}
        }
        function nextState(){
          try{
            var next=window.__NEXT_DATA__||JSON.parse(document.getElementById('__NEXT_DATA__').textContent);
            return next.props.pageProps.initialState;
          }catch(e){return null}
        }

        """#
        private static let orderListJS = #"""
        return await (async function(){
          var body=(document.body&&document.body.innerText||'').slice(0,1300);
          var login=location.pathname==='/login.html'||(/登录后查看|请登录|手机登录/.test(body)&&!/待收货|全部订单/.test(body));
          var blocked=/安全验证|访问过于频繁|滑块验证|人机验证/.test(body);
          var found={},offset="",partial=false;
          function add(sn,track,title,status,orderTime){
            sn=String(sn||'');if(!/^\d{6,}-?\d{6,}$/.test(sn))return;
            var v=found[sn]||{orderSn:sn,trackingNumber:'',title:'',status:''};
            if(track&&!v.trackingNumber&&/^[A-Za-z0-9-]{8,40}$/.test(String(track).trim()))v.trackingNumber=String(track).trim();
            if(title&&!v.title)v.title=String(title).slice(0,120);
            if(status&&!v.status)v.status=String(status).slice(0,100);
            if(orderTime&&!v.orderTime)v.orderTime=String(orderTime).slice(0,40);
            found[sn]=v;
          }
          var raw=window.rawData||window.__INITIAL_STATE__||null;
          var visited=new WeakSet(),nodes=0;
          function scan(v,d){
            if(!v||typeof v!=='object'||d>14||nodes++>20000||visited.has(v))return;
            visited.add(v);
            if(!Array.isArray(v)){
              var sn=v.order_sn||v.orderSn||v.orderSN;
              if(sn){
                if(v.offset)offset=String(v.offset);
                var goods=(v.order_goods||v.orderGoods||[])[0]||{};
                add(sn,v.tracking_number||v.trackingNumber||v.mail_no||v.mailNo||'',
                    v.goods_name||v.goodsName||goods.goods_name||goods.goodsName||v.item_title||'',
                    v.order_status_prompt||v.orderStatusPrompt||v.status_desc||v.statusDesc||v.orderStatusDesc||v.order_status_desc||'',
                    v.shipping_time||v.shippingTime||v.ship_time||v.shipTime||v.order_time||v.orderTime||v.create_time||v.createTime);
              }
            }
            Object.keys(v).slice(0,90).forEach(function(k){scan(v[k],d+1)});
          }
          try{scan(raw,0);scan(window.__INITIAL_STATE__,0);scan(nextState(),0)}catch(e){}
          document.querySelectorAll('[data-order-sn]').forEach(function(el){
            add(el.getAttribute('data-order-sn'),el.getAttribute('data-tracking-number'),'','');
          });
          document.querySelectorAll('a[href*="order_sn="]').forEach(function(el){
            try{
              var u=new URL(el.href,location.href);
              add(u.searchParams.get('order_sn'),u.searchParams.get('tracking_number'),
                  u.searchParams.get('goods_name')||el.innerText,'');
            }catch(e){}
          });
          var count=Object.keys(found).length;
          if(!login&&!blocked&&(count>=20||(count&&offset)||(!count&&allowFallback&&!/暂无订单|还没有订单/.test(body)))){
            for(var page=count?2:1;page<=3 && count<60;page++){
              var args={type:'all',page:page,size:20,origin_host_name:'mobile.yangkeduo.com',scene:'order_list_h5'};
              if(count)args.offset=offset||Object.keys(found)[count-1];
              var reply=await query('aristotle/order_list_v4',args,false);
              if(reply&&String(reply.error_code)==='54001'){blocked=true;break}
              if(reply&&String(reply.error_code)==='40001'){login=true;break}
              var batch=reply&&(reply.orders||reply.result&&reply.result.orders);
              if(!Array.isArray(batch)){partial=count>0;break}
              offset='';nodes=0;
              scan(batch,0);
              var total=Object.keys(found).length;
              if(total===count||batch.length<20)break;
              count=total;
            }
          }
          return JSON.stringify({login:login,blocked:blocked,partial:partial,empty:/暂无(?:相关|任何)?订单|还没有(?:相关|任何)?订单/.test(body),
            orders:Object.keys(found).slice(0,60).map(function(k){return found[k]})});
        })()
        """#

        private static let packageDetailsJS = #"""
        return await (async function(){
          var raw=window.rawData||window.__INITIAL_STATE__||nextState()||{};
          var store=raw.store||raw, trace=store.traceData||store.trace_data||{}, sh=trace.shipping||store.shipping||{};
          // Some detail pages wrap shipping in a nested page model.
          var expected=new URL(location.href).searchParams.get('order_sn');
          if(expected&&expected!==orderSn)throw new Error('Unexpected order');
          var target=typeof targetMail==='string'?targetMail.trim().toUpperCase():'';
          function matchesTarget(ship){
            if(!target)return true;
            if(location.origin!=='https://mobile.yangkeduo.com'||expected!==orderSn)return false;
            var sn=ship.order_sn||ship.orderSn;
            return (!sn||String(sn)===orderSn)&&String(ship.trackingNumber||ship.tracking_number||ship.mailNo||ship.mail_no||'').trim().toUpperCase()===target;
          }
          var seen=new WeakSet(),budget=3000;
          function findShipping(obj,depth){
            if(!obj||typeof obj!=='object'||depth>10||budget--<=0||seen.has(obj))return;
            seen.add(obj);
            var sn=obj.order_sn||obj.orderSn;
            if(expected&&sn&&String(sn)!==expected)return;
            var ship=obj.shipping;
            if(ship&&matchesTarget(ship)&&(ship.trackingNumber||ship.tracking_number||ship.mailNo||ship.mail_no))return ship;
            if(Array.isArray(obj))return;
            var keys=Object.keys(obj).slice(0,80);
            for(var i=0;i<keys.length;i++){
              var match=findShipping(obj[keys[i]],depth+1);
              if(match)return match;
            }
          }
          if(!matchesTarget(sh)||!(sh.trackingNumber||sh.tracking_number||sh.mailNo||sh.mail_no)){
            sh=findShipping(raw,0)||findShipping(window.__INITIAL_STATE__,0)||findShipping(nextState(),0)||sh;
          }
          var primary=trace.shipping||store.shipping;
          var cabinet=sh.cabinetData||sh.cabinet_data||(target&&primary!==sh?{}:(trace.cabinetData||trace.cabinet_data||store.cabinetData||store.cabinet_data||{})),body=document.body&&document.body.innerText||'';
          function string(x){return x==null?'':String(x)}
          var mail=string(sh.trackingNumber||sh.tracking_number||sh.mailNo||sh.mail_no||'');
          if(!target&&!mail){var m=body.match(/(?:运单号|快递单号|物流单号)[:：\s]*([A-Za-z0-9-]{8,})/);if(m)mail=m[1]}
          var route=[sh.traces,sh.traceList,sh.trace_list].find(x=>Array.isArray(x)&&x.length)||[];
          function eventTime(t){
            const value=string(t.timestamp||t.time||t.displayTime||t.display_time);
            return /^\d{10,13}$/.test(value)?Number(value)*(value.length===10?1000:1):Date.parse(value.replace(/-/g,'/'))||0;
          }
          route=route.filter(Boolean).sort((a,b)=>eventTime(b)-eventTime(a));
          const newest=route[0]||{};
          function sameParcel(row){
            const number=string(row.tracking_number||row.trackingNumber||row.mail_no||row.mailNo).trim().toUpperCase();
            const sn=string(row.order_sn||row.orderSn);
            return (!number||number===mail.trim().toUpperCase())&&(!sn||sn===orderSn);
          }
          function currentCode(){
            if(!matchesTarget(sh))return '';
            const state=string(newest.info||newest.desc||newest.content||newest.description||newest.status_desc);
            if(/已取件|已领取|本人签收|退回|退货|已取消|已妥投/.test(state))return '';
            // Do not expose a warehouse handoff number as a customer PIN.
            if(/中转仓|转运仓|仓库正在验收|仓库验收中|等待分拣|正在分拣|分拣中|分拣完成后|(?:正在|待|将为您)送货[进入]村|送货[进入]村中/.test(state||latest))return '';
            if(!/待取件|待领取|已入柜/.test(state)&&/运输中|派送中|已发往|已离开/.test(state))return '';
            const hint=window.__phCabinet;
            for(const raw of [sameParcel(newest)&&newest.pc,sameParcel(cabinet)&&cabinet.code,
              hint?.order===orderSn&&hint.mail===mail.trim().toUpperCase()&&hint.code,sh.pick_code,sh.pickCode,sh.pickup_code,sh.pickupCode]){
              const code=string(raw).replace(/^取件码[:：\s]*/,'').trim();
              if(/^(?:[A-Za-z0-9]{1,4}区[ \t]*)?[0-9]{1,4}号柜[ \t]*[0-9]{4,8}$/.test(code))return code.replace(/\s/g,'');
              if(/^[A-Za-z0-9][A-Za-z0-9_-]{1,19}$/.test(code)&&/\d/.test(code)&&code.toUpperCase()!==mail.toUpperCase())return code;
            }
            return '';
          }
          var rows=route.filter(Boolean).map(function(t){
            var stamp=string(t.timestamp);
            return {time:/^\d{10}(?:\d{3})?$/.test(stamp)?stamp:string(t.time||t.displayTime||t.display_time||stamp),
                    text:string(t.info||t.desc||t.content||t.description)};
          }).filter(function(t){return t.text&&!/无需物流/.test(t.text)}).slice(0,60);
          var forecast=sh.timeForecast||sh.time_forecast||{};
          var latest=string(forecast.traceStatusDesc||forecast.trace_status_desc||forecast.orderDetailStatusDesc||forecast.order_detail_status_desc||(rows[0]&&rows[0].text)||'');
          var login=location.pathname==='/login.html'||/登录后查看|请登录|手机登录/.test(body.slice(0,500));
          var blocked=/安全验证|滑块验证|人机验证|访问过于频繁/.test(body.slice(0,1000));
          var jump=trace.packageInfoJumpUrl||store.packageInfoJumpUrl||sh.packageInfoJumpUrl;
          var extra=new Set();
          if(checkSplit&&jump&&mail&&expected===orderSn&&!login&&!blocked){
            try{
              var params=new URL(jump,location.href).searchParams;
              var args={order_sn:orderSn,tracking_number:mail};
              ['shipping_id','jump_type','partial_shipment_period'].forEach(function(k){
                if(params.has(k))args[k]=params.get(k);
              });
              var packs=await query('express/split/pack',args,true);
              if(packs&&String(packs.error_code)==='54001')blocked=true;
              if(packs&&String(packs.error_code)==='40001')login=true;
              var list=packs&&packs.result&&packs.result.list;
              if(Array.isArray(list))list.forEach(function(row){
                if(!row||row.order_sn&&String(row.order_sn)!==orderSn)return;
                var no=string(row.tracking_number||row.trackingNumber).trim();
                if(no!==mail&&/^[A-Za-z0-9-]{8,40}$/.test(no))extra.add(no);
              });
            }catch(e){}
          }
          return JSON.stringify({
            login:login,blocked:blocked,extraMails:Array.from(extra),
            mailNo:matchesTarget(sh)?mail:"",
            company:string(sh.shippingName||sh.shipping_name||''),
            pickupCode:currentCode(),
            station:string(cabinet.companyName||cabinet.address||''),
            latest:latest,
            shippingSignals:[sh.pickupStatusDesc,sh.pickup_status_desc,sh.bizType,sh.biz_type,sh.deliveryType,sh.delivery_type,
              sh.shippingStatusDesc,sh.shipping_status_desc,sh.statusDesc,sh.status_desc,
              sh.shippingType,sh.shipping_type,sh.packageType,sh.package_type,sh.logisticsType,sh.logistics_type,
              forecast.traceStatusDesc,forecast.trace_status_desc,forecast.orderDetailStatusDesc,forecast.order_detail_status_desc,
              [sh.isReturnOrder,sh.is_return_order,sh.isReturnPackage,sh.is_return_package,sh.isReturn,sh.is_return,sh.isReturnShipping,sh.is_return_shipping,sh.isReverse,sh.is_reverse]
                .some(function(flag){return /^(1|true)$/i.test(string(flag))})?'RETURN':''].filter(function(x){return typeof x==='string'&&x}),
            tracks:rows
          });
        })()
        """#
    }
}
