// swift-tools-version: 6.0
// BackendKit — the engine-agnostic database connection seam and one product per
// engine, on CoreKit's repository abstraction (spec b7e2d4f6, 2026-09-12).
// Dependency direction: BackendKit → CoreKit only — never NetKit, never ShiKit.
// `BackendKitDuckDB` is reserved (no target until a consumer exists).
//
// `BackendKitPostgres` also carries the fleet's Postgres MIGRATION adapter
// (spec c8b11718 W6, BR-MIG-12): the engine-agnostic core — `MigrationStore`,
// `MigrationLedgerContract`, `MigrationVersion` — lives in shikki-plugin-api
// (W5, BR-MIG-11), and each adapter stays beside its driver.
import PackageDescription

let package = Package(
    name: "BackendKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "BackendKitCore", targets: ["BackendKitCore"]),
        .library(name: "BackendKitPostgres", targets: ["BackendKitPostgres"]),
    ],
    dependencies: [
        // 0.9.1: TypedEnvironment (the one env reader) + CoreKitTestSupport.TestScratch / TestPackagePaths
        .package(url: "https://github.com/FJ-Studios/CoreKit.git", from: "0.9.1"),
        .package(url: "https://github.com/vapor/postgres-nio.git", from: "1.22.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.5.0"),
        // The engine-agnostic migration core (spec c8b11718 W5, BR-MIG-11).
        //
        // PINNED TO THE 0.14.x LINE ON PURPOSE, and the reason is measured, not
        // stylistic. v0.14.0 is the LAST release of this kit with
        // `dependencies: []`; v0.15.0 added `obyw-one/CoreKit` and v0.16.0 added
        // `shikki-io/ShellKit`. Taking `from: "0.23.0"` would therefore
        //   · declare obyw-one/CoreKit >= 0.17 beside this package's own
        //     FJ-Studios/CoreKit >= 0.9.1 — one SwiftPM identity (`corekit`),
        //     two locations, whose cleanup the spec assigns to the org
        //     migration and not to this wave (c8b11718 rev 5); and
        //   · land a transitive ShellKit in a package whose stated seam rule is
        //     "BackendKit depends on CoreKit only" (README, spec b7e2d4f6).
        // Nothing is given up by staying here: the whole `Migrations/` core is
        // byte-identical from v0.11.0 through v0.23.0 (diffed 2026-12-06 —
        // MigrationStore, MigrationVersion and MigrationLedgerContract all
        // unchanged since commit dfe07b2). Raise this floor in the PR that
        // settles the CoreKit URL, never to chase a tag.
        .package(url: "https://github.com/shikki-io/shikki-plugin-api.git", .upToNextMinor(from: "0.14.0")),
    ],
    targets: [
        .target(
            name: "BackendKitCore",
            dependencies: [
                .product(name: "CoreKit", package: "CoreKit"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .target(
            name: "BackendKitPostgres",
            dependencies: [
                "BackendKitCore",
                .product(name: "PostgresNIO", package: "postgres-nio"),
                .product(name: "ShikkiPluginAPI", package: "shikki-plugin-api"),
            ]
        ),
        .testTarget(
            name: "BackendKitCoreTests",
            dependencies: [
                "BackendKitCore",
                .product(name: "CoreKitTestSupport", package: "CoreKit"),
            ]
        ),
        .testTarget(
            name: "BackendKitPostgresTests",
            dependencies: [
                "BackendKitPostgres",
                .product(name: "CoreKitTestSupport", package: "CoreKit"),
                // The migration contract the adapter is tested against — named
                // explicitly rather than ridden in transitively through
                // BackendKitPostgres.
                .product(name: "ShikkiPluginAPI", package: "shikki-plugin-api"),
            ]
        ),
    ]
)
