import Foundation
import SwiftUI
import WebKit
import UIKit

// Native WebKit port of the order-discovery path in utils/net.ts and utils/jd.ts.
// No bypass of platform challenge screens. Reads only in the user's logged-in
// WKWebView and imports packages with verified tracking numbers.

// Official JD navigation only, matching the reference project's HTTPS policy.
// Do not relax the response-capture origin check for external redirects.
private enum JDOrderNavigation {
    static let orders = URL(string: "https://trade.m.jd.com/order/orderlist_jdm.shtml")!
    static let home = URL(string: "https://my.m.jd.com/index.html?sceneval=2")!

    static func allows(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return false }
        return host == "jd.com" || host.hasSuffix(".jd.com")
    }

    // No URL path, query, fragment, cookie or user information in logs.
    // For a foreign host, retain only its final two DNS labels.
    static func destination(_ url: URL?) -> String {
        guard let url else { return "无地址" }
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else {
            return "非HTTP网页"
        }
        guard let host = url.host?.lowercased(), !host.isEmpty else { return "无域名" }
        let labels = host.split(separator: ".")
        let suffix = labels.suffix(2).joined(separator: ".")
        guard suffix.range(of: #"^[a-z0-9-]+\.[a-z][a-z0-9-]*$"#, options: .regularExpression) != nil else {
            return "非标准域名"
        }
        return allows(url) ? "京东官方域名" : String(suffix.prefix(80))
    }
}

private struct WebOrder: Decodable {
    var id: String
    var title: String
    var status: String
    var sku: String
    var shop: String
    var link: String? = nil
    var summary: String? = nil
    var code: String? = nil
    var station: String? = nil
    var verified: Bool? = nil
    var cancelled: Bool? = nil
    var summaryStatus: TrackingStatus? = nil
}
private struct WebShipment: Decodable {
    var mail: String
    var company: String
    var latest: String
    var pickup: String
    var station: String
    var tracks: [TrackNode]
    var cancelled: Bool? = nil
    var summaryStatus: TrackingStatus? = nil
    var login: Bool?
    var verify: Bool?
}
@MainActor final class NativeWebAutoSync: ObservableObject {
    static let shared = NativeWebAutoSync()
    // Two bounded lanes. Each account still has exactly one queue owner.
    static let pddLane = NativeWebAutoSync(isPddLane: true)
    private let isPddLane: Bool
    private var localCount: Int { pending.count + (activePlatform == nil ? 0 : 1) }
    static var prioritizedPlatforms: [String] {
        let active = ParcelStore.shared.snapshot.parcels.filter { $0.isTransit || $0.isPending }
        let known = Set(active.compactMap { $0.source })
        return platforms.filter { known.contains($0) } + platforms.filter { !known.contains($0) }
    }
    static let platforms = ["jd", "taobao", "pdd", "mistore", "vmall", "douyin"]
    @Published private(set) var activePlatform: String?
    @Published private(set) var activeAccountID: String?
    @Published private(set) var sequence = 0
    @Published private var pending: [String] = []
    private(set) var activeAutomatic = false
    private var foregroundPaused = false
    private var isRunning = false
    private var timeoutTask: Task<Void, Never>?
    private var queueDecisions: [String: String] = [:]
    // A WebKit task may time out after some orders were already parsed.
    // Keep verified parcels for the *current generation*, never discard them.
    private var partialPackages: [NativeSyncParcel] = []
    private var resumed: [String: Set<String>] = [:]
    func completedBeforePause(_ platform: String, _ account: String) -> Set<String> {
        resumed[platform + "|" + account] ?? []
    }
    func cancelAccount(_ accountID: String) {
        if !isPddLane { Self.pddLane.cancelAccount(accountID) }
        resumed = resumed.filter { !$0.key.hasSuffix("|" + accountID) }
        pending.removeAll { $0.hasSuffix("|" + accountID) }
        automatic = automatic.filter { !$0.hasSuffix("|" + accountID) }
        guard activeAccountID == accountID else { SyncProgress.shared.finishIfIdle(); return }
        timeoutTask?.cancel()
        timeoutTask = nil
        sequence += 1
        partialPackages = []
        activePlatform = nil
        activeAccountID = nil
        isRunning = false
        DispatchQueue.main.async { [weak self] in self?.startNext() }
    }

    private init(isPddLane: Bool = false) { self.isPddLane = isPddLane }

    func pauseForBackground() {
        if !isPddLane { Self.pddLane.pauseForBackground() }
        foregroundPaused = true
        guard let platform = activePlatform, let accountID = activeAccountID else { return }
        timeoutTask?.cancel()
        timeoutTask = nil
        let job = platform + "|" + accountID
        if ParcelAccounts.canSync(platform, accountID: accountID),
           platform != "pdd" || PddAccountProtection.webAccessAllowed {
            var captured = partialPackages
            for index in captured.indices { captured[index].accountID = accountID }
            if !captured.isEmpty {
                _ = NativeParcelSync.merge(captured, notifyNewArrival: false)
                for row in captured where !row.tracks.isEmpty {
                    let id = platform == "pdd" ? Parcel.waybill(row.mailNo) : row.orderID
                    if !id.isEmpty { resumed[job, default: []].insert(id) }
                }
            }
            UserDefaults.standard.removeObject(forKey: "native.web.completed." + job)
            UserDefaults.standard.removeObject(forKey: "native.web.autosync.at." + platform + "." + accountID)
            if !activeAutomatic || RefreshPolicy.mode != .manual {
                if activeAutomatic { automatic.insert(job) }
                if !pending.contains(job) { pending.insert(job, at: 0) }
            }
        }
        // Invalidate all callbacks belonging to the suspended WebKit reader.
        sequence += 1
        let capturedCount = partialPackages.count
        partialPackages = []
        activePlatform = nil
        activeAccountID = nil
        isRunning = false
        ParcelRunLog.record(platform, "进入后台前已捕获 \(capturedCount) 件，回到前台后重新读取订单页")
    }

    func resumeForeground() {
        if !isPddLane { Self.pddLane.resumeForeground() }
        foregroundPaused = false
        startNext()
    }

    func lastQueueDecision(_ platform: String, accountID: String) -> String {
        if !isPddLane && platform == "pdd" { return Self.pddLane.lastQueueDecision(platform, accountID: accountID) }
        return queueDecisions[platform + "|" + accountID] ?? "当前账号尚未加入同步队列"
    }

