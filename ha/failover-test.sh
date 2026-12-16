#!/usr/bin/env bash
#
# fly-valkey-ha failover-test — seven destructive scenarios. Tests 1-2 and 7 also
# assert that a write through the flycast front door lands on the new primary.
#
# Usage:
#   VALKEY_ADMIN_PASSWORD=<pw> SENTINEL_PASSWORD=<pw> \
#     ./failover-test.sh <staging-app>
#
# WARNING: Destructive. Stops machines, triggers real deploys.
# NEVER run against production. Use a dedicated <project>-redis-staging app.

set -euo pipefail

APP="${1:?app name required (use a staging app, NOT production)}"
ADMIN_PASSWORD="${VALKEY_ADMIN_PASSWORD:?VALKEY_ADMIN_PASSWORD env var required}"
SENTINEL_PW="${SENTINEL_PASSWORD:?SENTINEL_PASSWORD env var required}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# valkey-cli through the flycast front door (<app>.flycast:6379 → HAProxy →
# primary), for use inside a remote `sh -c "…"`. The admin password is the
# machine's own secret, expanded remotely; REDISCLI_AUTH keeps it out of argv.
FLYCAST_CLI="REDISCLI_AUTH=\$VALKEY_ADMIN_PASSWORD valkey-cli -h $APP.flycast -p 6379 --user admin"

# Refuse to run against anything that looks like production.
case "$APP" in
    *staging*|*test*|*dev*) ;;
    *) echo "✗ App name '$APP' lacks staging/test/dev marker — refusing to run." >&2
       echo "  Rename your staging app or set FAILOVER_TEST_FORCE=1 to override." >&2
       [ -n "${FAILOVER_TEST_FORCE:-}" ] || exit 1 ;;
esac

# ─── Shared helpers ──────────────────────────────────────────
sentinel_primary() {
    # Capture fully, THEN parse. Piping fly straight into `head -1` makes
    # head exit while fly is still writing the port line, which under
    # pipefail surfaces as exit 141 (SIGPIPE) and kills the script via
    # set -e. And fly ssh mixes its own chatter into STDOUT ("No machine
    # specified, using …"), so the answer line is selected by shape, not
    # position: a raw 6PN IP (current clusters) or <mid>.vm.<app>.internal
    # (pre-IP-addressing clusters). Optional $1 = machine id to query (default:
    # whichever machine flyctl picks).
    local out target=()
    [ -n "${1:-}" ] && target=(--machine "$1")
    out=$(fly ssh console -a "$APP" ${target[@]+"${target[@]}"} -C \
        "valkey-cli -p 26379 -a $SENTINEL_PW sentinel get-master-addr-by-name mymaster" \
        2>/dev/null) || return 1
    printf '%s\n' "$out" | tr -d '\r' | grep -m1 -E '^([0-9a-fA-F:]+|[^ ]+\.vm\.[^ ]+)$'
}

# Map the sentinel-reported primary address (6PN IP, or hostname on
# pre-IP-addressing clusters) to its machine id via `fly machines list`,
# so a stale address surfaces here rather than as a silent
# `fly machine stop ""` no-op downstream.
machine_id_for_host() {
    local addr="$1" mid
    if [[ "$addr" == *.vm.* ]]; then
        mid="${addr%%.vm.*}"
        fly machines list --app "$APP" -j \
            | jq -er ".[] | select(.id == \"$mid\") | .id" \
            || { echo "✗ machine id '$mid' not found in app $APP" >&2; return 1; }
    else
        fly machines list --app "$APP" -j \
            | jq -er ".[] | select(.private_ip == \"$addr\") | .id" \
            || { echo "✗ no machine with private_ip '$addr' in app $APP" >&2; return 1; }
    fi
}

