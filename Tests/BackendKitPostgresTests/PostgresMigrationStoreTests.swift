import BackendKitMigrations
import CoreKit
import CoreKitTestSupport
import Foundation
import Logging
import PostgresNIO
import Testing
@testable import BackendKitCore
@testable import BackendKitPostgres

// MARK: - PostgresMigrationStoreTests
//
// T-16 (spec c8b11718, phase 6): "apply with a throwing post-apply ledger
// read — transaction rolled back, connection clean, error surfaced".
//
// WHAT IS DOUBLED AND WHAT IS NOT, because BR-EC-02 asks for the artefact and
// not a re-implementation of it. The code under test here is the SHIPPED
// `MigrationApplyRunner` — the same type `PostgresMigrationStore.applyMigration`
// calls in production — and the SHIPPED `MigrationLedger` rules it delegates
// to. The only double is `MigrationSession`, the two-method driver boundary:
// a statement recorder in place of a leased `PostgresConnection`. Nothing in
// the ordering, the comparison or the error mapping is re-stated by the test.
//
// The driver half (`PostgresMigrationSession`, and `appliedMigrationVersions`'
// 42P01 reading) cannot be exercised without a server, so it is covered by the
// two live-gated suites at the bottom — both READ-ONLY, so running them cannot
// touch the fleet's real ledger.

@Suite("MigrationApplyRunner — one guarded transaction, rolled back on every throw")
struct PostgresMigrationStoreTests {

    // MARK: - Fixtures

    /// A well-formed migration: it creates something, then registers itself
    /// under its own filename, which is what BR-MIG-04 requires.
    static func wellFormedSQL(version: String) -> String {
        """
        CREATE TABLE demo_widget (id uuid PRIMARY KEY);
        INSERT INTO schema_migrations (version) VALUES ('\(version)');
        """
    }

    /// The headline defect the rule exists for: the file's name says one
    /// version and its body registers another (048_spec → 048_spec_v2).
    static func foreignVersionSQL(registering other: String) -> String {
        """
        CREATE TABLE demo_widget (id uuid PRIMARY KEY);
        INSERT INTO schema_migrations (version) VALUES ('\(other)');
        """
    }

    static let fileName = "0001_demo_widget.sql"
    static let version = "0001_demo_widget"

    private static func logger() -> Logger { Logger(label: "test.backendkit.migrations") }

    // MARK: - Refusal before anything reaches the server