    private func recordOutcome(platform: String, accountID: String?, success: Bool) {
        guard let accountID else { return }
        resumed.removeValue(forKey: platform + "|" + accountID)
        if success {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "native.web.autosync.at." + platform + "." + accountID)
        }
        let prefix = "native.web.retry." + platform + "." + accountID
        if success {
            UserDefaults.standard.removeObject(forKey: prefix + ".failures")
            UserDefaults.standard.removeObject(forKey: prefix + ".after")
        } else {
            let attempts = min(7, UserDefaults.standard.integer(forKey: prefix + ".failures") + 1)
            UserDefaults.standard.set(attempts, forKey: prefix + ".failures")
            let seconds = min(21_600.0, 300.0 * pow(2.0, Double(attempts - 1)))
            UserDefaults.standard.set(Date().timeIntervalSince1970 +
                seconds * Double.random(in: 0.8...1.2), forKey: prefix + ".after")
        }
    }

    func refreshAvailable() async {
        guard !foregroundPaused, UIApplication.shared.applicationState == .active else { return }
        startNext()
        guard RefreshPolicy.mode != .manual, ForegroundPolicy.due(lastSweep, after: 295) else { return }
        lastSweep = Date().timeIntervalSince1970
        for platform in Self.prioritizedPlatforms {
            if platform == "pdd" && !PddAccountProtection.webAccessAllowed { continue }
            if platform == "taobao" && UserDefaults.standard.object(forKey: "native.platform.enabled.taobao") as? Bool == false { continue }
            for profile in ParcelAccounts.accounts(for: platform) {
                let key = "native.web.autosync.at." + platform + "." + profile.id
                guard ForegroundPolicy.due(UserDefaults.standard.double(forKey: key),
                    after: ForegroundPolicy.interval(platform, account: profile.id, web: true)) else { continue }
                _ = await request(platform, accountID: profile.id)
            }
        }
    }

    private var lastSweep: TimeInterval = 0
    private var automatic = Set<String>()
    var remaining: Int { localCount + (isPddLane ? 0 : Self.pddLane.localCount) }

    func removeAutomaticJobs() {
        if !isPddLane { Self.pddLane.removeAutomaticJobs() }
        pending.removeAll { automatic.contains($0) }
        automatic.removeAll()
        SyncProgress.shared.finishIfIdle()
    }

    @discardableResult
    func request(_ platform: String, force: Bool = false, accountID: String? = nil) async -> Bool {
        if !isPddLane && platform == "pdd" {
            return await Self.pddLane.request(platform, force: force, accountID: accountID)
        }
        guard !foregroundPaused, UIApplication.shared.applicationState == .active,
              Self.platforms.contains(platform) else { return false }
        let selected = accountID ?? ParcelAccounts.activeID(for: platform)
        let job = platform + "|" + selected

        // Never start hidden PDD or a user-disabled Taobao source.
        if platform == "pdd" && !PddAccountProtection.webAccessAllowed {
            queueDecisions[job] = "拼多多包裹同步已暂停"
            return false
        }
        if platform == "taobao" &&
            (UserDefaults.standard.object(forKey: "native.platform.enabled.taobao") as? Bool) == false {
            queueDecisions[job] = "淘宝购物订单来源已关闭"
            return false
        }
        let retryAfter = UserDefaults.standard.double(
            forKey: "native.web.retry." + platform + "." + selected + ".after"
        )
        if UserDefaults.standard.double(forKey: "native.web.limited." + job) > Date().timeIntervalSince1970 {
            queueDecisions[job] = "平台限制访问，请等待十分钟后再试"
            return false
        }
        if !force && Date().timeIntervalSince1970 < retryAfter {
            queueDecisions[job] = "自动同步暂缓，等候失败退避窗口结束"
            ParcelRunLog.record(platform, "自动同步暂缓：此前网页读取失败，等待退避时间")
            return false
        }
        let generation = ParcelAccounts.syncGeneration(selected)
        guard ParcelAccounts.canSync(platform, accountID: selected) else { return false }
        let hasSession = await ParcelAccounts.hasSession(platform, accountID: selected)
        guard hasSession,
              ParcelAccounts.canSync(platform, accountID: selected),
              ParcelAccounts.syncGeneration(selected) == generation,
              !foregroundPaused, UIApplication.shared.applicationState == .active else {
            queueDecisions[job] = hasSession ? "账号或前台状态已变化，已取消本次请求" : "当前账号缺少登录信息，请重新登录"
            if force { ParcelRunLog.record(platform, "未排队，" + (queueDecisions[job] ?? "")) }
            return false
        }
        let key = "native.web.autosync.at." + platform + "." + selected
        let now = Date().timeIntervalSince1970
        if (activePlatform == platform && activeAccountID == selected) ||
            pending.contains(job) {
            if force {
                automatic.remove(job)
                if activePlatform == platform && activeAccountID == selected { activeAutomatic = false }
            }
            queueDecisions[job] = "订单同步任务已在队列中"
            if force { ParcelRunLog.record(platform, "购物订单正在读取或排队，本次不重复启动") }
            return true
        }
        let elapsed = now - UserDefaults.standard.double(forKey: "native.web.completed." + job)
        if force && elapsed >= 0 && elapsed < 30 {
            let remaining = Int(ceil(30 - elapsed))
            queueDecisions[job] = "30 秒防重复：约 \(max(1, remaining)) 秒后可重试"
            ParcelRunLog.record(platform, "手动同步防重复：30 秒内已成功完成")
            return false
        }
        if !force && !ForegroundPolicy.due(UserDefaults.standard.double(forKey: key),
            after: ForegroundPolicy.interval(platform, account: selected, web: true)) {
            queueDecisions[job] = "未达到前台自动刷新间隔"
            return false
        }
        resumed.removeValue(forKey: job)
        UserDefaults.standard.removeObject(forKey: "native.web.completed." + job)
        if !force { automatic.insert(job) }
        pending.append(job)
        queueDecisions[job] = "已加入网页同步队列，结果稍后写入包裹"
        ParcelRunLog.record(platform, force ? "手动同步已加入队列" : "前台自动同步已加入队列")
        startNext()
        return true
    }

    func checkpoint(_ parcel: NativeSyncParcel, platform: String,
                    accountID: String, generation: Int) {
        guard activePlatform == platform, activeAccountID == accountID,
              sequence == generation,
              ParcelAccounts.canSync(platform, accountID: accountID)
        else { return }
        if let index = partialPackages.firstIndex(where: {
            $0.orderID == parcel.orderID &&
            ($0.mailNo.isEmpty ||
             $0.mailNo.caseInsensitiveCompare(parcel.mailNo) == .orderedSame)
        }) {
            if !parcel.mailNo.isEmpty || partialPackages[index].mailNo.isEmpty {
                partialPackages[index] = parcel
            }
            return
        }
        partialPackages.append(parcel)
        ParcelRunLog.record(platform, "已暂存第 \(partialPackages.count) 件有效订单物流", level: "信息")
    }

    private func startNext() {
        SyncProgress.shared.finishIfIdle()
        guard !foregroundPaused, UIApplication.shared.applicationState == .active,
              activePlatform == nil, !pending.isEmpty else { return }
        let job = pending.removeFirst().components(separatedBy: "|")
        guard job.count == 2 else { startNext(); return }
        let platform = job[0], accountID = job[1]
        activeAutomatic = automatic.remove(job.joined(separator: "|")) != nil
        if activeAutomatic && RefreshPolicy.mode == .manual {
            startNext()
            return
        }
        // A queued job must never revive a profile removed during a previous
        // WebKit task. Skip it without creating another WKWebsiteDataStore.
        guard ParcelAccounts.canSync(platform, accountID: accountID) else {
            startNext()
            return
        }
        // Consent may have been revoked while this reader was queued.
        if (platform == "pdd" && !PddAccountProtection.webAccessAllowed) ||
            (platform == "taobao" && (UserDefaults.standard.object(forKey: "native.platform.enabled.taobao") as? Bool) == false) {
            startNext()
            return
        }
        sequence += 1
        partialPackages = []
        isRunning = true
        ParcelRunLog.record(platform, "开始读取官方订单网页")
        activePlatform = platform
        activeAccountID = accountID
        let requestNumber = sequence
        // Cancel the timeout worker as soon as the reader finishes, rather
        // than leaving one sleeping task per completed platform/account.
        timeoutTask?.cancel()
        timeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: platform == "pdd" ? 60_000_000_000 : 150_000_000_000)
            } catch { return }
            guard let self,
                  activePlatform == platform && activeAccountID == accountID &&
                  sequence == requestNumber else { return }
            ParcelRunLog.record(platform, "网页同步超时，任务已结束")
            if platform == "pdd" {
                finishPdd("拼多多购物订单：网页读取超时，请稍后重试", succeeded: false)
            } else {
                finish(platform, packages: partialPackages, failure: "网页同步超时，请稍后重试")
            }
        }
    }

    func finishPdd(_ message: String, succeeded: Bool,
                   expectedAccountID: String? = nil,
                   expectedSequence: Int? = nil) {
        guard activePlatform == "pdd",
              expectedAccountID == nil || activeAccountID == expectedAccountID,
              expectedSequence == nil || sequence == expectedSequence else { return }
        timeoutTask?.cancel()
        timeoutTask = nil
        let retained = activeAccountID.map { accountID in
            ParcelAccounts.canSync("pdd", accountID: accountID) && PddAccountProtection.webAccessAllowed
        } ?? false
        if retained, let accountID = activeAccountID {
            ParcelRunLog.record("拼多多", message, level: succeeded ? "成功" : "警告")
            UserDefaults.standard.set(message, forKey: "native.pdd.orders.result." + accountID)
            AccountQueryState.web(failure: succeeded ? nil : message, captured: !partialPackages.isEmpty)
                .save("pdd", accountID)
            recordOutcome(platform: "pdd", accountID: activeAccountID, success: succeeded)
        }
        if !succeeded, retained, partialPackages.isEmpty, let accountID = activeAccountID {
            Task { await ParcelNotifications.notifySyncFailure(
                platform: "pdd", accountID: accountID, scope: "购物订单") }
        }
        if succeeded && retained {
            if let id = activeAccountID { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "native.web.completed.pdd|" + id) }
            let syncedAt = Date().timeIntervalSince1970
            UserDefaults.standard.set(syncedAt,
                                      forKey: "native.sync.success.pdd")
            UserDefaults.standard.set(syncedAt, forKey: "native.home.lastRefresh")
            if let accountID = activeAccountID {
                UserDefaults.standard.set(syncedAt, forKey: "native.sync.success.pdd." + accountID)
            }
            ParcelStore.shared.publishWidgetTimestamp()
            ParcelBackgroundRefresh.scheduleNext()
        }
        if retained {
            SyncProgress.shared.outcome(succeeded)
            SyncProgress.shared.show(message)
        }
        UserDefaults.standard.set(message, forKey: "native.sync.result.pdd")
        if let accountID = activeAccountID {
            UserDefaults.standard.set(message, forKey: "native.sync.result.pdd." + accountID)
        }
        activePlatform = nil
        activeAccountID = nil
        partialPackages = []
        isRunning = false
        DispatchQueue.main.async { [weak self] in self?.startNext() }
    }

    func finish(_ platform: String, packages: [NativeSyncParcel], failure: String?,
                expectedAccountID: String? = nil,
                expectedSequence: Int? = nil) {
        guard activePlatform == platform,
              expectedAccountID == nil || activeAccountID == expectedAccountID,
              expectedSequence == nil || sequence == expectedSequence else { return }
        timeoutTask?.cancel()
        timeoutTask = nil
        let retained = activeAccountID.map { accountID in
            ParcelAccounts.canSync(platform, accountID: accountID)
        } ?? false
        // The final result may include a split shipment received after the last checkpoint.
        var recovered = packages
        for row in partialPackages where !recovered.contains(where: {
            $0.orderID == row.orderID && (row.mailNo.isEmpty || $0.mailNo.uppercased() == row.mailNo.uppercased())
        }) { recovered.append(row) }
        if retained, let account = activeAccountID {
            AccountQueryState.web(failure: failure, captured: !recovered.isEmpty).save(platform, account)
        }
        if retained, let account = activeAccountID, failure?.contains("平台限制访问") == true {
            UserDefaults.standard.set(Date().timeIntervalSince1970 + 600,
                                      forKey: "native.web.limited." + platform + "|" + account)
        }
        if retained {
            recordOutcome(platform: platform, accountID: activeAccountID,
                          success: failure == nil)
        }
        if failure != nil, recovered.isEmpty, retained, let accountID = activeAccountID {
            Task { await ParcelNotifications.notifySyncFailure(
                platform: platform, accountID: accountID) }
        }
        let description: String
        // A failed/expired WebKit read may still have captured valid shipments.
        // Persist these without claiming the *entire account* was synced.
        if !retained {
            description = "账号已解除授权，忽略滞后的网页同步结果"
        } else {
            var scoped = recovered
            let accountID = activeAccountID ?? ParcelAccounts.activeID(for: platform)
            for index in scoped.indices { scoped[index].accountID = accountID }
            let baselineKey = "native.sync.baseline.web." + platform + "." + accountID
            let syncedAt = Date().timeIntervalSince1970
            if failure == nil { UserDefaults.standard.set(syncedAt, forKey: "native.home.lastRefresh") }
            let activeCount = scoped.filter { $0.source != "jd" || $0.orderStatus != "已取消" }.count
            let merged = scoped.isEmpty ? 0 :
                NativeParcelSync.merge(scoped,
                    notifyNewArrival: failure == nil &&
                        UserDefaults.standard.bool(forKey: baselineKey))
            ParcelRunLog.record(platform,
                (failure == nil ? "同步成功" : "同步未完整结束") +
                "：读取有效物流 \(activeCount) 件，新增或更新 \(merged) 件" +
                (failure == nil ? "；已完成或重复包裹不会作为新件导入" : "；已保留有效结果"))
            if failure == nil {
                UserDefaults.standard.set(syncedAt, forKey: "native.web.completed." + platform + "|" + accountID)
                if merged == 0 { ParcelStore.shared.publishWidgetTimestamp() }
                UserDefaults.standard.set(true, forKey: baselineKey)
                UserDefaults.standard.set(syncedAt, forKey: "native.sync.success." + platform)
                UserDefaults.standard.set(syncedAt,
                                          forKey: "native.sync.success." + platform + "." + accountID)
                ParcelBackgroundRefresh.scheduleNext()
                description = "\(ParcelRunLog.displaySubsystem(platform))：识别 \(activeCount) 件，导入或更新 \(merged) 件。"
            } else if let failure {
                description = "\(ParcelRunLog.displaySubsystem(platform))：本轮已保留 \(activeCount) 件有效物流（合并 \(merged) 件），但仍有订单未完成：" + failure
                ParcelRunLog.record(platform, "本轮网页读取未完整结束；已保存的包裹不会回滚")
            } else {
                description = "同步任务未完成"
            }
        }
        partialPackages = []
        SyncProgress.shared.outcome(retained && failure == nil)
        SyncProgress.shared.show(description)
        UserDefaults.standard.set(description, forKey: "native.sync.result." + platform)
        if let accountID = activeAccountID {
            UserDefaults.standard.set(description, forKey: "native.sync.result." + platform + "." + accountID)
        }
        activePlatform = nil
        activeAccountID = nil
        isRunning = false
        // Defer the next WebKit update until the previous reader has disappeared.
        DispatchQueue.main.async { [weak self] in self?.startNext() }
    }
}

struct NativeWebAutoSyncHost: View {
    var body: some View {
        ZStack {
            WebOrderLane(sync: .shared)
            WebOrderLane(sync: .pddLane)
        }
    }
}

private struct WebOrderLane: View {
    @ObservedObject var sync: NativeWebAutoSync

