import SwiftUI
import UIKit
import CryptoKit
import AppIntents
import UserNotifications
import BackgroundTasks

/// A newly copied pickup SMS is recognized on foreground entry. iOS may show
/// its own Paste permission prompt; we never silently persist clipboard text.
private struct ClipboardParcelCandidate {
    let text: String
    let parsed: ParsedSMS
    let fingerprint: String

    var summary: String {
        var pieces: [String] = []
        if !parsed.code.isEmpty { pieces.append("取件码：" + parsed.code) }
        if !parsed.trackingNumber.isEmpty { pieces.append("运单号：" + parsed.trackingNumber) }
        if !parsed.station.isEmpty { pieces.append("取件点：" + parsed.station) }
        if !parsed.company.isEmpty { pieces.append("快递公司：" + parsed.company) }
        if !parsed.address.isEmpty { pieces.append("地址：" + parsed.address) }
        return pieces.joined(separator: "\n")
    }
}

@MainActor private final class ClipboardParcelMonitor: ObservableObject {
    @Published var candidate: ClipboardParcelCandidate?
    @Published var outcome: String?

    private let processedKey = "native.clipboard.lastHandledSHA256"
    private var previousChangeCount: Int = -1
    private var checking = false

    func checkOnForeground() {
        guard UserDefaults.standard.object(forKey: "native.clipboard.autoRecognize") as? Bool ?? true,
              !checking, candidate == nil else { return }
        let clipboard = UIPasteboard.general
        guard clipboard.hasStrings else { return }
        let changed = clipboard.changeCount
        guard changed != previousChangeCount else { return }
        previousChangeCount = changed
        checking = true
        defer { checking = false }

        // Reading another app's pasteboard is subject to the iOS paste consent
        // dialog. Restrict size and reject non-delivery text before proposing import.
        guard let raw = clipboard.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw.count <= 2000 else { return }
        let hash = SHA256.hash(data: Data(raw.utf8))
            .map { String(format: "%02x", $0) }.joined()
        guard hash != UserDefaults.standard.string(forKey: processedKey) else { return }
        let parsed = SMSParser.parse(raw)
        guard !parsed.code.isEmpty || !parsed.trackingNumber.isEmpty else { return }
        let keywords = ["取件", "取货", "提货", "开柜", "快递", "包裹",
                        "驿站", "兔喜", "运单", "物流", "单号",
                        "顺丰", "中通", "极兔", "圆通", "申通"]
        // Standalone prefixed waybills are valid candidates without SMS
        // keywords; keep numeric-only clipboard text excluded.
        guard keywords.contains(where: raw.contains) ||
              SMSParser.isCarrierTrackingNumber(parsed.trackingNumber) else { return }
        candidate = ClipboardParcelCandidate(text: raw, parsed: parsed, fingerprint: hash)
    }

    func dismiss() {
        if let candidate {
            UserDefaults.standard.set(candidate.fingerprint, forKey: processedKey)
        }
        candidate = nil
    }

    func save() {
        guard let candidate else { return }
        let parsed = candidate.parsed
        var parcel = Parcel()
        parcel.code = parsed.code
        parcel.mailNo = parsed.trackingNumber.isEmpty ? nil : parsed.trackingNumber
        parcel.courierStationName = parsed.station
        parcel.address = parsed.address
        parcel.trackCompany = parsed.company.isEmpty ? nil : parsed.company
        parcel.smsContent = candidate.text
        parcel.source = "clipboard"
        parcel.userTitle = parsed.code.isEmpty ? "剪贴板运单导入" : "短信智能识别"
        if !parsed.code.isEmpty { parcel.arrivedAt = Date().timeIntervalSince1970 * 1000 }
        let wasUpdated = ParcelStore.shared.upsertRecognizedText(parcel)
        UserDefaults.standard.set(candidate.fingerprint, forKey: processedKey)
        self.candidate = nil
        outcome = wasUpdated ? "已更新已有包裹，没有创建重复记录。" :
            (parsed.code.isEmpty ? "运单号已添加，可在包裹详情查询物流。" : "取件信息已添加到包裹助手。")
    }
}

