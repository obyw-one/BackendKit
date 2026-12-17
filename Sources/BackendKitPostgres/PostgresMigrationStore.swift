import BackendKitCore
import BackendKitMigrations
import Foundation
import Logging
import PostgresNIO

// MARK: - PostgresMigrationStore
//
// The fleet's Postgres migration adapter (spec c8b11718 W6, BR-MIG-12):
// "`MigrationStore` (read applied set, apply one file transactionally, report
// `applied/gained/lost`): `BackendKitPostgres.PostgresMigrationStore` over
// postgres-nio (ShikkiMCP + shikki), libsql in DataKit, SQLite in shi-qa."
//
// WHAT IT OWNS AND WHAT IT DOES NOT. The adapter owns the driver: the pinned
// connection, the transaction, the 42P01 reading, the row decode. It owns NO
// rules. The naming rule (BR-MIG-04), the static verification of what a file
// declares, the statement split, the identity gate and — this one matters —
// the ledger table's DDL all come from `BackendKitMigrations`'
// `MigrationLedger` / `MigrationLedgerContract`. An adapter that wrote its
// own `CREATE TABLE schema_migrations` would be a second shape of the ledger,
// which is the disease the spec exists to cure. `LedgerDDLIsTheKitsTests`
// scans this directory to keep it that way.
//
// EXTRACTED, NOT INVENTED. The transaction shape below is ShikkiMCP's
// `PostgresDBClient.applyMigration` (c8b11718 W2, shipped and running against
// the live ledger) moved behind the kit's protocol. Two deliberate changes:
//
//   1. The apply runs through `MigrationSession` — two methods, read the
//      ledger and execute one statement — instead of straight onto
//      `PostgresConnection`. The ordering rules (nothing before BEGIN, the
//      post-apply read INSIDE the guarded region, ROLLBACK on every throw,
//      COMMIT on none) are then assertable without a server, which is what
//      T-16 asks for. The seam is at the DRIVER boundary only: the shipped
//      `MigrationApplyRunner` is the code both the tests and production run.
//   2. `postgres-nio`'s own `withTransaction` is NOT used. The apply has to
//      read the ledger before and after inside the same transaction to report
//      `gained`/`lost`, and has to refuse and roll back on what it finds
//      there — a decision the driver's helper cannot make for us.
//
// ON THE FILE'S OWN BEGIN/COMMIT. `MigrationLedger.applicableStatements`
// strips them, and that is a change of custody rather than of semantics: left
// in, a file's `COMMIT` would close the runner's transaction half-way through
// and take its rollback with it.

/// What a migration apply found wrong that is not a driver failure and not a
/// static violation.
///
/// `BackendKitMigrations.MigrationApplyError` covers the three cases every engine
/// shares (a ledger violation, a driver failure, an unreadable ledger). These
/// two are what the ledger comparison inside the transaction can discover, and
/// one is reading the file at all. Each is thrown AFTER the transaction has
/// been rolled back.
public enum PostgresMigrationStoreError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The file ran without recording the version its filename claims, so it
    /// would be applied again on the next run, forever.
    case versionNotRecorded(file: String, expected: String, gained: [String])
    /// The file moved rows in the ledger it never declared (BR-MIG-04's
    /// `@ledger-registers:` header is the only way to declare one).
    case undeclaredLedgerChange(file: String, gained: [String], lost: [String])
    /// The `.sql` file could not be read from disk.
    case unreadableFile(path: String, reason: String)

    public var description: String {
        switch self {
        case .versionNotRecorded(let file, let expected, let gained):
            "\(file) applied but the ledger never gained '\(expected)' (gained: \(gained.joined(separator: ", ")))"
        case .undeclaredLedgerChange(let file, let gained, let lost):
            "\(file) changed the ledger in ways it did not declare — gained \(gained), lost \(lost)"
        case .unreadableFile(let path, let reason):
            "migration unreadable at \(path): \(reason)"
        }
    }
}

/// One pinned session an apply runs on — the adapter's only driver seam.
///
/// Deliberately two methods: everything else the apply does is a rule, and a
/// rule lives in the kit.
protocol MigrationSession: Sendable {
    /// The ledger's versions, read through the contract's own SELECT.
    func readLedgerVersions() async throws -> Set<String>
    /// Send one statement. Transaction control is a statement like any other,
    /// so `BEGIN` / `COMMIT` / `ROLLBACK` are visible to whoever holds the
    /// session.
    func execute(_ statement: String) async throws
}

/// `MigrationSession` over one leased `PostgresConnection`.
struct PostgresMigrationSession: MigrationSession {
    let connection: PostgresConnection
    let ledger: MigrationLedgerContract
    let logger: Logger

    func readLedgerVersions() async throws -> Set<String> {
        let rows = try await connection.query(
            PostgresQuery(unsafeSQL: ledger.selectAllVersionsSQL),
            logger: logger
        )
        var found: Set<String> = []
        for try await version in rows.decode(String.self) { found.insert(version) }
        return found
    }

