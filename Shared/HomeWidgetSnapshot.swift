import Foundation

// Shared by app and Widget extension; the Widget only reads this setting
// from its latest snapshot, never starts a network refresh.
enum RefreshPolicy {
    enum Mode: String { case smart, fixed, manual }
    static var mode: Mode {
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: "native.refresh.mode"), let mode = Mode(rawValue: raw) { return mode }
        return defaults.object(forKey: "native.refresh.app") == nil ? .smart : .fixed
    }
    static var minutes: Int {
        guard mode == .fixed else { return 15 }
        let configured = UserDefaults.standard.integer(forKey: "native.refresh.app")
        return configured == 0 ? 15 : max(5, min(120, configured))
    }

    enum Activity: Int { case idle = 60, transit = 30, pending = 10, dispatch = 5 }
    static func foregroundDelay(mode: Mode, preferred: Int, activity: Activity,
                                platform: String, web: Bool, lowPower: Bool) -> TimeInterval {
        if mode == .manual { return .infinity }
        let minutes: Int
        if mode == .fixed {
            minutes = max(5, min(120, preferred))
        } else if web {
            minutes = max(30, activity.rawValue)
        } else {
            let floor = platform == "mi" ? 15 : (platform.isEmpty ? 5 : 10)
            minutes = max(floor, activity.rawValue)
        }
        return TimeInterval((lowPower ? max(60, minutes) : minutes) * 60)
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

    static let empty = HomeWidgetSnapshot(
        pending: [], transit: [], pendingTotal: 0, transitTotal: 0,
        lastSync: .distantPast, showTransit: true)
}

enum HomeWidgetSharedStore {
    static let kind = "ParcelHelperHome"
    private static let filename = "parcelhelper-widget.json"

    // This ID must be present in both signed targets' App Groups entitlements.
    // iOS does not provide the SecTask entitlement-inspection API to apps.
    // Fail clearly instead of guessing another app's authorized group.
    static var configuredGroup: String {
        Bundle.main.object(forInfoDictionaryKey: "ParcelHelperWidgetGroup") as? String ?? ""
    }

    static func validGroup(_ group: String) -> Bool {
        group.range(of: #"^group\.[A-Za-z0-9][A-Za-z0-9.-]*$"#, options: .regularExpression) != nil &&
        !group.contains("..") && !group.hasSuffix(".")
    }

    private static var groupURL: URL? {
        let group = configuredGroup
        guard validGroup(group) else { return nil }
        #if os(iOS) || os(macOS)
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
        #else
        return nil
        #endif
    }

    static var activeGroup: String? {
        groupURL == nil ? nil : configuredGroup
    }

    static var isAvailable: Bool { groupURL != nil }

    static var hasSnapshot: Bool {
        canReadSnapshot
    }

    static var canReadSnapshot: Bool {
        guard let url = snapshotURL, let data = try? Data(contentsOf: url)
        else { return false }
        return (try? JSONDecoder().decode(HomeWidgetSnapshot.self, from: data)) != nil
    }

    private static var readableSnapshotURL: URL? { snapshotURL }

    private static var snapshotURL: URL? {
        groupURL?.appendingPathComponent(filename)
    }

    private static var operationsURL: URL? {
        (readableSnapshotURL?.deletingLastPathComponent() ?? groupURL)?
            .appendingPathComponent("parcelhelper-ops", isDirectory: true)
    }

    static func read() -> HomeWidgetSnapshot {
        guard let url = readableSnapshotURL, let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(HomeWidgetSnapshot.self, from: data)
        else { return .empty }
        let picked = Set(pendingPickedIDs())
        guard !picked.isEmpty else { return value }
        var copy = value
        let matched = copy.pending.filter { picked.contains($0.id) }.count
        copy.pending.removeAll { picked.contains($0.id) }
        // A pending operation may be older than the snapshot or refer to a
        // different parcel. Only subtract items actually present in it.
        copy.pendingTotal = max(0, copy.pendingTotal - matched)
        return copy
    }

    /// Persist the latest snapshot, but only notify WidgetKit if visible parcel
    /// information changed. A new lastSync timestamp alone is not a reason to
    /// spend the system's widget reload budget.
    static func writeWithChange(_ snapshot: HomeWidgetSnapshot) -> (saved: Bool, changed: Bool) {
        guard let url = snapshotURL else { return (false, false) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let previous = (try? Data(contentsOf: url))
            .flatMap { try? JSONDecoder().decode(HomeWidgetSnapshot.self, from: $0) }
        var lhs = snapshot
        var rhs = previous ?? .empty
        lhs.lastSync = .distantPast
        rhs.lastSync = .distantPast
        let changed = previous == nil ||
            (try? encoder.encode(lhs)) != (try? encoder.encode(rhs)) ||
            (previous.map { RefreshPolicy.shouldReloadTimestamp(previous: $0.lastSync, current: snapshot.lastSync) } ?? false)
        var published = snapshot
        if !changed, let previous { published.lastSync = previous.lastSync }
        guard let data = try? encoder.encode(published) else { return (false, false) }
        do {
            if (try? Data(contentsOf: url)) != data {
                try data.write(to: url, options: .atomic)
            }
            return (true, changed)
        } catch {
            return (false, false)
        }
    }

    @discardableResult
    static func write(_ snapshot: HomeWidgetSnapshot) -> Bool {
        writeWithChange(snapshot).saved
    }

    // AppIntent only writes a single operation. The main App remains the sole
    // writer of its authoritative ParcelStore database.
    static func requestPickup(_ id: String) -> Bool {
        guard let dir = operationsURL, UUID(uuidString: id) != nil else { return false }
        if pendingPickedIDs().contains(id) { return true }
        guard read().pending.contains(where: { $0.id == id }) else { return false }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(id.utf8).write(to: dir.appendingPathComponent(id + ".txt"), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func pendingPickedIDs() -> [String] {
        guard let dir = operationsURL,
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil
              ) else { return [] }
        return files.compactMap { file in
            guard file.pathExtension == "txt" else { return nil }
            let id = file.deletingPathExtension().lastPathComponent
            return UUID(uuidString: id) == nil ? nil : id
        }
    }

    static func clearPicked(_ ids: [String]) {
        guard let dir = operationsURL, let url = snapshotURL,
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(HomeWidgetSnapshot.self, from: data) else { return }
        let pending = Set(snapshot.pending.map { $0.id })
        for id in ids where UUID(uuidString: id) != nil && !pending.contains(id) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(id + ".txt"))
        }
    }
}
