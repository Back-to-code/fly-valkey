FROM valkey/valkey:8.1.13-alpine

# Tools the entrypoint + healthcheck need:
#   bash       — entrypoint shell
#   bind-tools — `dig`: machine discovery via 6PN DNS TXT
#                (vms.<app>.internal) + debugging 6PN DNS issues
#   gettext    — `envsubst` for rendering config templates
#   haproxy    — consumer front door: forwards <app>.flycast:6379 (Fly proxy
#                → :6380) to the current primary. >=3.1 for `init-state`;
#                the build fails loudly if the base Alpine ships older.
# Deliberately NOT installed: flyctl, curl, jq. The Machines API
# (_api.internal:4280) requires a Bearer token even over 6PN, and
# shipping a token to every machine adds operational overhead — 6PN
# DNS gives the same started-machine list auth-free.
RUN apk add --no-cache bash bind-tools gettext 'haproxy>=3.1'

COPY entrypoint.sh /entrypoint.sh
COPY health.sh /health.sh
COPY purge.sh /purge.sh
COPY conf/ /conf/

RUN chmod +x /entrypoint.sh /health.sh /purge.sh

EXPOSE 6379 6380 6381 26379

ENTRYPOINT ["/entrypoint.sh"]
