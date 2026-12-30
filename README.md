# fly-valkey

Production Valkey on Fly.io, in two shapes:

- **`single/`**: one machine. For caches that can rebuild from their source of record, and for queues whose in-flight jobs can be regenerated after a restart.
- **`ha/`**: three machines across three availability zones, with Sentinel failover and an HAProxy front door. Rolling deploys cause about a second of write blackout. Use it for sessions, queues and locks that must survive a node loss.

Both expose the same single private address, `<app>.flycast:6379`. Both enforce one ACL user per consuming service, scoped to its own key prefix. The apps of one project can share an instance, each reading and writing only its own keys; give every project its own instance (see [Access model](#access-model)).

Everything is plain Fly config and shell. The containers configure themselves from `fly.toml [env]` and Fly secrets at boot, so no tooling beyond `flyctl` is needed.

## Which one

| Workload | Pick |
|---|---|
| Object cache, page cache, anything regenerable | `single` |
| Queues (BullMQ, Horizon) where a restart may drop in-flight jobs | `single` with `MAXMEMORY_POLICY=noeviction` |
| Sessions that must survive a restart, queues that cannot lose work, locks | `ha` |

The HA template has been validated on staging with `ha/failover-test.sh`. Run that test against your own staging app before you rely on it in production.

## Sizing

Pick the smallest tier that fits. Raise it only when `INFO memory` shows `used_memory` approaching `maxmemory`. Prices are rough Fly list prices per machine, before volumes.

| Tier | `[[vm]]` | `MAXMEMORY` | `IO_THREADS` | `ACTIVEDEFRAG_CYCLE_MAX` | Volume | Auto-extend limit | ~$/mo |
|---|---|---|---|---|---|---|---|
| xs | shared, 1 CPU, 512 MB | `256mb` | 1 | 10 | 1 GB | 4GB | 2 |
| **s** | shared, 1 CPU, 1024 MB | `768mb` | 1 | 10 | 2 GB | 4GB | 3 |
| m | shared, 1 CPU, 2048 MB | `1500mb` | 1 | 10 | 3 GB | 6GB | 5 |
| m2 | shared, 2 CPU, 2048 MB | `1500mb` | 2 | 25 | 3 GB | 6GB | 8 |
| l | shared, 2 CPU, 4096 MB | `3072mb` | 2 | 25 | 6 GB | 12GB | 10 |
| xl | shared, 4 CPU, 8192 MB | `6gb` | 4 | 25 | 12 GB | 24GB | 20 |

`IO_THREADS` and the defrag budget follow the vCPU count. On a single shared vCPU, an extra I/O thread has no second core to run on, so it only competes with a main loop that is already being throttled. On `single`, these settings go in `[env]`. The HA config does not set them.

`SAVE_POLICY=rdb` (single only) needs at least two vCPUs, so `m2` or larger. A BGSAVE fork on one shared vCPU was measured stalling the main loop for 20 seconds or more. `m2` exists to give `m`'s dataset room for that fork.

`shared-cpu-2x` tops out at 4 GB, which is why `xl` uses four CPUs.

## Deploy: single

```bash
cd single
# Edit fly.toml: app, primary_region, CONSUMERS, and the tier values.
APP=my-valkey REGION=ams

fly apps create "$APP" --org <org>

# One password per consumer, plus the admin password. Keep them in a
# password manager: Fly will not show them again.
fly secrets set -a "$APP" --stage \
    VALKEY_ADMIN_PASSWORD="$(openssl rand -hex 32)" \
    SVC_APP_PASSWORD="$(openssl rand -hex 32)"

fly volumes create valkey_data -a "$APP" --region "$REGION" \
    --size 2 --snapshot-retention 7 --yes

# Allocate the private flycast address BEFORE the first deploy. Without
# --no-public-ips, flyctl gives a services config a public IP.
fly ips allocate-v6 --private -a "$APP"
fly deploy -a "$APP" --no-public-ips
fly ips list -a "$APP"   # expect only a private_v6 address
```

## Deploy: HA

```bash
cd ha
# Edit fly.toml. The region must have three availability zones.
APP=my-valkey-ha REGION=ams

fly apps create "$APP" --org <org>

fly secrets set -a "$APP" --stage \
    VALKEY_ADMIN_PASSWORD="$(openssl rand -hex 32)" \
    SENTINEL_PASSWORD="$(openssl rand -hex 32)" \
    SVC_APP_PASSWORD="$(openssl rand -hex 32)"

# One volume per machine, each in a different zone.
for i in 1 2 3; do
  fly volumes create valkey_data -a "$APP" --region "$REGION" \
      --size 2 --snapshot-retention 7 --require-unique-zone --yes
done

fly ips allocate-v6 --private -a "$APP"
# --detach: the primary_http check stays red until a second machine joins, so
# waiting for it here would time out.
fly deploy -a "$APP" --no-public-ips --detach
fly scale count 3 -a "$APP" --region "$REGION" --yes
```

On a cold start, each machine asks its peers' Sentinels for the current primary, and follows the answer only if that node confirms it is primary. If none does within about 30 seconds, the machine with the lowest ID elects itself primary and the others join it as replicas.

Check every node with `fly ssh console -a "$APP" --machine <id> -C /health.sh`.

## Prebuilt images

Every release tag publishes both shapes to the GitHub Container Registry, as `ghcr.io/back-to-code/fly-valkey-single` and `ghcr.io/back-to-code/fly-valkey-ha`, tagged with the version (`0.2.0`) and its minor line (`0.2`). To deploy one instead of building from this checkout, replace the `[build]` section of `fly.toml` with the image, pinned by digest:

```toml
[build]
  image = 'ghcr.io/back-to-code/fly-valkey-ha@sha256:<digest>'
```

The release run lists each digest in its summary. Each image carries a signed build-provenance attestation; check it before you pin a digest:

```bash
gh attestation verify oci://ghcr.io/back-to-code/fly-valkey-ha@sha256:<digest> --owner Back-to-code
```

## Connecting an app

Set these on the consuming app:

```bash
fly secrets set -a <consuming-app> \
    REDIS_HOST=<valkey-app>.flycast \
    REDIS_PORT=6379 \
    REDIS_USER=app \
    REDIS_PASSWORD=<SVC_APP_PASSWORD> \
    CACHE_PREFIX=app
```

The consumer can only touch keys and channels under `<name>:*`. Valkey does not add the prefix for you, so configure it in the client: Laravel `'prefix' => env('CACHE_PREFIX').':'`, ioredis `keyPrefix`, WordPress `WP_REDIS_PREFIX`. If the prefix and the user name differ, every write fails with `NOPERM`.

Clients need no Sentinel support, not even on HA. During a failover, HAProxy closes sessions to the old primary. The client reconnects to the same address and reaches the new one. A command in flight at that moment fails, and retrying it is the app's job. Idle and blocking connections (`BLPOP`, pub/sub) are held for up to an hour.

To check the scoping from the consuming app:

```bash
fly ssh console -a <consuming-app> -C \
    'valkey-cli -h $REDIS_HOST --user $REDIS_USER -a $REDIS_PASSWORD SET app:probe ok'     # OK
fly ssh console -a <consuming-app> -C \
    'valkey-cli -h $REDIS_HOST --user $REDIS_USER -a $REDIS_PASSWORD SET other:probe no'   # NOPERM
```

## Access model

| User | Who | Permissions | Secret |
|---|---|---|---|
| `default` | nobody | off | none |
| `<consumer>` | one per consuming service | `~<name>:*` and `&<name>:*`, `+@all -@dangerous`, plus scripting, `WAIT`, `INFO`, and the `CLIENT` subcommands that apply to the caller's own connection | `SVC_<NAME>_PASSWORD` |
| `admin` | operators, replication, Sentinel | everything | `VALKEY_ADMIN_PASSWORD` |

`-@dangerous` keeps `FLUSHALL`, `FLUSHDB`, `KEYS`, `CONFIG` and `DEBUG` away from consumers. Consumers don't get `CLIENT LIST` either, because it would show other consumers' connections. Never put the admin password in a consuming app.

On HA, the Sentinel port has its own ACL. Consumers authenticate as Sentinel's `default` user with `SENTINEL_PASSWORD`, which allows discovery only. Every control subcommand, including `FAILOVER`, `RESET`, `MONITOR` and the inter-Sentinel vote `IS-MASTER-DOWN-BY-ADDR`, sits behind `sentinel-admin`. The entrypoint refuses to start if Sentinel accepts an unauthenticated command or never answers the auth probe.

The ACL file is re-rendered from `CONSUMERS` and the secrets on every boot. A user added live with `ACL SETUSER` disappears at the next restart. `fly.toml` is the source of truth.

Flycast and 6PN are reachable from every app in the Fly org, so the per-consumer ACL is the only thing keeping sibling apps out of each other's data. It stops one app from reading or writing another's keys, but the consumers on an instance still share its memory and connection limits, and one consumer can list the others' key names with `SCAN`. Put one project's apps on an instance, one consumer per app, and never share an instance between projects or clients.

### Extra grant: `+flushdb`

Some clients need `FLUSHDB`, for example the WordPress object cache, which flushes on release. Set `SVC_<NAME>_GRANTS = '+flushdb'` in `[env]`. That is the only grant the entrypoint accepts: any other token stops it from starting. `FLUSHDB` ignores key scoping and wipes the whole database for every consumer, and for every kind of key one consumer keeps there. Grant it only when the instance holds a single consumer whose whole keyspace is a cache. Otherwise, scan the prefix and `UNLINK` the keys.

## Operating

**Add a consumer.** Append the name to `CONSUMERS`, run `fly secrets set --stage SVC_<NAME>_PASSWORD=...`, then `fly deploy`. Single restarts in about 10 seconds; HA rolls one machine at a time.

A name starts with a lowercase letter, followed by up to 62 lowercase letters, digits, `-` or `_`. `admin` and `default` are taken. Two names that differ only in `-` versus `_`, such as `my-app` and `my_app`, would share one secret, so the entrypoint refuses the second. Every password, the admin and Sentinel ones included, may contain only `A-Z a-z 0-9 . _ ~ + / = -`; `openssl rand -hex 32` fits. The entrypoint refuses to start on any of these violations and logs which one it hit.

**Remove a consumer.** Drop the name from `CONSUMERS`, deploy, then `fly secrets unset SVC_<NAME>_PASSWORD`. Its keys stay in place but nobody can reach them. To delete them:

```bash
fly ssh console -a <app> -C '/purge.sh <name>'
```

The script refuses a name still listed in `CONSUMERS`. It scans and deletes inside Valkey, so a key name is never split by a shell into another consumer's key. On HA it goes through the local HAProxy and always reaches the primary.

**Rotate a consumer password without downtime.**

1. Set `SVC_<NAME>_PASSWORD_OLD` to the current password and `SVC_<NAME>_PASSWORD` to a new one, then deploy. Both passwords now work.
2. Switch the consuming app to the new password and confirm it is stable.
3. Unset `SVC_<NAME>_PASSWORD_OLD` and deploy.

The admin and Sentinel passwords double as replication and quorum credentials on HA, so they can only be rotated in one step. Expect a short replication and quorum disruption while the rolling deploy runs.

**Move an HA app to another Fly organization.** The move gives every machine a new private IP and restarts them one at a time. Expect downtime, and run it with `--skip-health-checks`: the first machine has no replica yet, so its `primary_http` check cannot pass.

```bash
fly apps move <app> --org <org> --skip-health-checks
fly checks list -a <app>
```

If `primary_http` is still failing after a few minutes, the cluster has no primary. Stop all three machines, then start them together, so that they elect a new one: `fly machine stop <id> <id> <id> -a <app>`, then `fly machine start <id> <id> <id> -a <app>`. The lowest machine ID becomes primary with the data on its own volume, so writes since its last snapshot can be lost.

**Inspect.** `fly ssh console -a <app>`, then `REDISCLI_AUTH=$VALKEY_ADMIN_PASSWORD valkey-cli --user admin` with `INFO memory`, `INFO replication`, `ACL LIST`, `ACL LOG`, `SLOWLOG GET`. The rendered config is in `/etc/valkey.conf` and `/data/users.acl`. On HA, the entrypoint keeps its log for the current and previous boot in `/data/entrypoint.log` and `/data/entrypoint.log.1`. Fly's log shipper drops the last seconds of a stopping machine, so these files are the record of a drain.

## How HA works

- **Addressing by 6PN IP, not hostname.** Fly DNS drops a stopped machine's records at exactly the moment Sentinel needs to see it as down. With hostnames, failover stalled for more than 30 seconds on resolution retries; with IPs it takes about 8.
- **Discovery without an API token.** The peer list comes from the `vms.<app>.internal` TXT record. The Machines API would need a token on every machine.
- **Coordinated drain.** When the primary receives SIGINT or SIGTERM, it stops its own HAProxy, runs `CLIENT PAUSE WRITE`, waits for the replicas with `WAIT`, triggers `SENTINEL FAILOVER`, and only then shuts down. The daemons are started with the stop signals ignored, so Fly's group-wide signal can't kill Valkey before the drain runs. `kill_timeout = 15` gives the drain room to finish.
- **HAProxy primary check.** A node counts as primary only if it reports `role:master` and has a replica that is online with a lag of at most 2 seconds. A partitioned old primary fails that check within a few seconds rather than after the 60-second replication timeout. `shutdown-sessions` then evicts the clients still connected to it. The `primary_http` health check fails on every machine when no node passes this rule.
- **Fail fast.** If any of Valkey, Sentinel or HAProxy exits, the entrypoint exits too, and Fly restarts the machine. A half-alive node never lingers.

`ha/failover-test.sh <staging-app>` runs seven scenarios:

1. SIGKILL the primary.
2. Drain the primary gracefully.
3. Soak a rolling deploy.
4. Check that the consumer Sentinel credential can discover the primary but run no control command (failover, vote, reset, set, remove, monitor, config).
5. Keep a flycast connection idle for 10 minutes.
6. Hold a `BLPOP` for 5 minutes.
7. Partition the primary from its peers while it stays up.

The script is destructive. It refuses app names without `staging`, `test` or `dev` unless `FAILOVER_TEST_FORCE=1` is set. It needs `fly`, `jq` and both passwords in its environment.

## Persistence and recovery

**Single.** With the default `SAVE_POLICY=none`, nothing is saved and a restart is a cold start. The entrypoint also deletes any `dump.rdb` left from an earlier `rdb` deploy; otherwise that frozen dataset would be reloaded on every boot. With `rdb`, snapshots run after 15 minutes if at least 1 key changed, after 5 minutes if at least 10 changed, or after 1 minute if at least 10,000 changed. Valkey also saves on shutdown.

**HA.** RDB snapshots run at 10 minutes, 5 minutes and 1 minute, with the same change thresholds. AOF is off. Replication is diskless.

**Both.** Fly volume snapshots are kept for 7 days. There are no off-site backups; add your own if you need disaster recovery.

| Failure | Single | HA |
|---|---|---|
| Process crash or OOM | Fly restarts the machine, ~10–30 s | Sentinel fails over, ~10–15 s |
| Stuck process with the port still open | Not detected automatically; run `/health.sh`, then `fly machine restart` | Sentinel marks it down |
| Host or volume loss | Restore from a volume snapshot (below) or start empty | Replace the machine; it joins as a replica |

To restore a single node: `fly volumes snapshots list <vol-id>`, then `fly volumes create valkey_data --snapshot-id <id> ...`, destroy the dead machine and `fly deploy` again. The app name doesn't change, so consumers need no update.

## Limits

- A failing health check never restarts a machine; Fly only reports it. On HA, `primary_http` also catches a cluster without a primary. Single has a TCP check only. `/health.sh` does the deeper per-node check but has to be run by hand.
- No off-site backups.
- Single has no replicas and no failover.
- Consumers on one instance share memory and connection limits and can see each other's key names. Isolation between projects comes from separate instances.
- Pricing figures are approximate and drift with Fly's list prices.

## License

MIT. See [LICENSE](LICENSE).
