import Foundation
import SwiftUI

// Refresh only while the app is foregrounded. iOS doesn't guarantee
// unattended background polling for an ordinary unsigned/sideloaded app.
@MainActor enum NativeHomeRefresh {
    // SwiftUI's .refreshable task can be cancelled when its view disappears or
    // is rebuilt. Keep one independent refresh worker alive and let callers
    // await it, so navigating away does not cancel every URLSession request.
    private static var activeRefresh: Task<[String], Never>?
    private static var lastStarted: TimeInterval =
        UserDefaults.standard.double(forKey: "native.home.lastAttempt")

    static func refresh(force: Bool = false) async -> [String] {
        if let activeRefresh {
            return await activeRefresh.value
        }
        let interval = TimeInterval(RefreshPolicy.minutes) * 60
        let now = Date().timeIntervalSince1970
        guard force || now - lastStarted >= interval else { return [] }

        lastStarted = now
        UserDefaults.standard.set(now, forKey: "native.home.lastAttempt")
        // An unstructured Task does not inherit the view task's cancellation.
        let worker = Task { @MainActor () -> [String] in
            let results = await performRefresh(force: force)
            ParcelBackgroundRefresh.scheduleNext()
            activeRefresh = nil
            return results
        }
        activeRefresh = worker
        return await worker.value
    }

