import Foundation

struct NativeSyncDeferred: Error { let reason: String }
enum ParcelBackgroundRefresh { static let enabled = true }
enum PddAccountProtection { static let webAccessAllowed = true }
enum PddSessionVault { static func token(for account: String) -> String { "fixture" } }
enum ParcelAccounts {
  static func syncGeneration(_ account: String) -> Int { 0 }
  static func canSync(_ kind: String, accountID: String) -> Bool { accountID == "fixture" }
}
enum ParcelRunLog { static func record(_ platform: String, _ text: String) {} }
@MainActor enum CarrierTransport {
  static func receive(_ platform: String, account: String, pages: Int, warnings: inout [String], listOnly: Bool) async throws -> [Int] {
    precondition(pages == 1 && listOnly && NativeParcelSync.backgroundDiscovery)
    if platform == "sf" { warnings.append("partial") }
    return [platform == "sf" ? 3 : 4]
  }
}
@MainActor enum NativeParcelSync {
  static var activeJobs = Set<String>()
  static func pddPackages(accountID: String, listOnly: Bool) async throws -> [Int] {
    precondition(backgroundDiscovery && listOnly)
    return [1]
  }
  static func cainiaoPackages(
    accountID: String, manual: Bool, warnings: inout [String], listOnly: Bool
  ) async throws -> [Int] {
    precondition(backgroundDiscovery && listOnly && !manual)
    return [2]
  }
  static var seen = [Int]()
  static func merge(_ rows: [Int], notifyNewArrival: Bool) -> Int {
    seen += rows
    return rows.count
  }
}
@main struct Background {
  @MainActor static func main() async throws {
    do {
      try await NativeParcelSync.discover("pdd", account: "removed")
      preconditionFailure("removed account ran")
    } catch is NativeSyncDeferred {}
    for provider in ["pdd", "cainiao", "sf", "jdexpress"] {
      let complete = try await NativeParcelSync.discover(provider, account: "fixture")
      precondition(complete == (provider != "sf"))
      precondition(!NativeParcelSync.backgroundDiscovery && NativeParcelSync.activeJobs.isEmpty)
      UserDefaults.standard.removeObject(forKey: "native.bg.list." + provider + "|fixture")
    }
    precondition(NativeParcelSync.seen == [1, 2, 3, 4])
    print("PASS: background list mode and task isolation")
  }
}