    func execute(_ statement: String) async throws {
        _ = try await connection.query(PostgresQuery(unsafeSQL: statement), logger: logger)
    }
}

/// The apply itself: engine-agnostic, driver-free, and the code path
/// production runs (BR-MIG-10, BR-MIG-12).
enum MigrationApplyRunner {
    /// Statement text for the transaction boundary. Not a rule — the three
    /// words every SQL engine in the fleet spells the same way.
    enum TransactionStatement {
        static let begin = "BEGIN"
        static let commit = "COMMIT"
        static let rollback = "ROLLBACK"
    }

    /// Apply `sql` as the migration named `fileName`.
    ///
    /// Order, and every step of it is load-bearing:
    ///   1. verify the file statically — a violation is refused with NOTHING
    ///      sent to the server (BR-MIG-04);
    ///   2. read the ledger — a version already there is a no-op, and no
    ///      transaction is opened;
    ///   3. `BEGIN`, read the ledger again INSIDE it, run the file's
    ///      statements, read it a third time, compare;
    ///   4. `COMMIT` only if the comparison holds. Any throw between 3 and 4
    ///      rolls back before it propagates (BR-MIG-10).
    static func apply<Session: MigrationSession>(
        fileNamed fileName: String,
        sql: String,
        session: Session,
        logger: Logger
    ) async throws -> MigrationApplyOutcome {
        let declaration = MigrationLedger.declaration(forFileNamed: fileName, sql: sql)
        do {
            try MigrationLedger.verify(fileNamed: fileName, sql: sql)
        } catch let violation as MigrationLedger.Violation {
            throw MigrationApplyError.ledgerViolation(file: fileName, violation: violation)
        }

        let alreadyApplied = try await readLedgerBeforeTransaction(session, fileName: fileName)
        if alreadyApplied.contains(declaration.version) {
            return .noop(version: declaration.version)
        }

        let declared = versionsThisFileMayRegister(declaration)
        let statements = MigrationLedger.applicableStatements(sql)

        do {
            try await session.execute(TransactionStatement.begin)
        } catch {
            throw MigrationApplyError.driverFailed(file: fileName, underlying: error)
        }

        do {
            let before = try await readLedgerInsideTransaction(session, fileName: fileName)
            for statement in statements {
                do {
                    try await session.execute(statement)
                } catch {
                    throw MigrationApplyError.driverFailed(file: fileName, underlying: error)
                }
            }
            let after = try await readLedgerInsideTransaction(session, fileName: fileName)

            let gained = after.subtracting(before).sorted()
            let lost = before.subtracting(after).sorted()

            guard after.contains(declaration.version) else {
                throw PostgresMigrationStoreError.versionNotRecorded(
                    file: fileName,
                    expected: declaration.version,
                    gained: gained
                )
            }
            guard ledgerChangeWasDeclared(gained: gained, lost: lost, declared: declared, by: declaration)
            else {
                throw PostgresMigrationStoreError.undeclaredLedgerChange(
                    file: fileName,
                    gained: gained,
                    lost: lost
                )
            }

            do {
                try await session.execute(TransactionStatement.commit)
            } catch {
                throw MigrationApplyError.driverFailed(file: fileName, underlying: error)
            }
            return MigrationApplyOutcome(
                version: declaration.version,
                applied: true,
                gained: gained,
                lost: lost
            )
        } catch {
            await rollback(session, fileName: fileName, logger: logger)
            throw error
        }
    }

    /// A ledger read inside the transaction. Its failure is
    /// `ledgerUnreadable`, not `driverFailed`: it is the defect a `try/catch`
    /// around only the DDL hides, and the one that used to leave a
    /// transaction open on a pooled connection (panel e7061336, Dangerous).
     /// The ledger as it stands BEFORE any transaction is opened.
    ///
    /// Read here rather than inside: an already-applied version must not cost a transaction, and a ledger
    /// that cannot be read at all is a driver failure, never the post-apply `ledgerUnreadable`.
    private static func readLedgerBeforeTransaction<Session: MigrationSession>(
        _ session: Session,
        fileName: String
    ) async throws -> Set<String> {
        do {
            return try await session.readLedgerVersions()
        } catch {
            throw MigrationApplyError.driverFailed(file: fileName, underlying: error)
        }
    }

    /// What this file is allowed to put in the ledger: its own version, plus whatever its
    /// `@ledger-registers:` header declared.
    private static func versionsThisFileMayRegister(_ declaration: MigrationLedger.Declaration) -> Set<String> {
        var declared = Set(declaration.allowances.map(\.version))
        declared.insert(declaration.version)
        return declared
    }

    /// Whether the rows the file gained and lost are ones it declared: it may register itself and whatever
    /// it declared, and may retire a row only if it said it reconciles the ledger (BR-MIG-04).
    private static func ledgerChangeWasDeclared(
        gained: [String],
        lost: [String],
        declared: Set<String>,
        by declaration: MigrationLedger.Declaration
    ) -> Bool {
        Set(gained).isSubset(of: declared) && (lost.isEmpty || declaration.mutatesOtherRows)
    }

