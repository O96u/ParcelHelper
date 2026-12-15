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
        print("PASS: widget group candidates and validation")
    }
}
