# Testing

Tests run through kagami: `kagami test --all --strict` (every declared scope), or `kagami test --scope <scope> --strict`; scopes from `kagami test --scopes`. Never a bare `swift test`, except on Linux where kagami has no path yet: `.woodpecker/linux-build.yml` runs `swift test` there after `Scripts/install-libduckdb.sh` ([duckdb.md](duckdb.md)).

## Live Postgres

Every scope is green without a database. The live-Postgres tests (`BackendKitSQLTests`, `BackendKitPostgresTests`) SKIP unless `BACKENDKIT_LIVE_TESTS=1`. The switch is `LiveEnvKey.liveTests`, read through `LiveDatabase` (BackendKitTestSupport) from an injected `TypedEnvironment`. The connection is `PostgresConnectionConfig(environment:firstChoicePrefix: "SHIKKI_DB_")`, so `shikki-db` at `127.0.0.1:5433` works out of the box.

**A skip is not a pass.** `.enabled(if:)` on a false condition removes a test from the run rather than reporting it, and `XCTSkipUnless` prints a line nobody reads, so a suite stays green while proving nothing about Postgres. BackendKit 0.3.0 shipped that way: five live tests never executed, and the parameterised resource suites quietly dropped Postgres as an engine (`ResourceEngine.available`). Treat "N/N passed" as a claim about the engines that actually ran.

### Running them locally

```sh
eval "$(Scripts/live-postgres.sh up)"      # scratch podman Postgres on :55432, prints the env to export
kagami test --all --strict
Scripts/live-postgres.sh down
```

The container is scratch — a tmpfs data directory, no volume — and each test creates and drops its own uniquely named table, so nothing it holds matters. `Scripts/live-postgres.sh env` reprints the environment for a container already up.

### In CI

`.woodpecker/linux-build.yml` declares a `postgres` service, points the test step at it with libpq's own variables, and then **asserts by name that every live test ran** (`Scripts/assert-live-tests-ran.sh`). With a database declared, a live test that did not run is a misconfiguration and fails the job; it reports `N run, M skipped` either way. A skip is therefore only possible where no service is declared at all.

There is **no MySQL** in this package — no product, no dependency, no test. The only mention is prose in `MigrationLedgerContract`, describing what a future adapter would need. A MySQL service would have nothing to connect to.

## One process on Linux, one process per scope on macOS

The two gates do not isolate the same way, and the difference is a real source of red:

- **macOS** runs `kagami test --scope <scope>`, so each scope gets its own process. Two suites in different test targets never share process state.
- **Linux** runs `swift test`, which links every test target of the package into ONE binary (`BackendKitPackageTests.xctest`) and lets Swift Testing run the suites in parallel. Everything process-global is shared.

`Container.default` is process-global, and a cache captures it: `ResolvedJSONCoding` (what `.cache` resolves to) remembers the container that was default when the cache was built and asks it for the codec at every encode. So a suite that swaps or resets the default container takes the codec away from a cache another target built, and the victim fails with `No JSONCoding is registered under 'cache'` — on Linux only, and on whichever suite happened to be in flight.

That is Woodpecker pipeline 55 (commit `18f0e02`): `RepositoryContainerSwapTests` (BackendKitSQLite) used `DI.configure` with no codec assembly and `DI.reset()`, and `SQLCacheBackingConformanceTests` (BackendKitResource) failed for whichever engine was running. The rule, held by `DICodecHygieneTests`:

- a test that swaps the default container assembles `CoreKitJSONCodecAssembly` into it;
- a test that resets calls CoreKit's `resetDIKeepingFleetCodecs()`, never the plain `reset()`.

Both replacements ship in CoreKit's `CoreKitTestSupport`; neither is a BackendKit invention.

## Conventions

- Tests locate the package with CoreKit's `TestPackagePaths` and write only under `TestScratch` (the package's git-ignored `.tests/`). `FleetRatchetsTests` holds both rules, plus the `TaskDeadline` rule, across `Sources/` and `Tests/`.
- The reconnect ladder (`ReconnectPolicy`) is driven by CoreKit's `FakeDrainClock`: no test sleeps in real time.
- The kagami scope floors in `.kagami/scopes.override.toml` are the counts that pass with no server.
