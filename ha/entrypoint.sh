#!/usr/bin/env bash
#
# fly-valkey-ha entrypoint: sentinel-first role detection + coordinated drain.
#
# Three responsibilities:
#   1. Pick the correct boot role (cold cluster vs joining existing one).
#   2. Drain gracefully so rolling deploys don't cause 5-15s write blackouts.
#   3. Run HAProxy, the consumer front door behind <app>.flycast:6379.
#
# Machine discovery uses the 6PN DNS TXT record `vms.<app>.internal`
# — no flyctl, no FLY_API_TOKEN needed. (The Machines API at
# _api.internal:4280 requires a Bearer token even over 6PN — a
# token-less container gets 401 — so DNS is the only auth-free option.)

set -euo pipefail

: "${FLY_APP_NAME:?FLY_APP_NAME env required}"
: "${FLY_MACHINE_ID:?FLY_MACHINE_ID env required}"
: "${VALKEY_ADMIN_PASSWORD:?VALKEY_ADMIN_PASSWORD secret required}"
: "${SENTINEL_PASSWORD:?SENTINEL_PASSWORD secret required}"
: "${MAXMEMORY:=768mb}"               # 's' tier default (1GB VM, ~75% utilisation)
: "${MAXMEMORY_POLICY:=noeviction}"   # session-safe default
: "${CONSUMERS:=}"                    # comma-separated list of consumer names
# The ACL render reads CONSUMERS as one line, so names after a line break
# would be dropped without a word.
if [[ "$CONSUMERS" == *$'\n'* ]]; then
    echo "[entrypoint] ✗ CONSUMERS spans more than one line — refusing to start"
    exit 1
fi

: "${FLY_PRIVATE_IP:?FLY_PRIVATE_IP env required}"

APP="$FLY_APP_NAME"
# All cluster addressing uses raw 6PN IPs, NOT <mid>.vm.<app>.internal
# hostnames. Fly DNS drops a machine's records the moment it stops —
# exactly when sentinel needs to detect it as down — and a hostname-
# registered primary was observed to stall failover >30s in resolution
# retries ("Failed to resolve hostname" spam) vs ~8s for an IP-registered
# one. 6PN IPs are stable for a machine's lifetime; a *replaced* machine
# (new ID, new IP) simply joins as a fresh replica.
SELF_ADDR="$FLY_PRIVATE_IP"
SENTINEL_PORT=26379

# Log to stdout AND /data/entrypoint.log. Fly's log shipper reliably drops
# the container's final seconds of stdout during machine stop — exactly
# when the drain handler runs — so the volume copy is the durable record
# for post-mortem (`fly ssh console -C 'cat /data/entrypoint.log'`).
log() {
    echo "[entrypoint] $*"
    echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [entrypoint] $*" >> /data/entrypoint.log 2>/dev/null || true
}
# One-generation rotation, keeps the previous boot's log readable.
[ -f /data/entrypoint.log ] && mv -f /data/entrypoint.log /data/entrypoint.log.1 2>/dev/null


# valkey-cli auth helpers. Pass the password via REDISCLI_AUTH (env) rather
# than `-a` (argv) so it never lands in `ps` / /proc/<pid>/cmdline or the
# cli's "using -a may be unsafe" stderr warning. Two identities: `admin` on
# the data port (6379) and the shared sentinel password on the sentinel port.
# NOTE: these are shell functions, so `timeout … vksentinel` won't work
# (timeout execs a binary) — the one timeout'd call sets REDISCLI_AUTH inline.
vkadmin()    { REDISCLI_AUTH="$VALKEY_ADMIN_PASSWORD" valkey-cli --user admin "$@"; }
vksentinel() { REDISCLI_AUTH="$SENTINEL_PASSWORD" valkey-cli -p "$SENTINEL_PORT" "$@"; }
# Privileged sentinel identity (SENTINEL FAILOVER etc.) — the restricted
# `default`/consumer credential is denied these by the sentinel ACL.
vksentineladmin() { REDISCLI_AUTH="$VALKEY_ADMIN_PASSWORD" valkey-cli -p "$SENTINEL_PORT" --user sentinel-admin "$@"; }