    @Test("a file that registers a foreign version is refused with nothing sent to the server")
    func foreignVersionIsRefusedBeforeAnyStatement() async throws {
        let session = RecordingSession(ledger: [])
        await #expect(throws: MigrationApplyError.self) {
            try await MigrationApplyRunner.apply(
                fileNamed: Self.fileName,
                sql: Self.foreignVersionSQL(registering: "0001_demo_widget_v2"),
                session: session,
                logger: Self.logger()
            )
        }
        let statements = await session.statements
        let reads = await session.reads
        #expect(statements.isEmpty)
        #expect(reads == 0)
    }

    @Test("the refusal names the violation, not a generic driver failure")
    func refusalCarriesTheViolation() async throws {
        let session = RecordingSession(ledger: [])
        do {
            _ = try await MigrationApplyRunner.apply(
                fileNamed: Self.fileName,
                sql: Self.foreignVersionSQL(registering: "0001_demo_widget_v2"),
                session: session,
                logger: Self.logger()
            )
            Issue.record("expected MigrationApplyError.ledgerViolation")
        } catch MigrationApplyError.ledgerViolation(let file, let violation) {
            #expect(file == Self.fileName)
            #expect(
                violation
                    == .registersForeignVersion(
                        file: Self.fileName,
                        registered: "0001_demo_widget_v2",
                        expected: Self.version
                    )
            )
        }
    }

    // MARK: - The no-op

    @Test("a version already in the ledger is a no-op and opens no transaction")
    func alreadyAppliedIsANoop() async throws {
        let session = RecordingSession(ledger: [Self.version])
        let outcome = try await MigrationApplyRunner.apply(
            fileNamed: Self.fileName,
            sql: Self.wellFormedSQL(version: Self.version),
            session: session,
            logger: Self.logger()
        )
        #expect(outcome == .noop(version: Self.version))
        #expect(outcome.applied == false)
        let statements = await session.statements
        #expect(statements.isEmpty)
    }

    // MARK: - The happy path

    /// Three reads are expected: the no-op probe, then `before` and `after`, both inside the transaction.
    @Test("the apply is BEGIN, the file's statements, COMMIT — in that order")
    func happyPathIsOneGuardedTransaction() async throws {
        let session = RecordingSession(ledger: [])
        let outcome = try await MigrationApplyRunner.apply(
            fileNamed: Self.fileName,
            sql: Self.wellFormedSQL(version: Self.version),
            session: session,
            logger: Self.logger()
        )

        #expect(outcome.applied)
        #expect(outcome.version == Self.version)
        #expect(outcome.gained == [Self.version])
        #expect(outcome.lost.isEmpty)

        let statements = await session.statements
        #expect(statements.first == "BEGIN")
        #expect(statements.last == "COMMIT")
        #expect(statements.contains(where: { $0.contains("CREATE TABLE demo_widget") }))
        #expect(statements.contains(where: { $0.contains("INSERT INTO schema_migrations") }))
        let reads = await session.reads
        #expect(reads == 3)
    }

    /// Exactly one `BEGIN` and one `COMMIT` survive, and they are the runner's: the first and the last statement.
    @Test("the file's own BEGIN/COMMIT never reach the server — the runner owns the boundary")
    func theFilesOwnTransactionControlIsStripped() async throws {
        let session = RecordingSession(ledger: [])
        let sql = """
        BEGIN;
        CREATE TABLE demo_widget (id uuid PRIMARY KEY);
        INSERT INTO schema_migrations (version) VALUES ('\(Self.version)');
        COMMIT;
        """
        _ = try await MigrationApplyRunner.apply(
            fileNamed: Self.fileName,
            sql: sql,
            session: session,
            logger: Self.logger()
        )
        let statements = await session.statements
        #expect(statements.filter { $0 == "BEGIN" }.count == 1)
        #expect(statements.filter { $0 == "COMMIT" }.count == 1)
        #expect(statements.first == "BEGIN")
        #expect(statements.last == "COMMIT")
    }

    // MARK: - T-16: the throwing post-apply ledger read

    /// Read 1 is the no-op probe, read 2 is `before`, read 3 is `after` — the one this test makes throw.
    /// It is INSIDE the transaction, which is the whole point: a catch around only the DDL would leave the
    /// transaction open on a pooled connection.
    @Test("T-16: a throwing post-apply ledger read rolls back, never commits, and surfaces the error")
    func throwingPostApplyLedgerReadRollsBack() async throws {
        let session = RecordingSession(ledger: [], failOnRead: 3)
        do {
            _ = try await MigrationApplyRunner.apply(
                fileNamed: Self.fileName,
                sql: Self.wellFormedSQL(version: Self.version),
                session: session,
                logger: Self.logger()
            )
            Issue.record("expected MigrationApplyError.ledgerUnreadable")
        } catch MigrationApplyError.ledgerUnreadable(let file, _) {
            #expect(file == Self.fileName)
        }

        let statements = await session.statements
        #expect(statements.last == "ROLLBACK", "the transaction must be rolled back: \(statements)")
        #expect(!statements.contains("COMMIT"), "nothing may commit: \(statements)")
        #expect(statements.filter { $0 == "ROLLBACK" }.count == 1)
    }

    /// The `INSERT` after the failing `CREATE` must never have been sent.
    @Test("a statement that fails mid-apply rolls back and surfaces a driver failure")
    func failingStatementRollsBack() async throws {
        let session = RecordingSession(ledger: [], failOnStatementContaining: "CREATE TABLE")
        do {
            _ = try await MigrationApplyRunner.apply(
                fileNamed: Self.fileName,
                sql: Self.wellFormedSQL(version: Self.version),
                session: session,
                logger: Self.logger()
            )
            Issue.record("expected MigrationApplyError.driverFailed")
        } catch MigrationApplyError.driverFailed(let file, _) {
            #expect(file == Self.fileName)
        }

        let statements = await session.statements
        #expect(statements.last == "ROLLBACK")
        #expect(!statements.contains("COMMIT"))
        #expect(!statements.contains(where: { $0.contains("INSERT INTO schema_migrations") }))
    }

    // MARK: - What the ledger comparison catches

    /// `recordsItsOwnInserts: false` is the server shape where the INSERT silently did not take — an
    /// `ON CONFLICT DO NOTHING` against a row already there under another name, which is how five
    /// migrations reached the live database with no ledger row at all.
    @Test("a file that runs but never records its version is rolled back, not committed")
    func versionNotRecordedIsRolledBack() async throws {
        let session = RecordingSession(ledger: [], recordsItsOwnInserts: false)
        do {
            _ = try await MigrationApplyRunner.apply(
                fileNamed: Self.fileName,
                sql: Self.wellFormedSQL(version: Self.version),
                session: session,
                logger: Self.logger()
            )
            Issue.record("expected PostgresMigrationStoreError.versionNotRecorded")
        } catch PostgresMigrationStoreError.versionNotRecorded(let file, let expected, let gained) {
            #expect(file == Self.fileName)
            #expect(expected == Self.version)
            #expect(gained.isEmpty)
        }
        let statements = await session.statements
        #expect(statements.last == "ROLLBACK")
        #expect(!statements.contains("COMMIT"))
    }

    /// The file registers itself correctly, but applying it also retires somebody else's row — a cascade
    /// or a trigger the file never declared. BR-MIG-04 allows that only behind the header directive.
    @Test("a ledger row lost without an @ledger-registers: declaration is rolled back")
    func undeclaredLedgerChangeIsRolledBack() async throws {
        let session = RecordingSession(
            ledger: ["0000_pre_canonical"],
            retiresOnStatementContaining: "CREATE TABLE",
            retiring: "0000_pre_canonical"
        )
        do {
            _ = try await MigrationApplyRunner.apply(
                fileNamed: Self.fileName,
                sql: Self.wellFormedSQL(version: Self.version),
                session: session,
                logger: Self.logger()
            )
            Issue.record("expected PostgresMigrationStoreError.undeclaredLedgerChange")
        } catch PostgresMigrationStoreError.undeclaredLedgerChange(let file, let gained, let lost) {
            #expect(file == Self.fileName)
            #expect(gained == [Self.version])
            #expect(lost == ["0000_pre_canonical"])
        }
        let statements = await session.statements
        #expect(statements.last == "ROLLBACK")
        #expect(!statements.contains("COMMIT"))
    }

    // MARK: - The adapter owns no rules (BR-MIG-11)

    /// A hand-written `CREATE TABLE` or `SELECT` against the ledger is a SECOND shape of
    /// `schema_migrations`, the defect this spec exists to remove. The one shape comes from
    /// `MigrationLedgerContract.createTableSQL` and `.selectAllVersionsSQL`.
    @Test("the adapter writes no ledger DDL and no ledger SELECT of its own — both are the kit's")
    func theAdapterWritesNoLedgerSQLOfItsOwn() throws {
        let root = TestPackagePaths.sourcesRoot(ofModule: "BackendKitPostgres")
        guard FileManager.default.fileExists(atPath: root.path) else {
            Issue.record("Sources/BackendKitPostgres not found at \(root.path)")
            return
        }
        let hits = try Self.codeLines(under: root) { line in
            let lower = line.lowercased()
            if lower.contains("create table") { return true }
            return lower.contains("select version from")
        }
        #expect(hits.isEmpty, "ledger SQL hand-written in the adapter: \(hits)")
    }

    /// How a hit is labelled: the module's own sources directory, spelled once rather than built
    /// inline at the call site.
    private static let moduleSourcesLabel = "Sources/BackendKitPostgres"

    /// Non-comment, non-doc lines under `root`, matched by `predicate`.
    private static func codeLines(
        under root: URL,
        matching predicate: (String) -> Bool
    ) throws -> [String] {
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { return [] }
        var hits: [String] = []
        for case let relative as String in enumerator where relative.hasSuffix(".swift") {
            let contents = try String(
                contentsOf: root.appending(path: relative),
                encoding: .utf8
            )
            for (index, line) in contents.components(separatedBy: "\n").enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || trimmed.hasPrefix("///") { continue }
                if predicate(trimmed) {
                    hits.append("\(Self.moduleSourcesLabel)/\(relative):\(index + 1)")
                }
            }
        }
        return hits
    }
}