wait_for_primary_change() {
    local old="$1" timeout_s="${2:-30}" mid="${3:-}"
    local deadline=$(( $(date +%s) + timeout_s ))
    local cur
    while [ "$(date +%s)" -lt "$deadline" ]; do
        cur=$(sentinel_primary ${mid:+"$mid"} || true)
        if [ -n "$cur" ] && [ "$cur" != "$old" ]; then
            echo "$cur"
            return 0
        fi
        sleep 0.2
    done
    return 1
}

# Sentinel anti-flap backoff: after any failover attempt a sentinel
# refuses to start another for 2× failover-timeout (10s → 20s window).
# Every destructive test calls settle first so it measures a cluster
# that is WILLING to fail over — otherwise back-to-back scenarios land
# inside the previous test's backoff and read as bogus 30s+ failures.
settle() {
    echo "settling 25s (sentinel failover backoff = 2×failover-timeout)…"
    sleep 25
}

# Start a machine, retrying while Fly still reports it "active". After a
# SIGINT stop the drain handler + VM teardown take a few seconds, during
# which `fly machine start` fails with failed_precondition.
start_machine() {
    local mid="$1" i
    for i in $(seq 1 15); do
        if fly machine start "$mid" --app "$APP" 2>/dev/null; then
            return 0
        fi
        sleep 2
    done
    echo "✗ machine $mid did not accept start within 30s" >&2
    return 1
}

# Write through the flycast front door until it succeeds or the deadline (epoch
# seconds) passes, then confirm the key on new_primary directly. Optional $3 =
# machine id to run on (default: whichever started machine fly ssh picks; the
# old primary is stopped in tests 1-2, but in the partition test it is NOT, so
# that test pins a healthy machine). A write counts only if it COMPLETED within
# the budget: every attempt is bounded by the remaining time (remote busybox
# `timeout`) and elapsed time is re-checked after a successful SET.
# WRITE_ACKED_AT (epoch s) records when the SET was acknowledged, for callers'
# success messages.
WRITE_ACKED_AT=0
flycast_write_lands() {
    local new_primary="$1" deadline="$2" mid="${3:-}" key out remaining
    local target=()
    [ -n "$mid" ] && target=(--machine "$mid")
    key="ft:flycast:$(date +%s)"
    while remaining=$(( deadline - $(date +%s) )); [ "$remaining" -ge 1 ]; do
        out=$(fly ssh console -a "$APP" ${target[@]+"${target[@]}"} -C \
            "timeout $remaining sh -c \"$FLYCAST_CLI SET $key 1\"" \
            2>/dev/null | tr -d '\r' || true)
        if printf '%s\n' "$out" | grep -qx OK; then
            WRITE_ACKED_AT=$(date +%s)
            if [ "$WRITE_ACKED_AT" -gt "$deadline" ]; then
                echo "✗ flycast write to $APP.flycast succeeded but overran its budget by $(( WRITE_ACKED_AT - deadline ))s"
                return 1
            fi
            remaining=$(( deadline - $(date +%s) ))
            [ "$remaining" -ge 5 ] || remaining=5
            out=$(fly ssh console -a "$APP" ${target[@]+"${target[@]}"} -C \
                "timeout $remaining sh -c \"REDISCLI_AUTH=\$VALKEY_ADMIN_PASSWORD valkey-cli -h $new_primary --user admin GET $key\"" \
                2>/dev/null | tr -d '\r' || true)
            if printf '%s\n' "$out" | grep -qx 1; then
                return 0
            fi
            echo "✗ flycast write acknowledged but $key is absent on new primary $new_primary"
            return 1
        fi
        sleep 0.5
    done
    echo "✗ no write through $APP.flycast landed within its budget"
    return 1
}

