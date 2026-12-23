# Self-hosting CtrlX Relay

CtrlX Relay pairs Mac and iOS clients, routes end-to-end encrypted WebSocket
frames, and optionally sends APNs notifications. It does not decrypt terminal
content. The community configuration has no account, payment, or license
requirement.

## Requirements

- Docker with Compose v2
- A domain with TLS termination for public WSS access
- Approximately 1 CPU and 1 GB RAM for a small deployment
- Optional Apple APNs key for iOS system notifications

## Local development

```bash
git clone https://github.com/jicezeng/CtrlX.git
cd CtrlX
./sbin/auto-env.sh
./sbin/start_server.sh
```

`auto-env.sh` creates `CtrlxPackage/.env.local` and assigns a deterministic
worktree-specific port. Stop the Relay with `./sbin/stop_server.sh`.

Configuration is zero-parameter and follows one priority list:

```text
.env.local > .env.production > .env.development > .env.test
```

Only the first existing file is loaded. Lower-priority files are not merged.
Copy one of the committed `CtrlxPackage/.env.*.example` templates to the
matching active filename. Active files and APNs private keys are Git-ignored.

## Production

1. Copy `.env.production.example` to `.env.production` on the server.
2. Set `CTRLX_VERSION` and `CTRLX_SOURCE_REVISION` to the exact released tag and
   full Git commit. `/version` and `/source` expose this mapping for AGPL users.
3. Generate a metrics token of at least 32 random characters, or leave it empty
   to disable `/metrics`.
4. Leave all APNs credentials empty unless push notifications are required.
5. Start through a shell that exports the selected file, or use the repository
   deployment script from a clean primary worktree.

The generic Caddy configuration is `CtrlxPackage/caddy/ctrlx.caddy`. It
expects `CTRLX_RELAY_HOST` in Caddy's own service environment and proxies to
`127.0.0.1:8080`. No public domain is hard-coded in the source tree.

The zero-parameter deployment script reads the repository root environment file:

```bash
cp .env.example .env.production
# edit .env.production, then:
./scripts/deploy.sh
```

It refuses a dirty worktree, verifies that the remote `.env.production` reports
the same version and commit, starts the container, then validates `/health` and
`/source`.

## Endpoints

| Endpoint | Purpose |
| --- | --- |
| `GET /health` | Process health |
| `GET /ready` | Relay readiness |
| `GET /version` | Product, version, protocol, commit, source and license |
| `GET /source` | Corresponding source and AGPL license |
| `GET /metrics` | Authenticated Prometheus metrics; disabled without token |
| `POST /api/pairing/register` | Register a Mac pairing code |
| `POST /api/pairing/review-invitations` | Authenticated account creates a one-use 30-day review invitation (metered mode) |
| `DELETE /api/pairing/review-invitations/:pairId` | Owning account revokes an invitation or its redeemed pairing |
| `POST /api/pairing/complete` | Complete pairing from a viewer |
| `GET /api/access/status` | Authenticated account allowance in metered mode; mode discovery in open mode |
| `WS /api/ws` | Encrypted relay stream |
| `GET /api/speed-test` | Speed-test protocol discovery; no-cache, using the current Relay credential |
| `WS /api/speed-test` | Independent, bounded latency/upload/download test |

WebSocket frames and complete messages are limited to 1 MiB, with at most 1024
fragments per message. The Relay pings every 30 seconds to detect unresponsive
peers. Reconnecting closes the previous socket; a peer that does not acknowledge
a close frame is forcibly disconnected after 5 seconds.

### Connection speed test

Mac Settings → Relay and iOS Settings → Hosts & Connection offer a manual speed
test. It measures this device's connection to the Relay, not the remote Host:
connection setup, five round-trip samples, jitter, upload and download in Mbps.
Each direction transfers at most 4 MiB; a test is cancelled after 90 seconds.
Leaving the page, changing the Relay or backgrounding the app cancels an active
test so suspended time cannot be reported as network latency or throughput.
Starts are limited to six per minute per credential (or IP in open mode), and
twelve per minute across the Relay, independently of business connections.
Metered Relays require an existing account or paired-device credential, apply
the account's speed limit and charge the transferred test payload to its allowance.
Upgrade the Relay as well as the client to enable this feature. Older Relays
return an unsupported message; the test never reconnects a paired peer.
Reverse proxies must pass WebSocket upgrades for `/api/speed-test` as well as `/api/ws`.

