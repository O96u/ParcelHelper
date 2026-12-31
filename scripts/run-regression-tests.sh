#!/usr/bin/env bash
# Offline, synthetic fixtures only. No login, API key, signing or network access.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v swiftc >/dev/null
command -v node >/dev/null
node Tests/SFRoutePageTests.mjs
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
run_swift() {
  local name="$1"
  shift
  echo "== $name =="
  swiftc -parse-as-library "$@" -o "$work/$name"
  "$work/$name"
}
{
  echo 'import Foundation'
  echo '#if canImport(FoundationNetworking)'
  echo 'import FoundationNetworking'
  echo '#endif'
  sed -n '/^enum DouyinMallSession {/,/^}/p' App/ShopOrderReader.swift
} > "$work/mall.swift"
run_swift douyin-mall "$work/mall.swift" Tests/DouyinMallSessionTests.swift
{
  echo 'import Foundation'
  echo 'extension NativeParcelSync {'
  sed -n '/@TaskLocal static var backgroundDiscovery/,/^    }/p' App/NativePlatformSync.swift
  echo '}'
} > "$work/background.swift"
run_swift background "$work/background.swift" Tests/BackgroundDiscoveryTests.swift
run_swift parcel-model Shared/Models.swift Tests/ParcelModelTests.swift
# Compile the platform-independent portions with synthetic transport and store.
{
  echo 'import Foundation'
  sed -n '/^enum NativeSyncError:/,/^@MainActor enum WebCookieRequest/{ /^@MainActor enum WebCookieRequest/!p; }' App/NativePlatformSync.swift
  sed -n '/^struct NativeTrackLookup {/,/^}/p' App/NativeTracking.swift
  echo 'extension ParcelStore {'
  echo 'func persist() { snapshot.parcels = Self.collapseExactDuplicates(snapshot.parcels) }'
  sed -n '/private static let ignoredKey/,/private init()/{ /private init()/!p; }' Shared/Storage.swift
  sed -n '/func applySyncBatch/,/^    }/p' Shared/Storage.swift
  echo '}'
  echo 'extension NativeParcelSync {'
  sed -n '/static func codeKey/,/Native port of the exact/p; /static func lookupShipment/,/^    }/p' App/NativePlatformSync.swift
  sed -n '/static func cainiaoPackages/,$p' App/CainiaoSyncService.swift
  echo 'extension NativeParcelSync {'
  sed -n '/static func pddPackages/,$p' App/PddSyncService.swift
  echo '#if canImport(FoundationNetworking)'
  echo 'import FoundationNetworking'
  echo '#endif'
  echo 'extension NativeTracking {'
  sed -n '/private struct LookupKey:/,/private static func performLookup(/p; /private static func performLookup(/,/^    }/{ /private static func performLookup(/!p; }' App/NativeTracking.swift
  echo '}'
  sed -n '/^@MainActor enum CarrierTransport {/,/^}/p' App/NativePlatformSync.swift |
    sed '/let config = URLSessionConfiguration.ephemeral/,/let (data, response) = try await session.data/c\
        let (data, response) = try FixtureTransport.data(for: req)'
} > "$work/sync.swift"
run_swift shipment-merge Shared/Models.swift "$work/sync.swift" Tests/ShipmentMergeTests.swift
run_swift widget-group Shared/HomeWidgetSnapshot.swift Tests/WidgetGroupTests.swift
run_swift clipboard App/Parser.swift Tests/ClipboardParserTests.swift
run_swift douyin Shared/Models.swift App/Parser.swift App/DouyinImport.swift Tests/DouyinParserTests.swift
run_swift performance Shared/Models.swift Tests/ParcelPerformanceTests.swift
echo "== JD order fixtures =="
node Tests/JDOrdersHookTests.mjs
node Tests/CainiaoIdentityPhaseTests.mjs
node Tests/PddVisibleQRTests.mjs
node Tests/PddOrdersTests.mjs
node Tests/TaobaoOrdersTests.mjs
node Tests/ShopOrdersTests.mjs
echo "PASS: all offline regression suites"
