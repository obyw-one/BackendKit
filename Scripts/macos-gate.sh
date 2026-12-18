#!/bin/bash
# The macOS gate's entry point: run kagami over every scope, with a durable history home, holding the build slot.
#
#   Scripts/macos-gate.sh
#
# WHY THIS SCRIPT EXISTS — HOME. Woodpecker's `local` backend gives each step a THROWAWAY home under the system
# temp directory, and kagami refuses to put its history there (pipeline 88, step 5094, all 8 scopes):
#
#   HistoryStoreHome refused a sweep-zone path — kagami history MUST live outside the shikki sweep markers.
#   path: /var/folders/_f/…/T/woodpecker-local-286777712/home/.kagami, marker: /var/folders/
#   Fix: HOME must resolve to a location outside the sweep markers.
#
# The refusal is correct and must not be worked around. A gate's whole product is durable evidence, and
# `~/.kagami/history.db` is where the fleet reads whether a scope really passed. History written under
# /var/folders would be swept — the run would look recorded and leave nothing behind. `KAGAMI_SWEEP_MARKERS`
# could silence the check; that would buy a green step by discarding the thing the step is for.
#
# So HOME is pointed at the agent ACCOUNT's home, read from the directory service rather than hardcoded, and a
# home that is still inside a sweep zone fails the step loudly instead of running and recording nowhere.
#
# WHY THE SLOT. With HOME resolved, CI writes to the same `~/.kagami` the lanes on this machine use, so the gate
# now genuinely shares that history's write lock — a run that loses it exits 2, "could not run", whatever its
# tests did. The gate therefore takes the machine's build slot for the duration, like every lane does.
#
# EXIT CODES ARE THE DIAGNOSTIC, because the step log needs an authenticated session the lane does not have:
#   70  the environment is unusable          (Scripts/with-build-slot.sh)
#   71  no durable home — history would be swept
#   75  the build slot stayed busy           (Scripts/with-build-slot.sh)
#   *   kagami's own status, passed through: 1 = a scope failed, 2 = a scope could not run
set -u

readonly EXIT_NO_DURABLE_HOME=71

script_dir=$(cd "$(dirname "$0")" && pwd)

# The account's home, from the directory service. `$HOME` is not trusted here: that is the value the backend
# replaced. `id -un` names the user the agent actually runs as, so nothing is hardcoded to one machine.
account_home() {
    local user
    user=$(id -un 2>/dev/null) || return 1
    [ -n "$user" ] || return 1
    dscl . -read "/Users/$user" NFSHomeDirectory 2>/dev/null | awk 'NR == 1 { print $2 }'
}

durable_home=$(account_home) || durable_home=""
if [ -z "$durable_home" ] || [ ! -d "$durable_home" ]; then
    durable_home=${HOME:-}
fi

# The markers kagami refuses. Checked here too, so the failure names the cause instead of surfacing as eight
# identical scope errors a reader has to open a protected log to see.
case "$durable_home" in
    "" | /var/folders/* | /private/var/folders/* | /tmp/* | /private/tmp/*)
        echo "macos-gate: no durable home — kagami history would land in a sweep zone (resolved: '${durable_home:-unset}')" >&2
        echo "macos-gate: the agent account must have a real home directory; HOME from the backend was '${HOME:-unset}'" >&2
        exit "$EXIT_NO_DURABLE_HOME"
        ;;
esac

if [ ! -w "$durable_home" ]; then
    echo "macos-gate: resolved home '$durable_home' is not writable by $(id -un)" >&2
    exit "$EXIT_NO_DURABLE_HOME"
fi

export HOME="$durable_home"
echo "macos-gate: kagami history home is $HOME/.kagami"

# A shard an earlier aborted run left behind, merged before this run writes, so it cannot be read as this run's
# evidence. Never fatal: an undrained shard is a stale row, not a reason to refuse to test.
kagami history drain >/dev/null 2>&1 || true

exec env KAGAMI_LOCK_RETRY_MS=60000 WITH_BUILD_SLOT_OWNER=macos-gate \
    bash "$script_dir/with-build-slot.sh" kagami test --all --strict