# Long-lived flycast client, detached on machine $1 (setsid) so it outlives the
# SSH session that starts it: a fly ssh session held for minutes can drop on its
# own and would read as a proxy reset. $3 is a shell snippet whose output lines
# valkey-cli sends one by one on ONE connection; replies land in /tmp/$2.out on
# that machine. valkey-cli silently reconnects after a reset, so scenarios
# compare CLIENT ID before and after. REDISCLI_AUTH is exported by the outer
# shell, so the password is in no argv of the long-lived processes either.
# Optional $4 overrides the target ("<host> -p <port>", default the flycast door).
flycast_detached() {
    local mid="$1" name="$2" lines="$3" endpoint="${4:-$APP.flycast -p 6379}"
    fly ssh console -a "$APP" --machine "$mid" -C \
        "sh -c 'REDISCLI_AUTH=\$VALKEY_ADMIN_PASSWORD; export REDISCLI_AUTH; setsid sh -c \"($lines) | valkey-cli -h $endpoint --user admin > /tmp/$name.out 2>&1\" < /dev/null > /dev/null 2>&1 &'" \
        > /dev/null 2>&1
}

flycast_detached_output() {
    fly ssh console -a "$APP" --machine "$1" -C "cat /tmp/$2.out" 2>/dev/null | tr -d '\r' || true
}

first_started_machine() {
    fly machines list --app "$APP" -j | jq -er '[.[] | select(.state == "started")][0].id'
}

assert_replication_healthy() {
    local fail=0 info
    for mid in $(fly machines list --app "$APP" -j | jq -r '.[].id'); do
        info=$(fly ssh console -a "$APP" --machine "$mid" -C \
            "valkey-cli --user admin -a $ADMIN_PASSWORD info replication" 2>/dev/null || true)
        if echo "$info" | grep -q '^role:master'; then continue; fi
        if echo "$info" | grep -q '^role:slave' \
           && echo "$info" | grep -q '^master_link_status:up'; then continue; fi
        echo "✗ Machine $mid unhealthy:"
        echo "$info" | grep -E '^role:|^master_link_status:|^master_last_io_seconds_ago:' || true
        fail=1
    done
    return $fail
}

# ─── Test 1: uncontrolled failover (SIGKILL primary) ─────────
test_uncontrolled_failover() {
    echo
    echo "=== Test 1: uncontrolled failover ==="
    settle

    local old_primary new_primary mid start elapsed
    old_primary=$(sentinel_primary)
    mid=$(machine_id_for_host "$old_primary")
    echo "Current primary: $old_primary (machine $mid)"

    start=$(date +%s)
    echo "Killing machine $mid with SIGKILL (no drain)…"
    fly machine stop "$mid" --app "$APP" --signal SIGKILL

    if ! new_primary=$(wait_for_primary_change "$old_primary" 30); then
        echo "✗ FAILOVER DID NOT OCCUR within 30s"
        return 1
    fi
    elapsed=$(( $(date +%s) - start ))
    echo "✓ Failover: $old_primary → $new_primary in ~${elapsed}s"

    if [ "$elapsed" -gt 20 ]; then
        echo "✗ Uncontrolled failover exceeded 20s budget"
        return 1
    fi

    flycast_write_lands "$new_primary" $(( start + 20 )) || return 1
    echo "✓ Flycast write landed on $new_primary within ~$(( WRITE_ACKED_AT - start ))s (20s budget)"

    start_machine "$mid" || return 1
    sleep 15
    assert_replication_healthy || return 1
    echo "✓ Old primary rejoined as replica"
}

