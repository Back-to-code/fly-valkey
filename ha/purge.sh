#!/usr/bin/env bash
#
# Delete every key a removed consumer left behind:
#   fly ssh console -a <app> -C '/purge.sh <name>'
#
# SCAN and UNLINK run together in one Lua call per batch, so key names never
# pass through a shell. A key named `app:x other:k` cannot be split into
# another consumer's key, and every key is checked against the prefix before
# it is deleted.

set -euo pipefail

PORT=6380   # the local HAProxy, which always routes to the primary

name="${1:-}"
if ! [[ "$name" =~ ^[a-z][a-z0-9_-]{0,62}$ ]]; then
    echo "usage: $0 <consumer-name>" >&2
    exit 2
fi
# A listed consumer is still live: remove it from CONSUMERS and deploy first.
if [[ ",${CONSUMERS//[[:space:]]/}," == *",$name,"* ]]; then
    echo "✗ '$name' is still in CONSUMERS; remove it and deploy before purging" >&2
    exit 1
fi

# shellcheck disable=SC2016 # Lua source, not shell
script='
local prefix = ARGV[2] .. ":"
local reply = redis.call("SCAN", ARGV[1], "MATCH", prefix .. "*", "COUNT", 1000)
local deleted = 0
for _, key in ipairs(reply[2]) do
    if string.sub(key, 1, #prefix) == prefix then
        redis.call("UNLINK", key)
        deleted = deleted + 1
    end
end
return {reply[1], deleted}'

cursor=0
total=0
while :; do
    out=$(REDISCLI_AUTH="$VALKEY_ADMIN_PASSWORD" valkey-cli -p "$PORT" --user admin --no-auth-warning \
        EVAL "$script" 0 "$cursor" "$name" 2>&1) || true
    if ! [[ "$out" =~ ^([0-9]+)$'\n'([0-9]+)$ ]]; then
        echo "✗ unexpected reply after $total keys: $out" >&2
        exit 1
    fi
    cursor=${BASH_REMATCH[1]}
    total=$((total + BASH_REMATCH[2]))
    [ "$cursor" = 0 ] && break
done
echo "purged $total keys under $name:"
