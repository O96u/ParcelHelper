import Foundation
import SwiftUI
import UIKit

@MainActor enum ForegroundPolicy {
    static func activity(_ parcel: Parcel) -> RefreshPolicy.Activity {
        guard parcel.type == "delivery" else { return .idle }
        switch parcel.listGroup {
        case .pending: return .pending
        case .transit:
            let text = parcel.currentTrackingText
            return ["派送中", "正在派送", "即将送达", "派件中", "到达驿站"].contains(where: text.contains) ? .dispatch : .transit
        default: return .idle
        }
    }

    static func delay(_ activity: RefreshPolicy.Activity, platform: String = "", web: Bool = false) -> TimeInterval {
        RefreshPolicy.foregroundDelay(mode: RefreshPolicy.mode, preferred: RefreshPolicy.minutes,
            activity: activity, platform: platform, web: web, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    static func interval(_ platform: String, account: String, web: Bool = false) -> TimeInterval {
        var urgency = RefreshPolicy.Activity.idle
        if RefreshPolicy.mode == .smart {
            for parcel in ParcelStore.shared.snapshot.parcels {
                let owners = parcel.linkedAccounts ?? []
                guard owners.isEmpty ? parcel.source == platform : owners.contains(account) else { continue }
                let state = activity(parcel)
                if state.rawValue < urgency.rawValue { urgency = state }
                if urgency == .dispatch { break }
            }
        }
        return delay(urgency, platform: platform, web: web)
    }

    static func due(_ last: Double, after interval: TimeInterval) -> Bool {
        let now = Date().timeIntervalSince1970
        return interval.isFinite && (last > now || now - last >= interval)
    }
}

@MainActor final class SyncProgress: ObservableObject {
    static let shared = SyncProgress()
    @Published private(set) var native = ""
    @Published private(set) var summary = ""
    private var clearTask: Task<Void, Never>?
    private(set) var collecting = false
    private var submitting = false
    private var inserted = Set<String>()
    private var updated = Set<String>()
    private var failures = 0
    private var successes = 0
    func startManual() {
        submitting = true
        collecting = true
        native = "检查已授权账号"
        summary = ""
    }
    func changed(_ id: String, new: Bool) {
        guard collecting else { return }
        if new { inserted.insert(id) } else { updated.insert(id) }
    }
    func outcome(_ success: Bool) {
        guard collecting else { return }
        if success { successes += 1 } else { failures += 1 }
    }
    func submitted() {
        submitting = false
        finishIfIdle()
    }
    func finishIfIdle() {
        guard collecting, !submitting, NativeWebAutoSync.shared.remaining == 0 else { return }
        collecting = false
        let count = updated.subtracting(inserted).count
        var message = "新增 \(inserted.count) 件 · 更新 \(count) 件"
        if failures > 0 { message += " · \(failures) 项未完成，详见同步日志" }
        if successes == 0 && failures == 0 { message = "暂无新查询，请检查账号授权或稍后再试" }
        show(message)
        inserted.removeAll()
        updated.removeAll()
        failures = 0
        successes = 0
    }
    private var completed = 0
    private var total = 0
    func begin(_ count: Int) {
        completed = 0
        total = count
        summary = ""
        native = count > 0 ? "同步平台账号 0/\(count)" : "检查订阅运单"
    }
    func advance() {
        completed += 1
        native = completed == total ? "检查订阅运单" : "同步平台账号 \(completed)/\(total)"
    }
    func end() { native = "" }
    func show(_ message: String) {
        clearTask?.cancel()
        summary = message
        clearTask = Task {
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            summary = ""
        }
    }
}

@MainActor enum NativeHomeRefresh {
    private static var activeRefresh: Task<[String], Never>?
    private static var manual = false
    private static var lastSweep: TimeInterval = 0

    static func refresh(force: Bool = false) async -> [String] {
        if let activeRefresh {
            let wasManual = manual
            let result = await activeRefresh.value
            if force && !wasManual { return await refresh(force: true) }
            return result
        }
        guard force || (RefreshPolicy.mode != .manual && ForegroundPolicy.due(lastSweep, after: 295)) else { return [] }
        lastSweep = Date().timeIntervalSince1970
        manual = force
        let worker = Task { @MainActor () -> [String] in
            let results = await performRefresh(force: force)
            SyncProgress.shared.end()
            activeRefresh = nil
            return results
        }
        activeRefresh = worker
        return await worker.value
    }

    private static func refreshSubscriptions(force: Bool) async -> Int {
        let store = ParcelStore.shared
        let hasCainiao = await ParcelAccounts.hasSession("taobao", accountID: ParcelAccounts.activeID(for: "taobao"))
        let fallbackAvailable = NativeTracking.isConfigured || NativeTracking.isKuaidi100Configured ||
            (hasCainiao && PlatformSession.isEnabled("cainiao"))
        let candidates = store.snapshot.parcels.filter { parcel in
            let source = parcel.source ?? ""
            let direct = CarrierFeed.service(parcel.mailNo ?? "", hint: parcel.shipperCode ?? "") != nil
            let key = "native.subscription.at." + parcel.uuid
            let stalePdd = source == "pdd" && PddAccountProtection.webAccessAllowed &&
                (force || parcel.needsRouteRefresh()) && parcel.trackingAccountIDs.contains { id in
                    ParcelAccounts.canSync("pdd", accountID: id) &&
                    UserDefaults.standard.double(forKey: "native.sync.retryAfter.pdd." + id) <= Date().timeIntervalSince1970
                }
            let linked = parcel.trackingAccountIDs
            let enrich = linked.count > 1 && (force || parcel.needsRouteRefresh()) &&
                linked.contains { ParcelAccounts.canSync("taobao", accountID: $0) || ParcelAccounts.canSync("pdd", accountID: $0) }
            guard !(parcel.mailNo ?? "").isEmpty, direct || enrich || stalePdd ||
                  ["clipboard", "kdniao", "kuaidi100", "public", "publictracking", "manual", ""].contains(source) ||
                  ["sf","jdexpress"].contains(source) || fallbackAvailable else { return false }
            let state = ForegroundPolicy.activity(parcel)
            return state != .idle &&
                ForegroundPolicy.due(UserDefaults.standard.double(forKey: key), after: force ? 0 : ForegroundPolicy.delay(state))
        }.sorted {
            if $0.isPending != $1.isPending { return $0.isPending }
            return UserDefaults.standard.double(forKey: "native.subscription.at." + $0.uuid) <
            UserDefaults.standard.double(forKey: "native.subscription.at." + $1.uuid)
        }
        var updated = 0
        var queried = false
        var fresh = false
        // Candidates already rotate by last attempt, including failed lookups.
        let batch = SyncBatch.select(candidates, limit: force ? 6 : 3, round: 0) {
            $0.isPending ? 0 : 1
        }
        for parcel in batch {
            guard !Task.isCancelled, let mail = parcel.mailNo else { break }
            let key = "native.subscription.at." + parcel.uuid
            guard UIApplication.shared.applicationState == .active, force || RefreshPolicy.mode != .manual else { break }
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
            do {
                let found = try await NativeTracking.lookup(mail, source: parcel.source,
                    shipperCode: parcel.shipperCode ?? "", phone: NativeTracking.phone(for: mail),
                    accountIDs: parcel.trackingAccountIDs, pddLookups: parcel.pddLookups,
                    newerThan: TrackMerge.latest(parcel.trackNodes).flatMap { TrackMerge.date($0.time) }, bypassCache: force, recordHistory: false)
                guard !Task.isCancelled, var current = store.snapshot.parcels.first(where: {
                    $0.uuid == parcel.uuid && $0.mailNo == mail && ($0.linkedAccounts ?? []) == (parcel.linkedAccounts ?? [])
                }) else { continue }
                let previous = current
                TrackMerge.apply(to: &current, nodes: found.nodes, summary: found.latest, summaryStatus: found.summaryStatus)
                if current.isPending && current.displayCode.isEmpty && !found.pickupCode.isEmpty {
                    current.code = found.pickupCode
                    current.codes = Array(([found.pickupCode] + current.codes).prefix(3))
                }
                if !found.company.isEmpty { current.trackCompany = found.company }
                if !found.shipperCode.isEmpty { current.shipperCode = found.shipperCode }
                if !found.isCached {
                    current.trackUpdatedAt = Date().timeIntervalSince1970 * 1000
                    fresh = true
                }
                SyncProgress.shared.outcome(true)
                if current != previous {
                    store.upsert(current, persistNow: false)
                    queried = true
                }
                if current.hasSyncedContentChange(comparedTo: previous) {
                    SyncProgress.shared.changed(current.uuid, new: false)
                    updated += 1
                    await ParcelNotifications.notifyUpdate(previous: previous, current: current)
                }
            } catch {
                SyncProgress.shared.outcome(false)
                ParcelRunLog.record("物流订阅", "本次查询失败，等待下一轮重试", level: "警告")
            }
        }
        if fresh { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "native.home.lastRefresh") }
        if queried || fresh { store.persist() }
        return updated
    }

    private struct Job: Sendable {
        let platform: String
        let account: String
        let name: String
    }

    private static func runLane(_ jobs: [Job], force: Bool) async -> [String] {
        var reports: [String] = []
        for job in jobs {
            guard UIApplication.shared.applicationState == .active,
                  force || RefreshPolicy.mode != .manual else { break }
            defer { SyncProgress.shared.advance() }
            do {
                let result = try await NativeParcelSync.run(job.platform, force: force, accountID: job.account)
                SyncProgress.shared.outcome(result.errors.isEmpty)
                reports.append(job.name + " · " + result.description)
            } catch let skip as NativeSyncDeferred {
                if force { reports.append(job.name + " · " + skip.reason) }
            } catch {
                SyncProgress.shared.outcome(false)
                ParcelRunLog.record(job.platform, "账号同步未完成", level: "警告")
                reports.append(job.name + " · " + error.localizedDescription)
            }
        }
        return reports
    }

    private static func performRefresh(force: Bool) async -> [String] {
        async let subscriptions = refreshSubscriptions(force: force)
        var lanes = [[Job](), [Job]()]
        let defaults = UserDefaults.standard
        for id in NativeParcelSync.platforms {
            if id == "cainiao" && defaults.object(forKey: "native.platform.enabled.cainiao") as? Bool == false { continue }
            if id == "pdd" && !PddAccountProtection.webAccessAllowed { continue }
            let lane = lanes[0].count <= lanes[1].count ? 0 : 1
            let kind = ParcelAccounts.canonical(id)
            let accounts = id == "mi" ? [ParcelAccounts.activeID(for: id)] : ParcelAccounts.accounts(for: kind).map(\.id)
            for account in accounts {
                let suffix = id + "." + account
                if !force {
                    let last = defaults.double(forKey: "native.sync.at." + suffix)
                    guard defaults.double(forKey: "native.sync.retryAfter." + suffix) <= Date().timeIntervalSince1970,
                          ForegroundPolicy.due(last, after: ForegroundPolicy.interval(id, account: account)) else { continue }
                }
                if id == "mi" {
                    guard NativeMiExpress.hasSession else { continue }
                } else {
                    guard await ParcelAccounts.hasSession(kind, accountID: account) else { continue }
                }
                let name = id == "mi" ? "小米" : ParcelAccounts.displayName(account, platform: kind)
                lanes[lane].append(Job(platform: id, account: account, name: name))
            }
        }
        let left = lanes[0], right = lanes[1]
        if force || !left.isEmpty { SyncProgress.shared.begin(left.count + right.count) }
        async let first = runLane(left, force: force)
        async let second = runLane(right, force: force)
        let (firstReports, secondReports) = await (first, second)
        var reports = firstReports + secondReports
        guard UIApplication.shared.applicationState == .active, force || RefreshPolicy.mode != .manual else { return reports }
        let subscriptionCount = await subscriptions
        if subscriptionCount > 0 { reports.append("已更新订阅物流 \(subscriptionCount) 件") }
        if force || !reports.isEmpty {
            ParcelBackgroundRefresh.scheduleNext()
            ParcelRunLog.record("前台同步", "原生查询结束，账号 \(left.count + right.count) 个，订阅更新 \(subscriptionCount) 件")
        }
        return reports
    }
}

@MainActor enum ParcelManualSync {
    private static var active: Task<[String], Never>?
    static func refreshAll() async -> [String] {
        if let active { return await active.value }
        // Per-account queue ownership coalesces running jobs while allowing interrupted ones to retry.
        let worker = Task { @MainActor () -> [String] in
            SyncProgress.shared.startManual()
            defer {
                active = nil
                SyncProgress.shared.submitted()
            }
            let web = NativeWebAutoSync.shared
            var queued = 0
            async let native = NativeHomeRefresh.refresh(force: true)
            for platform in NativeWebAutoSync.prioritizedPlatforms {
                if platform == "pdd" && !PddAccountProtection.webAccessAllowed { continue }
                for account in await ParcelAccounts.authorizedAccounts(for: platform) {
                    if await web.request(platform, force: true, accountID: account.id) {
                        queued += 1
                    }
                }
            }
            var messages = await native
            if queued > 0 { messages.append("本轮涉及 \(queued) 个网页任务，读取进度和结果见平台导入。") }
            if messages.isEmpty { messages.append("本轮无可执行任务，请检查授权或稍后再试。") }
            return messages
        }
        active = worker
        return await worker.value
    }
}