    var body: some View {
        Group {
            if let platform = sync.activePlatform,
               let accountID = sync.activeAccountID {
                Group {
                    // Capture this reader instance's generation, so a late
                    // callback cannot accidentally complete a newer reader.
                    let generation = sync.sequence
                    if platform == "pdd" {
                        PddOrdersAutoSyncReader(
                            accountID: accountID,
                            onParcel: { parcel in
                                sync.checkpoint(parcel, platform: "pdd", accountID: accountID, generation: generation)
                            },
                            isStillCurrent: {
                                sync.activePlatform == "pdd" &&
                                sync.activeAccountID == accountID &&
                                sync.sequence == generation &&
                                ParcelAccounts.canSync("pdd", accountID: accountID) && PddAccountProtection.webAccessAllowed
                            }
                        ) { message, succeeded in
                            Task { @MainActor in
                                sync.finishPdd(message, succeeded: succeeded,
                                               expectedAccountID: accountID,
                                               expectedSequence: generation)
                            }
                        }
                    } else if ShopOrderReader.supports(platform) {
                        ShopOrderReader(platform: platform, accountID: accountID, sequence: generation) { rows, error in
                            sync.finish(platform, packages: rows, failure: error,
                                        expectedAccountID: accountID, expectedSequence: generation)
                        }
                    } else {
                        NativeWebOrderReader(
                            platform: platform, accountID: accountID,
                            onProgress: { _ in },
                            onComplete: { packages, error in
                                Task { @MainActor in
                                    sync.finish(platform, packages: packages, failure: error,
                                                expectedAccountID: accountID,
                                                expectedSequence: generation)
                                }
                            },
                            onParcel: { parcel in
                                Task { @MainActor in
                                    sync.checkpoint(parcel, platform: platform,
                                                    accountID: accountID, generation: generation)
                                }
                            }
                        )
                    }
                }
                .id("\(platform)-\(sync.sequence)")
                .frame(width: 390, height: 680)
                .opacity(0.002)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

struct NativeWebOrderPage: View {
    let platform: String
    var accountID: String? = nil
    let onFinish: (String) -> Void
    @State private var detail = "正在访问订单列表…"
    @State private var received = false
    @State private var readerRevision = 0
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if !received { ProgressView().controlSize(.small) }
                Text(detail).font(.footnote).lineLimit(3)
                Spacer()
                if received {
                    Button("重新读取") {
                        received = false
                        detail = "正在访问订单列表…"
                        readerRevision += 1
                    }
                    .font(.footnote)
                }
            }.padding(12)
            NativeWebOrderReader(platform: platform, accountID: accountID) { progress in
                detail = progress
            } onComplete: { packages, failure in
                Task { @MainActor in
                    guard !received else { return }
                    received = true
                    var scoped = packages
                    let selected = accountID ?? ParcelAccounts.activeID(for: platform)
                    for index in scoped.indices { scoped[index].accountID = selected }
                    let baselineKey = "native.sync.baseline.web." + platform + "." + selected
                    let syncedAt = Date().timeIntervalSince1970
                    // Even when some later order needs verification, save
                    // already verified shipments rather than discarding them.
                    let activeCount = scoped.filter { $0.source != "jd" || $0.orderStatus != "已取消" }.count
                    let count = scoped.isEmpty ? 0 :
                        NativeParcelSync.merge(scoped,
                            notifyNewArrival: failure == nil &&
                                UserDefaults.standard.bool(forKey: baselineKey))
                    ParcelRunLog.record(platform, "手动读取：有效运单 \(activeCount) 件，成功合并 \(count) 件")
                    if let failure {
                        detail = scoped.isEmpty ? failure :
                            "已保留 \(activeCount) 件有效物流（合并 \(count) 件）；其余订单：" + failure
                        ParcelRunLog.record(platform, "手动网页读取未完整结束，已保留有效包裹")
                    } else {
                        if count == 0 { ParcelStore.shared.persist() }
                        UserDefaults.standard.set(syncedAt, forKey: "native.home.lastRefresh")
                        UserDefaults.standard.set(true, forKey: baselineKey)
                        UserDefaults.standard.set(syncedAt, forKey: "native.sync.success." + platform)
                        UserDefaults.standard.set(syncedAt,
                                                  forKey: "native.sync.success." + platform + "." + selected)
                        detail = "\(platform == "jd" ? "京东" : "淘宝")：读取 \(activeCount) 件有效物流包裹，导入或更新 \(count) 件。"
                    }
                    UserDefaults.standard.set(detail, forKey: "native.sync.result." + platform)
                    // Successfully extracted orders: finish automatically.
                    // On authentication challenge/errors, remain visible to explain.
                    if failure == nil {
                        try? await Task.sleep(nanoseconds: 550_000_000)
                        onFinish(detail)
                    }
                }
            }
        }
        .id(readerRevision)
        .navigationTitle(platform == "jd" ? "京东订单同步" : "淘宝订单同步")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("完成") { onFinish(detail) }
            }
        }
    }
}

private struct NativeWebOrderReader: UIViewRepresentable {
    let platform: String
    var accountID: String? = nil
    let onProgress: (String) -> Void
    let onComplete: ([NativeSyncParcel], String?) -> Void
    var onParcel: ((NativeSyncParcel) -> Void)? = nil


    // Follow HandyCode's document-start response capture and parcly's
    // structured logistics metadata, without exporting raw account JSON.
    // The local snapshot is normalized to safe order fields only.
    private static let jdTerminalPattern = #"/(?:^|[，。！：\s])(?:您的?|该|此|本)?(?:订单|运单|包裹|物流|交易)(?:已经|已被|已|被)(?:取消|关闭|作废)|^(?:已取消|取消成功|已关闭|退款成功|已退款|已取消该订单|订单取消成功|取消订单成功|(?:ORDER_)?CANCEL(?:L?ED|_SUCCESS)?|CLOSED|REFUNDED)(?:$|[，。！：\s])|^(?:您|用户|商家|系统)?已取消(?:该|此|本)?订单/i"#

