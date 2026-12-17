#!/usr/bin/env bash
#
# fly-valkey-single entrypoint: render ACL + config, exec valkey-server.
#
# Single-node template's minimal counterpart to fly-valkey-ha's entrypoint.
# No sentinel, no replication, no coordinated drain — just ACL render +
# config render + foreground server. Signal handling falls through to
# valkey-server itself: under SAVE_POLICY=rdb that means SHUTDOWN SAVE on
# SIGTERM; under the default SAVE_POLICY=none there is nothing to save, any
# leftover /data/dump.rdb is deleted at boot (see render_conf), and the dataset
# is gone on restart, by design (cache workload).

set -euo pipefail

: "${VALKEY_ADMIN_PASSWORD:?VALKEY_ADMIN_PASSWORD secret required}"
: "${MAXMEMORY:=768mb}"
: "${CONSUMERS:=}"
# The ACL render reads CONSUMERS as one line, so names after a line break
# would be dropped without a word.
if [[ "$CONSUMERS" == *$'\n'* ]]; then
    echo "[entrypoint] ✗ CONSUMERS spans more than one line — refusing to start"
    exit 1
fi
# Tier-derived runtime tuning, set in fly.toml [env]. The defaults
# are the safe shared-cpu-1x shape: no RDB fork, no io-thread (there is no
# second core to offload to), and defrag on but with the small cycle budget so
# it can't monopolize the single throttled core.
: "${MAXMEMORY_POLICY:=allkeys-lru}"
: "${SAVE_POLICY:=none}"
: "${IO_THREADS:=1}"
: "${ACTIVEDEFRAG:=yes}"
: "${ACTIVEDEFRAG_CYCLE_MAX:=10}"

log() { echo "[entrypoint] $*"; }

# Every password lands in an ACL line as one `>password` token. Whitespace
# would split it into extra ACL rules, so passwords are held to a
# base64/URL-safe alphabet.
password_ok() { [[ "$1" =~ ^[A-Za-z0-9._~+/=-]+$ ]]; }

# ─── ACL users.acl render ────────────────────────────────────
# Dual-password support: if SVC_<UPPER>_PASSWORD_OLD is set (by
# the rotation step in the README), the user gets BOTH passwords. Both
# are valid until the _OLD secret is unset and the app redeployed.
render_acl() {
    local block="" count=0 seen=" " v name upper_name pw_var pw_old_var pw pw_old pw_clause grants_var grants extra_grants g
    for v in VALKEY_ADMIN_PASSWORD; do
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
            # fly.toml [env]). Fail-closed allowlist: only +flushdb is
            # permitted. Refusing to start on any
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
    export VALKEY_ADMIN_PASSWORD
    # Valkey's aclfile parser rejects anything that doesn't start with
    # `user` — no # comments, no blank lines. Strip them on the way to
    # /data so the rendered file is parser-clean.
    envsubst < /conf/users.acl.template \
        | grep -vE '^[[:space:]]*(#|$)' \
        > /data/users.acl
    chmod 600 /data/users.acl
    log "rendered /data/users.acl ($count consumers)"
}

# ─── valkey.conf render ──────────────────────────────────────
# Every tier-dependent directive is rendered here from [env]. Each input is
# checked against a fail-closed allowlist first — the same posture as the ACL
# grants above: a typo'd or injected value must refuse to start, never render
# a config that silently disagrees with what the operator deployed.
render_conf() {
    local save_directives io_threads_do_reads

    case "$MAXMEMORY_POLICY" in
        allkeys-lru|noeviction) ;;
        *) log "✗ invalid MAXMEMORY_POLICY '$MAXMEMORY_POLICY' (want: allkeys-lru|noeviction) — refusing to start"; exit 1 ;;
    esac
    case "$SAVE_POLICY" in
        none) save_directives='save ""' ;;
        rdb)  save_directives=$'save 900 1\nsave 300 10\nsave 60 10000' ;;
        *)    log "✗ invalid SAVE_POLICY '$SAVE_POLICY' (want: none|rdb) — refusing to start"; exit 1 ;;
    esac
    case "$IO_THREADS" in
        [1-8]) ;;
        *)     log "✗ invalid IO_THREADS '$IO_THREADS' (want: 1-8) — refusing to start"; exit 1 ;;
    esac
    case "$ACTIVEDEFRAG" in
        yes|no) ;;
        *)      log "✗ invalid ACTIVEDEFRAG '$ACTIVEDEFRAG' (want: yes|no) — refusing to start"; exit 1 ;;
    esac
    case "$ACTIVEDEFRAG_CYCLE_MAX" in
        [1-9]|[1-6][0-9]|7[0-5]) ;;
        *) log "✗ invalid ACTIVEDEFRAG_CYCLE_MAX '$ACTIVEDEFRAG_CYCLE_MAX' (want: 1-75) — refusing to start"; exit 1 ;;
    esac
    if [ "$IO_THREADS" -ge 2 ]; then
        io_threads_do_reads=yes
    else
        io_threads_do_reads=no
    fi

    # Only now that every input validated (nothing destructive before a
    # refusal): `save ""` stops NEW snapshots, but a dump.rdb already on the
    # volume — written by an earlier rdb-policy deploy, or by that deploy's
    # SIGTERM save on the way out of a conversion — is still LOADED at every
    # boot. Left in place it resurrects a frozen dataset forever, since keys
    # without a TTL never age out of it. Delete it, so "no persistence" means
    # what it says.
    if [ "$SAVE_POLICY" = none ] && [ -f /data/dump.rdb ]; then
        log "SAVE_POLICY=none — deleting /data/dump.rdb; a leftover snapshot would be reloaded on every restart"
        rm -f /data/dump.rdb
    fi

    SAVE_DIRECTIVES="$save_directives"
    IO_THREADS_DO_READS="$io_threads_do_reads"
    export MAXMEMORY MAXMEMORY_POLICY SAVE_DIRECTIVES IO_THREADS IO_THREADS_DO_READS ACTIVEDEFRAG ACTIVEDEFRAG_CYCLE_MAX
    envsubst < /conf/valkey.conf.template > /etc/valkey.conf
    log "rendered /etc/valkey.conf (maxmemory=$MAXMEMORY policy=$MAXMEMORY_POLICY save=$SAVE_POLICY io-threads=$IO_THREADS activedefrag=$ACTIVEDEFRAG cycle-max=$ACTIVEDEFRAG_CYCLE_MAX)"
}

render_acl
render_conf

log "starting valkey-server"
exec valkey-server /etc/valkey.conf