## Optional account authentication and traffic quotas

`RELAY_ACCESS_MODE=open` remains the default. To enable account access keys and
shared monthly allowances, explicitly select `metered` and mount a writable,
persistent `DATA_DIRECTORY`. Metered mode cannot be combined with the existing
Lemon Squeezy licensing configuration. Invalid mode or storage configuration
fails startup; storage failures during service reject traffic.

Create an account using the Relay executable inside that instance's container:

```bash
docker exec <relay-container> ./CtrlxExternalServer relay-admin account create \
  --name alice --monthly-quota 50GiB
```

The command returns the account ID and a newly generated key. Deliver the key
privately; it cannot be read back from the database. In Mac Host settings, open
Relay → Relay Traffic and save the key. Pair each Viewer normally.
Pair-specific Host/Viewer credentials are then saved separately in Keychain.
Authenticated network access requires HTTPS/WSS; loopback HTTP is permitted
for local development and SSH tunnels.

To provide application instructions for a restricted public Relay, set the optional
`RELAY_ACCESS_HELP_MESSAGE` in the selected Relay environment file, then restart
with the updated Relay build. For example:

```dotenv
RELAY_ACCESS_HELP_MESSAGE="此公共 Relay 供交流学习使用，首次接入需开通账号并获取 Access Token。请发送邮件至 agent@gravtice.com 申请。取得 Token 后，在 Mac 的 Settings → Relay → Relay Traffic → Access Key 中保存，再进行设备配对。"
```

The Relay appends this plain text to the existing reason only for
`RELAY_AUTH_REQUIRED` (missing, invalid, expired or revoked credentials), across
access status, pairing and WebSocket errors. Existing clients display the returned
message; no client or protocol update is required. Error codes, HTTP statuses and
credential checks stay unchanged. Quota, disabled-account, permission, rate-limit
and storage errors retain their own reasons. Unset/blank values add no guidance;
open-mode self-hosted Relays are unaffected. This option does not pause pairing or
prevent authenticated accounts from connecting. `PAIRING_PAUSED_MESSAGE` instead
refuses **all** new registrations and should be used only for maintenance.

The Mac's Relay Traffic section combines its account and paired Hosts. The same
account's allowance is shown once, using the latest quota revision. Viewer-only
Macs can read the allowance through their pairing credentials. Check and Reconnect
rechecks each credential independently; a healthy account cannot restore a revoked
pairing's access.

For a prepared review Host, Remote Access → Review Invitation creates a 256-bit
hex token. It can be redeemed once in the iOS or Mac Viewer pairing page within
30 days. Ordinary codes still expire after five minutes. The Relay stores only
the invitation hash and Host registration metadata, using the same transactional
pairing ledger and E2EE exchange. This feature requires metered-mode account
authentication; older or open-mode Relays reject it explicitly.

Host restart retains the pending invitation's Relay, device/key identity and
expiry, but not the token. Keep the token in private review notes; it grants full
Host access through normal pairing. Revocation is available before redemption,
including after expiry. After redemption, use Paired Viewers to unpair; the
redemption deadline does not automatically expire a completed pairing.