    static let jdDocumentHook = #"""
    (function(){
      if (window.top!==window || !/(^|\.)jd\.com$/i.test(location.hostname)) return;
      if (window.ParcelHelperJD) return;
      var stored=[], structured=false, logistics=null, revision=0, responses=0, orderResponses=0;
      function clean(v,n){return typeof v==='string'?v.slice(0,n):String(v==null?'':v).slice(0,n);}
      function jdURL(raw){
        if(typeof raw!=='string'||!raw)return '';
        try{
          var url=new URL(raw,location.href);
          return url.protocol==='https:'&&/(^|\.)jd\.com$/i.test(url.hostname)
            ? url.href.slice(0,900) : '';
        }catch(e){return ''}
      }
      function pickup(value){
        var t=clean(value,1800);
        var m=t.match(/(?:取件码|提货码|取货码|自提码|开箱码|取件密码)\s*(?:为|是)?\s*[:：\s【\[\(（]*([A-Za-z0-9-]{3,16})(?![A-Za-z0-9-])/);
        if(m)return m[1];
        m=t.match(/(?:请凭|凭码)\s*([A-Za-z0-9-]{4,14})\s*(?:到|前往|取件|领取)/);
        return m?m[1]:'';
      }
      function station(value){
        var t=clean(value,1500).replace(/\s+/g,' ');
        var m=t.match(/【([^】]{2,60}(?:驿站|自提点|代收点|快递柜|自提柜|超市)[^】]{0,25})】/);
        return m?m[1].slice(0,80):'';
      }
      function trackingStatus(value){
        var label=clean(value,40).trim();
        if(['已取件','已自提','已提货'].includes(label))return 'picked';
        if(['待取件','待自提','待提货','已到站','驿站代签收','快递柜签收'].includes(label))return 'pending';
        if(['已签收','已妥投','已送达'].includes(label))return 'signed';
        return ['本人签收','已送达收件人'].includes(label)?'delivered':null;
      }
      function isInstant(o,progress){
        var deals=o.specialDealList||[];
        if(Array.isArray(deals)&&deals.some(function(v){return v&&(v.isStore2Home===true||v.isStore2Home===1||v.isStore2Home==='1')}))return true;
        var u=clean(progress.progressLink,500).toLowerCase();
        if(/store2home|daojia|instant/.test(u))return true;
        var msg=[o.message,o.messageTitle,progress.content,progress.tip].join(' ');
        return /秒送|京东到家|即时配送|分钟送达|分钟达/.test(msg);
      }
      function order(o){
        if(!o||typeof o!=='object')return null;
        var id=clean(o.orderId||o.orderid||o.dealId,80);
        if(!/^\d{8,}$/.test(id))return null;
        var info=o.orderStatusInfo||{},p=o.progressInfo||{};
        var status=clean(info.orderStatusName||o.orderStatusName||o.orderStatus,90);
        if(isInstant(o,p))return null;
        var goods=Array.isArray(o.wareInfoList)?o.wareInfoList[0]||{}:{};
        var sku=clean(goods.skuId||goods.skuid||o.skuId,50);
        var shop=clean((o.shopInfo||{}).shopId||o.shopId,50);
        var msg=clean(p.content||p.subContent||p.tip||p.title||o.messageTitle||o.message,1200);
        var prompt=o.promptInfo||{},promptValue=clean(prompt.content,250);
        if(Array.isArray(prompt.variableList)){
          var k=0;
          promptValue=promptValue.replace(/%%%/g,function(){return clean(prompt.variableList[k++],40)});
        }
        var desc=[msg,promptValue,clean(p.tip,200),status].join(' ');
        // Keep a terminal row so a stale page or missing-order retry cannot revive it.
        if([status,o.orderStatusName,o.orderStatus,p.content,p.subContent,p.tip,p.title,
            o.messageTitle,o.message,promptValue].some(function(v){return \#(NativeWebOrderReader.jdTerminalPattern).test(clean(v,1200).trim())}))
          return {id:id,title:'',status:'已取消',sku:'',shop:'',cancelled:true,verified:false};
        if(/取消|关闭|退款|cancel|close|refund/i.test(status))return null;
        var code=pickup(desc);
        var link=jdURL(p.progressLink);
        var detailLink=jdURL(o.orderDetailLink);
        if(!link&&/deal_wuliu|logistics|ordertrack|expressdetail/i.test(detailLink))link=detailLink;
        var courierProgress=/配送中|正在配送|配送途中|派送中|正在派送|运输中|已揽收|已发货|已出库|快递员|配送员|物流运输/.test(desc);
        var logisticsProgress=p.progressId==='logistics'||/deal_wuliu|logistics|ordertrack|expressdetail/i.test(link);
        var summaryStatus=(logisticsProgress?trackingStatus(msg):null)||trackingStatus(status);
        var verified=!!summaryStatus||logisticsProgress||courierProgress||/待收货|等待收货|待取件|待自提|待提货/.test(status);
        var active=/待发货|待收货|待出库|运输|配送|派送|待取|已出库|正在出库|waitreceive|shipping|delivering/i.test(status);
        // Ignore unrelated orders: a structured courier link/track or an
        // active shipping state/pickup code is required.
        if(!verified&&!active&&!code)return null;
        return {id:id,title:clean(goods.wareName||o.wareName||'京东订单',170),
          status:status,sku:sku,shop:shop,link:link,
          summary:msg||promptValue||clean(p.tip,200)||status,code:code,
          station:station(desc),verified:verified,summaryStatus:summaryStatus};
      }
      function consume(root){
        var lists=[],steps=0;
        function walk(node,depth){
          if(!node||typeof node!=='object'||depth>12||steps++>5000)return;
          if(Array.isArray(node)){
            for(var i=0;i<Math.min(node.length,50);i++)walk(node[i],depth+1);
            return;
          }
          if(Array.isArray(node.orderList)&&(node.orderList.length===0||node.orderList.some(function(x){return x&&(x.orderId||x.orderid||x.dealId)}))){
            lists.push(node.orderList.slice(0,100));
          }
          Object.keys(node).slice(0,60).forEach(function(key){
            try{walk(node[key],depth+1)}catch(e){}
          });
        }
        walk(root,0);
        if(!lists.length)return;
        structured=true;
        orderResponses++;
        var rows={},count=0;
        lists.forEach(function(list){list.forEach(function(item){
          var out=order(item);
          if(!out)return;
          count++;
          var old=rows[out.id];
          if(!old||out.cancelled||(!old.cancelled&&!old.link&&out.link))rows[out.id]=out;
        })});
        var normalized=Object.keys(rows).map(function(k){return rows[k]});
        // Do not let a later unrelated empty result erase a richer snapshot.
        var merged={};
        stored.forEach(function(x){merged[x.id]=x});
        normalized.forEach(function(x){
          var old=merged[x.id];
          if(old&&old.cancelled)return;
          merged[x.id]=old&&!x.cancelled?Object.assign({},old,x,{link:x.link||old.link}):x;
        });
        var next=Object.keys(merged).map(function(k){return merged[k]});
        if(JSON.stringify(next)!==JSON.stringify(stored)){stored=next.slice(0,200);revision++}
      }
      function consumeLogistics(root){
        var steps=0,found=null;
        function scan(node,depth){
          if(!node||typeof node!=='object'||depth>9||steps++>5000||found)return;
          if(Array.isArray(node)){node.slice(0,45).forEach(function(x){scan(x,depth+1)});return}
          var summary=clean(node.wlStateDesc,450);
          var summaryStatus=trackingStatus(summary);
          if(!node.createTime&&!node.crateTime&&\#(NativeWebOrderReader.jdTerminalPattern).test(summary.trim())){
            found={mail:'',company:'',latest:'已取消',pickup:'',station:'',tracks:[],cancelled:true};
            return;
          }
          var carriers=Array.isArray(node.carrierInfos)?node.carrierInfos:[];
          var carrier=carriers.length===1&&carriers[0]||{};
          var mail=clean(node.carriageId||node.waybillCode||node.mailNo||node.waybillNumber||carrier.waybillNumber,40);
          var spot=node.virtualNumberInfo||{};
          var identifiedStatus=summaryStatus&&/^[A-Za-z0-9-]{8,40}$/.test(mail);
          var traces=Array.isArray(node.tracePointVOList)?node.tracePointVOList:[];
          if(!traces.length&&/^[A-Za-z0-9-]{8,40}$/.test(mail)&&Array.isArray(node.orderMessageList)){
            traces=node.orderMessageList.filter(function(m){return m&&m.message&&!/收货地址|收件地址|收件人信息/.test(m.message)&&(m.crateTime||m.createTime)})
              .map(function(m){return {createTime:m.crateTime||m.createTime,wlStateDesc:m.message}});
          }
          if(traces.length||identifiedStatus){
            var tracks=traces.slice(0,45).map(function(x){
              if(!x||typeof x!=='object')return null;
              var date=clean(x.createTime,40),desc=clean(x.wlStateDesc,450);
              if(!date||!desc)return null;
              if(/^\d{12,13}$/.test(date)){
                var dt=new Date(Number(date));
                if(!isNaN(dt.getTime())){
                  var pad=function(v){return String(v).padStart(2,'0')};
                  date=dt.getFullYear()+'-'+pad(dt.getMonth()+1)+'-'+pad(dt.getDate())+' '+
                    pad(dt.getHours())+':'+pad(dt.getMinutes())+':'+pad(dt.getSeconds());
                }
              }
              return {time:date,text:desc,status:trackingStatus(desc)};
            }).filter(Boolean);
            if(tracks.length||identifiedStatus){
              tracks.sort(function(a,b){return b.time.localeCompare(a.time)});
              var latest=summaryStatus?summary:tracks[0].text;
              found={mail:mail,company:clean(node.carrier||carrier.carrierName,50),latest:latest,
                pickup:pickup(latest),station:station(latest),tracks:tracks,summaryStatus:summaryStatus};
              // Accept explicitly named pickup fields only within this shipment.
              var explicit=clean(node.pickupCode||node.takeCode||node.pickup_code||node.take_code||node.pickCode,30);
              if(!explicit&&/^[A-Za-z0-9-]{3,14}$/.test(spot.virtualNumber||'')&&!/^1[3-9][0-9]{9}$/.test(spot.virtualNumber)){
                explicit=String(spot.virtualNumber);
              }
              if(/^[A-Za-z0-9][A-Za-z0-9-]{2,19}$/.test(explicit)&&!/^(none|null|undefined|needsms)$/i.test(explicit))found.pickup=explicit;
              var locationName=clean(node.stationName||node.pickupStationName||node.idPickSiteAddress||spot.stationName,80);
              if(locationName)found.station=locationName;
              return;
            }
          }
          Object.keys(node).slice(0,60).forEach(function(k){scan(node[k],depth+1)});
        }
        scan(root,0);
        if(found)logistics=found;
      }
      function capture(raw){
        try{
          responses++;
          var str=typeof raw==='string'?raw:JSON.stringify(raw);
          if(!str||str.length>2097152)return;
          var hasOrders=str.indexOf('"orderList"')>=0;
          var hasLogs=str.includes('"orderMessageList"')||str.indexOf('"tracePointVOList"')>=0||str.indexOf('"wlStateDesc"')>=0;
          if(!hasOrders&&!hasLogs)return;
          var root=typeof raw==='string'?JSON.parse(raw):raw;
          if(hasOrders)consume(root);
          if(hasLogs)consumeLogistics(root);
        }catch(e){}
      }
      var originalSend=XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.send=function(){
        this.addEventListener('load',function(){
          try{
            var u=new URL(this.responseURL,location.href);
            if(u.protocol!=='https:'||!/(^|\.)jd\.com$/i.test(u.hostname))return;
            if(this.responseType==='json')capture(this.response);
            else if(!this.responseType||this.responseType==='text')capture(this.responseText);
          }catch(e){}
        });
        return originalSend.apply(this,arguments);
      };
      var originalFetch=window.fetch;
      if(originalFetch)window.fetch=function(){
        var result=originalFetch.apply(this,arguments);
        if(result&&typeof result.then==='function'){
          result.then(function(res){
            try{
              var u=new URL(res.url,location.href);
              if(u.protocol==='https:'&&/(^|\.)jd\.com$/i.test(u.hostname)){
                res.clone().text().then(capture).catch(function(){});
              }
            }catch(e){}
          }).catch(function(){});
        }
        return result;
      };
      window.ParcelHelperJD={
        snapshot:function(){return {received:structured,orders:stored.slice(0,200),revision:revision,responses:responses,orderResponses:orderResponses}},
        logistics:function(){return logistics}
      };
    })()
    """#

    func makeCoordinator() -> Coordinator {
        Coordinator(platform: platform, accountID: accountID, onProgress: onProgress,
                    onComplete: onComplete, onParcel: onParcel)
    }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = ParcelAccounts.webStore(for: platform, accountID: accountID)
        if platform == "jd" {
            // Document-start hook captures only JD's own structured
            // order/logistics responses in the signed-in WKWebView.
            // No raw response, cookie or token crosses into Swift.
            config.userContentController.addUserScript(WKUserScript(
                source: Self.jdDocumentHook,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        }
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        let url = platform == "jd" ?
            "https://trade.m.jd.com/order/orderlist_jdm.shtml" :
            "https://h5.m.taobao.com/mlapp/olist.html"
        view.load(URLRequest(url: URL(string: url)!))
        return view
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.finished = true
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
        uiView.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        func webView(_ webView: WKWebView,
                     decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let scheme = action.request.url?.scheme?.lowercased()
            if platform == "jd", action.targetFrame?.isMainFrame != false {
                guard JDOrderNavigation.allows(action.request.url) else {
                    decisionHandler(.cancel)
                    // A banner/popup may request a foreign URL while the
                    // real order document remains visible. Cancelling the
                    // request is sufficient; do not terminate its reader.
                    if action.targetFrame == nil {
                        record("已忽略京东网页的外部弹窗")
                    } else if scheme == "https" || scheme == "http" {
                        handleBlockedJDRequest(webView, url: action.request.url)
                    } else {
                        record("已阻止京东跳转外部应用或非网页协议")
                    }
                    return
                }
            }
            decisionHandler(scheme == "https" || scheme == "http" ||
                            scheme == "about" ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            guard platform == "jd", response.isForMainFrame else {
                decisionHandler(.allow)
                return
            }
            guard JDOrderNavigation.allows(response.response.url) else {
                decisionHandler(.cancel)
                handleBlockedJDRequest(webView, url: response.response.url)
                return
            }
            if let http = response.response as? HTTPURLResponse {
                record("官方主页面 HTTP 状态：\(http.statusCode)")
            }
            decisionHandler(.allow)
        }

        private func handleBlockedJDRequest(_ webView: WKWebView, url: URL?) {
            guard !finished else { return }
            if JDOrderNavigation.allows(jdCommittedURL) {
                if !jdLoggedIgnoredRedirect {
                    jdLoggedIgnoredRedirect = true
                    record("已拦截附加跳转：\(JDOrderNavigation.destination(url))，保留当前京东页面继续读取")
                }
                // A cancelled provisional navigation can invalidate an
                // earlier scheduled read even though the document survives.
                if stage == .orderList && !scanning {
                    scanning = true
                    scheduleOrderRead(webView, after: 1.0)
                }
                // Tracking's existing timeout will skip only this order if
                // its requested detail document never commits.
                return
            }
            rejectJDNavigation(webView, url: url)
        }

        private func rejectJDNavigation(_ webView: WKWebView, url: URL?) {
            guard !finished, !jdRedirectRecoveryScheduled else { return }
            record("京东主页面离开官方域名，已阻止：\(JDOrderNavigation.destination(url))")
            // One bounded alternative; never loop or read the foreign page.
            guard stage == .orderList, !usedJDFallback else {
                complete("京东订单网页跳转异常，已停止读取，请稍后重试。")
                return
            }
            usedJDFallback = true
            jdRedirectRecoveryScheduled = true
            orderPageVersion += 1
            scanning = false
            structuredReadWaits = 0
            emptyReadAttempts = 0
            DispatchQueue.main.async { [weak self, weak webView] in
                guard let self, let webView, !self.finished else { return }
                self.jdRedirectRecoveryScheduled = false
                self.record("尝试京东官方个人中心备用入口")
                webView.load(URLRequest(url: JDOrderNavigation.home))
            }
        }

        // JD's mobile order entry may open in target=_blank/window.open.
        // Keep official H5 navigation in this signed-in session instead of
        // silently losing the page or handing off to another installed app.
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard action.targetFrame == nil,
                  let url = action.request.url,
                  ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  let host = url.host?.lowercased(),
                  (platform == "jd"
                    ? (host == "jd.com" || host.hasSuffix(".jd.com"))
                    : (host == "taobao.com" || host.hasSuffix(".taobao.com") ||
                       host == "tmall.com" || host.hasSuffix(".tmall.com")))
            else { return nil }
            webView.load(action.request)
            return nil
        }
        enum Stage { case orderList, tracking }
        let platform: String
        let accountID: String?
        let onProgress: (String) -> Void
        let onComplete: ([NativeSyncParcel], String?) -> Void
        let onParcel: ((NativeSyncParcel) -> Void)?
        var stage = Stage.orderList
        var orders: [WebOrder] = []
        var loaded: [NativeSyncParcel] = []
        var position = 0
        var scanning = false
        var finished = false
        var usedJDFallback = false
        private var orderPageVersion = 0
        var emptyReadAttempts = 0
        private var usedTaobaoPC = false
        private var taobaoReadAttempts = 0
        var structuredReadWaits = 0
        private var jdPageReads = 0
        private var jdPreviousCount = 0
        private var jdStableReads = 0
        private var jdPendingTabAttempted = false
        private var jdPageDiagnosticsLogged = false
        private var jdRedirectRecoveryScheduled = false
        private var jdHomeClickAttempted = false
        private var jdCommittedURL: URL?
        private var jdLoggedIgnoredRedirect = false
        private var jdCommittedTrackingSerial: Int?
        private var orderReadTicket = 0
        private var jdAccumulated: [String: WebOrder] = [:]
        var trackingReadAttempts = 0
        var missingTracking = 0
        private var trackingPageSerial = 0
        private var trackingPageTimeout: DispatchWorkItem?

        private func record(_ stage: String, level: String? = nil) {
            let category = platform == "jd" ? "京东网页" : "淘宝网页"
            Task { @MainActor in ParcelRunLog.record(category, stage, level: level) }
        }

        init(platform: String, accountID: String?,
             onProgress: @escaping (String) -> Void,
             onComplete: @escaping ([NativeSyncParcel], String?) -> Void,
             onParcel: ((NativeSyncParcel) -> Void)?) {
            self.platform = platform
            self.accountID = accountID
            self.onProgress = onProgress
            self.onComplete = onComplete
            self.onParcel = onParcel
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).domain == NSURLErrorDomain &&
                (error as NSError).code == NSURLErrorCancelled { return }
            guard !finished, !jdRedirectRecoveryScheduled else { return }
            if stage == .tracking {
                trackingPageTimeout?.cancel()
                record("物流详情页无法打开：已跳过第 \(position + 1) 笔")
                if position < orders.count { preserveJDOrderSummary(orders[position]) }
                missingTracking += 1
                position += 1
                next(webView)
            } else {
                record("订单页打开失败（网络或页面访问错误）")
                complete("页面加载失败：\(error.localizedDescription)")
            }
        }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            if stage == .orderList {
                orderPageVersion += 1
                scanning = false
                structuredReadWaits = 0
                emptyReadAttempts = 0
                jdPageDiagnosticsLogged = false
            }
        }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            guard platform == "jd", !finished else { return }
            jdCommittedURL = webView.url
            jdLoggedIgnoredRedirect = false
            if stage == .tracking && JDOrderNavigation.allows(webView.url) {
                jdCommittedTrackingSerial = trackingPageSerial
            }
        }

        private func scheduleOrderRead(_ webView: WKWebView, after delay: TimeInterval) {
            let version = orderPageVersion
            orderReadTicket += 1
            let ticket = orderReadTicket
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak webView] in
                guard let self, let view = webView, !self.finished,
                      self.stage == .orderList, self.orderPageVersion == version,
                      self.orderReadTicket == ticket else { return }
                self.readOrders(view)
            }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !finished else { return }
            if platform == "jd", !JDOrderNavigation.allows(webView.url) {
                rejectJDNavigation(webView, url: webView.url)
                return
            }
            if stage == .orderList && !scanning {
                scanning = true
                if platform == "jd" && !jdHomeClickAttempted &&
                   webView.url?.host?.lowercased() == "my.m.jd.com" {
                    jdHomeClickAttempted = true
                    let version = orderPageVersion
                    webView.evaluateJavaScript(Self.openJDOrders) { [weak self, weak webView] value, _ in
                        guard let self, let view = webView, !self.finished,
                              self.stage == .orderList, self.orderPageVersion == version else { return }
                        if value as? Bool == true {
                            self.record("个人首页已触发待收货或全部订单入口，等待页面切换")
                            self.scheduleOrderRead(view, after: 4.0)
                        } else {
                            self.record("个人首页未找到订单入口，改用官方订单列表")
                            self.usedJDFallback = true
                            if let url = URL(string: "https://trade.m.jd.com/order/orderlist_jdm.shtml") {
                                view.load(URLRequest(url: url))
                            }
                        }
                    }
                } else {
                    scheduleOrderRead(webView, after: 3.0)
                }
            } else if stage == .tracking {
                let serial = trackingPageSerial
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self, weak webView] in
                    guard let self, let view = webView, !self.finished,
                          self.trackingPageSerial == serial else { return }
                    self.readTracking(view, pageVersion: serial)
                }
            }
        }
        private func readOrders(_ webView: WKWebView) {
            guard !finished, stage == .orderList else { return }
            if platform == "jd", !JDOrderNavigation.allows(jdCommittedURL ?? webView.url) {
                rejectJDNavigation(webView, url: webView.url)
                return
            }
            let version = orderPageVersion
            let script = platform == "jd" ? Self.jdOrdersJS : Self.taobaoOrdersJS
            webView.evaluateJavaScript(script) { [weak self, weak webView] value, error in
                guard let self, let webView, !self.finished,
                      self.stage == .orderList, self.orderPageVersion == version else { return }
                guard error == nil, let text = value as? String, let data = text.data(using: .utf8),
                      let result = try? JSONDecoder().decode(OrdersResponse.self, from: data) else {
                    self.record("订单页脚本无法解析：官方页面结构可能已变化")
                    self.complete("订单列表解析失败，页面可能已变更")
                    return
                }
                if self.platform == "jd" && result.foreign == true {
                    self.rejectJDNavigation(webView, url: webView.url)
                    return
                }
                if self.platform == "jd" && !self.jdPageDiagnosticsLogged {
                    self.jdPageDiagnosticsLogged = true
                    self.record("页面诊断：原生\(JDOrderNavigation.destination(webView.url))；\(result.diagnostic ?? "无")")
                }
                if self.platform == "jd" && self.emptyReadAttempts == 0 && self.structuredReadWaits == 0 {
                    self.record("订单页环境：\(result.page ?? "未知")，官方接口：\(result.structured == true ? "已识别" : "未识别")")
                }
                self.record("订单页检查：候选 \(result.orders.count) 笔，来源 \(result.source ?? "网页")")
                // JD's asynchronous order_list_m response can arrive after
                // the first DOM render. Let the document-start hook settle
                // before treating a fragile DOM guess as the order list.
                if self.platform == "jd" && result.structured != true &&
                   self.structuredReadWaits < 8 && !result.login && !result.verify && result.problem == nil {
                    self.structuredReadWaits += 1
                    self.scheduleOrderRead(webView, after: 1.5)
                    return
                }
                if self.platform == "jd", let problem = result.problem {
                    self.record(problem == "busy" ? "京东官方订单服务繁忙" : "京东官方订单页加载异常")
                    self.complete("京东官方订单页暂时不可用，请稍后重试或在授权页面核对订单")
                    return
                }
                if self.platform == "jd" && result.page == "登录页" {
                    self.record("京东订单请求重定向到登录页")
                    self.complete("京东订单页面仍要求登录，请完成账号验证后再同步")
                    return
                }
                if result.verify {
                    self.record("页面要求安全验证，暂停自动读取")
                    self.complete("平台要求安全验证，请在官方页面完成验证后重新同步")
                    return
                }
                if result.login {
                    self.record("订单页出现登录提示，当前网页会话失效")
                    self.complete("未检测到有效账号登录，请先授权")
                    return
                }
                if self.platform == "jd", result.page == "订单页", !self.jdPendingTabAttempted {
                    for row in result.orders where row.cancelled == true {
                        self.jdAccumulated[row.id] = row
                    }
                    self.jdPendingTabAttempted = true
                    webView.evaluateJavaScript(Self.jdSelectPending) { [weak self, weak webView] value, _ in
                        guard let self, let webView, !self.finished,
                              self.stage == .orderList, self.orderPageVersion == version else { return }
                        if value as? Bool == true {
                            self.jdAccumulated = self.jdAccumulated.filter { $0.value.cancelled == true }
                            self.record("已切换官方待收货筛选")
                        }
                        self.scheduleOrderRead(webView, after: 2.5)
                    }
                    return
                }
                var available = result.orders
                if self.platform == "jd" && (!result.orders.isEmpty || !self.jdAccumulated.isEmpty) {
                    for order in result.orders {
                        if let prior = self.jdAccumulated[order.id],
                           prior.cancelled == true || (order.cancelled != true && prior.verified == true && order.verified != true) { continue }
                        self.jdAccumulated[order.id] = order
                    }
                    available = self.jdAccumulated.values.sorted { $0.id > $1.id }
                    let grew = available.count > self.jdPreviousCount
                    self.jdStableReads = grew ? 0 : self.jdStableReads + 1
                    self.jdPreviousCount = available.count
                    if self.jdPageReads < 8 && self.jdStableReads < 2 && available.count < 200 {
                        self.jdPageReads += 1
                        webView.evaluateJavaScript(Self.jdLoadNextPage) { [weak self, weak webView] _, _ in
                            guard let self, let webView, !self.finished,
                                  self.stage == .orderList, self.orderPageVersion == version else { return }
                            self.record("京东订单翻页检查：已累计 \(self.jdAccumulated.count) 笔")
                            self.scheduleOrderRead(webView, after: 1.8)
                        }
                        return
                    }
                }
                if self.platform == "taobao" && available.isEmpty && self.taobaoReadAttempts < 8 {
                    self.taobaoReadAttempts += 1
                    webView.evaluateJavaScript("window.scrollTo(0, document.body.scrollHeight)") { [weak self, weak webView] _, _ in
                        guard let self, let webView, !self.finished,
                              self.stage == .orderList, self.orderPageVersion == version else { return }
                        self.scheduleOrderRead(webView, after: 1.0)
                    }
                    return
                }
                if self.platform == "taobao" && available.isEmpty && !self.usedTaobaoPC {
                    self.usedTaobaoPC = true
                    self.taobaoReadAttempts = 0
                    self.record("淘宝移动订单页无结果，尝试官方电脑版订单页")
                    if let url = URL(string: "https://buyertrade.taobao.com/trade/itemlist/list_bought_items.htm") {
                        webView.load(URLRequest(url: url))
                        return
                    }
                }
                if self.platform == "jd" && (result.structured == true || !available.isEmpty) {
                    let account = self.accountID ?? ParcelAccounts.activeID(for: "jd")
                    let prefix = (account == ParcelAccounts.legacyID("jd") ? "jd" : "jd:" + account) + ":"
                    var knownIDs = Set(available.map(\.id))
                    let existing = ParcelStore.shared.snapshot.parcels.filter {
                        ($0.isTransit || $0.isPending) && $0.allOrderIDs.contains(where: { $0.hasPrefix(prefix) })
                    }.sorted { ($0.trackUpdatedAt ?? 0) < ($1.trackUpdatedAt ?? 0) }
                    let missing = existing.filter { parcel in
                        !parcel.allOrderIDs.contains { $0.hasPrefix(prefix) && knownIDs.contains(String($0.dropFirst(prefix.count))) }
                    }
                    let round = UserDefaults.standard.integer(forKey: "native.web.orderCursor.jd." + account)
                    for parcel in SyncBatch.select(missing, limit: 5, round: round, rank: { $0.isPending ? 0 : 1 }) {
                        let id = String((parcel.allOrderIDs.first(where: { $0.hasPrefix(prefix) }) ?? "").dropFirst(prefix.count))
                        guard id.range(of: #"^\d{8,}$"#, options: .regularExpression) != nil,
                              knownIDs.insert(id).inserted else { continue }
                        available.insert(WebOrder(id: id, title: parcel.itemTitle ?? "", status: "", sku: "", shop: ""), at: 0)
                    }
                }
                let owner = self.accountID ?? ParcelAccounts.activeID(for: self.platform)
                let prefix = (owner == ParcelAccounts.legacyID(self.platform) ? self.platform : self.platform + ":" + owner) + ":"
                let open = ParcelStore.shared.snapshot.parcels.filter { !$0.isDone }
                let openIDs = Set(open.flatMap { $0.allOrderIDs })
                let unsignedIDs = Set(open.filter { !$0.isSigned }.flatMap { $0.allOrderIDs })
                let eligible = available.filter { order in
                    guard order.id.range(of: #"^\d{8,}$"#, options: .regularExpression) != nil else { return false }
                    if self.platform == "jd", order.cancelled == true {
                        self.cancelJDOrder(order)
                        return false
                    }
                    let known = (order.summaryStatus == .picked ? openIDs : unsignedIDs).contains(prefix + order.id)
                    if known { return true }
                    if order.summaryStatus == .picked || order.summaryStatus == .signed || order.summaryStatus == .delivered {
                        return false
                    }
                    return !ShipmentImport.finishedOrder(order.status) && !["退款成功", "已退款", "已关闭", "已取消"].contains {
                        order.status.contains($0)
                    } && (!order.status.contains("已签收") ||
                        (self.platform == "jd" && (!(order.code ?? "").isEmpty || Parcel.isStationArrival(order.summary ?? ""))))
                }
                let queue = NativeWebAutoSync.shared
                let limit = self.platform == "jd" ? (queue.activeAutomatic ? 8 : 15) : (queue.activeAutomatic ? 6 : 10)
                let cursorKey = "native.web.orderCursor." + self.platform + "." + owner
                let round = UserDefaults.standard.integer(forKey: cursorKey)
                let live = ParcelStore.shared.snapshot.parcels.filter { $0.isTransit || $0.isPending }
                let activeIDs = Set(live.flatMap { $0.allOrderIDs })
                let pendingIDs = Set(live.filter { $0.isPending }.flatMap { $0.allOrderIDs })
                if self.platform == "jd" {
                    // Preserve all verified active summaries before applying the detail-query budget.
                    for order in eligible where order.verified == true {
                        self.preserveJDOrderSummary(order)
                    }
                }
                let done = NativeWebAutoSync.shared.completedBeforePause(self.platform, owner)
                self.orders = SyncBatch.select(eligible.filter { !done.contains($0.id) }, limit: limit, round: round) {
                    let key = prefix + $0.id
                    return pendingIDs.contains(key) ? 0 : (activeIDs.contains(key) ? 1 : 2)
                }
                if self.platform == "jd", eligible.isEmpty, !available.isEmpty,
                   available.allSatisfy({ $0.cancelled == true }) {
                    self.finished = true
                    self.onComplete(self.loaded, nil)
                    return
                }
                if self.orders.isEmpty && !eligible.isEmpty && !done.isEmpty {
                    self.finished = true
                    self.onComplete(self.loaded, nil)
                    return
                }
                UserDefaults.standard.set(SyncBatch.next(round), forKey: cursorKey)
                self.record("筛选后可查询 \(self.orders.count) 笔订单")
                if self.platform == "jd" && self.orders.isEmpty && result.structured == true && self.usedJDFallback {
                    self.record("官方结构化订单列表已返回，但没有传统快递或待取订单；不把秒送等 DOM 内容误当快递")
                    self.finished = true
                    self.onComplete(self.loaded, nil)
                    return
                }
                if self.orders.isEmpty {
                    if self.emptyReadAttempts < 2 {
                        self.emptyReadAttempts += 1
                        self.scheduleOrderRead(webView, after: 2.0)
                        return
                    }
                    if self.platform == "jd" && result.page == "个人首页" && self.usedJDFallback {
                        self.record("备用入口仍停留在个人首页")
                        self.complete("京东个人首页未成功进入订单列表，请检查账号登录状态")
                        return
                    }
                    if self.platform == "jd" && !self.usedJDFallback {
                        self.record("官方订单列表无结果，尝试个人中心备用入口")
                        self.usedJDFallback = true
                        self.emptyReadAttempts = 0
                        self.scanning = false
                        if let url = URL(string: "https://my.m.jd.com/index.html?sceneval=2") {
                            webView.load(URLRequest(url: url))
                            return
                        }
                    }
                    self.record("订单列表及备用页面均未识别到符合条件的订单")
                    self.complete("未识别到可查询的订单。页面可能未加载完毕、账号需要安全验证，或平台调整了订单结构。")
                } else {
                    if self.platform == "jd" && result.structured == true {
                        for order in self.orders {
                            self.preserveJDOrderSummary(order)
                        }
                    }
                    self.stage = .tracking
                    self.position = 0
                    self.next(webView)
                }
            }
        }
        private func jdParcel(for order: WebOrder) -> Parcel? {
            let account = accountID ?? ParcelAccounts.activeID(for: "jd")
            let prefix = account == ParcelAccounts.legacyID("jd") ? "jd" : "jd:" + account
            let matched = ParcelStore.shared.snapshot.parcels.filter { $0.allOrderIDs.contains(prefix + ":" + order.id) }
            return matched.count == 1 ? matched.first : nil
        }

        private func cancelJDOrder(_ order: WebOrder) {
            if loaded.contains(where: { $0.orderID == order.id && $0.orderStatus == "已取消" }) { return }
            let staged = loaded.contains { $0.orderID == order.id }
            guard staged || jdParcel(for: order) != nil else { return }
            loaded.removeAll { $0.orderID == order.id }
            var row = NativeSyncParcel(source: "jd")
            row.accountID = accountID ?? ParcelAccounts.activeID(for: "jd")
            row.orderID = order.id
            row.orderStatus = "已取消"
            row.latest = row.orderStatus
            loaded.append(row)
            onParcel?(row)
        }

        private func preserveJDOrderSummary(_ order: WebOrder,
                                            tracks: [TrackNode] = [],
                                            note: String? = nil) {
            guard platform == "jd" else { return }
            let code = (order.code ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = (note ?? order.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isVerified = order.verified == true
            guard !code.isEmpty || (isVerified && !summary.isEmpty) else { return }
            if order.summaryStatus == .picked || order.summaryStatus == .signed || order.summaryStatus == .delivered {
                // Order-level completion is only attributable to an existing single parcel.
                guard jdParcel(for: order) != nil else { return }
            }
            // A verified courier status or pickup code may exist before JD
            // generates a waybill. Never use the order number as a fake waybill.
            if let slot = loaded.firstIndex(where: {
                $0.orderID == order.id && $0.mailNo.isEmpty
            }) {
                if !tracks.isEmpty {
                    loaded[slot].tracks = tracks
                    if !summary.isEmpty { loaded[slot].latest = summary }
                    onParcel?(loaded[slot])
                    record("官方物流轨迹已补齐（尚无有效运单号）")
                }
                return
            }
            var item = NativeSyncParcel(source: "jd")
            item.accountID = accountID ?? ""
            item.orderID = order.id
            item.orderStatus = order.status
            item.verifiedJDOrderLogistics = isVerified
            item.title = order.title
            item.code = code
            item.station = order.station ?? ""
            item.latest = summary
            item.summaryStatus = order.summaryStatus
            item.tracks = tracks
            item.arrived = !code.isEmpty || Parcel.isStationArrival(summary)
            loaded.append(item)
            onParcel?(item)
            record("订单物流进度已保留（官方结构化订单，暂无有效运单号）")
        }

        private func next(_ webView: WKWebView) {
            guard !finished else { return }
            trackingPageTimeout?.cancel()
            if position >= orders.count {
                let validCount = loaded.filter { $0.source != "jd" || $0.orderStatus != "已取消" }.count
                record("物流详情读取结束：成功 \(validCount) 件，未取得有效单号 \(missingTracking) 笔")
                if loaded.isEmpty && !orders.isEmpty {
                    complete("已发现 \(orders.count) 笔订单，但物流详情未取得有效运单号。可能是订单未发货、页面未加载、要求安全验证或页面结构已变化；请在「运行日志」查看阶段记录。")
                    return
                }
                finished = true
                onComplete(loaded, nil)
                return
            }
            trackingReadAttempts = 0
            let order = orders[position]
            onProgress("正在查询 \(position + 1)/\(orders.count) 笔订单的物流")
            let url: String
            if platform == "jd" {
                // Structured order_list_m includes the *real* progressLink.
                // Do not hard-code dealState=7/orderType=22 or guess SKU IDs.
                let official = order.link.flatMap(URL.init(string:))
                let allowed = official?.scheme?.lowercased() == "https" &&
                    (official?.host?.lowercased() == "jd.com" ||
                     official?.host?.lowercased().hasSuffix(".jd.com") == true)
                if allowed, let official {
                    url = official.absoluteString
                } else {
                    var components = URLComponents(string:
                        "https://trade.m.jd.com/order/deal_wuliu_jdm.shtml")!
                    components.queryItems = [
                        URLQueryItem(name: "from", value: "orderdetail"),
                        URLQueryItem(name: "dealState", value: "7"),
                        URLQueryItem(name: "dealId", value: order.id),
                        URLQueryItem(name: "orderType", value: "22"),
                        URLQueryItem(name: "skuid", value: order.sku),
                        URLQueryItem(name: "shopid", value: order.shop),
                        URLQueryItem(name: "source", value: "m_inner_orderList.track_orderTrack")
                    ]
                    url = components.url!.absoluteString
                }
            } else {
                url = "https://pages-g.m.taobao.com/wow/z/app/mtb/logisticsV2/h5-detail?x-ssr=true&bizOrderId=\(order.id)&viewLogisticDetail=true&skipEnterAnimation=true&forceThemis=true&disableNav=YES"
            }
            guard let parsed = URL(string: url) else { position += 1; next(webView); return }
            trackingPageSerial += 1
            if platform == "jd" {
                let version = trackingPageSerial
                let index = position
                let watchdog = DispatchWorkItem { [weak self, weak webView] in
                    guard let self, let view = webView, !self.finished,
                          self.position == index, self.trackingPageSerial == version else { return }
                    self.record("第 \(index + 1) 笔：京东物流页单笔等待超时，继续下一笔")
                    self.preserveJDOrderSummary(self.orders[index])
                    self.missingTracking += 1
                    self.position += 1
                    self.next(view)
                }
                trackingPageTimeout = watchdog
                DispatchQueue.main.asyncAfter(deadline: .now() + 11, execute: watchdog)
            }
            webView.load(URLRequest(url: parsed))
        }
        private func readTracking(_ webView: WKWebView, pageVersion: Int) {
            guard !finished, position < orders.count,
                  trackingPageSerial == pageVersion else { return }
            if platform == "jd" && jdCommittedTrackingSerial != pageVersion { return }
            let expectedIndex = position
            let script = platform == "jd" ? Self.jdTrackingJS : Self.taobaoTrackingJS
            webView.evaluateJavaScript(script) { [weak self, weak webView] value, scriptError in
                guard let self, let webView, !self.finished,
                      self.position == expectedIndex,
                      self.trackingPageSerial == pageVersion,
                      self.position < self.orders.count else { return }
                if scriptError == nil,
                   let json = value as? String, let data = json.data(using: .utf8),
                   let shipment = try? JSONDecoder().decode(WebShipment.self, from: data) {
                    if shipment.verify == true {
                        self.record("物流详情要求安全验证，停止本轮读取")
                        self.complete("物流页面要求官方安全验证，请在京东网页完成验证后重新同步")
                        return
                    }
                    if shipment.login == true {
                        self.record("物流详情跳转到登录页，停止本轮读取")
                        self.complete("京东物流网页会话已失效，请重新登录后同步")
                        return
                    }
                    if self.platform == "jd", shipment.cancelled == true ||
                        ShipmentImport.cancelledWaybill(shipment.latest) ||
                        ShipmentImport.cancelledWaybill(TrackMerge.latest(shipment.tracks)?.text ?? "") {
                        self.cancelJDOrder(self.orders[self.position])
                        self.position += 1
                        self.next(webView)
                        return
                    }
                    if shipment.mail.range(of: #"^[A-Za-z0-9-]{8,40}$"#,
                                           options: .regularExpression) == nil {
                        if self.platform == "jd", !shipment.tracks.isEmpty {
                            self.preserveJDOrderSummary(self.orders[self.position],
                                tracks: shipment.tracks, note: shipment.latest)
                            self.position += 1
                            self.next(webView)
                        } else {
                            self.retryTracking(webView, pageVersion: pageVersion)
                        }
                        return
                    }
                    let order = self.orders[self.position]
                    var item = NativeSyncParcel(source: self.platform)
                    item.accountID = self.accountID ?? ""
                    item.orderID = order.id
                    item.orderStatus = order.status
                    item.mailNo = shipment.mail
                    item.company = shipment.company
                    item.title = order.title
                    item.latest = shipment.latest.isEmpty ? (order.summary ?? order.status) : shipment.latest
                    if Parcel.isStationArrival(order.summary ?? "") &&
                        !Parcel.confirmsFinalDelivery(item.latest) && !Parcel.confirmsRecipientPickup(item.latest) &&
                        !Parcel.isReturn(item.latest) {
                        item.latest = order.summary ?? item.latest
                    }
                    // Prefer detail data; a verified order summary may already
                    // contain pickup metadata that is absent from the detail H5.
                    item.code = shipment.pickup.isEmpty && self.platform == "jd" && order.verified == true
                        ? (order.code ?? "") : shipment.pickup
                    item.station = shipment.station.isEmpty && self.platform == "jd" && order.verified == true
                        ? (order.station ?? "") : shipment.station
                    item.tracks = shipment.tracks
                    item.summaryStatus = shipment.summaryStatus
                    if item.summaryStatus == nil, self.platform == "jd", let known = self.jdParcel(for: order),
                       (known.mailNo ?? "").isEmpty || known.mailNo?.caseInsensitiveCompare(item.mailNo) == .orderedSame {
                        item.summaryStatus = order.summaryStatus
                    }
                    item.arrived = !item.code.isEmpty || Parcel.isStationArrival(item.latest) || Parcel.isStationArrival(order.summary ?? "")
                    if let slot = self.loaded.firstIndex(where: {
                        $0.orderID == item.orderID && $0.mailNo.isEmpty
                    }) {
                        self.loaded[slot] = item
                    } else {
                        self.loaded.append(item)
                    }
                    self.trackingPageTimeout?.cancel()
                    self.onParcel?(item)
                    self.record("第 \(self.position + 1) 笔：已识别有效运单及 \(shipment.tracks.count) 条轨迹")
                    self.position += 1
                    self.next(webView)
                    return
                }
                self.retryTracking(webView, pageVersion: pageVersion, parseFailed: true)
            }
        }

        private func retryTracking(_ webView: WKWebView, pageVersion: Int, parseFailed: Bool = false) {
            guard !finished, trackingPageSerial == pageVersion else { return }
            if trackingReadAttempts < 2 {
                trackingReadAttempts += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.7) { [weak self, weak webView] in
                    guard let self, let view = webView, !self.finished,
                          self.trackingPageSerial == pageVersion else { return }
                    self.readTracking(view, pageVersion: pageVersion)
                }
                return
            }
            trackingPageTimeout?.cancel()
            record("第 \(position + 1) 笔：重试后" + (parseFailed ? "物流页读取或解析失败" : "未找到完整运单号"),
                   level: parseFailed ? "错误" : "警告")
            if position < orders.count { preserveJDOrderSummary(orders[position]) }
            missingTracking += 1
            position += 1
            next(webView)
        }
        private func complete(_ error: String) {
            guard !finished else { return }
            trackingPageTimeout?.cancel()
            finished = true
            onComplete(loaded, error)
        }
        struct OrdersResponse: Decodable {
            let login: Bool
            let verify: Bool
            let orders: [WebOrder]
            let source: String?
            let structured: Bool?
            let page: String?
            let diagnostic: String?
            let problem: String?
            let foreign: Bool?
        }
        private static let openJDOrders = #"""
        (function(){
          var nodes=Array.from(document.querySelectorAll('a,div,span'));
          var el=nodes.find(function(x){
            return /^(待收货|进行中)$/.test((x.textContent||'').trim()) && x.children.length<3 && x.getClientRects().length;
          });
          if(!el)el=document.querySelector('.my_order_entrance.type_orders');
          if(!el)el=nodes.find(function(x){return (x.textContent||'').trim()==='全部订单'&&x.children.length<3&&x.getClientRects().length});
          if(el) { el.click(); return true; } return false;
        })()
        """#
        // JD uses multiple H5 layouts: old data-eparam cards, newer anchor
        // links, and client-side initial state. Read only the current signed-in
        // official page; no private API calls or login/session bypass.
        private static let jdSelectPending = #"""
        (function(){
          var candidates=Array.from(document.querySelectorAll('a,button,[role="tab"],[class*="tab"]'));
          var tab=candidates.find(function(el){
            return /^(待收货|等待收货)$/.test((el.textContent||'').trim()) && el.getClientRects().length &&
              !/active|selected|current/i.test(el.className||'') && el.getAttribute('aria-selected')!=='true';
          });
          if(!tab)return false;
          tab.click();return true;
        })()
        """#
        private static let jdLoadNextPage = #"""
        (function(){
          var candidates=Array.from(document.querySelectorAll('button,a,[role="button"]'));
          var more=candidates.find(function(el){
            return /^(加载更多|查看更多订单|下一页|更多订单)$/.test((el.textContent||'').trim())
              && !el.disabled && el.getAttribute('aria-disabled')!=='true' && el.getClientRects().length;
          });
          if(more){more.click();return true}
          var scroll=document.scrollingElement||document.documentElement;
          if(scroll){scroll.scrollTop=scroll.scrollHeight;window.dispatchEvent(new Event('scroll'))}
          return !!scroll;
        })()
        """#
        private static let jdOrdersJS = #"""
        (function(){
          if(location.protocol!=='https:'||!/(^|\.)jd\.com$/i.test(location.hostname))
            return JSON.stringify({login:false,verify:false,orders:[],foreign:true});
          var body=(document.body&&document.body.innerText||'').slice(0,4500);
          var path=(location.pathname||'').toLowerCase();
          var page=/login|passport|plogin/.test(location.hostname+path)?'登录页':
            /orderlist|order\/list/.test(path)?'订单页':
            location.hostname==='my.m.jd.com'||/myjd|index\.html|\/home/.test(path)?'个人首页':'其他页面';
          var hooked=null;
          try{hooked=window.ParcelHelperJD&&window.ParcelHelperJD.snapshot()}catch(e){}
          var orders=[],seen={},stats={attrs:0,links:0,state:0};
          if(hooked&&hooked.received){
            (hooked.orders||[]).forEach(function(o){seen[o.id]=orders.length+1;orders.push(o)});
          }
          function cardOf(el){
            if(!el||!el.closest) return document.body;
            return el.closest('[class*="order-card"],[class*="order_item"],[class*="orderItem"],[class*="order_list"],[data-orderid],[data-order-id]')||
                   el.closest('li,article,section')||el.parentElement||el;
          }
          function add(id,el,raw,source){
            id=String(id||'').trim();
            if(!/^\d{8,}$/.test(id))return;
            var previous=seen[id]?orders[seen[id]-1]:null;
            var card=cardOf(el),extra=raw||{};
            var sku=(extra.orderSkus&&extra.orderSkus[0])||{};
            var titleNode=card&&card.querySelector&&card.querySelector(
              '[class*="goods_name"],[class*="product_name"],[class*="goodsName"],[class*="desc"],[class*="sku_name"]');
            var statusNode=el&&card&&card!==document.body&&card.querySelector&&card.querySelector(
              '[class*="order_state"],[class*="orderStatus"],[class*="status"],[class*="state"]');
            var title=titleNode?(titleNode.innerText||titleNode.textContent||'').trim().slice(0,120):'';
            var status=statusNode?(statusNode.innerText||statusNode.textContent||'').trim().slice(0,80):
                       String(extra.orderStatusName||extra.statusName||extra.orderStatus||'').slice(0,80);
            var logisticsNode=el&&card&&card!==document.body&&card.querySelector&&card.querySelector('[class*="order_wuliubar"]');
            var summary=logisticsNode?String(logisticsNode.innerText||logisticsNode.textContent||'').trim().slice(0,1200):'';
            var verified=!!el&&/待收货|等待收货|待取件|待自提|运输|派送|配送|已发货|已出库/.test(status+' '+summary)&&!/秒送|京东到家|即时配送/.test(status+' '+summary);
            var row={id:id,title:title,status:status,
              sku:String(sku.skuid||sku.skuId||extra.skuid||extra.skuId||''),
              shop:String(extra.shopId||extra.shopid||sku.shopid||''),
              summary:summary||status,verified:verified};
            if(previous&&previous.cancelled)return;
            var progress=extra.progressInfo||{};
            if([status,summary,extra.orderStatusName,extra.statusName,extra.orderStatus,
                (extra.orderStatusInfo||{}).orderStatusName,progress.content,progress.subContent,
                progress.tip,progress.title,(extra.promptInfo||{}).content].some(function(v){
              return \#(NativeWebOrderReader.jdTerminalPattern).test(String(v||'').trim());
            })){
              row.cancelled=true;row.verified=false;row.status='已取消';
              if(previous){orders[seen[id]-1]=row;return}
            }
            if(previous){
              ['title','status','sku','shop','summary'].forEach(function(k){if(!previous[k]&&row[k])previous[k]=row[k]});
              if(summary&&!previous.verified){previous.summary=summary;previous.verified=verified}
            }else{
              seen[id]=orders.length+1;orders.push(row);
            }
            stats[source]++;
          }
          document.querySelectorAll('[class*="order_state"]').forEach(function(st){
            var card=st;
            while(card&&card.parentElement){
              card=card.parentElement;
              if(card.querySelector&&card.querySelector('[class*="order_item"]'))break;
            }
            var ep=card&&card.querySelector&&card.querySelector('[data-eparam]');
            if(!ep)return;
            var raw={};
            try{raw=JSON.parse((ep.getAttribute('data-eparam')||'').replace(/&quot;/g,'"'))}catch(e){}
            add(raw.orderid||raw.orderId||raw.dealId,ep,raw,'attrs');
          });
          document.querySelectorAll('[data-eparam]').forEach(function(el){
            var raw={};try{raw=JSON.parse((el.getAttribute('data-eparam')||'').replace(/&quot;/g,'"'))}catch(e){}
            add(raw.orderid||raw.orderId||raw.dealId,el,raw,'attrs');
          });
          document.querySelectorAll('[data-orderid],[data-order-id],[data-dealid]').forEach(function(el){
            add(el.getAttribute('data-orderid')||el.getAttribute('data-order-id')||
                el.getAttribute('data-dealid'),el,{},'attrs');
          });
          // Several current JD mobile layouts expose IDs only in order-detail links.
          document.querySelectorAll('a[href], [data-href]').forEach(function(el){
            var href=el.getAttribute('href')||el.getAttribute('data-href')||'';
            if(!/(?:orderid|dealid|order_id)[=%3D:]/i.test(href))return;
            var match=href.match(/(?:orderid|dealid|order_id)(?:=|%3D|:)(\d{8,})/i);
            if(match)add(match[1],el,{},'links');
          });
          // Limited, local search of already-rendered page state; never sends
          // account data to native code. Identifiers remain inside this WebView.
          var visited=new WeakSet(),nodes=0;
          function walk(v,depth){
            if(!v||typeof v!=='object'||depth>12||nodes++>7000||visited.has(v))return;
            visited.add(v);
            if(!Array.isArray(v)){
              var id=v.orderId||v.orderid||v.dealId;
              if(id)add(id,null,v,'state');
            }
            Object.keys(v).slice(0,65).forEach(function(key){
              try{walk(v[key],depth+1)}catch(e){}
            });
          }
          [window.__INITIAL_STATE__,window.__PRELOADED_STATE__,
           window.__NEXT_DATA__,window.pageData].forEach(function(v){
              try{walk(v,0)}catch(e){}
           });
          var notice=document.querySelector&&document.querySelector('[class*="index-module__errorCon"]');
          var noticeText=notice?String(notice.innerText||'').slice(0,500):'';
          var problem=null;
          if(!orders.length){
            if(/大促异常火爆|快速通道|服务繁忙/.test(noticeText||body))problem='busy';
            else if(/加载失败|无法加载|重新加载|网络异常|服务异常/.test(noticeText||body))problem='unavailable';
          }
          var host=location.hostname==='trade.m.jd.com'?'交易页域名':location.hostname==='my.m.jd.com'?'个人中心域名':location.hostname==='plogin.m.jd.com'?'登录域名':/(^|\.)jd\.com$/.test(location.hostname)?'其他京东域名':'非京东域名';
          var diagnostic=host+'，文档'+(document.readyState||'未知')+'，正文长度'+body.length+'，捕获器'+(hooked?'已安装':'未安装')+'，响应'+(hooked?hooked.responses||0:0)+'，订单响应'+(hooked?hooked.orderResponses||0:0);
          return JSON.stringify({
            diagnostic:diagnostic,problem:problem,
            login:/请登录|登录后查看|账号登录/.test(body)&&!orders.length,
            verify:/滑块验证|人机验证|安全验证|异常登录/.test(body),
            source:(hooked&&hooked.received?'官方接口 + ':'')+'属性'+stats.attrs+' 链接'+stats.links+' 页面状态'+stats.state,
            structured:!!(hooked&&hooked.received),page:page,orders:orders.slice(0,200)
          });
        })()
        """#
        private static let taobaoOrdersJS = #"""
        (function(){
          var raw=window.currentUltronData||window.rawData||null, seen={},o=[];
          function add(id,title,status){
            id=String(id||'');
            if(!/^\d{10,}$/.test(id))return;
            if(!seen[id]){
              seen[id]={id:id,title:'',status:'',sku:'',shop:''};
              o.push(seen[id]);
            }
            if(!seen[id].title&&typeof title==='string')seen[id].title=title.slice(0,120);
            if(!seen[id].status&&typeof status==='string')seen[id].status=status;
          }
          var visited=new WeakSet(),nodes=0;
          function walk(v,d){
            if(!v||typeof v!=='object'||d>16||nodes++>20000||visited.has(v))return;
            visited.add(v);
            var id=v.bizOrderId||v.biz_order_id||v.orderId||v.order_id;
            if(id) add(id,v.itemTitle||v.item_title||v.title||'',v.statusDesc||v.status_desc||v.status||'');
            Object.keys(v).slice(0,100).forEach(function(k){walk(v[k],d+1)});
          }
          try{walk(raw,0);walk(window.rawData,0)}catch(e){}
          try{
            var blob=JSON.stringify(raw)||'';
            var re=/(?:bizOrderId=|"orderId"\s*:\s*"?|"bizOrderId"\s*:\s*"?)(\d{10,})/g,m;
            while((m=re.exec(blob))&&o.length<80)add(m[1],'','');
          }catch(e){}
          document.querySelectorAll('a[href]').forEach(function(el){
            var href=el.getAttribute('href')||'';
            var match=href.match(/(?:bizOrderId|orderId|biz_order_id)=(\d{10,})/i);
            if(match)add(match[1],'','');
          });
          var html=document.documentElement&&document.documentElement.outerHTML||'';
          (html.match(/bizOrderId[=%:"\\]+[0-9]{10,}/g)||[]).forEach(function(v){
            var m=v.match(/\d{10,}/);if(m)add(m[0],'','');
          });
          var s=(document.body&&document.body.innerText||'').slice(0,1200);
          return JSON.stringify({login:/请登录|登录后查看/.test(s)&&!o.length,
            verify:/滑块验证|人机验证|安全验证/.test(s),orders:o.slice(0,40)});
        })()
        """#
        private static let jdTrackingJS = #"""
        (function(){
          if(location.protocol!=='https:'||!/(^|\.)jd\.com$/i.test(location.hostname))
            return JSON.stringify({mail:'',company:'',latest:'',pickup:'',station:'',tracks:[]});
          var hooked=null;
          try{hooked=window.ParcelHelperJD&&window.ParcelHelperJD.logistics()}catch(e){}
          var txt=(document.body&&document.body.innerText||'').split('可能您还想要')[0].slice(0,70000);
          var html=(document.documentElement&&document.documentElement.outerHTML||'').slice(0,450000);
          function get(text,regex){var m=text.match(regex);return m?m[1]:''}
          // JD-operated and third-party shipments use different labels.
          var mail=get(txt,/(?:运单号|快递单号|物流单号|京东快递单号|运单编号|物流编号|快递编号)\s*[:：]?\s*([A-Za-z0-9-]{8,40})/i);
          if(!mail)mail=get(html,/(?:waybillCode|waybillNo|mailNo|expressNo|trackingNumber|logisticsNo|waybillNumber)["\\]?\s*[:=]\s*["\\]?([A-Za-z0-9-]{8,40})/i);
          var company=get(txt,/(?:国内承运人|承运人|配送方|快递公司|物流公司)\s*[:：]?\s*([^\s]{2,15})/);
          var code=get(txt,/(?:取件码|提货码|取货码|自提码|取件密码)\s*(?:为|是)?\s*[:：\s【\[（(]*([A-Za-z0-9][A-Za-z0-9-]{2,19})(?![A-Za-z0-9-])/);
          if(/^(none|null|undefined|needsms)$/i.test(code))code='';
          var station=get(txt,/(?:驿站名称|自提点名称|取件点名称)\s*[:：]\s*([^\r\n]{2,80})/);
          if(!station&&code){
            station=get(txt,/(?:取件码|提货码|取货码|自提码)\s*[:：]?\s*[A-Za-z0-9-]{3,20}[^\r\n]*[\r\n]+([^\r\n]{2,80}(?:驿站|代收点|自提点|快递柜|栋店|号店)[^\r\n]{0,15})/);
          }
          var login=/请登录|登录后查看/.test(txt)&&!mail&&!(hooked&&hooked.mail);
          var verify=/滑块验证|安全验证|人机验证/.test(txt);
          // Only inspect the current status header, never historical scans or action buttons.
          var header=txt.split(/\d{4}[-/]\d{1,2}[-/]\d{1,2}/)[0].slice(0,400);
          if([hooked&&hooked.latest].concat(header.split(/\r?\n/)).some(function(v){
            return \#(NativeWebOrderReader.jdTerminalPattern).test(String(v||'').trim());
          }))return JSON.stringify({mail:'',company:'',latest:'已取消',pickup:'',station:'',tracks:[],cancelled:true,login:login,verify:verify});
          if(hooked&&((hooked.tracks&&hooked.tracks.length)||hooked.summaryStatus)){
            // Do not borrow a code from another shipment on a multi-parcel page.
            var sameMail=!!mail&&!!hooked.mail&&mail.toUpperCase()===hooked.mail.toUpperCase();
            var result=Object.assign({},hooked,{login:login,verify:verify});
            if(sameMail){
              if(!result.pickup&&code)result.pickup=code;
              if(!result.station&&station)result.station=station;
            }
            return JSON.stringify(result);
          }
          var tracks=[];
          // Some tracking pages omit seconds in dates, and some use '/'.
          var re=/(\d{4}[-/]\d{1,2}[-/]\d{1,2}\s+\d{2}:\d{2}(?::\d{2})?)\s*([\s\S]*?)(?=\d{4}[-/]\d{1,2}[-/]\d{1,2}\s+\d{2}:\d{2}|$)/g,m;
          while((m=re.exec(txt))&&tracks.length<40){
            var note=m[2].replace(/\s+/g,' ').trim();
            if(note)tracks.push({time:m[1],text:note.slice(0,500)});
          }
          return JSON.stringify({mail:mail,company:company,
            latest:tracks[0]?tracks[0].text:'',pickup:code,station:station,tracks:tracks,login:login,verify:verify});
        })()
        """#
        private static let taobaoTrackingJS = #"""
        (function(){
          var html=document.documentElement&&document.documentElement.outerHTML||'';
          function g(re){var m=html.match(re);return m?m[1]:''}
          var numbers=new Set();
          function collect(source,re){
            var m;while((m=re.exec(source))!==null)if(/\d/.test(m[1]))numbers.add(m[1]);
          }
          collect(html.replace(/&quot;/g,'"'),/"(?:mailNo|mail_no|waybillNo|waybillNumber|logisticsNo)"\s*:\s*"([A-Za-z0-9-]{8,40})"/gi);
          if(!numbers.size)collect(document.body&&document.body.innerText||"",/(?:运单号|物流单号|快递单号)[ \t：:]*([A-Za-z0-9-]{8,40})(?=\s|复制|$)/g);
          var mail=numbers.size===1?Array.from(numbers)[0]:"";
          var company=g(/"(?:logisticCompany|logistic_company)":\{[^}]*?"name":"([^"]+)"/);
          var station=g(/"LASTONE_TRACE_CODING":\{[^}]*?"address":"([^"]+)"/);
          var code=g(/"(?:pickupCode|takeCode|pickup_code|take_code)":"([A-Za-z0-9-]{3,20})"/);
          var tracks=[],at=html.search(/"multiStage"\s*:\s*\[/);
          if(at>=0){
            var start=html.indexOf('[',at),dep=0,q=false,esc=false,end=-1;
            for(var i=start;i<html.length;i++){
              var c=html[i];
              if(q){if(esc){esc=false;continue}if(c==='\\'){esc=true;continue}if(c==='"')q=false;continue}
              if(c==='"'){q=true;continue}if(c==='['||c==='{')dep++;else if(c===']'||c==='}'){dep--;if(dep===0){end=i+1;break}}
            }
            if(end>start){try{
              JSON.parse(html.slice(start,end)).forEach(function(s){
                var v=s.labelDesc||{},parts=v.richContent||[];
                var joined=parts.map(function(x){return x.text||''}).join('');
                var text=joined.length>(v.text||'').length?joined:v.text||'';
                if(text&&!/号码保护|无需物流/.test(text))tracks.push({time:String(s.subtitle||''),text:String(text).slice(0,500)});
              });
            }catch(e){}}
          }
          return JSON.stringify({mail:mail,company:company,latest:tracks[0]?tracks[0].text:g(/"statusDesc"\s*:\s*"([^"]+)"/),pickup:code,station:station,tracks:tracks.slice(0,40)});
        })()
        """#
    }
}
