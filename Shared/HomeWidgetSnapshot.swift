import Foundation
#if os(iOS)
import Security
#endif

// Shared by app and Widget extension; the Widget only reads this setting
// from its latest snapshot, never starts a network refresh.
enum RefreshPolicy {
    static var minutes: Int {
        let configured = UserDefaults.standard.object(forKey: "native.refresh.app") as? Int ?? 15
        return max(5, min(120, configured))
    }

    static func backgroundDelay(hasPending: Bool, hasActive: Bool,
                                discoveringNew: Bool = false,
                                nearArrival: Bool = false,
                                lowPower: Bool = false,
                                preferredMinutes: Int = minutes) -> TimeInterval {
        let preferred = TimeInterval(max(5, min(120, preferredMinutes)) * 60)
        if lowPower { return max(6 * 3600, preferred) }
        if hasPending || nearArrival { return max(30 * 60, preferred) }
        if hasActive { return max(3 * 3600, preferred) }
        return max((discoveringNew ? 6 : 12) * 3600, preferred)
    }

    // WidgetKit uses this only as a suggested date, not an execution timer.
    static func widgetDelay(hasSnapshot: Bool, pending: Int, transit: Int,
                            preferredMinutes: Int) -> TimeInterval {
        let preferred = TimeInterval(max(5, min(120, preferredMinutes)) * 60)
        if !hasSnapshot || pending > 0 { return max(30 * 60, preferred) }
        if transit > 0 { return max(3 * 3600, preferred) }
        return max(12 * 3600, preferred)
    }

    static func shouldReloadTimestamp(previous: Date, current: Date) -> Bool {
        guard current > previous else { return false }
        return previous == .distantPast || current.timeIntervalSince(previous) >= 30 * 60 ||
            !Calendar.current.isDate(previous, inSameDayAs: current)
    }
}


// A small, credential-free snapshot shared by the containing app and WidgetKit.
// The signing tool must grant BOTH binaries the same App Group entitlement.
struct HomeWidgetParcel: Codable, Identifiable, Hashable {
    var id: String
    var code: String
    var company: String
    var title: String
    var station: String
    var latest: String
    var source: String
}

struct HomeWidgetSnapshot: Codable {
    var pending: [HomeWidgetParcel]
    var transit: [HomeWidgetParcel]
    var pendingTotal: Int
    var transitTotal: Int
    var lastSync: Date
    var showTransit: Bool
    // Optional to keep snapshots produced by older versions decodable.
    var refreshMinutes: Int? = nil
    // A publication date distinguishes shared copies even when lastSync is unchanged.
    var publishedAt: Date? = nil

    static let empty = HomeWidgetSnapshot(
        pending: [], transit: [], pendingTotal: 0, transitTotal: 0,
        lastSync: .distantPast, showTransit: true)
}

enum HomeWidgetSharedStore {
    static let kind = "ParcelHelperHome"
    private static let filename = "parcelhelper-widget.json"

    static var configuredGroup: String {
        Bundle.main.object(forInfoDictionaryKey: "ParcelHelperWidgetGroup") as? String ?? ""
    }

    // A re-signed app and its embedded Widget normally share the containing
    // bundle identifier. Only consider our configured or derived group;
    // containerURL must independently authorize each signed process.
    static func groupCandidates(configured: String, bundleID: String,
                                isWidget: Bool) -> [String] {
        let appID = containingBundleID(bundleID, isWidget: isWidget)
        var seen = Set<String>()
        return [configured, appID.isEmpty ? "" : "group." + appID].filter {
            $0.range(of: #"^group\.[A-Za-z0-9][A-Za-z0-9.-]*$"#,
                     options: .regularExpression) != nil &&
            !$0.contains("..") && !$0.hasSuffix(".") && seen.insert($0).inserted
        }
    }

    static func containingBundleID(_ id: String, isWidget: Bool) -> String {
        if !isWidget { return id }
        return id.hasSuffix(".widget") ? String(id.dropLast(".widget".count)) : ""
    }

    // Only the explicitly configured group and the app's own bundle-derived
    // group may be considered. Security.framework enforces actual entitlement.
    static func keychainCandidates(configured: String, prefix: String,
                                    bundleID: String, isWidget: Bool) -> [String] {
        let appID = containingBundleID(bundleID, isWidget: isWidget)
        var seen = Set<String>()
        return [configured, prefix.isEmpty || appID.isEmpty ? "" : prefix + "." + appID + ".widgetdata"].filter {
            $0.range(of: #"^[A-Za-z0-9]+\.[A-Za-z0-9][A-Za-z0-9.-]*\.widgetdata$"#,
                     options: .regularExpression) != nil &&
            !$0.contains("..") && seen.insert($0).inserted
        }
    }