# Every password lands in an ACL line as one `>password` token, and the admin
# password also lands in valkey.conf, sentinel.conf and the HAProxy health
# check. Whitespace, quotes or `#` would split or cut those lines, so
# passwords are held to a base64/URL-safe alphabet.
password_ok() { [[ "$1" =~ ^[A-Za-z0-9._~+/=-]+$ ]]; }

# ─── ACL users.acl render ────────────────────────────────────
# Build the per-consumer ACL block from $CONSUMERS + each consumer's
# SVC_<UPPER>_PASSWORD env var. Then envsubst the template into the
# volume-resident users.acl. Valkey loads aclfile at startup. The file is
# re-rendered on every boot, so a redeploy is what propagates consumer
# changes — there is no live `ACL LOAD` path.
#
# Dual-password support: if SVC_<UPPER>_PASSWORD_OLD is also set (the
# soft rotation in the README), the user gets BOTH passwords. Both
# are valid for auth until the operator unsets the _OLD secret,
# which triggers a redeploy that emits
# only the active password.
render_acl() {
    local block="" count=0 seen=" " v name upper_name pw_var pw_old_var pw pw_old pw_clause grants_var grants extra_grants g
    for v in VALKEY_ADMIN_PASSWORD SENTINEL_PASSWORD; do
        password_ok "${!v}" || { log "✗ $v contains characters outside [A-Za-z0-9._~+/=-] — refusing to start"; exit 1; }
    done
    if [ -n "$CONSUMERS" ]; then
        IFS=',' read -ra _consumers <<< "$CONSUMERS"
        for name in "${_consumers[@]}"; do
            # Trim the ends only, so `api, account` works but `my app` fails
            # the name check below instead of turning into `myapp`.
            name="${name#"${name%%[![:space:]]*}"}"
            name="${name%"${name##*[![:space:]]}"}"
            [ -z "$name" ] && continue
            # The name is the ACL user, its key and channel prefix, and part of
            # its secret's env var name. Anything outside this shape could widen
            # the prefix (`a*` covers `apple:`), take over a built-in user, or
            # break the ACL line.
            if ! [[ "$name" =~ ^[a-z][a-z0-9_-]{0,62}$ ]]; then
                log "✗ invalid consumer name '$name' (want a lowercase letter, then up to 62 of [a-z0-9_-]) — refusing to start"
                exit 1
            fi
            case "$name" in
                admin|default) log "✗ consumer name '$name' is reserved — refusing to start"; exit 1 ;;
            esac
            upper_name="$(echo "$name" | tr '[:lower:]-' '[:upper:]_')"
            # my-app and my_app would both read SVC_MY_APP_PASSWORD.
            if [[ "$seen" == *" $upper_name "* ]]; then
                log "✗ consumer '$name' repeats or collides with an earlier consumer on SVC_${upper_name}_* — refusing to start"
                exit 1
            fi
            seen+="$upper_name "
            pw_var="SVC_${upper_name}_PASSWORD"
            pw_old_var="SVC_${upper_name}_PASSWORD_OLD"
            pw="${!pw_var:-}"
            pw_old="${!pw_old_var:-}"
            if [ -z "$pw" ]; then
                log "✗ missing $pw_var env for consumer '$name' — refusing to start"
                exit 1
            fi
            if ! password_ok "$pw" || { [ -n "$pw_old" ] && ! password_ok "$pw_old"; }; then
                log "✗ $pw_var or its _OLD contains characters outside [A-Za-z0-9._~+/=-] — refusing to start"
                exit 1
            fi
            pw_clause=">${pw}"
            if [ -n "$pw_old" ]; then
                pw_clause="${pw_clause} >${pw_old}"
                log "consumer '$name' has pending rotation — emitting both passwords"
            fi
            # Optional per-consumer extra ACL grants (SVC_<UPPER>_GRANTS, set in
            # fly.toml [env]). Fail-closed
            # allowlist: only +flushdb is permitted. Refusing to start on any
            # other token mirrors the missing-password guard above — an
            # env-injected +@dangerous/KEYS/CONFIG must never silently widen
            # the consumer's ACL.
            grants_var="SVC_${upper_name}_GRANTS"
            grants="${!grants_var:-}"
            extra_grants=""
            if [ -n "$grants" ]; then
                for g in $grants; do
                    case "$g" in
                        +flushdb) extra_grants+=" $g" ;;
                        *) log "✗ disallowed grant '$g' in $grants_var for consumer '$name' — refusing to start"; exit 1 ;;
                    esac
                done
            fi
            # ACL shape:
            #   +@all -@dangerous       all data ops on own keyspace, deny @dangerous
            #   +wait +@scripting       re-grant WAIT (replication ack) + Lua
            #   +info +cluster|info     client libs (BullMQ, Horizon, ioredis, etc.)
            #                           probe these at startup for version + cluster
            #                           detection — read-only, safe
            #   +client|id|info|getname|setname
            #                           own-connection introspection used by
            #                           connection pools; deliberately NOT
            #                           +client|list (would leak other consumers'
            #                           connections) or +client|kill
            block+="user ${name} on ~${name}:* &${name}:* +@all -@dangerous +wait +@scripting +info +cluster|info +client|id +client|info +client|getname +client|setname${extra_grants} ${pw_clause}"$'\n'
            count=$((count + 1))
        done
    fi
    export CONSUMER_ACL_BLOCK="$block"
    # Valkey's aclfile parser rejects anything that doesn't start with
    # `user` — no # comments, no blank lines. The .template carries inline
    # docs for human maintainers; strip them on the way to /data so the
    # rendered file is parser-clean.
    envsubst < /conf/users.acl.template \
        | grep -vE '^[[:space:]]*(#|$)' \
        > /data/users.acl
    chmod 600 /data/users.acl
    log "rendered /data/users.acl ($count consumers)"
}
render_acl