    private static func refreshSubscriptions(force: Bool) async -> Int {
        let store = ParcelStore.shared
        let now = Date().timeIntervalSince1970
        let fallbackAvailable = NativeTracking.isConfigured || NativeTracking.isKuaidi100Configured || NativeTracking.publicFallbackEnabled
        let candidates = store.snapshot.parcels.filter { parcel in
            let source = parcel.source ?? ""
            let key = "native.subscription.at." + parcel.uuid
            return (parcel.isTransit || parcel.isPending) && !parcel.hasDeliveryException && parcel.mailNo != nil &&
                (["clipboard", "kdniao", "kuaidi100", "public", "publictracking", "manual", ""].contains(source) ||
                 (source == "jd" && fallbackAvailable)) &&
                (force || now - UserDefaults.standard.double(forKey: key) >= Double(RefreshPolicy.minutes) * 60)
        }.sorted {
            UserDefaults.standard.double(forKey: "native.subscription.at." + $0.uuid) <
            UserDefaults.standard.double(forKey: "native.subscription.at." + $1.uuid)
        }
        var updated = 0
        var queried = false
        var fresh = false
        for parcel in candidates.prefix(3) {
            guard !Task.isCancelled, let mail = parcel.mailNo else { break }
            let key = "native.subscription.at." + parcel.uuid
            if !force && now - UserDefaults.standard.double(forKey: key) < Double(RefreshPolicy.minutes * 60) { continue }
            UserDefaults.standard.set(now, forKey: key)
            do {
                let found = try await NativeTracking.lookup(mail, source: parcel.source,
                    shipperCode: parcel.shipperCode ?? "", phone: NativeTracking.phone(for: mail),
                    accountIDs: parcel.linkedAccounts ?? [],
                    newerThan: TrackMerge.latest(parcel.trackNodes).flatMap { TrackMerge.date($0.time) })
                guard !Task.isCancelled, var current = store.snapshot.parcels.first(where: {
                    $0.uuid == parcel.uuid && $0.mailNo == mail && ($0.linkedAccounts ?? []) == (parcel.linkedAccounts ?? [])
                }) else { continue }
                let previous = current
                TrackMerge.apply(to: &current, nodes: found.nodes, summary: found.latest, summaryStatus: found.summaryStatus)
                if !found.company.isEmpty { current.trackCompany = found.company }
                if !found.shipperCode.isEmpty { current.shipperCode = found.shipperCode }
                if !found.isCached {
                    current.trackUpdatedAt = Date().timeIntervalSince1970 * 1000
                    fresh = true
                }
                if current != previous {
                    store.upsert(current, persistNow: false)
                    queried = true
                }
                if current.hasSyncedContentChange(comparedTo: previous) {
                    updated += 1
                    await ParcelNotifications.notifyUpdate(previous: previous, current: current)
                }
            } catch {
                ParcelRunLog.record("物流订阅", "本次查询失败，等待下一轮重试", level: "警告")
            }
        }
        if fresh { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "native.home.lastRefresh") }
        if queried || fresh { store.persist() }
        return updated
    }

    private static func isCancelledRequest(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    private static func performRefresh(force: Bool) async -> [String] {
        var results: [String] = []
        var interrupted: [String] = []

        let taskID = String(UUID().uuidString.prefix(8))
        let started = Date()
        ParcelRunLog.record("前台同步", force ? "手动刷新开始" : "按刷新间隔检查", taskID: taskID)
        defer { ParcelRunLog.record("前台同步", "任务结束", taskID: taskID, elapsed: Date().timeIntervalSince(started)) }
        for id in NativeParcelSync.platforms {
            if id == "mi" {
                guard NativeMiExpress.hasSession else { continue }
                do {
                    let result = try await NativeParcelSync.run("mi", force: force)
                    ParcelRunLog.record("小米", "发现 \(result.found) 件，合并 \(result.imported) 件")
                    results.append(result.description)
                } catch let skip as NativeSyncDeferred {
                    ParcelRunLog.record("小米", "本次未重复请求：" + skip.reason, level: "信息")
                    if force { results.append("小米：" + skip.reason) }
                } catch {
                    ParcelRunLog.record("小米", "原生查询失败（详见平台同步结果）")
                    if force { results.append("小米：" + error.localizedDescription) }
                }
                continue
            }
            if id == "cainiao" &&
                (UserDefaults.standard.object(forKey: "native.platform.enabled.cainiao") as? Bool) == false {
                continue
            }
            if id == "pdd" && !PddAccountProtection.webAccessAllowed { continue }
            let kind = id == "cainiao" ? "taobao" : id
            let accounts = await ParcelAccounts.authorizedAccounts(for: kind)
            for account in accounts {
                let scope = id == "pdd" ? "驿站包裹" : "原生接口"
                do {
                    let result = try await NativeParcelSync.run(id, force: force,
                                                                 accountID: account.id)
                    ParcelRunLog.record(id, scope + "：发现 \(result.found) 件，合并 \(result.imported) 件")
                    results.append(account.nickname + " · " + result.description)
                } catch let skip as NativeSyncDeferred {
                    ParcelRunLog.record(id, scope + "未重复请求：" + skip.reason, level: "信息")
                    if force { results.append(account.nickname + " · " + scope + "：" + skip.reason) }
                } catch {
                    if isCancelledRequest(error) {
                        ParcelRunLog.record(id, scope + "请求被取消")
                        interrupted.append(id)
                    } else {
                        ParcelRunLog.record(id, scope + "失败（详见平台同步结果）")
                        if force { results.append(account.nickname + "：" + error.localizedDescription) }
                    }
                }
            }
        }

        let subscriptions = await refreshSubscriptions(force: force)
        if subscriptions > 0 { results.append("已更新订阅物流 \(subscriptions) 件") }
        ParcelRunLog.record("前台同步", "原生接口阶段结束；结果 \(results.count) 条，中断 \(interrupted.count) 条")
        // Only record a successful foreground refresh if a provider actually
        // succeeded. A failed or empty pass must not claim fresh logistics.
        // Provider-specific native.sync.success.* keys remain authoritative.
        if force && !interrupted.isEmpty {
            results.append("部分平台的网络同步被中断（\(interrupted.joined(separator: "、"))），可稍后重试；已有包裹数据不会因此被删除")
        }
        if force && results.isEmpty { return ["没有已授权且支持自动同步的平台"] }
        return results
    }
}

/// One manual action refreshes both the native APIs and authorized web orders.
/// WebKit readers run in a serialized queue; queued means started, not finished.
@MainActor enum ParcelManualSync {
    static func refreshAll() async -> [String] {
        var messages = await NativeHomeRefresh.refresh(force: true)
        var queued = 0
        for platform in NativeWebAutoSync.platforms {
            for account in await ParcelAccounts.authorizedAccounts(for: platform) {
                if await NativeWebAutoSync.shared.request(
                    platform, force: true, accountID: account.id) {
                    queued += 1
                }
            }
        }
        if queued > 0 {
            ParcelRunLog.record("前台同步", "网页读取已安排 \(queued) 个任务，尚未执行完毕")
            messages.append("已安排 \(queued) 个网页订单同步任务，结果稍后在账号授权页显示。")
        }
        return messages
    }
}