/// Show the same local logistics alert while the app is in the foreground.
final class ParcelNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions:
                        [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        ParcelBackgroundRefresh.register()
        return true
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler:
                                    @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let id = response.notification.request.content.userInfo["parcelUUID"] as? String {
            UserDefaults.standard.set(id, forKey: "native.notification.openParcel")
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Notification.Name("ParcelNotificationOpen"), object: nil)
            }
        }
        completionHandler()
    }
}

@main struct ParcelHelperApp: App {
    @UIApplicationDelegateAdaptor(ParcelNotificationDelegate.self) private var notificationDelegate

    init() {
        // Update the parameters that iOS indexes for App Shortcuts after
        // installation/upgrade. Registration is still controlled by iOS.
        ParcelHelperShortcuts.updateAppShortcutParameters()
    }

    @StateObject private var store = ParcelStore.shared
    @StateObject private var clipboardMonitor = ClipboardParcelMonitor()
    @StateObject private var updateCenter = ParcelUpdateCenter.shared
    private var showLaunchUpdate: Bool {
        scenePhase == .active && updateCenter.launchOffer != nil &&
        clipboardMonitor.candidate == nil && clipboardMonitor.outcome == nil
    }
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("native.appearance.color") private var themeColor = "blue"
    @State private var didCheckInitialNotificationPermission = false

    @MainActor private func checkForeground() async {
        guard UIApplication.shared.applicationState == .active, RefreshPolicy.mode != .manual else { return }
        async let native = NativeHomeRefresh.refresh()
        await NativeWebAutoSync.shared.refreshAvailable()
        _ = await native
    }

    var body: some Scene {
        WindowGroup {
            MainView().environmentObject(store)
                .tint(AppTheme.color(themeColor))
                .preferredColorScheme(store.snapshot.preferences.appearanceMode == "dark" ? .dark : store.snapshot.preferences.appearanceMode == "light" ? .light : nil)
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    NativeWebAutoSync.shared.resumeForeground()
                    if !HomeWidgetSharedStore.pendingPickedIDs().isEmpty { store.persist() }
                    ParcelBackgroundRefresh.scheduleNext()
                    if !didCheckInitialNotificationPermission {
                        didCheckInitialNotificationPermission = true
                        Task {
                            // Only iOS can show the system alert, and only when
                            // permission has not been decided. Never re-prompt
                            // someone who already allowed or denied it.
                            let status = await UNUserNotificationCenter.current()
                                .notificationSettings().authorizationStatus
                            guard status == .notDetermined else { return }
                            _ = await ParcelNotifications.requestPermission()
                        }
                    }
                    clipboardMonitor.checkOnForeground()
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    await checkForeground()
                    guard !Task.isCancelled else { return }
                    await ParcelUpdateCenter.shared.checkOnLaunch()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        NativeWebAutoSync.shared.pauseForBackground()
                        store.persist()
                        ParcelBackgroundRefresh.scheduleNext()
                    }
                }
                // A foreground-only timer is needed when the user leaves the
                // app open for hours: onAppear/onChange alone do not respect
                // the configured refresh interval until the next app switch.
                .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
                    guard scenePhase == .active else { return }
                    Task { await checkForeground() }
                }
                .alert(clipboardMonitor.candidate == nil ? "剪贴板识别" :
                       (clipboardMonitor.candidate?.parsed.code.isEmpty == true ?
                        "添加快递订阅？" : "识别到取件信息"),
                       isPresented: Binding(
                    get: { clipboardMonitor.candidate != nil || clipboardMonitor.outcome != nil },
                    set: { if !$0 {
                        clipboardMonitor.dismiss()
                        clipboardMonitor.outcome = nil
                    } }
                )) {
                    if clipboardMonitor.candidate != nil {
                        Button("忽略", role: .cancel) { clipboardMonitor.dismiss() }
                        Button(clipboardMonitor.candidate?.parsed.code.isEmpty == true ?
                               "添加订阅" : "导入包裹") { clipboardMonitor.save() }
                    } else {
                        Button("确定") { clipboardMonitor.outcome = nil }
                    }
                } message: {
                    Text(clipboardMonitor.candidate?.summary ?? clipboardMonitor.outcome ?? "")
                }
                .disabled(showLaunchUpdate)
                .accessibilityHidden(showLaunchUpdate)
                .overlay {
                    if showLaunchUpdate, let release = updateCenter.launchOffer {
                        ParcelLaunchUpdateDialog(release: release) {
                            updateCenter.dismissLaunchOffer()
                        }
                    }
                }
                .onOpenURL { url in
                    guard url.scheme == "parcelhelper", url.host == "parcel" else { return }
                    if url.query?.contains("act=pick") == true,
                       let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "uuid" })?.value {
                        store.markDone(id, done: true)
                    }
                }
        }
    }
}