# ─── Machine discovery via 6PN DNS ───────────────────────────
# TXT vms.<app>.internal = comma-separated "machineID region" pairs,
# STARTED machines only (matches the old metadata state filter). dig
# exits 0 with empty output when the record is empty/absent, so an
# empty result means "no peers visible", not a crash under set -e.
list_machines() {
    dig +short txt "vms.${APP}.internal" \
        | tr -d '"' | tr ',' '\n' | awk 'NF {print $1}'
}

# ─── Role detection ──────────────────────────────────────────
# 1. Ask any sibling sentinel who the current primary is.
# 2. If that node confirms it is primary → boot as its replica.
# 3. If no sibling names a live primary within ~30s → cold cluster.
#    Fall back to lowest-machine-ID-elects-primary.
# resolve_addr <machine-id> — 6PN IP of a STARTED machine via Fly DNS.
resolve_addr() {
    dig +short aaaa "${1}.vm.${APP}.internal" | head -1
}

# A sentinel keeps naming a dead primary until it fails over, and never stops
# if it never reached that primary (every IP changes when the app moves to
# another Fly org). Following such an address leaves this node an orphan its
# own sentinel cannot repair, so the node itself must confirm the role.
is_primary() {
    local role
    role=$(REDISCLI_AUTH="$VALKEY_ADMIN_PASSWORD" timeout 3 valkey-cli \
        -h "$1" -p 6379 --user admin role 2>/dev/null | head -1) || return 1
    [ "$role" = "master" ]
}

