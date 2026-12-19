import Foundation
import Testing

@testable import BackendKitMigrations

// MARK: - MigrationLedgerContractTableNameTests

/// The same migration file, verified under a non-default ledger table name.
///
/// `MigrationLedgerContract` carries `tableName` and `SQLMigrationStore` honoured it, while every check in
/// ``MigrationLedger`` matched the literal `schema_migrations`. That failed in BOTH directions: a file
/// registering itself in the configured table was reported as registering nothing, and an `UPDATE` against
/// that table was invisible to the rule that forbids a migration reconciling the ledger from inside its own
/// body. A verifier that invents violations AND misses them is worse than one that refuses to run.
@Suite("the ledger rules read the contract's table name, not a literal")
struct MigrationLedgerContractTableNameTests {

    private static let renamed = MigrationLedgerContract(tableName: "my_ledger")
    private static let standard = MigrationLedgerContract()

    private func registration(into table: String, version: String = "001_initial") -> String {
        """
        CREATE TABLE widget (id INTEGER PRIMARY KEY);
        INSERT INTO \(table) (version) VALUES ('\(version)');
        """
    }

    // MARK: A file that registers itself in the configured table is accepted

    @Test("a file registering into the configured table passes")
    func registrationIntoTheConfiguredTableIsAccepted() throws {
        try MigrationLedger.verify(
            fileNamed: "001_initial.sql",
            sql: registration(into: "my_ledger"),
            contract: Self.renamed)
    }

    /// The false violation: before this, the file above was reported as never registering itself, which
    /// reads as "it would re-apply on every run" — a correct migration accused of being broken.
    @Test("the same file under the default contract is reported, and names the table it looked in")
    func registrationIntoAnotherTableIsRefused() {
        do {
            try MigrationLedger.verify(
                fileNamed: "001_initial.sql",
                sql: registration(into: "my_ledger"),
                contract: Self.standard)
            Issue.record("expected a violation")
        } catch let violation as MigrationLedger.Violation {
            #expect(violation.description.contains("schema_migrations"))
            #expect(violation.description.contains("001_initial"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("the default contract still accepts the fleet's own table, unchanged")
    func defaultContractIsUnchanged() throws {
        try MigrationLedger.verify(
            fileNamed: "001_initial.sql",
            sql: registration(into: "schema_migrations"))
    }

    // MARK: The missed violation

    /// The dangerous direction: a migration rewriting other ledger rows is supposed to be refused unless it
    /// declares `-- @ledger-registers:`. Under a renamed table that rule silently stopped applying.
    @Test("an undeclared rewrite of the configured table is caught")
    func undeclaredMutationOfTheConfiguredTableIsCaught() {
        let sql = """
            INSERT INTO my_ledger (version) VALUES ('002_retire');
            UPDATE my_ledger SET version = '002_retire' WHERE version = '001_initial';
            """
        #expect(throws: MigrationLedger.Violation.self) {
            try MigrationLedger.verify(fileNamed: "002_retire.sql", sql: sql, contract: Self.renamed)
        }
    }

    @Test("a declared rewrite of the configured table is allowed")
    func declaredMutationOfTheConfiguredTableIsAllowed() throws {
        let sql = """
            -- @ledger-registers: 001_initial — retires the pre-canonical row
            INSERT INTO my_ledger (version) VALUES ('002_retire');
            UPDATE my_ledger SET version = '002_retire' WHERE version = '001_initial';
            """
        try MigrationLedger.verify(fileNamed: "002_retire.sql", sql: sql, contract: Self.renamed)
    }

    // MARK: Reading a declaration

    @Test("a declaration reads the versions written into the configured table")
    func declarationReadsTheConfiguredTable() {
        let declaration = MigrationLedger.declaration(
            forFileNamed: "001_initial.sql",
            sql: registration(into: "my_ledger"),
            contract: Self.renamed)
        #expect(declaration.registers == ["001_initial"])
        #expect(!declaration.mutatesOtherRows)
    }

    @Test("a declaration under the wrong contract reads nothing from the file")
    func declarationUnderTheWrongContractReadsNothing() {
        let declaration = MigrationLedger.declaration(
            forFileNamed: "001_initial.sql",
            sql: registration(into: "my_ledger"),
            contract: Self.standard)
        #expect(declaration.registers.isEmpty)
    }

    @Test("a rewrite of the configured table is seen as a rewrite")
    func declarationSeesTheMutation() {
        let sql = """
            INSERT INTO my_ledger (version) VALUES ('002_retire');
            DELETE FROM my_ledger WHERE version = '001_initial';
            """
        let renamed = MigrationLedger.declaration(
            forFileNamed: "002_retire.sql", sql: sql, contract: Self.renamed)
        let standard = MigrationLedger.declaration(
            forFileNamed: "002_retire.sql", sql: sql, contract: Self.standard)
        #expect(renamed.mutatesOtherRows)
        #expect(!standard.mutatesOtherRows, "the default contract has no business reading my_ledger")
    }

    // MARK: Branching

    @Test("branching on the configured table is refused")
    func branchOnTheConfiguredTableIsRefused() {
        let sql = """
            IF EXISTS (SELECT 1 FROM my_ledger WHERE version = '001_initial') THEN
                INSERT INTO my_ledger (version) VALUES ('002_retire');
            END IF;
            """
        #expect(throws: MigrationLedger.Violation.self) {
            try MigrationLedger.verify(fileNamed: "002_retire.sql", sql: sql, contract: Self.renamed)
        }
    }

    // MARK: Case

    /// SQL is case-insensitive about identifiers, and the scan lowercases the statement; a contract written
    /// in capitals must still match.
    @Test("the table name matches whatever case the contract and the file are written in")
    func tableNameIsCaseInsensitive() throws {
        try MigrationLedger.verify(
            fileNamed: "001_initial.sql",
            sql: registration(into: "MY_LEDGER"),
            contract: MigrationLedgerContract(tableName: "my_ledger"))
        try MigrationLedger.verify(
            fileNamed: "001_initial.sql",
            sql: registration(into: "my_ledger"),
            contract: MigrationLedgerContract(tableName: "MY_LEDGER"))
    }
}