// MARK: - RecordingSession

/// The driver double: records every statement in order, and can be told to
/// fail at exactly the point a test is about.
///
/// An actor because the runner awaits it from a non-isolated context and the
/// test then reads what it recorded.
actor RecordingSession: MigrationSession {
    enum Failure: Error, Equatable {
        case ledgerReadFailed(read: Int)
        case statementFailed(String)
    }

    private(set) var statements: [String] = []
    private(set) var reads = 0
    private var ledger: Set<String>

    private let failOnRead: Int?
    private let failOnStatementContaining: String?
    private let recordsItsOwnInserts: Bool
    private let retiresOnStatementContaining: String?
    private let retiring: String?

    init(
        ledger: Set<String>,
        failOnRead: Int? = nil,
        failOnStatementContaining: String? = nil,
        recordsItsOwnInserts: Bool = true,
        retiresOnStatementContaining: String? = nil,
        retiring: String? = nil
    ) {
        self.ledger = ledger
        self.failOnRead = failOnRead
        self.failOnStatementContaining = failOnStatementContaining
        self.recordsItsOwnInserts = recordsItsOwnInserts
        self.retiresOnStatementContaining = retiresOnStatementContaining
        self.retiring = retiring
    }

    func readLedgerVersions() async throws -> Set<String> {
        reads += 1
        if reads == failOnRead { throw Failure.ledgerReadFailed(read: reads) }
        return ledger
    }

    func execute(_ statement: String) async throws {
        statements.append(statement)
        if let needle = failOnStatementContaining, statement.contains(needle) {
            throw Failure.statementFailed(statement)
        }
        if let needle = retiresOnStatementContaining,
           statement.contains(needle),
           let retired = retiring {
            ledger.remove(retired)
        }
        guard recordsItsOwnInserts, let registered = Self.registeredVersion(in: statement) else {
            return
        }
        ledger.insert(registered)
    }

    /// What `INSERT INTO schema_migrations … VALUES ('x')` writes. The server
    /// is what makes a ledger row appear, so the double does it too.
    private static func registeredVersion(in statement: String) -> String? {
        guard statement.lowercased().contains("insert into schema_migrations") else { return nil }
        let quoted = statement.split(separator: "'", omittingEmptySubsequences: false)
        guard quoted.count >= 2 else { return nil }
        return String(quoted[1])
    }
}