# ─── Test 2: controlled drain (SIGINT primary → coordinated) ─
test_controlled_drain() {
    echo
    echo "=== Test 2: controlled drain ==="
    settle

    local old_primary new_primary mid start_ns elapsed_ms end_ns stop_pid
    old_primary=$(sentinel_primary)
    mid=$(machine_id_for_host "$old_primary")
    echo "Current primary: $old_primary (machine $mid)"

    start_ns=$(date +%s%N)
    echo "Stopping machine $mid with SIGINT (drain handler should engage)…"
    fly machine stop "$mid" --app "$APP" --signal SIGINT &
    stop_pid=$!

    if ! new_primary=$(wait_for_primary_change "$old_primary" 10); then
        echo "✗ DRAIN FAILOVER DID NOT OCCUR within 10s"
        kill "$stop_pid" 2>/dev/null || true
        return 1
    fi
    end_ns=$(date +%s%N)
    elapsed_ms=$(( (end_ns - start_ns) / 1000000 ))
    echo "✓ Controlled failover: $old_primary → $new_primary in ${elapsed_ms}ms"

    # Coordinated drain budget. The IN-CLUSTER blackout is ~1-1.7s (SIGINT →
    # +switch-master, verified from fly logs timestamps), but this script
    # measures from the operator's machine through `fly machine stop` issuance
    # plus fly-ssh polling — each sentinel_primary poll is a full SSH session
    # (~1s). Budget = ~1.7s real + ~2-3 round-trips of observer overhead.
    # If this trips, read `fly logs` timestamps (SIGINT → +switch-master)
    # before blaming the CLIENT PAUSE/WAIT path.
    if [ "$elapsed_ms" -gt 8000 ]; then
        echo "✗ Coordinated drain exceeded 8s smoke budget"
        echo "  In-cluster truth: fly ssh console --machine <victim> -C 'cat /data/entrypoint.log.1'"
        echo "  (signal → 'failover complete' should be ~2s; the rest is fly-ssh observer overhead)"
        return 1
    fi
    if [ "$elapsed_ms" -gt 5000 ]; then
        echo "⚠ Drain slower than expected (5s incl. overhead) — check /data/entrypoint.log.1 timestamps"
    fi

    # Write budget runs from the observed promotion (each fly ssh poll costs
    # ~1s, so a deadline from SIGINT can leave no time for an attempt).
    local promoted_at=$(( end_ns / 1000000000 ))
    flycast_write_lands "$new_primary" $(( promoted_at + 8 )) || return 1
    echo "✓ Flycast write landed on $new_primary within ~$(( WRITE_ACKED_AT - promoted_at ))s of promotion (8s budget)"

    wait "$stop_pid" || true
    start_machine "$mid" || return 1
    sleep 15
    assert_replication_healthy || return 1
    echo "✓ Old primary rejoined as replica"
}

# ─── Test 3: rolling-deploy soak ─────────────────────────────
# Re-deploys the same image (no-op upgrade) and measures end-to-end
# write disruption with a 10-writes-per-second background probe.
test_rolling_deploy() {
    echo
    echo "=== Test 3: rolling-deploy soak ==="
    settle

    local probe_log
    probe_log=$(mktemp -t redis-probe-XXXX.log)

    # Background write probe
    (
        local i=0 primary
        primary=$(sentinel_primary)
        while true; do
            if fly ssh console -a "$APP" -C \
                "valkey-cli -h $primary --user admin -a $ADMIN_PASSWORD SET soak:$i $i" \
                > /dev/null 2>&1; then
                echo "$(date +%s%N) OK"
            else
                echo "$(date +%s%N) FAIL"
                primary=$(sentinel_primary || echo "$primary")
            fi
            i=$((i + 1))
            sleep 0.1
        done
    ) > "$probe_log" &
    local probe_pid=$!

    sleep 2  # baseline probe data
    echo "Triggering rolling deploy (no-op rebuild)…"
    fly deploy "$SCRIPT_DIR" --app "$APP" --strategy rolling --no-public-ips

    sleep 5  # capture post-deploy state
    kill "$probe_pid" 2>/dev/null || true
    wait "$probe_pid" 2>/dev/null || true  # reap quietly — else bash prints "Terminated: 15" job notice

    local fail_count total_count
    fail_count=$(grep -c FAIL "$probe_log" || true)
    total_count=$(wc -l < "$probe_log")
    echo "Probe: $fail_count failed writes / $total_count total"

    # At 10 writes/sec, target ≤10 failures (~1s blackout) with coordinated
    # drain. Allow 20 (~2s) in CI for jitter.
    if [ "$fail_count" -gt 20 ]; then
        echo "✗ Rolling-deploy disruption exceeded 2s budget"
        echo "  Expected <10 failures with coordinated drain; got $fail_count"
        echo "  Timeline log: $probe_log"
        return 1
    fi

    assert_replication_healthy || return 1
    echo "✓ Rolling deploy completed within blackout budget"
    rm -f "$probe_log"
}

