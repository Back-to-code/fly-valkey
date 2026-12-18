FROM valkey/valkey:8.1.13-alpine

# Note: net.core.somaxconn is governed by the Fly host kernel — Fly Machines
# run unprivileged containers, /etc/sysctl.conf isn't applied without init.
# Fly hosts default somaxconn well above 511, so valkey's tcp-backlog 511
# is honoured without intervention.

# Tools the entrypoint needs:
#   bash       — entrypoint shell
#   gettext    — `envsubst` for rendering config + ACL templates
RUN apk add --no-cache bash gettext

COPY entrypoint.sh /entrypoint.sh
COPY health.sh /health.sh
COPY purge.sh /purge.sh
COPY conf/ /conf/

RUN chmod +x /entrypoint.sh /health.sh /purge.sh

EXPOSE 6379

ENTRYPOINT ["/entrypoint.sh"]