// MARK: - LiveLedgerTestEnvKey

/// The one switch these suites read, as a CoreKit `EnvironmentKey`
/// (BackendKit #2 review: no raw `environment["…"]`).
private enum LiveLedgerTestEnvKey: String, EnvironmentKey {
    case liveTests = "BACKENDKIT_LIVE_TESTS"
}

// MARK: - PostgresMigrationStoreLiveTests

/// The driver half, against a real server. Both tests are READ-ONLY: they
/// never apply a migration and never write a ledger row, so running them on a
/// machine with the fleet's database cannot touch the real
/// `schema_migrations`.
///
/// WHY NO LIVE APPLY TEST, stated rather than implied: the kit's
/// `MigrationLedger.verify` matches the literal `schema_migrations` in a
/// file's SQL, while `MigrationLedgerContract` parameterises the table a store
/// reads. A migration file that passes verification therefore always writes to
/// the real ledger, so an apply cannot be isolated to a throwaway table.
/// Exercising the live apply path needs a scratch database, which is a
/// harness this repo does not have — filed as such, not papered over.
@Suite("PostgresMigrationStore — live ledger reads (BACKENDKIT_LIVE_TESTS=1)")
struct PostgresMigrationStoreLiveTests {
    private static let environment = TypedEnvironment.current()

