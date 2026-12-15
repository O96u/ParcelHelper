import Foundation

@main struct WidgetGroupTests {
    static func main() {
        func groups(_ configured: String, _ id: String, _ widget: Bool) -> [String] {
            HomeWidgetSharedStore.groupCandidates(configured: configured, bundleID: id, isWidget: widget)
        }
        precondition(groups("group.original", "com.example.app", false) == ["group.original", "group.com.example.app"])
        precondition(groups("group.original", "com.example.app.widget", true) == ["group.original", "group.com.example.app"])
        precondition(groups("group.com.example.app", "com.example.app", false) == ["group.com.example.app"])
        precondition(groups("$(PH_WIDGET_GROUP)", "com.example.app.widget", true) == ["group.com.example.app"])
        precondition(groups("", "com.example.unknown", true).isEmpty)
        precondition(groups("group.bad..id", "", false).isEmpty)
        precondition(groups("group.bad.", "com.example.app", false) == ["group.com.example.app"])
        precondition(RefreshPolicy.widgetDelay(hasSnapshot: false, pending: 0, transit: 0, preferredMinutes: 15) == 1800)
        precondition(RefreshPolicy.widgetDelay(hasSnapshot: true, pending: 2, transit: 0, preferredMinutes: 60) == 3600)
        precondition(RefreshPolicy.widgetDelay(hasSnapshot: true, pending: 0, transit: 2, preferredMinutes: 15) == 10800)
        precondition(RefreshPolicy.widgetDelay(hasSnapshot: true, pending: 0, transit: 0, preferredMinutes: 15) == 43200)
        let now = Date()
        precondition(RefreshPolicy.shouldReloadTimestamp(previous: .distantPast, current: now))
        precondition(RefreshPolicy.shouldReloadTimestamp(previous: now.addingTimeInterval(-1800), current: now))
        precondition(!RefreshPolicy.shouldReloadTimestamp(previous: now, current: now))
        precondition(HomeWidgetSharedStore.keychainCandidates(configured: "TEAM.com.muxui.ParcelHelper.widgetdata", prefix: "TEAM", bundleID: "com.example.app.widget", isWidget: true) == ["TEAM.com.muxui.ParcelHelper.widgetdata", "TEAM.com.example.app.widgetdata"])
        precondition(HomeWidgetSharedStore.keychainCandidates(configured: "$(AppIdentifierPrefix)com.muxui.ParcelHelper.widgetdata", prefix: "", bundleID: "com.example.app", isWidget: false).isEmpty)
        precondition(RefreshPolicy.backgroundDelay(hasPending: false, hasActive: true, nearArrival: true, preferredMinutes: 15) == 1800)
        precondition(RefreshPolicy.backgroundDelay(hasPending: false, hasActive: false, discoveringNew: true, preferredMinutes: 15) == 21600)
        precondition(RefreshPolicy.backgroundDelay(hasPending: true, hasActive: true, lowPower: true, preferredMinutes: 15) == 21600)
        print("PASS: widget shared group candidates, adaptive intervals and timestamp policy")
    }
}