# ─── Test 4: consumer credential is discovery-only ───────────
# The shared sentinel password authenticates the restricted `default` user.
# It must answer discovery and be refused every control subcommand (those live
# behind sentinel-admin). This is the gate for the sentinel ACL: if it fails,
# the aclfile didn't take effect on this Valkey build.
#
# The denied probes are chosen to be harmless if the ACL were missing: a
# nonexistent master name, a pattern that matches nothing, the value already
# set, epoch 0. A denial must be NOPERM; any other error means the command ran.
sentinel_as_consumer() {
    fly ssh console -a "$APP" -C "valkey-cli -p 26379 -a $SENTINEL_PW $*" 2>&1 | tr -d '\r'
}

test_consumer_sentinel_acl() {
    echo
    echo "=== Test 4: consumer Sentinel credential is discovery-only ==="
    local out cmd fail=0

    out=$(sentinel_as_consumer sentinel get-master-addr-by-name mymaster)
    if ! grep -qE '^([0-9a-fA-F:]+|[^ ]+\.vm\.[^ ]+)$' <<<"$out"; then
        echo "✗ consumer credential cannot run discovery (wrong SENTINEL_PASSWORD?)"
        echo "  Got: '$out'"
        return 1
    fi
    echo "✓ discovery allowed"

    for cmd in \
        "sentinel failover ft-nonexistent" \
        "sentinel is-master-down-by-addr 127.0.0.1 6379 0 ft-probe-runid" \
        "sentinel reset ft-nonexistent-*" \
        "sentinel set mymaster down-after-milliseconds 5000" \
        "sentinel remove ft-nonexistent" \
        "sentinel monitor ft-nonexistent 127.0.0.1 0 2" \
        "sentinel config get resolve-hostnames" \
        "sentinel flushconfig" \
        "sentinel debug"; do
        out=$(sentinel_as_consumer "$cmd")
        if grep -qiE 'NOPERM|no permissions' <<<"$out"; then
            echo "✓ denied: $cmd"
        else
            echo "✗ SECURITY: consumer credential was NOT denied: $cmd"
            echo "  Got: '$out'"
            fail=1
        fi
    done

    if [ "$fail" -ne 0 ]; then
        echo "  The restricted default-user ACL is not in effect (sentinel aclfile"
        echo "  unsupported on this build, or misconfigured). DO NOT promote to prod."
        return 1
    fi
}

# ─── Test 5: idle flycast connection survives 10 minutes ─────
# An idle pooled connection must not be cut by Fly proxy or HAProxy (timeout
# client/server 1h). Same CLIENT ID after the idle = same connection.
test_flycast_idle_connection() {
    echo
    echo "=== Test 5: flycast connection idle 10 minutes ==="
    local mid out ids
    mid=$(first_started_machine) || return 1
    flycast_detached "$mid" ft-idle "echo CLIENT ID; sleep 600; echo CLIENT ID" || return 1
    echo "Client started on $mid; idling 10 minutes…"
    sleep 620

    out=$(flycast_detached_output "$mid" ft-idle)
    ids=$(printf '%s\n' "$out" | grep -E '^[0-9]+$' || true)
    if [ "$(printf '%s\n' "$ids" | grep -c .)" -ne 2 ] || [ "$(printf '%s\n' "$ids" | sort -u | wc -l | tr -d ' ')" -ne 1 ]; then
        echo "✗ Idle flycast connection was reset (CLIENT ID before/after differ or missing)"
        echo "  Output: $out"
        return 1
    fi
    echo "✓ Idle flycast connection survived 10 minutes (CLIENT ID $(printf '%s\n' "$ids" | head -1))"
}

