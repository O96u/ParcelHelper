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
        func delay(_ activity: RefreshPolicy.Activity, _ platform: String = "",
                   mode: RefreshPolicy.Mode = .smart, web: Bool = false,
                   low: Bool = false, preferred: Int = 15) -> TimeInterval {
            RefreshPolicy.foregroundDelay(mode: mode, preferred: preferred, activity: activity,
                                          platform: platform, web: web, lowPower: low)
        }
        precondition(delay(.dispatch) == 300)
        precondition(delay(.pending, "pdd") == 600)
        precondition(delay(.dispatch, "mi") == 900)
        precondition(delay(.transit, "cainiao") == 1800)
        precondition(delay(.pending, "pdd", web: true) == 1800)
        precondition(delay(.idle, "taobao", web: true) == 3600)
        precondition(delay(.dispatch, mode: .manual).isInfinite)
        precondition(delay(.idle, mode: .fixed, preferred: 2) == 300)
        precondition(delay(.pending, mode: .fixed, preferred: 200) == 7200)
        precondition(delay(.dispatch, low: true) == 3600)
        precondition(delay(.idle, mode: .fixed, low: true, preferred: 90) == 5400)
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
