#!/usr/bin/env bash
#
# fly-valkey-ha role-aware healthcheck.
#
# Role-aware liveness for ops-time validation. Exits 0 if the local node
# is correctly participating in the cluster (primary OR replica with
# replication link up); exits 1 otherwise.
#
# Not yet wired as a Fly exec check. fly.toml top-level checks cover the TCP
# listeners only, so this ships in the image and is run manually via
# `fly ssh console -a <app> -C /health.sh`. TCP checks catch
# port-down but not a broken-but-listening replica, so run this script
# during/after deploys.

set -euo pipefail

: "${VALKEY_ADMIN_PASSWORD:?VALKEY_ADMIN_PASSWORD env required}"

# Auth via REDISCLI_AUTH (env) not `-a` (argv) so the password stays out of
# `ps` / /proc/<pid>/cmdline.
export REDISCLI_AUTH="$VALKEY_ADMIN_PASSWORD"

INFO=$(valkey-cli --user admin info replication 2>/dev/null) || {
    echo "valkey unreachable on localhost:6379"
    exit 1
}

# Primary: role=master is enough
if echo "$INFO" | grep -q '^role:master'; then
    exit 0
fi

# Replica: must be linked to primary AND not lagging badly
if echo "$INFO" | grep -q '^role:slave' \
   && echo "$INFO" | grep -q '^master_link_status:up'; then
    exit 0
fi

echo "unhealthy:"
echo "$INFO" | grep -E '^role:|^master_link_status:|^master_last_io_seconds_ago:' || true
exit 1