# ─── Test 6: BLPOP blocks 5 minutes through flycast ──────────
# Horizon-style blocking pop: the client blocks past any queue block timeout,
# then a push from another connection must reach it on the SAME connection.
test_flycast_blocking_pop() {
    echo
    echo "=== Test 6: flycast BLPOP blocking 5 minutes ==="
    local mid out ids
    mid=$(first_started_machine) || return 1
    fly ssh console -a "$APP" -C "sh -c \"$FLYCAST_CLI DEL ft:blpop\"" > /dev/null 2>&1 || return 1
    flycast_detached "$mid" ft-blpop "echo CLIENT ID; echo BLPOP ft:blpop 400; echo CLIENT ID" || return 1
    echo "BLPOP started on $mid; blocking 5 minutes…"
    sleep 300

    fly ssh console -a "$APP" -C "sh -c \"$FLYCAST_CLI LPUSH ft:blpop delivered\"" > /dev/null 2>&1 || return 1
    sleep 10

    out=$(flycast_detached_output "$mid" ft-blpop)
    ids=$(printf '%s\n' "$out" | grep -E '^[0-9]+$' || true)
    if ! printf '%s\n' "$out" | grep -qx delivered \
       || [ "$(printf '%s\n' "$ids" | grep -c .)" -ne 2 ] \
       || [ "$(printf '%s\n' "$ids" | sort -u | wc -l | tr -d ' ')" -ne 1 ]; then
        echo "✗ Blocked BLPOP did not receive the push on its original connection"
        echo "  Output: $out"
        return 1
    fi
    echo "✓ BLPOP blocked 5 minutes through flycast and received the push"
}

# ─── Test 7: live partition of the primary ───────────────────
# The old primary stays UP and reachable by its own HAProxy but is cut off from
# its peers (no FIN, no RST: packets just vanish). Asserts the HAProxy primary
# rule: sentinel promotes a peer, a session held through the old primary's OWN
# HAProxy (127.0.0.1:6380 on that machine) is evicted, and new flycast writes
# land on the promoted primary.
#
# Why local: that session's backend path is HAProxy -> the node's own valkey,
# which the per-peer ip6tables rules do not touch. Only the primary check
# (replica lag > 2 after ~2s plus 2 failed checks at 1s ≈ 4-5s -> mark down ->
# shutdown-sessions) can close it, so a closed session proves HAProxy eviction,
# not partition fallout. A session via <app>.flycast could land on a peer's
# HAProxy, whose link to the old primary is exactly what the rules cut.
# Before the cut the session must report role:master (proves it is served by
# the old primary). After eviction valkey-cli's reconnect finds no healthy
# backend (every backend of that HAProxy is down), so "closed" = the second
# CLIENT ID is absent or differs; an identical second ID means still attached.
#
# Budgets (measured from the moment the rules are in):
#   promotion   30s  sentinel down-after 5s + election/failover-timeout ≈ 10s,
#                    plus ~1s per fly-ssh poll, same slack as test 1
#   write       20s  HAProxy convergence, measured from the observed promotion
#   session     the held client sends its 2nd CLIENT ID 20s after it started;
#               the cut lands ~3s after that, so the probe fires ≥15s after the
#               cut = primary-check bound (≈5s) + 10s observer slack.
# ip6tables is installed at test time only (never in the Dockerfile). 6PN is
# IPv6. Rules are tagged by exact peer IP and are removed by heal_partition,
# also from the EXIT trap, so a failed scenario cannot leave the node cut off.
PARTITION_MID=""
PARTITION_IPS=()

