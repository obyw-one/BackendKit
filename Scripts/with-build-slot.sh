#!/bin/bash
# Run a command while holding this machine's build slot, then release it.
#
#   Scripts/with-build-slot.sh <command> [args...]
#
#   WITH_BUILD_SLOT_OWNER     what to record as the owner (default: "with-build-slot.sh")
#   WITH_BUILD_SLOT_WAIT      seconds to wait for the slot (default: 1200)
#   WITH_BUILD_SLOT_DIR       the slot directory (default: $HOME/.shikki/tmp/build-slot)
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
set -u

slot=${WITH_BUILD_SLOT_DIR:-$HOME/.shikki/tmp/build-slot}
owner=${WITH_BUILD_SLOT_OWNER:-with-build-slot.sh}
budget=${WITH_BUILD_SLOT_WAIT:-1200}

[ "$#" -ge 1 ] || { echo "with-build-slot: no command given" >&2; exit 2; }

mkdir -p "$(dirname "$slot")"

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
        echo "with-build-slot: slot taken after ${waited}s"
        break
    fi
    sleep 10
    waited=$((waited + 10))
done

if [ "$taken" = no ]; then
    echo "with-build-slot: held by [$(head -1 "$slot/owner" 2>/dev/null)] for ${budget}s — refusing to run beside another build" >&2
    exit 1
fi

trap release EXIT INT TERM

"$@"
