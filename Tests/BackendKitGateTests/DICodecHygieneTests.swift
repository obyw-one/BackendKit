import CoreKitTestSupport
import Foundation
import Testing

// MARK: - DICodecHygiene

/// The scan behind ``DICodecHygieneTests``: where a test file swaps the process-global DI container
/// without leaving the fleet JSON codecs in it.
///
/// `Container.default` is one variable for the whole process. On Linux every test target of this package
/// is linked into ONE test binary and Swift Testing runs the suites in parallel, so a swap made by one
/// suite is seen by every other. A cache holds a `ResolvedJSONCoding`, which captures the container that
/// was default when the cache was made and asks it for the codec at every encode, so a swap that drops
/// the codec breaks a cache built in another target. That is Woodpecker pipeline 55 on this repository:
/// `SQLCacheBackingConformanceTests` failed with "No JSONCoding is registered under 'cache'" for whichever
/// engine happened to be in flight, while the macOS gate stayed green because kagami runs one scope per
/// process and the two suites never meet there.
///
/// Two shapes are refused, and CoreKit 0.21.0 already ships the replacement for each:
/// a plain `reset()` on `DI` (use `resetDIKeepingFleetCodecs()`), and a `configure` call whose assemblies
/// do not include `CoreKitJSONCodecAssembly`.
///
/// The banned spellings are written in pieces so this scanner never reports its own source, which is the
/// same device `FleetRatchetsTests` uses, and a comment line is not a call.
private enum DICodecHygiene {

    /// One refused line of one file.
    struct Hit: Equatable, CustomStringConvertible {
        let file: String
        let line: Int
        let reason: String

        var description: String { "\(file):\(line): \(reason)" }
    }

    /// The reset that calls `cleanup()` on whatever container is default — a neighbour's included.
    static let plainReset = "DI." + "reset()"
    /// The swap that installs a freshly built container as the default.
    static let configureCall = "DI." + "configure("
    /// The assembly that puts the fleet's JSON codecs into a container.
    static let codecAssembly = "CoreKitJSON" + "CodecAssembly"

    static let plainResetReason =
        "the plain reset wipes the container a suite beside this one captured — use resetDIKeepingFleetCodecs()"
    static let missingAssemblyReason =
        "this file swaps Container.default but never assembles \(codecAssembly): a neighbour's cache loses its codec"

    /// Every refused line under `testsRoot`, reported as `Tests/<path>:<line>`.
    static func scan(testsRoot: URL) throws -> [Hit] {
        try files(in: testsRoot).flatMap { url in
            scanText(try String(contentsOf: url, encoding: .utf8), at: relativePath(of: url, under: testsRoot))
        }
    }

    /// The Swift files under `testsRoot`, in a stable order so a report never reshuffles.
    static func files(in testsRoot: URL) throws -> [URL] {
        let walker = FileManager.default.enumerator(at: testsRoot, includingPropertiesForKeys: nil)
        guard let walk = walker else { return [] }
        return walk.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }
    }

    static func relativePath(of url: URL, under root: URL) -> String {
        let prefix = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(prefix) else { return path }
        return "Tests" + path.dropFirst(prefix.count)
    }

    /// The refused lines of one file's text. A line whose first non-blank characters are `//` is prose, not a call.
    static func scanText(_ text: String, at file: String) -> [Hit] {
        let code = text.components(separatedBy: "\n").enumerated().filter { !isComment($0.element) }
        var hits = code
            .filter { $0.element.contains(plainReset) }
            .map { Hit(file: file, line: $0.offset + 1, reason: plainResetReason) }
        let swaps = code.filter { $0.element.contains(configureCall) }
        if let first = swaps.first, !code.contains(where: { $0.element.contains(codecAssembly) }) {
            hits.append(Hit(file: file, line: first.offset + 1, reason: missingAssemblyReason))
        }
        return hits.sorted { $0.line < $1.line }
    }

    static func isComment(_ line: String) -> Bool { line.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
}

// MARK: - DICodecHygieneTests

/// The ratchet itself, plus the fixtures that prove the scanner is wired rather than silently empty.
@Suite("DI codec hygiene — a container swap in one suite never costs another suite its codec")
struct DICodecHygieneTests {
    private static let scratch = TestScratch.forPackage()

    private static var testsRoot: URL {
        TestPackagePaths.packageRoot().appending(path: "Tests", directoryHint: .isDirectory)
    }

    @Test("no test file swaps the container without the fleet codecs")
    func testsKeepTheFleetCodecs() throws {
        let hits = try DICodecHygiene.scan(testsRoot: Self.testsRoot)
        #expect(hits.isEmpty, "\(hits)")
    }

    @Test("the scan really reads this package's test files")
    func theScanReadsTheTree() throws {
        let files = try DICodecHygiene.files(in: Self.testsRoot)
        #expect(files.count >= 20, "the walk found \(files.count) Swift files under Tests/, which is not this package")
        #expect(files.contains { $0.lastPathComponent == "RepositoryContainerSwapTests.swift" })
    }

    @Test("a plain reset is reported with its line")
    func plainResetIsReported() {
        let source = "func tearDown() {\n    \(DICodecHygiene.plainReset)\n}\n"
        let hits = DICodecHygiene.scanText(source, at: "Fixture.swift")
        #expect(hits.count == 1)
        #expect(hits.first?.line == 2)
    }

    @Test("a swap with no codec assembly is reported once, at the first swap")
    func swapWithoutTheAssemblyIsReported() {
        let swap = "    \(DICodecHygiene.configureCall)for: .mock, assemblies: [OtherAssembly()])\n"
        let hits = DICodecHygiene.scanText("import CoreKit\n" + swap + swap, at: "Fixture.swift")
        #expect(hits.count == 1)
        #expect(hits.first?.line == 2)
    }

    @Test("a swap that assembles the codecs and resets keeping them is clean")
    func theFixedShapeIsClean() {
        let source = """
            defer { resetDIKeepingFleetCodecs() }
            \(DICodecHygiene.configureCall)for: .mock, assemblies: [\(DICodecHygiene.codecAssembly)(), OtherAssembly()])
            """
        #expect(DICodecHygiene.scanText(source, at: "Fixture.swift").isEmpty)
    }

    @Test("prose that names the plain reset is not a call")
    func commentsAreNotCalls() {
        let source = "// never call \(DICodecHygiene.plainReset) here\n    /// nor \(DICodecHygiene.plainReset) here\n"
        #expect(DICodecHygiene.scanText(source, at: "Fixture.swift").isEmpty)
    }

    @Test("the scan walks a fixture tree on disk and reports the file it found")
    func theScanWalksATree() throws {
        let tree = try Self.scratch.makeScratchDir(scope: "di-codec-hygiene")
        defer { try? Self.scratch.removeScratchDir(tree) }
        let nested = tree.appending(path: "Inner", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try "func tearDown() {\n    \(DICodecHygiene.plainReset)\n}\n"
            .write(to: nested.appending(path: "Offender.swift"), atomically: true, encoding: .utf8)

        let hits = try DICodecHygiene.scan(testsRoot: tree)
        #expect(hits.count == 1)
        #expect(hits.first?.file.hasSuffix("Inner/Offender.swift") == true)
        #expect(hits.first?.line == 2)
    }
}
