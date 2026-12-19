#!/bin/bash
# Run a command while holding this machine's build slot, then release it.
#
#   Scripts/with-build-slot.sh <command> [args...]
#
#   WITH_BUILD_SLOT_OWNER     what to record as the owner (default: with-build-slot.sh, plus CI_PIPELINE_NUMBER)
#   WITH_BUILD_SLOT_WAIT      seconds to wait for the slot (default: 1200)
#   WITH_BUILD_SLOT_DIR       the slot directory (default: <home>/.shikki/tmp/build-slot)
#
# Why a CI step needs this. The macOS gate runs UNCONTAINERIZED on the maintainer's Mac, the same machine where
# lanes build and run kagami against the same `~/.kagami` history. Two concurrent runs contend for that history's
# write lock, and a run whose history cannot be written exits 2 — "could not run" — even when every test passed.
# That is how develop went red the day the gate was first switched on for it: `26/26` green, `Write-lock busy past
# the retry budget`, scope reported as failed (Woodpecker pipelines 84 and 85, 2026-12-18).
#
# Exit 2 stays a failure, because an unrecorded run is not evidence. The contention is what gets removed: CI joins
# the machine's build-slot protocol (~/.shikki/tmp/BUILD-SLOT-PROTOCOL.md) instead of being its one exempt
# participant. The slot is taken with `mkdir`, which is atomic, and the owner file is written by the same command
# that creates the directory, so a crashed holder is recognisable rather than anonymous.
#
# A timeout FAILS rather than running anyway: running beside another build is the defect being fixed.
#
# EXIT CODES ARE THE DIAGNOSTIC. Woodpecker's step logs need an authenticated session to read, and this lane has
# none, so the only signal that reliably crosses that wall is the step's exit code. The script therefore keeps its
# own failures out of the range a test runner uses: 70 = the environment is unusable, 75 = the slot stayed busy.
# Anything else is the wrapped command's own status, passed through untouched. Pipeline 88 cost a blind round trip
# for want of this distinction.
set -u

readonly EXIT_BAD_ENVIRONMENT=70
readonly EXIT_SLOT_BUSY=75

# `$HOME` is not assumed. A CI agent may hand a step a minimal environment, and under `set -u` a bare `$HOME`
# there aborts the script before the first line of real work — from outside, indistinguishable from a failing
# gate. An unresolvable home is named as such instead.
home=${HOME:-}
if [ -z "$home" ]; then
    home=$(cd ~ 2>/dev/null && pwd) || home=""
fi
if [ -z "$home" ]; then
    echo "with-build-slot: HOME is unset and ~ does not resolve — cannot locate the slot" >&2
    exit "$EXIT_BAD_ENVIRONMENT"
fi

slot=${WITH_BUILD_SLOT_DIR:-$home/.shikki/tmp/build-slot}
budget=${WITH_BUILD_SLOT_WAIT:-1200}
owner=${WITH_BUILD_SLOT_OWNER:-with-build-slot.sh}
if [ -n "${CI_PIPELINE_NUMBER:-}" ]; then
    owner="$owner pipeline ${CI_PIPELINE_NUMBER}"
fi

if [ "$#" -lt 1 ]; then
    echo "with-build-slot: no command given" >&2
    exit "$EXIT_BAD_ENVIRONMENT"
fi

if ! mkdir -p "$(dirname "$slot")" 2>/dev/null; then
    echo "with-build-slot: cannot create $(dirname "$slot")" >&2
    exit "$EXIT_BAD_ENVIRONMENT"
fi

# Only ever unmakes what this process made: `release` is installed as a trap AFTER the slot is taken, so a run
# that waited and gave up cannot remove the holder's directory.
release() {
    if [ -f "$slot/owner" ]; then
        command rm -f -- "$slot/owner"
    fi
    rmdir -- "$slot" 2>/dev/null || true
}

waited=0
taken=no
while [ "$waited" -lt "$budget" ]; do
    if mkdir "$slot" 2>/dev/null; then
        printf 'owner=%s\npid=%s\ntaken=%s\n' "$owner" "$$" "$(date '+%F %T')" > "$slot/owner"
        taken=yes
        echo "with-build-slot: slot taken after ${waited}s by [$owner]"
        break
    fi
    sleep 10
    waited=$((waited + 10))
done

if [ "$taken" = no ]; then
    echo "with-build-slot: held by [$(head -1 "$slot/owner" 2>/dev/null)] for ${budget}s — refusing to run beside another build" >&2
    exit "$EXIT_SLOT_BUSY"
fi

trap release EXIT INT TERM

"$@"