discover_primary() {
    local peers peer addr result
    peers=$(list_machines 2>/dev/null | grep -v "^${FLY_MACHINE_ID}$" || true)
    for peer in $peers; do
        addr=$(resolve_addr "$peer") || continue
        [ -z "$addr" ] && continue
        result=$(REDISCLI_AUTH="$SENTINEL_PASSWORD" timeout 3 valkey-cli \
            -h "$addr" -p "$SENTINEL_PORT" \
            sentinel get-master-addr-by-name mymaster 2>/dev/null | head -1) || continue
        [ -z "$result" ] && continue
        if is_primary "$result"; then
            echo "$result"
            return 0
        fi
        # stderr: stdout is this function's return value.
        log "ignoring primary $result named by $peer: it does not answer as primary" >&2
    done
    return 1
}

log "discovering existing primary via sibling sentinels (up to 30s)"
PRIMARY_ADDR=""
for _ in $(seq 1 10); do
    if PRIMARY_ADDR=$(discover_primary); then
        log "discovered primary: $PRIMARY_ADDR"
        break
    fi
    sleep 3
done

if [ -n "$PRIMARY_ADDR" ]; then
    ROLE=replica
else
    # Cold cluster bootstrap — lowest machine ID elects itself primary.
    #
    # Wait for all 3 machines to register as `started` in metadata before
    # electing. Without this, three peers calling list_machines at slightly
    # different moments can each see a different "lowest" mid (e.g. peer A
    # sees {1,2,3} → elects 1; peer C sees {2,3} during 1's still-pending
    # transition → elects 2). They reconcile via sentinel eventually but
    # the churn is expensive: false failovers, replication tears, alerts.
    EXPECTED_PEERS=3
    for _ in $(seq 1 10); do
        COUNT=$(list_machines | wc -l | tr -d ' ')
        if [ "$COUNT" -ge "$EXPECTED_PEERS" ]; then
            break
        fi
        log "cold cluster: only $COUNT/$EXPECTED_PEERS peers visible — waiting"
        sleep 3
    done

    LOWEST=$(list_machines | sort | head -1)
    if [ -z "$LOWEST" ]; then
        # Not even self visible in DNS — discovery is broken. Electing
        # anyway risks split-brain (every isolated node would self-elect),
        # so fail closed and let Fly restart us into a working state.
        log "✗ no machines visible via vms.${APP}.internal TXT — refusing to elect; exiting"
        exit 1
    fi
    if [ "$FLY_MACHINE_ID" = "$LOWEST" ]; then
        ROLE=primary
        PRIMARY_ADDR="$SELF_ADDR"
        log "cold cluster — this machine ($FLY_MACHINE_ID) is lowest ID; booting as primary"
    else
        ROLE=replica
        PRIMARY_ADDR=""
        for _ in $(seq 1 10); do
            PRIMARY_ADDR=$(resolve_addr "$LOWEST")
            [ -n "$PRIMARY_ADDR" ] && break
            log "waiting for DNS on elected primary $LOWEST"
            sleep 2
        done
        if [ -z "$PRIMARY_ADDR" ]; then
            log "✗ elected primary $LOWEST has no resolvable 6PN address — exiting for restart"
            exit 1
        fi
        log "cold cluster — booting as replica of $LOWEST ($PRIMARY_ADDR)"
    fi
fi

# ─── Config render ───────────────────────────────────────────
if [ "$ROLE" = "primary" ]; then
    REPLICAOF_DIRECTIVE=""
else
    REPLICAOF_DIRECTIVE="replicaof ${PRIMARY_ADDR} 6379"
fi

export PRIMARY_ADDR REPLICAOF_DIRECTIVE VALKEY_ADMIN_PASSWORD SENTINEL_PASSWORD MAXMEMORY MAXMEMORY_POLICY
envsubst < /conf/valkey.conf.template   > /etc/valkey.conf
envsubst < /conf/sentinel.conf.template > /etc/sentinel.conf

# Sentinel ACL users (static: restricted `default` for consumers + privileged
# `sentinel-admin`). Strip docs to parser-clean form like the data-plane aclfile.
envsubst < /conf/sentinel-users.acl.template \
    | grep -vE '^[[:space:]]*(#|$)' \
    > /data/sentinel-users.acl
