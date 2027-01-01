import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main
struct DouyinMallSessionTests {
    static func main() {
        let list = "https://ec.ecombdapi.com/order/yata/orderListQuery"
        let detail = "https://ec.snssdk.com/logistics/ajaxindex?id=1234567890123456789&b_type_new=0&device_id=0&is_outside=1"
        let other = "https://ec.ecombdapi.com.example.org/order/yata/orderListQuery"
        precondition(DouyinMallSession.listing(list) == true)
        precondition(DouyinMallSession.listing(detail) == false)
        for url in [other, list + "?target=x", detail + "&redirect=x", list.replacingOccurrences(of: "https:", with: "http:")] {
            precondition(DouyinMallSession.listing(url) == nil)
        }
        func cookie(_ name: String, _ domain: String = ".douyin.com", expires: Date = .distantFuture) -> HTTPCookie {
            HTTPCookie(properties: [.name: name, .value: "synthetic", .domain: domain, .path: "/", .expires: expires])!
        }
        let sample = [cookie("sessionid"), cookie("analytics"), cookie("sid_tt", ".example.org"),
                      cookie("sid_guard", expires: .distantPast)]
        // #36. A restored credential cannot finish an explicit login.
        precondition(DouyinMallSession.loginDomain(".douyin.com"))
        precondition(DouyinMallSession.loginDomain("www.douyin.com"))
        precondition(!DouyinMallSession.loginDomain("notdouyin.com"))
        precondition(!DouyinMallSession.loginDomain("douyin.com.example.org"))
        precondition(!DouyinMallSession.loginVerified([], excluding: []))
        precondition(!DouyinMallSession.loginVerified(sample, excluding: ["synthetic"]))
        precondition(!DouyinMallSession.loginVerified([cookie("sessionid", ".jd.com")], excluding: []))
        precondition(!DouyinMallSession.loginVerified([cookie("sessionid", expires: .distantPast)], excluding: []))
        precondition(DouyinMallSession.loginVerified(sample, excluding: ["another-account"]))
        let freshID = HTTPCookie(properties: [.name:"sessionid", .value:"fresh", .domain:".douyin.com", .path:"/"])!
        precondition(!DouyinMallSession.loginVerified(sample + [freshID], excluding: ["synthetic"]))
        precondition(DouyinMallSession.loginVerified([freshID], excluding: ["synthetic"]))
        func allowed(_ address: String, _ consent: Bool) -> [String] {
            DouyinMallSession.authorizedCookies(sample, destination: address, consent: consent).map(\.name)
        }
        precondition(allowed(list, false).isEmpty && allowed(other, true).isEmpty)
        precondition(allowed(list, true) == ["sessionid"] && allowed(detail, true) == ["sessionid"])
        precondition(DouyinMallSession.authorizedCookies([cookie("sid_tt")], destination: list, consent: true).isEmpty)
        precondition(DouyinMallSession.preference("one") != DouyinMallSession.preference("two"))
        let now = Date()
        let snapshot = DouyinMallSession.Snapshot(account: "one", cookies: sample, now: now)
        let restored = try! JSONDecoder().decode(DouyinMallSession.Snapshot.self, from: JSONEncoder().encode(snapshot))
        let tomorrow = now.addingTimeInterval(86400)
        precondition(restored.restore(account: "one", destination: list, consent: true, now: tomorrow).map(\.name) == ["sessionid"])
        precondition(restored.restore(account: "two", destination: list, consent: true).isEmpty)
        precondition(restored.restore(account: "one", destination: other, consent: true).isEmpty)
        precondition(restored.restore(account: "one", destination: detail, consent: false).isEmpty)
        precondition(restored.restore(account: "one", destination: list, consent: true, now: now.addingTimeInterval(7 * 86400)).isEmpty)
        let short = DouyinMallSession.Snapshot(account: "one", cookies: [cookie("sessionid", expires: now.addingTimeInterval(60))])
        precondition(short.restore(account: "one", destination: list, consent: true, now: tomorrow).isEmpty)
        let live = [cookie("sessionid")]
        let full = live + [cookie("sid_guard")]
        precondition(DouyinMallSession.backup(live: live, saved: full).count == 2)
        precondition(DouyinMallSession.backup(live: full, saved: full).isEmpty)
        let otherID = HTTPCookie(properties: [.name:"sessionid", .domain:".douyin.com", .path:"/", .value:"other"])!
        precondition(DouyinMallSession.backup(live: [otherID], saved: full).isEmpty)
        precondition(DouyinMallSession.rejected(200, "250000002", ""))
        precondition(!DouyinMallSession.rejected(401, "401", "需要安全验证"))
        precondition(!DouyinMallSession.rejected(429, nil, ""))
        let rotated = DouyinMallSession.refreshed(live, response:[otherID,cookie("analytics")])
        precondition(rotated.count == 1 && rotated.first?.value == "other")
        precondition(DouyinMallSession.refreshed(live, response:[cookie("sessionid", expires:.distantPast)]).isEmpty)
        print("PASS: same-account retry, rotation, expiry and challenge handling")
        print("PASS: overnight restoration, expiry and account isolation")
        print("PASS: per-account Douyin consent, restricted destinations and minimal session fields")
    }
}
