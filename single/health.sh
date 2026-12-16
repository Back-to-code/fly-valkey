#!/usr/bin/env bash
#
# fly-valkey-single health check.
#
# Liveness check for ops-time validation. Exits 0 if valkey is
# responding to commands; exits 1 otherwise.
#
# Not yet wired as a Fly exec check. fly.toml top-level checks cover the TCP
# listener only, so this ships in the image and is run manually via
# `fly ssh console -a <app> -C /health.sh`. It catches a stuck-but-port-open
# valkey (deadlocked, blocked on disk I/O, mid-FLUSHALL, runaway Lua) that a
# TCP check misses. See the README, "Recovery".

set -euo pipefail

: "${VALKEY_ADMIN_PASSWORD:?VALKEY_ADMIN_PASSWORD env required}"

# Auth via REDISCLI_AUTH (env) not `-a` (argv) so the password stays out of
# `ps` / /proc/<pid>/cmdline.
export REDISCLI_AUTH="$VALKEY_ADMIN_PASSWORD"

# PING is the cheapest round-trip that actually exercises the main
# thread. valkey-cli connects to localhost:6379, authenticates as
# admin (the `default` user is disabled per ACL),
# issues PING, and prints PONG on success. Allowed during LOADING
# state, so a slow RDB hydration at boot doesn't fail the check —
# Fly's grace_period covers the startup window separately.
RESP=$(valkey-cli --user admin ping 2>&1) || {
    echo "valkey-cli failed: $RESP" >&2
    exit 1
}

if [ "$RESP" != "PONG" ]; then
    echo "unexpected PING response: $RESP" >&2
    exit 1
fi
exit 0