    static var isLive: Bool { environment.flag(LiveLedgerTestEnvKey.liveTests) }

    private static func store(
        ledger: MigrationLedgerContract,
        host: PostgresClientHost
    ) -> PostgresMigrationStore {
        PostgresMigrationStore(client: host.client, ledger: ledger)
    }

    private static func liveHost() -> PostgresClientHost {
        let connection = PostgresConnectionConfig(
            environment: environment,
            firstChoicePrefix: "SHIKKI_DB_"
        )
        return PostgresClientHost(connection: connection, reconnect: false)
    }

    /// Identity, proven on a ledger this test creates and fills itself: the version it put in reads back as that
    /// STRING, never as a count.
    ///
    /// It used to assert `!applied.isEmpty` against the shared `schema_migrations`, which made it a test of whether
    /// the machine's database happened to be populated. It passed on a developer box carrying fleet rows and failed
    /// on every scratch server, CI's included, so the live gate could not be switched on while it stood.
    ///
    /// The row is written directly rather than through `applyMigration`, because the apply path's static verifier
    /// requires the file to INSERT into `schema_migrations` by that literal name and so cannot be pointed at a
    /// private table. Reading is what this test is about, and the read goes through the contract's own SELECT.
    /// Its table is uniquely named and dropped, so the shared ledger is never touched.
    @Test("the applied set reads back by identity, not as a count", .enabled(if: isLive))
    func liveAppliedSetIsIdentity() async throws {
        let host = Self.liveHost()
        defer { host.close() }
        let suffix = Int.random(in: 100_000...999_999)
        let contract = MigrationLedgerContract(tableName: "backendkit_live_ledger_\(suffix)")
        let version = "0001_live_identity_\(suffix)"
        let store = Self.store(ledger: contract, host: host)
        try await store.createLedgerTableIfNeeded()
        defer {
            let client = host.client
            Task { try? await Self.drop(table: contract.tableName, client: client) }
        }

        _ = try await host.client.query(
            PostgresQuery(
                unsafeSQL: "INSERT INTO \(contract.tableName) (version) VALUES ('\(version)')",
                binds: PostgresBindings()))

        let applied = try await store.appliedMigrationVersions()
        #expect(applied.contains(version), "the ledger did not read back the version it holds")
        #expect(applied.allSatisfy { !$0.isEmpty })
    }

    /// `DROP TABLE IF EXISTS`, for the scratch tables the live tests make.
    private static func drop(table: String, client: PostgresClient) async throws {
        _ = try await client.query(PostgresQuery(unsafeSQL: "DROP TABLE IF EXISTS \(table)", binds: PostgresBindings()))
    }

    /// A table name nothing has ever created: the 42P01 path, which is the kit's "not bootstrapped"
    /// signal (BR-MIG-08).
    @Test("an absent ledger table reads as an empty set, not an error", .enabled(if: isLive))
    func liveAbsentLedgerIsNotBootstrapped() async throws {
        let host = Self.liveHost()
        defer { host.close() }
        let contract = MigrationLedgerContract(
            tableName: "backendkit_absent_ledger_\(Int.random(in: 100_000...999_999))"
        )
        let store = Self.store(ledger: contract, host: host)
        let applied = try await store.appliedMigrationVersions()
        #expect(applied.isEmpty)
    }
}
