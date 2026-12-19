import CoreKitTestSupport
import Foundation
import Testing

// MARK: - DuckDBPointerLifetime

/// The scan behind ``DuckDBPointerLifetimeTests``: a C function that is handed `&local` and whose RESULT is a
/// pointer into that local, used after the call has returned.
///
/// `duckdb_string_t` is a union. A short VARCHAR or BLOB is INLINED in the struct itself; a long one is behind a
/// pointer the struct holds. `duckdb_string_t_data(&cell)` therefore returns, for an inlined value, a pointer INTO
/// `cell` — and `cell` here is a local `var`, a copy of the cell read out of the result chunk.
///
/// Swift's `&x` argument is only guaranteed to address `x` for the DURATION of the call. The compiler may pass a
/// temporary and write it back afterwards, so a pointer derived from `&x` and dereferenced after the call has
/// returned is reading memory the language does not promise is still there. Copying the bytes on the next line is
/// exactly that. It is undefined behaviour that usually appears to work, which is why no round-trip test catches
/// it: the temporary is typically the local, the bytes are typically intact, and the suite is typically green.
///
/// The fix is not to copy differently but to keep the copy INSIDE the scope that owns the pointer —
/// `withUnsafeMutablePointer(to:)` — which is the only construct that promises the address stays valid for the
/// body. So this ratchet refuses the call shape rather than asserting on behaviour no test can reliably provoke.
///
/// Scoped to this one C function deliberately. A general "no `&` at a C call" rule would be noise: passing `&x` to
/// a function that only READS during the call is correct and common. What is refused is the combination this
/// function has — an inout-converted local whose returned pointer outlives the call.
///
/// The banned spelling is assembled from pieces so the scanner never reports its own source, the same device
/// ``DICodecHygieneTests`` uses.
private enum DuckDBPointerLifetime {

    /// One refused line of one file.
    struct Hit: Equatable, CustomStringConvertible {
        let file: String
        let line: Int
        let reason: String

        var description: String { "\(file):\(line): \(reason)" }
    }

    /// The accessor that returns a pointer into the cell it is given.
    static let dataAccessor = "duckdb_string_t" + "_data"

    /// The scope that makes such a pointer safe to read from.
    static let scopedPointer = "withUnsafeMutablePointer"

    static let reason =
        "\(dataAccessor)(&local) returns a pointer INTO that local for an inlined cell, and the bytes are read "
        + "after the call returns — wrap the read in \(scopedPointer)(to:) so the address is valid for the copy"

    /// Every refused line under `sourcesRoot`, reported as `Sources/<path>:<line>`.
    static func scan(sourcesRoot: URL) throws -> [Hit] {
        try files(in: sourcesRoot).flatMap { url in
            scanText(try String(contentsOf: url, encoding: .utf8), at: relativePath(of: url, under: sourcesRoot))
        }
    }

    /// The Swift files under `sourcesRoot`, in a stable order so a report never reshuffles.
    static func files(in sourcesRoot: URL) throws -> [URL] {
        guard let walk = FileManager.default.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil) else {
            return []
        }
        return walk.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }
    }

    static func relativePath(of url: URL, under root: URL) -> String {
        let prefix = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(prefix) else { return path }
        return "Sources" + path.dropFirst(prefix.count)
    }

    /// The refused lines of one file's text: a call that converts a local with `&` at the call site. A pointer
    /// handed in from an enclosing `withUnsafeMutablePointer` body is spelled without `&` and is the safe shape.
    static func scanText(_ text: String, at file: String) -> [Hit] {
        text.components(separatedBy: "\n")
            .enumerated()
            .filter { !isComment($0.element) }
            .filter { $0.element.contains(dataAccessor + "(&") }
            .map { Hit(file: file, line: $0.offset + 1, reason: reason) }
    }

    static func isComment(_ line: String) -> Bool { line.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
}

// MARK: - DuckDBPointerLifetimeTests

/// The ratchet itself, plus the fixtures that prove the scanner is wired rather than silently empty.
@Suite("DuckDB cell bytes are copied while the pointer into the cell is still valid")
struct DuckDBPointerLifetimeTests {

    private static var sourcesRoot: URL {
        TestPackagePaths.packageRoot().appending(path: "Sources", directoryHint: .isDirectory)
    }

    @Test("no source reads a duckdb cell's bytes through a pointer that outlives the call")
    func cellPointersDoNotOutliveTheirCall() throws {
        let hits = try DuckDBPointerLifetime.scan(sourcesRoot: Self.sourcesRoot)
        #expect(hits.isEmpty, "\(hits)")
    }

    /// Without this, a walk that found nothing would report the same empty result as a clean tree — the
    /// silent-empty-walk trap this package's other ratchets guard against.
    @Test("the scan really reads this package's sources")
    func theScanReadsTheTree() throws {
        let files = try DuckDBPointerLifetime.files(in: Self.sourcesRoot)
        #expect(files.count >= 20, "the walk found \(files.count) Swift files under Sources/, which is not this package")
        #expect(files.contains { $0.lastPathComponent == "DuckDBCAPIDriver.swift" })
    }

    @Test("the unsafe call shape is reported with its line")
    func unsafeShapeIsReported() {
        let source = "var cell = cell\nlet p = \(DuckDBPointerLifetime.dataAccessor)(&cell)\nreturn copy(p)\n"
        let hits = DuckDBPointerLifetime.scanText(source, at: "Fixture.swift")
        #expect(hits.count == 1)
        #expect(hits.first?.line == 2)
    }

    @Test("a pointer owned by a scope is not reported")
    func scopedPointerIsAccepted() {
        let source = "\(DuckDBPointerLifetime.scopedPointer)(to: &cell) { p in\n"
            + "    \(DuckDBPointerLifetime.dataAccessor)(p)\n}\n"
        #expect(DuckDBPointerLifetime.scanText(source, at: "Fixture.swift").isEmpty)
    }

    @Test("prose describing the unsafe shape is not a call")
    func commentIsNotACall() {
        let source = "// never write \(DuckDBPointerLifetime.dataAccessor)(&cell) and read after the call\n"
        #expect(DuckDBPointerLifetime.scanText(source, at: "Fixture.swift").isEmpty)
    }
}