chmod 600 /data/sentinel-users.acl
log "rendered /data/sentinel-users.acl (default + sentinel-admin)"

# HAProxy config lives in /run, off the persistent /data volume. Only
# FLY_APP_NAME is substituted: HAProxy expands the admin password from its own
# environment, so the rendered file holds no secret.
# shellcheck disable=SC2016 # literal SHELL-FORMAT for envsubst
envsubst '${FLY_APP_NAME}' < /conf/haproxy.cfg.template > /run/haproxy.cfg

# ─── Coordinated drain on SIGINT/SIGTERM ─────────────────────
# Fly's `machine stop` and rolling-deploy machine replacement default
# to SIGINT. Trap both for safety.
drain() {
    log "termination signal received — draining (self=$SELF_ADDR)"

    # Stop the front door first, before CLIENT PAUSE: this node's HAProxy must
    # not keep forwarding Fly proxy traffic into the pause. Consumers reconnect
    # through <app>.flycast to a peer's HAProxy; the peers' shutdown-sessions
    # closes their side when this primary is demoted.
    pkill -KILL haproxy || true

    # Everything is IP-addressed (see header): the monitor entry is a 6PN
    # IP and replicas register by source IP, so get-master-addr-by-name
    # returns an IP comparable to our own FLY_PRIVATE_IP. Retry an empty
    # answer briefly — a transiently busy local sentinel must not flip a
    # primary's drain onto the skip-failover branch.
    local current_primary=""
    local _i
    for _i in 1 2 3; do
        current_primary=$(vksentinel \
            sentinel get-master-addr-by-name mymaster 2>/dev/null | head -1 || true)
        [ -n "$current_primary" ] && break
        sleep 0.3
    done
    log "drain: sentinel says primary='$current_primary' self='$SELF_ADDR'"

    if [ "$current_primary" = "$SELF_ADDR" ]; then
        log "this node is primary — running coordinated failover (GCP pattern)"

        # 1. Pause new writes (reads + replication continue). Admin user
        #    required for CLIENT PAUSE (in @admin).
        log "step 1/4: CLIENT PAUSE WRITE 2000"
        vkadmin CLIENT PAUSE 2000 WRITE > /dev/null 2>&1 || true

        # 2. Wait for replicas to fully catch up
        log "step 2/4: WAIT 2 1500 (drain replication)"
        local acked
        acked=$(vkadmin WAIT 2 1500 2>/dev/null || echo 0)
        log "$acked/2 replicas caught up at promotion time"

        # 3. Trigger election. Replicas are at zero lag → no data loss.
        log "step 3/4: SENTINEL FAILOVER mymaster"
        vksentineladmin sentinel failover mymaster > /dev/null 2>&1 || true

        # 4. Poll for new primary
        log "step 4/4: poll for new primary"
        local i new_primary
        for i in $(seq 1 8); do
            new_primary=$(vksentinel \
                sentinel get-master-addr-by-name mymaster 2>/dev/null | head -1 || true)
            if [ -n "$new_primary" ] && [ "$new_primary" != "$SELF_ADDR" ]; then
                log "failover complete: $SELF_ADDR → $new_primary"
                break
            fi
            sleep 0.25
        done
    else
        log "not primary (primary=$current_primary) — skipping coordinated failover"
    fi

    # Conditional SHUTDOWN: NOSAVE if no longer primary (RDB would be stale),
    # SAVE if drain failed and we're still primary (preserve unreplicated
    # writes). Query while the local sentinel is still alive — asking after
    # the kill below would always read as "not primary".
    local still_primary
    still_primary=$(vksentinel \
        sentinel get-master-addr-by-name mymaster 2>/dev/null | head -1 || true)

    # Stop sentinel. KILL, not TERM — the daemons are spawned with SIGTERM
    # ignored (see process-start block) and sentinel keeps no state that
    # needs a graceful exit (config rewrites are synchronous).
    pkill -KILL valkey-sentinel || true
    if [ "$still_primary" = "$SELF_ADDR" ]; then
        log "still primary at drain end — SHUTDOWN SAVE"
        vkadmin SHUTDOWN SAVE > /dev/null 2>&1 || true
    else
        log "no longer primary — SHUTDOWN NOSAVE"
        vkadmin SHUTDOWN NOSAVE > /dev/null 2>&1 || true
    fi
    exit 0
}
# ─── Start processes ─────────────────────────────────────────
# Spawn the daemons with SIGINT/SIGTERM IGNORED. Fly's machine-stop signal
# can reach the whole process group, not just this script — and a default-
# disposition valkey-server commits suicide on SIGINT before the drain
# handler gets to orchestrate (observed: instant exit → no SENTINEL
# FAILOVER → consumers eat the slow 5s-sdown path). Ignored dispositions
# inherit through fork+exec, trapped ones reset to default — so ignore
# FIRST, spawn, then install our trap. drain() stops the daemons
# explicitly (SHUTDOWN / pkill), which works regardless of disposition.
# HAProxy installs its own SIGINT/SIGTERM handlers, so a group-wide stop
# signal ends it at once — the same thing drain() does first.
trap '' SIGINT SIGTERM

