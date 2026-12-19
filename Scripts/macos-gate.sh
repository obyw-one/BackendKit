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

# `Scripts/durable-home.sh` owns this, and `musl-cross.yml` uses the same script: the backend replaces HOME for
# EVERY step on this agent, so every gate that reads the maintainer's home needs one answer, not a copy each.
durable_home=$(bash "$script_dir/durable-home.sh") || exit "$EXIT_NO_DURABLE_HOME"

export HOME="$durable_home"
echo "macos-gate: kagami history home is $HOME/.kagami"

# A shard an earlier aborted run left behind, merged before this run writes, so it cannot be read as this run's
# evidence. Never fatal: an undrained shard is a stale row, not a reason to refuse to test.
kagami history drain >/dev/null 2>&1 || true

# 45 minutes, not the wrapper's default 20. Pipeline 96 waited the default out and exited 75 while two lanes held
# slots for long builds — a correct refusal, but the gate asking for a 20-minute window on a machine whose builds
# run for 35 is a gate that fails on traffic rather than on the code. The repository's pipeline timeout is 180 and
# a full matrix needs ~120, so 45 is what is left to spend waiting. Exceeding it is still a refusal, never a run
# beside another build.
exec env KAGAMI_LOCK_RETRY_MS=60000 WITH_BUILD_SLOT_OWNER=macos-gate WITH_BUILD_SLOT_WAIT=2700 \
    bash "$script_dir/with-build-slot.sh" kagami test --all --strict