   private static func readLedgerInsideTransaction<Session: MigrationSession>(
        _ session: Session,
        fileName: String
    ) async throws -> Set<String> {
        do {
            return try await session.readLedgerVersions()
        } catch {
            throw MigrationApplyError.ledgerUnreadable(file: fileName, underlying: error)
        }
    }

    /// Roll back, and say so loudly if the rollback itself fails — a
    /// connection that cannot roll back must not go back to the pool as if it
    /// were clean.
    private static func rollback<Session: MigrationSession>(
        _ session: Session,
        fileName: String,
        logger: Logger
    ) async {
        do {
            try await session.execute(TransactionStatement.rollback)
        } catch {
            logger.error("applyMigration \(fileName): ROLLBACK failed — \(error)")
        }
    }
}

/// The fleet's Postgres `MigrationStore` (BR-MIG-12).
///
/// ```swift
/// let host = PostgresClientHost(connection: connection)
/// let store = PostgresMigrationStore(client: host.client)
/// let shipped = try MigrationManifest.versions(in: directory)
/// for name in try await store.missing(from: shipped) { … }
/// ```
///
/// `missing(from:)` is the kit's identity gate (BR-MIG-08) and comes free with
/// the protocol conformance — this type never counts rows.
public struct PostgresMigrationStore: MigrationStore {
    // MARK: - Dependencies

    private let client: PostgresClient
    private let ledger: MigrationLedgerContract
    private let logger: Logger

    // MARK: - Init

    /// - Parameters:
    ///   - client: the `PostgresClient` from a `PostgresClientHost`.
    ///   - ledger: the ledger-table contract. Defaults to the fleet's
    ///     `schema_migrations`; a plugin or a test names its own table here
    ///     and the DDL still comes from the kit (BR-MIG-11).
    ///   - logger: where a failed ROLLBACK goes. Default label:
    ///     `"backendkit.postgres.migrations"`.
    public init(
        client: PostgresClient,
        ledger: MigrationLedgerContract = MigrationLedgerContract(),
        logger: Logger = Logger(label: "backendkit.postgres.migrations")
    ) {
        self.client = client
        self.ledger = ledger
        self.logger = logger
    }

    // MARK: - MigrationStore

    /// Every version in the ledger, by identity — never a count (BR-MIG-08).
    ///
    /// An absent ledger table (SQLSTATE 42P01) is an EMPTY set, which is the
    /// kit's "not bootstrapped" signal. It is not an error, and it is not the
    /// same as a ledger that exists and lacks a shipped version: that one is
    /// degraded, and `missing(from:)` names which rows.
    public func appliedMigrationVersions() async throws -> Set<String> {
        do {
            let rows = try await client.query(
                PostgresQuery(unsafeSQL: ledger.selectAllVersionsSQL),
                logger: logger
            )
            var found: Set<String> = []
            for try await version in rows.decode(String.self) { found.insert(version) }
            return found
        } catch let error as PSQLError {
            if error.serverInfo?[.sqlState] == Self.undefinedTableSQLState { return [] }
            throw error
        }
    }

    @discardableResult
    public func applyMigration(at url: URL) async throws -> MigrationApplyOutcome {
        let sql: String
        do {
            sql = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw PostgresMigrationStoreError.unreadableFile(
                path: url.path,
                reason: "\(error)"
            )
        }
        return try await applyMigration(named: url.lastPathComponent, sql: sql)
    }

    // MARK: - Applying by name

    /// Apply `sql` as the migration named `fileName`, on one pinned
    /// connection inside one transaction (BR-MIG-10).
    @discardableResult
    public func applyMigration(named fileName: String, sql: String) async throws
        -> MigrationApplyOutcome {
        let ledger = ledger
        let logger = logger
        return try await client.withConnection { connection in
            try await MigrationApplyRunner.apply(
                fileNamed: fileName,
                sql: sql,
                session: PostgresMigrationSession(
                    connection: connection,
                    ledger: ledger,
                    logger: logger
                ),
                logger: logger
            )
        }
    }

    // MARK: - Bootstrapping the ledger

    /// Create the ledger table if it is absent, with the kit's DDL.
    ///
    /// Not called implicitly by `applyMigration`: an empty ledger means "not
    /// bootstrapped" (BR-MIG-08) and a host decides when to cross that line —
    /// silently creating the table on the first apply is how a mistyped table
    /// name becomes a second, empty ledger nobody is reading.
    public func createLedgerTableIfNeeded() async throws {
        _ = try await client.query(
            PostgresQuery(unsafeSQL: ledger.createTableSQL),
            logger: logger
        )
    }

    // MARK: - Constants

    /// `undefined_table` — Postgres' code for "relation does not exist".
    static let undefinedTableSQLState = "42P01"
}
