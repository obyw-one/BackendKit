import CoreKitTestSupport
import Foundation
import Testing
@testable import BackendKitCore

/// Spec c8fa126c W5 — f1a7c3e8's T-03, which asked that BackendKit pin the new
/// CoreKit tag and cross-build.
///
/// BackendKit is the one package in this wave that was ALREADY clean: zero
/// Apple-only imports, zero `#if`, both musl triples exit 0. What was wrong was
/// its manifest — it pinned `FJ-Studios/CoreKit` 0.9.1, the old org and eight
/// minors back, and its own header comment asserted "CoreKit is NOT Linux-clean
/// today". That claim stopped being true at CoreKit 0.14.0.
///
/// This ratchet exists because "already clean" is the state that regresses
/// silently: a backend runs on Linux, and the first `import os` added here would
/// be caught by nothing until a deploy
/// ([[a-wave-that-adds-a-ratchet-binds-every-later-wave]]).
@Suite("BackendKit portability ratchet")
struct BackendKitPortabilityRatchetTests {
    private static let forbidden = [
        "os", "SwiftUI", "Combine", "Network", "UIKit", "AppKit", "CryptoKit", "Security", "Metal",
        "CoreFoundation",
    ]

    private static func sourcesRoot() -> URL {
        TestPackagePaths.packageRoot().appending(path: "Sources", directoryHint: .isDirectory)
    }

    @Test("no Apple-only import anywhere in BackendKit — it is Foundation, CoreKit and PostgresNIO")
    func noAppleImports() throws {
        var offenders: [String] = []
        let files = try Self.swiftFiles(under: Self.sourcesRoot())
        #expect(files.count > 5, "ratchet scanned too few files — locator drift?")
        for file in files {
            for (index, raw) in try Self.lines(of: file).enumerated() {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("import ") else { continue }
                let module = line.dropFirst("import ".count).trimmingCharacters(in: .whitespaces)
                if Self.forbidden.contains(module) {
                    offenders.append("\(file.lastPathComponent):\(index + 1) import \(module)")
                }
            }
        }
        #expect(offenders.isEmpty, "Apple-only imports in BackendKit: \(offenders)")
    }

    /// Outside `BackendKitDuckDB`, whose job is to choose between duckdb-swift and
    /// the C API per platform, BackendKit carries no `#if`: a new one should be
    /// argued for in review, not discovered in a deploy.
    @Test("outside BackendKitDuckDB there is no compilation condition")
    func noCompilationConditions() throws {
        var offenders: [String] = []
        for file in try Self.swiftFiles(under: Self.sourcesRoot()) where !file.path.contains("/BackendKitDuckDB/") {
            for (index, raw) in try Self.lines(of: file).enumerated() {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("#if") {
                    offenders.append("\(file.lastPathComponent):\(index + 1) \(line)")
                }
            }
        }
        #expect(offenders.isEmpty, "compilation conditions in BackendKit: \(offenders)")
    }

    /// The manifest claim this wave corrected, pinned as text so it cannot drift back: the dependency is
    /// obyw-one's CoreKit, at or above the fleet's current floor.
    ///
    /// The match is on `FJ-Studios/CoreKit.git`, WITH the `.git`, because that is the PIN form. Matching the
    /// bare `FJ-Studios/CoreKit` flagged this wave's own manifest comment, which names the old pin as
    /// history — measured: the first run of this test failed on its own prose. A ratchet must measure the
    /// thing it names, and the thing named here is a dependency declaration, not a mention.
    ///
    /// 0.17.0 was the first Linux-clean release and is why this ratchet exists; the floor it enforces is the
    /// fleet's current one, so a later bump cannot be silently undone.
    @Test("the CoreKit dependency is obyw-one's, at the Linux-clean floor")
    func coreKitPinIsCurrent() throws {
        let manifest = try String(
            contentsOf: TestPackagePaths.packageRoot().appending(path: "Package.swift"), encoding: .utf8)
        #expect(
            manifest.contains("obyw-one/CoreKit.git"),
            "FJ-Studios/CoreKit is the old org; a pin there resolves a CoreKit that is not Linux-clean"
        )
        #expect(!manifest.contains("FJ-Studios/CoreKit.git"))
        let floor = try #require(
            manifest.firstMatch(of: /obyw-one\/CoreKit\.git", from: "0\.(\d+)\.\d+"/).flatMap { Int($0.1) })
        #expect(floor >= Self.coreKitMinorFloor, "the fleet floor is 0.\(Self.coreKitMinorFloor).0; the manifest pins 0.\(floor)")
    }

    /// The CoreKit minor this package may not drop below: the fleet's current floor, raised with the pin.
    private static let coreKitMinorFloor = 23

    private static func lines(of file: URL) throws -> [String] {
        try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
    }

    private static func swiftFiles(under root: URL) throws -> [URL] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        return walker.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }
}