partition_script() {
    local op="$1" ip s=""; shift
    local tail=""
    [ "$op" = "-D" ] && tail=" 2>/dev/null || true"
    for ip in "$@"; do
        s+="ip6tables $op INPUT -s $ip -p tcp -m multiport --ports 6379,26379 -j DROP$tail; "
        s+="ip6tables $op OUTPUT -d $ip -p tcp -m multiport --ports 6379,26379 -j DROP$tail; "
    done
    printf '%s' "$s"
}

# Idempotent; never fails (used from the EXIT trap).
heal_partition() {
    [ -n "$PARTITION_MID" ] || return 0
    fly ssh console -a "$APP" --machine "$PARTITION_MID" -C \
        "sh -c '$(partition_script -D "${PARTITION_IPS[@]}")'" > /dev/null 2>&1 || true
    PARTITION_MID=""
    return 0
}

test_partition_failover() {
    echo
    echo "=== Test 7: live partition of the primary ==="
    settle

    local old_primary new_primary mid new_mid start t_client out ids first_id new_ip peer_mid pid pip
    old_primary=$(sentinel_primary)
    mid=$(machine_id_for_host "$old_primary")
    PARTITION_IPS=()
    peer_mid=""
    while read -r pid pip; do
        [ -n "$pip" ] || continue
        PARTITION_IPS+=("$pip")
        [ -n "$peer_mid" ] || peer_mid="$pid"
    done < <(fly machines list --app "$APP" -j | jq -r ".[] | select(.id != \"$mid\") | \"\(.id) \(.private_ip)\"")
    if [ "${#PARTITION_IPS[@]}" -eq 0 ]; then
        echo "✗ no peers found for primary $mid"
        return 1
    fi
    echo "Current primary: $old_primary (machine $mid); peers: ${PARTITION_IPS[*]}"

    fly ssh console -a "$APP" --machine "$mid" -C \
        "sh -c 'apk add --no-cache iptables >/dev/null 2>&1; command -v ip6tables >/dev/null || apk add --no-cache ip6tables >/dev/null 2>&1; command -v ip6tables'" \
        > /dev/null 2>&1 || { echo "✗ could not install ip6tables on $mid"; return 1; }

    trap heal_partition EXIT
    # Held through the old primary's OWN HAProxy (local listener), see header.
    flycast_detached "$mid" ft-partition "echo CLIENT ID; echo INFO replication; sleep 20; echo CLIENT ID" \
        "127.0.0.1 -p 6380" || return 1
    t_client=$(date +%s)
    sleep 3
    out=$(flycast_detached_output "$mid" ft-partition)
    first_id=$(printf '%s\n' "$out" | grep -E '^[0-9]+$' | head -n1 || true)
    if ! printf '%s\n' "$out" | grep -q '^role:master' || [ -z "$first_id" ]; then
        echo "✗ held session is not attached to the old primary through its own HAProxy"
        echo "  Output: $out"
        return 1
    fi

    PARTITION_MID="$mid"
    start=$(date +%s)
    echo "Cutting $mid off from its peers on 6379/26379…"
    fly ssh console -a "$APP" --machine "$mid" -C \
        "sh -c 'set -e; $(partition_script -I "${PARTITION_IPS[@]}")'" > /dev/null 2>&1 \
        || { echo "✗ could not install partition rules on $mid"; return 1; }

    # Poll a peer: the partitioned node's sentinel is in the minority and flyctl's default machine can be that node.
    if ! new_primary=$(wait_for_primary_change "$old_primary" 30 "$peer_mid"); then
        echo "✗ PARTITION FAILOVER DID NOT OCCUR within 30s"
        return 1
    fi
    echo "✓ Failover under partition: $old_primary → $new_primary in ~$(( $(date +%s) - start ))s"

    new_mid=$(machine_id_for_host "$new_primary") || return 1
    # Write budget runs from the observed promotion, so a 20-30s promotion is
    # not misreported as a flycast write miss.
    local promoted_at
    promoted_at=$(date +%s)
    flycast_write_lands "$new_primary" $(( promoted_at + 20 )) "$new_mid" || return 1
    echo "✓ Flycast write landed on $new_primary within ~$(( WRITE_ACKED_AT - promoted_at ))s of promotion (20s budget)"

    while [ "$(date +%s)" -lt $(( t_client + 25 )) ]; do sleep 1; done
    out=$(flycast_detached_output "$mid" ft-partition)
    ids=$(printf '%s\n' "$out" | grep -E '^[0-9]+$' || true)
    # Fail closed: the read must still hold the pre-cut proof (role:master and
    # the same first CLIENT ID). Empty/truncated output is a failure, not eviction.
    if ! printf '%s\n' "$out" | grep -q '^role:master' \
       || [ "$(printf '%s\n' "$ids" | head -n1)" != "$first_id" ]; then
        echo "✗ could not read the held session's output (or its first CLIENT ID is gone); eviction unproven"
        echo "  Output: $out"
        return 1
    fi
    if [ "$(printf '%s\n' "$ids" | grep -c .)" -eq 2 ] \
       && [ "$(printf '%s\n' "$ids" | sort -u | wc -l | tr -d ' ')" -eq 1 ]; then
        echo "✗ Session held through the old primary's HAProxy was NOT evicted (same CLIENT ID after the cut)"
        echo "  Output: $out"
        return 1
    fi
    echo "✓ Held session was evicted by the old primary's own HAProxy (primary check, not partition fallout)"

    heal_partition
    echo "Partition removed; waiting for $mid to rejoin as replica…"
    new_ip=$(fly machines list --app "$APP" -j | jq -r ".[] | select(.id == \"$new_mid\") | .private_ip")
    local info rejoined=0 rdeadline=$(( $(date +%s) + 60 )) masters m
    while [ "$(date +%s)" -lt "$rdeadline" ]; do
        info=$(fly ssh console -a "$APP" --machine "$mid" -C \
            "valkey-cli --user admin -a $ADMIN_PASSWORD info replication" 2>/dev/null | tr -d '\r' || true)
        if printf '%s\n' "$info" | grep -q '^role:slave' \
           && printf '%s\n' "$info" | grep -q '^master_link_status:up' \
           && { printf '%s\n' "$info" | grep -qF "master_host:$new_primary" \
                || { [ -n "$new_ip" ] && printf '%s\n' "$info" | grep -qF "master_host:$new_ip"; }; }; then
            rejoined=1
            break
        fi
        sleep 2
    done
    if [ "$rejoined" -ne 1 ]; then
        echo "✗ Old primary $mid did not rejoin as replica of $new_primary within 60s (split brain?)"
        printf '%s\n' "$info" | grep -E '^role:|^master_host:|^master_link_status:' || true
        return 1
    fi
    masters=0
    for m in $(fly machines list --app "$APP" -j | jq -r '.[].id'); do
        if fly ssh console -a "$APP" --machine "$m" -C \
            "valkey-cli --user admin -a $ADMIN_PASSWORD info replication" 2>/dev/null | tr -d '\r' | grep -q '^role:master'; then
            masters=$((masters + 1))
        fi
    done
    if [ "$masters" -ne 1 ]; then
        echo "✗ $masters machines report role:master after heal (expected exactly 1)"
        return 1
    fi
    assert_replication_healthy || return 1
    echo "✓ Old primary rejoined as replica of $new_primary; exactly one master"
    settle
}

# ─── Runner ──────────────────────────────────────────────────
# Test 4 first — it's an auth assertion (non-destructive when the ACL is
# correct) and gates the rest: no point soak-testing a misconfigured ACL.
test_consumer_sentinel_acl
test_uncontrolled_failover
test_controlled_drain
test_rolling_deploy
test_flycast_idle_connection
test_flycast_blocking_pop
test_partition_failover
echo
echo "✓ All seven scenarios passed."
