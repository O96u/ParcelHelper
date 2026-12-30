import Foundation

// Deterministic data, no fragile absolute timing threshold. Print timings so
// developers can compare like-for-like builds; device UI performance is separate.
@main struct ParcelPerformanceTests {
    static func main() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let now = TrackMerge.date("2026-12-01 12:00:00")!
        var older = Parcel()
        older.createdAt = now.addingTimeInterval(-86400).timeIntervalSince1970 * 1000
        older.pickedByUser = true
        older.pickedAt = now.timeIntervalSince1970 * 1000
        older.courierStationName = "东门"
        older.trackNodes = [
            TrackNode(time: "2026-12-01 11:00:00", text: "待取件"),
            TrackNode(time: "2026-11-30 11:00:00", text: "已揽收")
        ]
        let month = try await ParcelStatistics.report(parcels: [older], stations: [], range: "month",
                                                       now: now, calendar: calendar)
        precondition(month.total == 0 && month.picked == 0 && month.monthCount == 1)
        precondition(month.ranking.first?.0 == "东门" && month.months.count == 5)
        precondition(month.arrivalCount == 1 && month.averageArrivalMinute == 660)
        precondition(month.pickup.seconds == 3600 && month.shipping.count == 0)
        let all = try await ParcelStatistics.report(parcels: [older], stations: [], range: "all", now: now)
        precondition(all.picked == 1 && all.shipping.seconds == 86400)

        let events = (0..<60).map { i in
            TrackNode(time: String(format: "2026-11-24 12:%02d:00", i),
                      text: i == 59 ? "已到站" : "运输中")
        }
        let parcels: [Parcel] = (0..<250).map { _ in
            var parcel = Parcel()
            TrackMerge.apply(to: &parcel, nodes: events, summary: "已到站")
            return parcel
        }
        let reportStart = ProcessInfo.processInfo.systemUptime
        let report = try await ParcelStatistics.report(parcels: parcels, stations: [], range: "all", now: now)
        precondition(report.pending == 250 && report.arrivalCount == 250 && report.inTransit == 0)
        print(String(format: "PASS: statistics, 250 × 60 events, %.3f s",
                     ProcessInfo.processInfo.systemUptime - reportStart))
        let start = ProcessInfo.processInfo.systemUptime
        var total = 0
        for _ in 0..<10 {
            total += parcels.filter(\.isPending).count
            total += parcels.filter(\.isTransit).count
        }
        precondition(total == 2500)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        print(String(format: "PASS: 250 parcels × 60 events × 10 passes, %.3f s", elapsed))
    }
}
