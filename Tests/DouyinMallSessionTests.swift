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
        func allowed(_ address: String, _ consent: Bool) -> [String] {
            DouyinMallSession.authorizedCookies(sample, destination: address, consent: consent).map(\.name)
        }
        precondition(allowed(list, false).isEmpty && allowed(other, true).isEmpty)
        precondition(allowed(list, true) == ["sessionid"] && allowed(detail, true) == ["sessionid"])
        precondition(DouyinMallSession.authorizedCookies([cookie("sid_tt")], destination: list, consent: true).isEmpty)
        precondition(DouyinMallSession.preference("one") != DouyinMallSession.preference("two"))
        print("PASS: per-account Douyin consent, restricted destinations and minimal session fields")
    }
}
