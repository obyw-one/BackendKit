#!/bin/bash
# Fail unless every live-database test actually executed, and report the tally.
#
#   Scripts/assert-live-tests-ran.sh TEST_OUTPUT_FILE
#
# Why by name, and why a failure: `.enabled(if:)` on a false condition does not report a skip in Swift Testing, it
# removes the test from the run, and XCTSkipUnless prints a skip nobody reads. Either way the suite stays green while
# proving nothing, which is how BackendKit 0.3.0 shipped with four live tests never executed. With a server declared,
# a live test that did not run is a misconfiguration, so it stops the job instead of passing quietly.
#
# Matching is on the test titles as Swift Testing and XCTest print them. A renamed test fails here, loudly, which is
# the intended failure: this file and the test titles are one pair, and the error says which name went missing.
set -u

output=${1:?usage: assert-live-tests-ran.sh TEST_OUTPUT_FILE}
[ -f "$output" ] || { echo "assert-live-tests-ran: no such file: $output" >&2; exit 1; }

live_tests=(
    "save / get / list / delete round-trip against a live Postgres"
    "save / get / list / delete round-trip, hostile string survives as data"
    "the applied set reads back by identity, not as a count"
    "an absent ledger table reads as an empty set, not an error"
    "testPostgresDriverConformance"
)

missing=0
ran=0
for title in "${live_tests[@]}"; do
    if grep -qF -- "$title" "$output"; then
        ran=$((ran + 1))
    else
        echo "assert-live-tests-ran: DID NOT RUN — $title" >&2
        missing=$((missing + 1))
    fi
done

echo "assert-live-tests-ran: ${ran} run, ${missing} skipped, of ${#live_tests[@]} live-database tests"

if [ "$missing" -ne 0 ]; then
    cat >&2 <<'EOF'
assert-live-tests-ran: a live test did not run while a database was declared for this job.
  * the service may not be reachable (check the wait-for-postgres step), or
  * BACKENDKIT_LIVE_TESTS is not set to 1 in this step's environment, or
  * a test was renamed and this script's list was not updated with it.
EOF
    exit 1
fi

postgres_cases=$(grep -cE 'engine → postgres' "$output" || true)
echo "assert-live-tests-ran: ${postgres_cases} parameterised resource case(s) reached the postgres engine"
if [ "$postgres_cases" -eq 0 ]; then
    echo "assert-live-tests-ran: the resource suites never reached postgres; ResourceEngine.available dropped it" >&2
    exit 1
fi
