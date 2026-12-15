import Foundation

@main struct WidgetGroupTests {
    static func main() {
        precondition(HomeWidgetSharedStore.validGroup("group.com.example.app"))
        precondition(!HomeWidgetSharedStore.validGroup("$(PH_WIDGET_GROUP)"))
        precondition(!HomeWidgetSharedStore.validGroup(""))
        precondition(!HomeWidgetSharedStore.validGroup("group.bad..id"))
        precondition(!HomeWidgetSharedStore.validGroup("group.bad."))
        precondition(!HomeWidgetSharedStore.validGroup("com.example.app"))
        precondition(RefreshPolicy.widgetDelay(hasSnapshot: false, pending: 0, transit: 0, preferredMinutes: 15) == 1800)
        precondition(RefreshPolicy.widgetDelay(hasSnapshot: true, pending: 2, transit: 0, preferredMinutes: 60) == 3600)
        precondition(RefreshPolicy.widgetDelay(hasSnapshot: true, pending: 0, transit: 2, preferredMinutes: 15) == 10800)
        precondition(RefreshPolicy.widgetDelay(hasSnapshot: true, pending: 0, transit: 0, preferredMinutes: 15) == 43200)
        let now = Date()
        precondition(RefreshPolicy.shouldReloadTimestamp(previous: .distantPast, current: now))
        precondition(RefreshPolicy.shouldReloadTimestamp(previous: now.addingTimeInterval(-1800), current: now))
        precondition(!RefreshPolicy.shouldReloadTimestamp(previous: now, current: now))
        precondition(RefreshPolicy.backgroundDelay(hasPending: false, hasActive: true, nearArrival: true, preferredMinutes: 15) == 1800)
        precondition(RefreshPolicy.backgroundDelay(hasPending: false, hasActive: false, discoveringNew: true, preferredMinutes: 15) == 21600)
        precondition(RefreshPolicy.backgroundDelay(hasPending: true, hasActive: true, lowPower: true, preferredMinutes: 15) == 21600)
        print("PASS: configured widget group validation, adaptive intervals and timestamp policy")
    }
}