// BGAppRefresh is an opportunistic, API-only task. It must never construct a
// hidden WKWebView or promise 15-minute background polling.
private final class ParcelBGTaskCompletion {
    private let lock = NSLock()
    private var finished = false

    func finish(_ task: BGTask, success: Bool) {
        lock.lock()
        let shouldFinish = !finished
        finished = true
        lock.unlock()
        if shouldFinish { task.setTaskCompleted(success: success) }
    }
}

@MainActor enum ParcelBackgroundRefresh {
    nonisolated static var identifier: String {
        let ids = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        return ids.first { $0.hasSuffix(".refresh") } ?? ""
    }
    private static let enabledKey = "native.bg.refresh.enabled"
    static var enabled: Bool { RefreshPolicy.mode != .manual && (UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true) }
    private static var listAccounts: [(platform: String, account: String)] {
        var result: [(String, String)] = []
        let defaults = UserDefaults.standard
        for platform in ["jdexpress", "sf"] {
            for profile in ParcelAccounts.accounts(for: platform) where !profile.isLegacy ||
                defaults.bool(forKey: "native.sync.baseline." + platform + "." + profile.id) {
                result.append((platform, profile.id))
            }
        }
        if PddAccountProtection.webAccessAllowed {
            for profile in ParcelAccounts.accounts(for: "pdd") where !PddSessionVault.token(for: profile.id).isEmpty {
                result.append(("pdd", profile.id))
            }
        }
        if defaults.object(forKey: "native.platform.enabled.cainiao") as? Bool != false {
            for profile in ParcelAccounts.accounts(for: "taobao") where defaults.bool(forKey: "native.sync.baseline.cainiao." + profile.id) {
                result.append(("cainiao", profile.id))
            }
        }
        return result
    }