log "starting valkey-server as $ROLE (primary=$PRIMARY_ADDR)"
valkey-server   /etc/valkey.conf   --daemonize no &
SERVER_PID=$!

sleep 2

log "starting valkey-sentinel"
valkey-sentinel /etc/sentinel.conf --daemonize no &
SENTINEL_PID=$!

log "starting haproxy (flycast front door on :6380)"
haproxy -db -f /run/haproxy.cfg &
HAPROXY_PID=$!

trap drain SIGINT SIGTERM

# ─── Fail closed: sentinel must enforce auth ─────────────────
# Sentinel auth runs through an aclfile. If this Valkey build
# doesn't honor `aclfile` in sentinel mode, sentinel could come up with the
# built-in `default` user (nopass, +@all) — wide open. Poll until sentinel
# answers, then require that an UNAUTHENTICATED command is rejected. A PONG
# with no auth means the ACL didn't load → refuse to run (crash-loop is loud
# and safe; it surfaces on staging before this reaches prod). A sentinel that
# never answers within 20s is unproven, not safe: refuse to run then too.
auth_enforced=0
for _ in $(seq 1 40); do
    resp=$(valkey-cli -p "$SENTINEL_PORT" ping 2>&1 || true)
    case "$resp" in
        *NOAUTH*|*WRONGPASS*|*"no authentication"*)
            log "sentinel auth enforced (unauthenticated ping rejected)"
            auth_enforced=1
            break ;;
        PONG)
            log "✗ FATAL: sentinel accepted an unauthenticated PING — ACL not enforced; refusing to run"
            exit 1 ;;
        *)  sleep 0.5 ;;  # not listening yet / connection refused
    esac
done
if [ "$auth_enforced" -ne 1 ]; then
    log "✗ FATAL: sentinel never answered the auth probe (last reply: ${resp:-none}); refusing to run"
    exit 1
fi

# Wait for ANY managed process to exit. Bare `wait` (no args) blocks until
# ALL children exit, which would leave a half-dead container alive (e.g. server
# up, sentinel or proxy dead) with nothing to trigger a restart. `wait -n`
# returns on the FIRST exit so we can bail and let Fly recreate the machine.
# The drain trap takes over first on SIGINT/SIGTERM. (Needs bash ≥4.3 —
# alpine ships bash 5.)
EXIT=0
wait -n || EXIT=$?
dead=""
kill -0 "$SERVER_PID" 2>/dev/null || dead="valkey-server"
kill -0 "$SENTINEL_PID" 2>/dev/null || dead="${dead:+$dead, }valkey-sentinel"
kill -0 "$HAPROXY_PID" 2>/dev/null || dead="${dead:+$dead, }haproxy"
log "${dead:-a managed process} exited (status $EXIT) — exiting to force machine restart"
exit "$EXIT"
