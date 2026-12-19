# Platforms

`platforms:` in `Package.swift` declares Apple minimums only (macOS 14, iOS 17, tvOS 18, visionOS 1); it does not exclude Linux, nor a platform per target. Floors follow CoreKit 0.13.0 (iOS 17 / macOS 14; tvOS and visionOS are not declared by CoreKit, so SwiftPM builds it at its oldest supported version there). Every engine dependency declares lower floors. CoreKit's core is Linux-clean: SwiftUI lives in the Apple-only `CoreKitUI` product, which BackendKit never imports.

Every product is offered on macOS, iOS, tvOS, visionOS and Linux with the same public API. The only per-platform difference is what `BackendKitDuckDB` is built on ([duckdb.md](duckdb.md)).

| product                                   | macOS, iOS, tvOS, visionOS | Linux              |
| ----------------------------------------- | -------------------------- | ------------------ |
| `BackendKitCore`, `BackendKitSQL`, `BackendKitSQLite` | yes            | yes                |
| `BackendKitPostgres`                      | yes                        | yes                |
| `BackendKitDuckDB`                        | duckdb-swift               | libduckdb C API    |

`BackendKitSQL` is engine-neutral (SQLKit only, no driver); NetKit's wire layer never imports it.

## Measured

Postgres on iOS and tvOS (2026-11-07): the live Codable round-trip (`PostgresRepository`, over `PostgresClientHost`) and the live `SQLRepository` round-trip (over `PostgresSQLHost`) connected to a real Postgres 17 (SCRAM auth), wrote and read back on an iOS 26.5 Simulator and a tvOS 26.5 Simulator through `xcodebuild test`; the server's own log shows the statements. A Simulator is not a device (it shares the Mac's network stack and permissions), so a run on hardware is still the consumer's to confirm. visionOS is built (`generic/platform=visionOS Simulator`) by the macOS gate on a release branch — see *What CI had actually run* below for when that first happened, which is later than this file used to imply.

## Gates

- `.woodpecker/linux-build.yml`: build and test on Linux, with a live Postgres service (a skip fails the job).
- `.woodpecker/macos-gate.yml` (maintainer's Mac only), split by branch because a full run needs 2 to 2.5 hours:

| trigger | what it proves |
| ------- | -------------- |
| push to `develop` | `kagami test --all --strict`, then `xcodebuild build` for macOS |
| push to `release/*`, `beta/*` | the same, plus `xcodebuild build` for the iOS, tvOS and visionOS Simulators |
| `manual`, any gated branch | the full matrix on demand |

### What CI had actually run, as of 0.3.1

Worth stating plainly, because this file previously described a matrix no pipeline had ever executed. The macOS gate did not trigger on `develop` until 0.3.0 had already shipped, and its first run of any kind was Woodpecker pipeline 92 (2026-12-18), which exceeded a 60-minute budget part-way through the iOS Simulator build. **Before `release/0.3.1`, no iOS, tvOS or visionOS Simulator build had ever completed in this repository's CI.**

So the Apple-platform claims above rested on the maintainer running builds by hand, plus the iOS and tvOS live-Postgres runs recorded under *Measured*. `release/0.3.1` is the first branch to exercise the three Simulator platforms in CI. The `kagami` suites, by contrast, have a recorded history: 8 scopes, 228 tests, 0 failures at `ab0a1dd`.