    static func cancelScheduled() {
        if !identifier.isEmpty { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
        UserDefaults.standard.removeObject(forKey: nextScheduledKey)
        UserDefaults.standard.set("用户已关闭后台刷新", forKey: "native.bg.refresh.scheduleStatus")
    }
    private static let nextScheduledKey = "native.bg.refresh.nextScheduledAt"
    private static let parcelCursorKey = "native.bg.refresh.trackingCursor"
    private static var scheduling = false
    private static var running = false

    nonisolated static func register() {
        let id = identifier
        guard !id.isEmpty, !id.contains("$(") else {
            UserDefaults.standard.set("缺少有效的任务标识", forKey: "native.bg.refresh.registration")
            return
        }
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: id,
            using: nil
        ) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in handle(refresh) }
        }
        UserDefaults.standard.set(registered ? "已注册" : "注册失败", forKey: "native.bg.refresh.registration")
    }

    static func scheduleNext() {
        guard enabled else { cancelScheduled(); return }
        guard !identifier.isEmpty, !identifier.contains("$("),
              UserDefaults.standard.string(forKey: "native.bg.refresh.registration") == "已注册" else {
            UserDefaults.standard.set("后台任务未注册，请检查签名和 Info.plist", forKey: "native.bg.refresh.scheduleStatus")
            return
        }
        guard UIApplication.shared.backgroundRefreshStatus == .available else {
            UserDefaults.standard.set("系统后台 App 刷新不可用", forKey: "native.bg.refresh.scheduleStatus")
            return
        }
        guard !scheduling else { return }
        scheduling = true
        var activity = RefreshPolicy.Activity.idle
        for parcel in ParcelStore.shared.snapshot.parcels {
            let state = ForegroundPolicy.activity(parcel)
            if state.rawValue < activity.rawValue { activity = state }
            if activity == .dispatch { break }
        }
        let discovery = !listAccounts.isEmpty || NativeMiExpress.hasSession || ParcelAccounts.accounts(for: "fengchao").contains {
            NativeFengchao.hasSession(for: $0.id)
        }
        let tracking = !listAccounts.isEmpty || NativeTracking.isConfigured || NativeTracking.isKuaidi100Configured
        guard discovery || (tracking && activity != .idle) else {
            scheduling = false
            cancelScheduled()
            UserDefaults.standard.set("暂无可在后台查询的账号或运单", forKey: "native.bg.refresh.scheduleStatus")
            return
        }
        let interval = RefreshPolicy.backgroundDelay(
            hasPending: activity == .pending, hasActive: activity != .idle,
            discoveringNew: discovery, nearArrival: activity == .dispatch,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
        // The app may reopen repeatedly while a background request is queued.
        // Cancelling and rescheduling on every activation pushes its earliest
        // start farther into the future and can starve background refreshes.
        let earliest = Date().addingTimeInterval(interval)
        BGTaskScheduler.shared.getPendingTaskRequests { requests in
            Task { @MainActor in
                defer { scheduling = false }
                guard enabled else { cancelScheduled(); return }
                if let existing = requests.first(where: { $0.identifier == identifier }),
                   (existing.earliestBeginDate ?? .distantPast) <= earliest {
                    UserDefaults.standard.set(existing.earliestBeginDate?.timeIntervalSince1970 ?? 0, forKey: nextScheduledKey)
                    UserDefaults.standard.set("系统已有待执行申请", forKey: "native.bg.refresh.scheduleStatus")
                    return
                }
                let request = BGAppRefreshTaskRequest(identifier: identifier)
                request.earliestBeginDate = earliest
                do {
                    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
                    try BGTaskScheduler.shared.submit(request)
                    UserDefaults.standard.set(earliest.timeIntervalSince1970, forKey: nextScheduledKey)
                    UserDefaults.standard.set("已提交申请（不是实际运行时间）", forKey: "native.bg.refresh.scheduleStatus")
                    ParcelRunLog.record("后台刷新", "已向系统申请后台刷新")
                } catch {
                    UserDefaults.standard.removeObject(forKey: nextScheduledKey)
                    UserDefaults.standard.set("申请失败：系统错误 \((error as NSError).code)", forKey: "native.bg.refresh.scheduleStatus")
                    ParcelRunLog.record("后台刷新", "系统未接受后台刷新申请")
                }
            }
        }
    }

    private static func handle(_ task: BGAppRefreshTask) {
        // The previous request is now executing; schedule its successor.
        UserDefaults.standard.removeObject(forKey: nextScheduledKey)
        guard enabled else { cancelScheduled(); task.setTaskCompleted(success: true); return }
        scheduleNext()
        guard !running else { task.setTaskCompleted(success: false); return }
        running = true
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "native.bg.refresh.lastStarted")
        UserDefaults.standard.set("执行中", forKey: "native.bg.refresh.lastResult")
        let completion = ParcelBGTaskCompletion()
        ParcelRunLog.record("后台刷新", "系统已启动后台任务")
        var watchdog: Task<Void, Never>?
        let work = Task { @MainActor in
            defer { running = false; watchdog?.cancel() }
            // Cancel only the network phase. Keep the outer task alive to flush
            // earlier successful jobs before the system watchdog fires.
            let succeeded = await withTaskGroup(of: Bool.self) { group in
                group.addTask { await refreshEligibleAccounts() }
                group.addTask {
                    try? await Task.sleep(for: .seconds(16))
                    return false
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            var persisted = false
            if !Task.isCancelled {
                ParcelStore.shared.persist()
                persisted = await ParcelStore.shared.flushPersistence()
            }
            let success = succeeded && persisted && !Task.isCancelled
            if !Task.isCancelled {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "native.bg.refresh.lastFinished")
                if !persisted { UserDefaults.standard.set("本地保存失败", forKey: "native.bg.refresh.lastResult") }
            }
            if !Task.isCancelled { scheduleNext() }
            ParcelRunLog.record("后台刷新", success ? "后台任务结束" : "后台任务失败或中断")
            completion.finish(task, success: success)
        }
        // A soft execution budget independent of the system's hard expiry.
        // URLSession cancellation is cooperative; NativeParcelSync checks
        // cancellation before it touches the authoritative parcel store.
        let timer = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 19_000_000_000)
                guard !Task.isCancelled else { return }
                work.cancel()
                UserDefaults.standard.set("达到执行时间预算，已取消", forKey: "native.bg.refresh.lastResult")
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "native.bg.refresh.lastFinished")
                completion.finish(task, success: false)
            } catch { }
        }
        watchdog = timer
        task.expirationHandler = {
            work.cancel()
            timer.cancel()
            UserDefaults.standard.set("系统提前结束后台任务", forKey: "native.bg.refresh.lastResult")
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "native.bg.refresh.lastFinished")
            completion.finish(task, success: false)
        }
    }

    private static func refreshOneExistingWaybill() async -> Bool? {
        let platforms = Set(listAccounts.map { $0.platform })
        let universal = platforms.contains("cainiao") || NativeTracking.isConfigured || NativeTracking.isKuaidi100Configured
        let candidates = ParcelStore.shared.snapshot.parcels.filter {
            (universal || platforms.contains(CarrierFeed.service($0.mailNo ?? "", hint: $0.shipperCode ?? "") ?? "") ||
                ($0.source == "pdd" && platforms.contains("pdd"))) &&
            $0.type == "delivery" && ($0.isTransit || $0.isPending) &&
            ForegroundPolicy.due(UserDefaults.standard.double(forKey: "native.subscription.at." + $0.uuid), after: 1800) &&
            ($0.mailNo ?? "").range(of: #"^[A-Za-z0-9-]{8,40}$"#, options: .regularExpression) != nil
        }.sorted {
            let a = UserDefaults.standard.double(forKey: "native.subscription.at." + $0.uuid)
            let b = UserDefaults.standard.double(forKey: "native.subscription.at." + $1.uuid)
            return a == b ? $0.uuid < $1.uuid : a < b
        }
        let cursor = max(0, UserDefaults.standard.integer(forKey: parcelCursorKey))
        // Reserve every third background opportunity for in-transit parcels.
        let preferPending = cursor % 3 != 2
        guard let candidate = candidates.first(where: { $0.isPending == preferPending }) ?? candidates.first else { return nil }
        UserDefaults.standard.set((cursor % 3 + 1) % 3, forKey: parcelCursorKey)
        guard let mail = candidate.mailNo else { return nil }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "native.subscription.at." + candidate.uuid)
        do {
            let found = try await NativeParcelSync.$backgroundDiscovery.withValue(true) {
                try await NativeTracking.lookup(
                mail, source: candidate.source, shipperCode: candidate.shipperCode ?? "",
                phone: NativeTracking.phone(for: mail),
                accountIDs: candidate.trackingAccountIDs, pddLookups: candidate.pddLookups, backgroundOnly: true,
                newerThan: TrackMerge.latest(candidate.trackNodes).flatMap { TrackMerge.date($0.time) })
            }
            guard !Task.isCancelled else { return false }
            guard var current = ParcelStore.shared.snapshot.parcels.first(where: {
                $0.uuid == candidate.uuid && $0.mailNo == mail &&
                ($0.linkedAccounts ?? []) == (candidate.linkedAccounts ?? [])
            }) else { return nil }
            let previous = current
            TrackMerge.apply(to: &current, nodes: found.nodes, summary: found.latest, summaryStatus: found.summaryStatus)
            if current.isPending && current.displayCode.isEmpty && !found.pickupCode.isEmpty {
                current.code = found.pickupCode
                current.codes = Array(([found.pickupCode] + current.codes).prefix(3))
            }
            if !found.company.isEmpty { current.trackCompany = found.company }
            if !found.shipperCode.isEmpty { current.shipperCode = found.shipperCode }
            if !found.isCached { current.trackUpdatedAt = Date().timeIntervalSince1970 * 1000 }
            let changed = current.hasSyncedContentChange(comparedTo: previous)
            if !found.isCached {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "native.home.lastRefresh")
            }
            if current != previous { ParcelStore.shared.upsert(current) }
            if changed { await ParcelNotifications.notifyUpdate(previous: previous, current: current) }
            ParcelRunLog.record("后台刷新", found.isCached ? "物流使用缓存，未计入实时查询" : "已查询 1 件物流，更新 \(changed ? 1 : 0) 件")
            return found.isCached ? nil : true
        } catch {
            ParcelRunLog.record("后台刷新", "物流补查未获得有效结果")
            return false
        }
    }

    private static func refreshEligibleAccounts() async -> Bool {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else {
            UserDefaults.standard.set("低电量模式，跳过查询", forKey: "native.bg.refresh.lastResult")
            ParcelRunLog.record("后台刷新", "低电量模式，跳过查询")
            return true
        }
        // Authorized lightweight account checks must also discover new
        // parcels when the current local list is empty.
        let deadline = Date().addingTimeInterval(16)
        let now = Date().timeIntervalSince1970
        var jobs: [(platform: String, account: String?)] = []
        if NativeMiExpress.hasSession && now - UserDefaults.standard.double(forKey: "native.sync.success.mi") >= 3600 {
            jobs.append(("mi", nil))
        }
        for account in await ParcelAccounts.authorizedAccounts(for: "fengchao") {
            let last = UserDefaults.standard.double(forKey: "native.sync.success.fengchao." + account.id)
            if now - last >= 1800 { jobs.append(("fengchao", account.id)) }
        }
        if (!listAccounts.isEmpty || NativeTracking.isConfigured || NativeTracking.isKuaidi100Configured),
           ParcelStore.shared.snapshot.parcels.contains(where: {
               $0.type == "delivery" && ($0.isPending || $0.isTransit)
           }) {
            jobs.append(("waybill", nil))
        }
        let defaults = UserDefaults.standard
        for (platform, account) in listAccounts {
            let suffix = platform + "." + account
            let last = max(defaults.double(forKey: "native.sync.at." + suffix),
                           defaults.double(forKey: "native.bg.list." + platform + "|" + account))
            if now - last >= 1800 && now >= defaults.double(forKey: "native.sync.retryAfter." + suffix) &&
                !ProviderCooldown(platform, account).active {
                jobs.append((platform, account))
            }
        }
        guard !jobs.isEmpty else {
            UserDefaults.standard.set("无到期任务，正常跳过", forKey: "native.bg.refresh.lastResult")
            ParcelRunLog.record("后台刷新", "没有到期的可查询任务")
            return true
        }
        func attemptKey(_ job: (platform: String, account: String?)) -> String {
            "native.bg.lastAttempt." + job.platform + "|" + (job.account ?? "")
        }
        let rotated = jobs.sorted { defaults.double(forKey: attemptKey($0)) < defaults.double(forKey: attemptKey($1)) }
        var succeeded = 0, failed = 0, partial = 0
        for job in rotated.prefix(2) {
            guard enabled, !Task.isCancelled, Date() < deadline else { break }
            defaults.set(Date().timeIntervalSince1970, forKey: attemptKey(job))
            if job.platform == "waybill" {
                if let result = await refreshOneExistingWaybill() {
                    if result { succeeded += 1 } else { failed += 1 }
                }
            } else {
                do {
                    let complete: Bool
                    if let account = job.account, ["pdd","cainiao","sf","jdexpress"].contains(job.platform) {
                        complete = try await NativeParcelSync.discover(job.platform, account: account)
                    } else {
                        let result = try await NativeParcelSync.run(job.platform, accountID: job.account)
                        complete = result.errors.isEmpty
                    }
                    if complete { succeeded += 1 } else { partial += 1 }
                } catch is NativeSyncDeferred { continue }
                catch { failed += 1 }
            }
        }
        let summary = "成功 \(succeeded) 项，部分完成 \(partial) 项，失败 \(failed) 项，跳过 \(jobs.count - succeeded - failed - partial) 项"
        UserDefaults.standard.set(Task.isCancelled ? "查询中断，" + summary : summary, forKey: "native.bg.refresh.lastResult")
        ParcelRunLog.record("后台刷新", summary)
        return !Task.isCancelled && failed == 0 && partial == 0
    }
}