Authenticated registration, pairing status and WebSocket attempts are limited
per verified credential; allowance queries are limited per verified account.
Invalid or missing credentials consume separate anonymous buckets. For anonymous
pairing attempts behind a reverse proxy, set `RELAY_TRUSTED_PROXY_IPS` to the
comma-separated **socket peer IPs** of your proxies. The default is empty and
trusts no forwarding headers. A host-local Caddy connecting directly to a native
Relay typically uses `127.0.0.1,::1`; with Docker, configure the proxy/gateway
address actually seen inside the Relay container. Do not list public clients or
an entire private subnet. Unlisted peers cannot change buckets with forged
headers. The Relay walks `X-Forwarded-For` from right to left through only the
listed proxies, stopping at the first untrusted hop. Ensure your edge proxy
overwrites untrusted incoming forwarding headers; see
[Caddy's forwarding-header behavior](https://caddyserver.com/docs/caddyfile/directives/reverse_proxy#headers).

Monthly traffic is shared across the account's Hosts and paired Viewers. Months
start at 00:00 in Asia/Shanghai. Each admitted encrypted forwarding counts its
complete application envelope once; both directions and each Viewer count.
Negotiated v2 forwarding also charges the chunk headers and the Relay ACKs sent
back to the source; these are public egress too.
APNs delivery counts the encoded notification body. Controlled pairing, status
and heartbeat traffic is free and rate-limited. These bytes exclude TCP/TLS
overhead and do not equal the cloud provider's network bill.

Each account also has a shared bandwidth limit, default **2.5 Mbps** (decimal
2,500,000 bits/s, or 312,500 bytes/s). All pairings, both forwarding directions
and APNs bodies share it; opening more connections does not multiply the limit.
Traffic waits asynchronously using a bounded per-account token bucket (starting
empty, burst capped at `min(64 KiB, 50 ms × rate)`), yielding the account turn
every at most 50 ms so small requests do not stall behind large transfers while
high-rate streams avoid micro-sleep throughput loss. Account rate and status
snapshots are cached for 1 second (shared with the rate limiter's refresh
deadline, invalidated immediately on in-process updates).
Messages retain each ordered stream's order. This shapes application payloads,
not TCP/TLS overhead or a strict instantaneous network-interface rate. Legacy
WebSocket envelopes remain whole (up to 1 MiB). When the Relay and both peers advertise transport v2:

- Legacy Relays (without `relayTransportConfig`), `<= 2.5 Mbps` accounts, and
  legacy v2 senders use 16 KiB chunks with at most **4 × 16 KiB (64 KiB)**
  unacknowledged per sender.
- Against a high-rate or open new Relay, a new sender talking to a legacy v2
  receiver (which omits `maxRelayTransportChunkBytes` in `peerHello`) stays on
  16 KiB chunks and negotiates up to **16 × 16 KiB (256 KiB)** in flight.
- When Relay, Host, and Viewer all support adaptive v2 transport, higher
  account rates and open mode negotiate up to **32 × 64 KiB (2 MiB)**—strictly
  below the 8 MiB account ingress budget—keeping four credits reserved for
  interactive, terminal and audio traffic; connected adaptive peers also receive
  live window updates when the account's rate tier changes. Account-wide queued/active work is limited to 8 MiB / 4,096 frames
across connections. These changes need no new operator setting; see
[the transport contract](streaming-architecture.md#shared-relay-transport-version-2).
Heartbeats use a separate bounded lane so a bulk transfer cannot block liveness.
The existing bounded inbound queues still disconnect an overflowing producer
instead of dropping terminal bytes or growing memory without limit. Open mode
has no account bandwidth shaping.

```bash
docker exec <relay-container> ./CtrlxExternalServer relay-admin usage show --account alice
docker exec <relay-container> ./CtrlxExternalServer relay-admin quota add \
  --account alice --month 2026-11 --amount 20GiB \
  --request-id support-20261101-001 --reason 'Temporary allowance'
docker exec <relay-container> ./CtrlxExternalServer relay-admin account set \
  --account alice --monthly-quota 60GiB
docker exec <relay-container> ./CtrlxExternalServer relay-admin account show --account alice
docker exec <relay-container> ./CtrlxExternalServer relay-admin account set \
  --account alice --rate-limit-mbps 5
docker exec <relay-container> ./CtrlxExternalServer relay-admin account disable --account alice
docker exec <relay-container> ./CtrlxExternalServer relay-admin account enable --account alice
docker exec <relay-container> ./CtrlxExternalServer relay-admin key rotate --account alice
docker exec <relay-container> ./CtrlxExternalServer relay-admin pair revoke --pair <pair-id>
```

Use a unique request ID before each new top-up; retry with the same parameters
and ID to avoid adding twice. New top-ups must target the current billing month; retries of an existing ID
retain the original month. Top-ups expire at month end. Base
allowance changes apply next month. Key rotation normally preserves pair
credentials; `key rotate --revoke-pairs` also revokes them. Administration is
local-only; no public management API is exposed.

`account create` also accepts `--rate-limit-mbps`; omitting it uses 2.5 Mbps.
`account set` accepts a monthly quota, a rate, or both. Rates are positive decimal
Mbps with up to six decimal places; `account show` reports the configured integer
`rateLimitBitsPerSecond`. Updates are persistent and apply to connected clients
without restarting the Relay (an ongoing shaped message refreshes within one
second). Bandwidth settings do not change monthly usage or allowances.
On upgrade, existing accounts receive the 2.5 Mbps default without changing
credentials, pairing or usage. The database migrates to schema 2; rolling back
to a schema-1 Relay requires restoring its pre-upgrade database backup.

The Relay enforces monthly quotas in real time in memory (summing persisted,
in-flight committing, and pending bytes so an account never exceeds its
remaining allowance) and batches debits to SQLite via a single additive
`UPDATE usage SET used_bytes=used_bytes+?` transaction (preserving WAL and
`synchronous=FULL` concurrency safety with `relay-admin`). Under normal I/O, a
flush is initiated once pending bytes reach **1 MiB** or **500 ms** have elapsed
since the first buffered byte, as well as when remaining quota reaches **0**, on
in-process status queries, on administrative quota/account mutations, on socket
disconnect (including speed-test connections), and on graceful shutdown. If a
synchronous flush rolls back, only previously committed traffic stays pending
while the rejected frame is not billed; a known write failure blocks subsequent
traffic with `.unavailable` (never `.quotaExceeded`) until SQLite writes succeed
again, and failed flushes retry automatically with bounded backoff (`500 ms`–`5 s`).

**Crash and out-of-process read boundaries:** `synchronous=FULL` protects every
committed SQLite transaction, but **1 MiB** and **500 ms** are normal
flush-initiation triggers rather than a hard upper bound on uncommitted traffic.
While one batch is waiting to commit (for example under an external SQLite write
lock or slow disk I/O), concurrent admissions can buffer an additional in-memory
batch within the remaining quota, and failed flushes keep previously admitted
bytes pending across retry backoff. A sudden process crash (`SIGKILL`) or power
loss can therefore lose any admitted bytes that are still committing, buffered
in memory, or awaiting retry. Likewise, an out-of-process
`relay-admin usage show` only reads committed SQLite transactions and cannot
force a running Relay to flush its in-memory ledger, so its figure can lag
behind live traffic until pending flushes commit. A disconnect after
admission may still leave admitted bytes charged without peer delivery. An
insufficient allowance rejects the whole next message, preserves the actual
remainder and closes the affected stream. Clients retain their pairing and show
the restriction. Active clients check for recovery every 30 seconds and on
foreground entry; users can also choose Check and Reconnect. Recovery requests
fresh snapshots and never replays uncertain write operations. Local Host tasks
continue.

The authoritative store is `DATA_DIRECTORY/relay-access.sqlite` with SQLite
WAL and FULL synchronization. Back up the stopped isolated instance's complete
data directory, or use SQLite's online backup facilities; copying just the main
file while running can omit committed WAL data. Legacy `pairs.json` remains
untouched and is not granted account authority. Enabling metered mode requires
new authentication and pairing. Deploy compatible clients first, then set an
appropriate `MIN_CLIENT_VERSION` with unknown versions rejected before switching
the service. Returning to open mode restores open admission and is not a quota
recovery procedure. See [design and acceptance status](relay-access-quota-design.md).

## APNs

For push notifications, mount a `.p8` key read-only at `/secrets/AuthKey.p8`
and configure `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_BUNDLE_ID` and
`APNS_ENVIRONMENT`. `APNS_BUNDLE_ID` must match the installed CtrlX iOS build;
the current iOS distribution identity is `com.gravtice.ctrlx`. Ad Hoc and
TestFlight/App Store builds use `APNS_ENVIRONMENT=production`; development-signed
builds use the development environment.

If APNs values are absent, the Relay continues to provide pairing and live WSS
transport without iOS system notifications. There is no background-monitor or
local-alert fallback; Mac Viewer desktop notifications still use the live socket.

## Security notes

- Expose only the TLS reverse proxy; the Compose port binds to loopback.
- Back up the Relay data directory and test restoration.
- Treat pairing records, IP addresses, device metadata and APNs tokens as
  personal data even though terminal content is encrypted.
- Rotate APNs and monitoring credentials without committing them.
- Set `MIN_CLIENT_VERSION=3.0.0` and reject unknown versions for a CtrlX-only
  production Relay; CtrlX 3 intentionally does not share Gallager 2.x identity.