    private static var activeContainers: [(id: String, url: URL)] {
        let candidates = groupCandidates(configured: configuredGroup,
                                         bundleID: Bundle.main.bundleIdentifier ?? "",
                                         isWidget: Bundle.main.bundleURL.pathExtension == "appex")
        #if os(iOS) || os(macOS)
        return candidates.compactMap { group in
            guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group),
                  FileManager.default.fileExists(atPath: url.path) else { return nil }
            return (group, url)
        }
        #else
        return []
        #endif
    }

    static var activeGroup: String? { activeContainers.first?.id }
    static var activeGroups: [String] { activeContainers.map { $0.id } }
    static var isAvailable: Bool { !activeContainers.isEmpty || !WidgetKeychain.groups.isEmpty }
    static var keychainGroup: String? { WidgetKeychain.groups.first }
    static var keychainReadable: Bool {
        WidgetKeychain.groups.contains { group in
            WidgetKeychain.read(group: group, service: WidgetKeychain.snapshotService, account: "snapshot")
                .flatMap { try? JSONDecoder().decode(HomeWidgetSnapshot.self, from: $0) } != nil
        }
    }

    private static var snapshotURLs: [URL] { activeContainers.map { $0.url.appendingPathComponent(filename) } }
    private static var operationsURLs: [URL] { activeContainers.map { $0.url.appendingPathComponent("parcelhelper-ops", isDirectory: true) } }

    private static var copies: [(data: Data, snapshot: HomeWidgetSnapshot)] {
        var result: [(Data, HomeWidgetSnapshot)] = []
        func append(_ data: Data?) {
            if let data, let model = try? JSONDecoder().decode(HomeWidgetSnapshot.self, from: data) {
                result.append((data, model))
            }
        }
        for url in snapshotURLs { append(try? Data(contentsOf: url)) }
        for group in WidgetKeychain.groups {
            append(WidgetKeychain.read(group: group, service: WidgetKeychain.snapshotService, account: "snapshot"))
        }
        return result
    }

    private static var latest: HomeWidgetSnapshot? {
        copies.map { $0.snapshot }.reduce(nil as HomeWidgetSnapshot?) { best, next in
            guard let best else { return next }
            return (next.publishedAt ?? next.lastSync) > (best.publishedAt ?? best.lastSync) ? next : best
        }
    }

    static var hasSnapshot: Bool { latest != nil }
    static var canReadSnapshot: Bool { latest != nil }

    static func read() -> HomeWidgetSnapshot {
        guard var copy = latest else { return .empty }
        let picked = Set(pendingPickedIDs())
        let matched = copy.pending.filter { picked.contains($0.id) }.count
        copy.pending.removeAll { picked.contains($0.id) }
        copy.pendingTotal = max(0, copy.pendingTotal - matched)
        return copy
    }

    static func writeWithChange(_ snapshot: HomeWidgetSnapshot) -> (saved: Bool, changed: Bool) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let previous = latest
        var lhs = snapshot
        var rhs = previous ?? .empty
        lhs.lastSync = .distantPast
        rhs.lastSync = .distantPast
        lhs.publishedAt = nil
        rhs.publishedAt = nil
        let changed = previous == nil ||
            (try? encoder.encode(lhs)) != (try? encoder.encode(rhs)) ||
            (previous.map { RefreshPolicy.shouldReloadTimestamp(previous: $0.lastSync, current: snapshot.lastSync) } ?? false)
        var published = snapshot
        if changed {
            published.publishedAt = Date()
        } else if let previous {
            published.lastSync = previous.lastSync
            published.publishedAt = previous.publishedAt
        }
        guard let data = try? encoder.encode(published) else { return (false, false) }
        var saved = false
        var repaired = false
        // Publish to every authorized route so the extension can choose the
        // newest valid copy even when the signing tool grants asymmetric groups.
        for url in snapshotURLs {
            do {
                let old = try? Data(contentsOf: url)
                if old != data { try data.write(to: url, options: .atomic); repaired = true }
                saved = true
            } catch { }
        }
        if data.count <= 64 * 1024 {
            for group in WidgetKeychain.groups {
                let old = WidgetKeychain.read(group: group, service: WidgetKeychain.snapshotService, account: "snapshot")
                if old == data { saved = true }
                else if WidgetKeychain.write(data, group: group, service: WidgetKeychain.snapshotService, account: "snapshot") {
                    saved = true
                    repaired = true
                }
            }
        }
        return (saved, changed || repaired)
    }

    @discardableResult
    static func write(_ snapshot: HomeWidgetSnapshot) -> Bool { writeWithChange(snapshot).saved }

    // Each pickup operation is independent, so concurrent intents cannot
    // overwrite each other's pending IDs.
    static func requestPickup(_ id: String) -> Bool {
        guard UUID(uuidString: id) != nil else { return false }
        if pendingPickedIDs().contains(id) { return true }
        guard read().pending.contains(where: { $0.id == id }) else { return false }
        var saved = false
        let data = Data(id.utf8)
        for dir in operationsURLs {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try data.write(to: dir.appendingPathComponent(id + ".txt"), options: .atomic)
                saved = true
            } catch { }
        }
        for group in WidgetKeychain.groups {
            if WidgetKeychain.write(data, group: group, service: WidgetKeychain.operationService, account: id) { saved = true }
        }
        return saved
    }

    static func pendingPickedIDs() -> [String] {
        var ids = Set<String>()
        for dir in operationsURLs {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for file in files where file.pathExtension == "txt" {
                let id = file.deletingPathExtension().lastPathComponent
                if UUID(uuidString: id) != nil { ids.insert(id) }
            }
        }
        for group in WidgetKeychain.groups {
            ids.formUnion(WidgetKeychain.operationIDs(group: group).filter { UUID(uuidString: $0) != nil })
        }
        return ids.sorted()
    }

    // Clear an operation only on a channel whose published copy no longer
    // contains that pending parcel; retain it on failed/stale channels.
    static func clearPicked(_ ids: [String]) {
        func removable(_ data: Data?) -> [String] {
            guard let data, let snapshot = try? JSONDecoder().decode(HomeWidgetSnapshot.self, from: data) else { return [] }
            let pending = Set(snapshot.pending.map { $0.id })
            return ids.filter { UUID(uuidString: $0) != nil && !pending.contains($0) }
        }
        for dir in operationsURLs {
            let url = dir.deletingLastPathComponent().appendingPathComponent(filename)
            for id in removable(try? Data(contentsOf: url)) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(id + ".txt"))
            }
        }
        for group in WidgetKeychain.groups {
            for id in removable(WidgetKeychain.read(group: group, service: WidgetKeychain.snapshotService, account: "snapshot")) {
                WidgetKeychain.remove(group: group, service: WidgetKeychain.operationService, account: id)
            }
        }
    }
}

