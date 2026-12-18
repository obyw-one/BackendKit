#!/bin/bash
# Print a home directory whose contents survive, or fail with 71.
#
#   home=$(bash Scripts/durable-home.sh) || exit $?
#
# Woodpecker's `local` backend gives each step a THROWAWAY home under the system temp directory. Two gates on
# this repository read the maintainer's real home and both broke on it:
#
#   * macos-gate — kagami refuses to write history into a sweep zone (pipeline 88, all 8 scopes):
#       HistoryStoreHome refused a sweep-zone path … path: /var/folders/…/woodpecker-local-286777712/home/.kagami
#   * musl-cross — the swift.org toolchain lives in ~/Library/Developer/Toolchains, which is empty under that
#     home, so the gate exits 1 in 0 minutes reporting a toolchain that is in fact installed (pipeline 96).
#
# `$HOME` is therefore not trusted: it is the value the backend replaced. The ACCOUNT's home is read from the
# directory service instead, keyed on the user the agent actually runs as, so nothing is pinned to one machine.
#
# Exit 71 — no durable home — rather than a silent fallback. A gate that writes its evidence somewhere that gets
# swept has not been gated; it has been given the appearance of one.
set -u

readonly EXIT_NO_DURABLE_HOME=71

account_home() {
    local user
    user=$(id -un 2>/dev/null) || return 1
    [ -n "$user" ] || return 1
    dscl . -read "/Users/$user" NFSHomeDirectory 2>/dev/null | awk 'NR == 1 { print $2 }'
}

resolved=$(account_home) || resolved=""
if [ -z "$resolved" ] || [ ! -d "$resolved" ]; then
    resolved=${HOME:-}
fi

case "$resolved" in
    "" | /var/folders/* | /private/var/folders/* | /tmp/* | /private/tmp/*)
        echo "durable-home: resolved '${resolved:-unset}', which is a sweep zone or unset" >&2
        echo "durable-home: HOME from the backend was '${HOME:-unset}'; the agent account needs a real home" >&2
        exit "$EXIT_NO_DURABLE_HOME"
        ;;
esac

if [ ! -w "$resolved" ]; then
    echo "durable-home: '$resolved' is not writable by $(id -un)" >&2
    exit "$EXIT_NO_DURABLE_HOME"
fi

printf '%s\n' "$resolved"