private enum WidgetKeychain {
    static let snapshotService = "com.muxui.ParcelHelper.widget.snapshot"
    static let operationService = "com.muxui.ParcelHelper.widget.pickup"
    #if os(iOS)
    private static let lock = NSLock()
    private static var cachedPrefix: String?
    // Discover our own default signing prefix with a non-secret temporary item.
    // Never inspect other apps, enumerate unrelated credentials or use private APIs.
    private static func signingPrefix() -> String {
        lock.lock()
        defer { lock.unlock() }
        if let cachedPrefix { return cachedPrefix }
        let account = UUID().uuidString
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: snapshotService + ".prefixProbe",
            kSecAttrAccount as String: account
        ]
        var add = query
        add[kSecValueData as String] = Data([0])
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        guard SecItemAdd(add as CFDictionary, &result) == errSecSuccess else { return "" }
        defer { SecItemDelete(query as CFDictionary) }
        guard let attrs = result as? [String: Any],
              let access = attrs[kSecAttrAccessGroup as String] as? String,
              let prefix = access.split(separator: ".").first else { return "" }
        cachedPrefix = String(prefix)
        return String(prefix)
    }

    private static func query(group: String, service: String, account: String? = nil) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrAccessGroup as String: group,
                                  kSecAttrService as String: service,
                                  kSecAttrSynchronizable as String: false]
        if let account { q[kSecAttrAccount as String] = account }
        return q
    }
    #endif

    static var groups: [String] {
        #if os(iOS)
        let configured = Bundle.main.object(forInfoDictionaryKey: "ParcelHelperWidgetKeychainGroup") as? String ?? ""
        let candidates = HomeWidgetSharedStore.keychainCandidates(configured: configured, prefix: signingPrefix(),
            bundleID: Bundle.main.bundleIdentifier ?? "", isWidget: Bundle.main.bundleURL.pathExtension == "appex")
        return candidates.filter { group in
            var q = query(group: group, service: snapshotService, account: "snapshot")
            q[kSecReturnAttributes as String] = true
            var out: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &out)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        #else
        return []
        #endif
    }

    static func read(group: String, service: String, account: String) -> Data? {
        #if os(iOS)
        var q = query(group: group, service: service, account: account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
        #else
        return nil
        #endif
    }

    static func write(_ data: Data, group: String, service: String, account: String) -> Bool {
        #if os(iOS)
        let q = query(group: group, service: service, account: account)
        let attrs = [kSecValueData as String: data]
        let status = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var add = q
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let inserted = SecItemAdd(add as CFDictionary, nil)
        if inserted == errSecDuplicateItem { return SecItemUpdate(q as CFDictionary, attrs as CFDictionary) == errSecSuccess }
        return inserted == errSecSuccess
        #else
        return false
        #endif
    }

    static func operationIDs(group: String) -> [String] {
        #if os(iOS)
        var q = query(group: group, service: operationService)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let items = out as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
        #else
        return []
        #endif
    }

    static func remove(group: String, service: String, account: String) {
        #if os(iOS)
        SecItemDelete(query(group: group, service: service, account: account) as CFDictionary)
        #endif
    }
}
