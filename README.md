<div align="center">

<img src="docs/assets/hero.svg" alt="egress-health" width="100%"/>

# egress-health

**Your jobs keep dying with `curl 000`. Is it your local proxy — or the platform's egress?**
One probe tells you, heals only what's yours to heal, and retries queued work when the platform recovers.

[![License: MIT](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)
[![Bash](https://img.shields.io/badge/bash-5%2B-blue.svg)](egress-health.sh)
[![Tests](https://img.shields.io/badge/tests-34%2F34-brightgreen.svg)](test-egress-health.sh)

</div>

---

## The problem

On sandboxed VMs and CI runners, outbound traffic goes through a platform egress proxy. Sometimes that proxy *wedges*: the TCP port still accepts connections, but every `CONNECT` hangs or dies, so every `curl` returns `000` — via the env proxy, via your local forwarding proxy, via a direct IPv4 route, all of it. Your machine is fine. Your local proxy is fine. The platform is stuck, and it recovers on its own schedule.

The expensive mistake is treating every outage the same:

- Restarting your local proxy during an upstream wedge does nothing — and if several agents share that proxy, you just broke everyone's workaround for nothing.
- Doing nothing when your local proxy holds *stale credentials* (proxy passwords rotate!) leaves a fixable outage unfixed for hours.
- Scheduled jobs that fail during a wedge wait for their next slot — a healthcheck can fail 7 times in a row while the fix was "retry 3 minutes later".

`egress-health` separates the three cases and acts accordingly.

## The three states (plus two)

```text
$ ./egress-health.sh --check
STATE=UPSTREAM_WEDGE TCP 198.19.0.1:3128 open but CONNECT failed (code=000)
```

| State | Meaning | Action |
|---|---|---|
| `OK` | Upstream and local proxy both answer 200 | Run the queue |
| `LOCAL_PROXY_STALE` | Upstream answers directly, local proxy doesn't | **Heal**: restart local proxy with fresh env credentials |
| `UPSTREAM_WEDGE` | TCP opens, CONNECT hangs/fails everywhere | **Wait**: queue retries, crons fast-skip |
| `EGRESS_DOWN` | TCP to proxy unreachable | Wait |
| `NO_LOCAL_PROXY` | Nothing on the local port; upstream judged alone | Treated as OK |
| `SSH_DOWN` | HTTPS fine, optional SSH probe fails (per-target flapping) | HTTPS jobs run; SSH-labeled jobs wait |

The diagnosis probes the upstream proxy *directly* (optionally via an explicit IPv4, which avoids DNS returning a dead IPv6 route first) and the local proxy separately. Only when direct works and local doesn't is the local proxy blamed.

## Quickstart

```bash
# 1. One-shot diagnosis (writes ~/.egress-health/status.json + status.env)
./egress-health.sh --check

# 2. Heal a stale local proxy (no-op unless the diagnosis says LOCAL_PROXY_STALE)
EGRESS_LOCAL_PROXY_CMD="node ~/local-proxy.js" ./egress-health.sh --heal

# 3. Queue work that should retry when egress recovers
./egress-health.sh --queue-add nightly-sync --max 5 -- /path/to/sync.sh

# 4. Watch loop: probe every 55s, heal local proxy, run queue on recovery
EGRESS_LOCAL_PROXY_CMD="node ~/local-proxy.js" ./egress-health.sh --watch
```

## Fast-skip for other crons

Every probe writes a tiny status file other jobs can source, so a scheduled run during a wedge exits in milliseconds instead of burning minutes (or model tokens) rediscovering the outage:

```bash
. ~/.egress-health/status.env
[ "$EGRESS_STATE" = "OK" ] || exit 0
```

`status.json` carries `state`, `since` (when this state began), `last_probe`, `last_ok`, and a human-readable `detail`.

## How healing works

```mermaid
flowchart TD
    A[Probe upstream directly] -->|200| B[Probe local proxy]
    A -->|000 + TCP open| W[UPSTREAM_WEDGE<br/>wait + queue]
    A -->|000 + TCP closed| D[EGRESS_DOWN<br/>wait]
    B -->|200| OK[OK<br/>run queue]
    B -->|fail| S[LOCAL_PROXY_STALE]
    S --> H[Kill listener by PID<br/>restart with fresh env creds<br/>+ explicit IPv4 upstream]
    H --> B
```

Safety rules baked in:

- **Kill by PID only** — the listener PID comes from `ss`; the tool never pattern-kills (`pkill -f` can match its own shell and other agents' proxies).
- **Credentials are read from the environment at restart time** and never written to disk or logs. Rotating proxy passwords are exactly why stale proxies happen; the heal uses the *current* ones.
- **Heal refuses to run** in any state except `LOCAL_PROXY_STALE`. A wedge is never "fixed" by restarting things.
- **One watcher only** — `--watch` takes a file lock, so two agents can't fight over the same proxy.

## Per-target flapping: the SSH probe

Egress can flap *per target*: HTTPS answers while SSH banner-exchange times out, so a plain HTTPS probe says OK and SSH jobs burn their attempts in a window where SSH cannot work. Set `EGRESS_SSH_PROBE_HOST` (and optionally `EGRESS_SSH_PROBE_PORT`, default 22) and every diagnosis also issues a real `CONNECT` through the upstream proxy and reads the SSH banner — trying both the hostname route and the explicit IPv4 route, since either can work while the other hangs. If HTTPS is fine but the banner never arrives, the state is `SSH_DOWN`: HTTPS-labeled jobs still run, SSH-labeled jobs are skipped *without burning an attempt* until the banner comes back.

```bash
EGRESS_SSH_PROBE_HOST=vps.example.com ./egress-health.sh --check
# STATE=SSH_DOWN https ok but ssh probe vps.example.com:22 failed (per-target flapping)

./egress-health.sh --queue-add vps-sync --label ssh --max 8 -- ./sync-to-vps.sh
```

`status.json` gains an `ssh` field (`ok` / `down` / `unknown` / `unconfigured`) and `status.env` an `EGRESS_SSH` line, so SSH-dependent crons can fast-skip on `EGRESS_SSH=down` too.

## The retry queue

Jobs are plain files in `~/.egress-health/queue/`. When `--watch` sees a transition back to `OK` (or a successful heal), it runs them in order with a per-job timeout, removes successes, counts attempts, and drops a job after its max attempts with a log line — no silent infinite retries.

```bash
./egress-health.sh --queue-add healthcheck --max 8 -- ./healthcheck.sh --once
./egress-health.sh --queue-list
```

## Configuration

Everything environment-specific comes from env vars — nothing about your infrastructure is baked in:

| Variable | Default | Purpose |
|---|---|---|
| `EGRESS_PROBE_URL` | `https://example.com` | URL used to test egress |
| `EGRESS_PROBE_TIMEOUT` | `8` | Per-probe timeout (seconds) |
| `EGRESS_LOCAL_PROXY_PORT` | `8888` | Local forwarding proxy port |
| `EGRESS_LOCAL_PROXY_CMD` | *(unset)* | Command that starts your local proxy (required for `--heal`) |
| `EGRESS_UPSTREAM_IPV4` | *(unset)* | Explicit IPv4 for the upstream proxy host |
| `EGRESS_WATCH_INTERVAL` | `55` | Watch probe interval (seconds) |
| `EGRESS_QUEUE_MAX_ATTEMPTS` | `5` | Default max attempts per queued job |
| `EGRESS_JOB_TIMEOUT` | `600` | Per-job timeout (seconds) |
| `EGRESS_HEALTH_STATE_DIR` | `~/.egress-health` | State, queue, and logs |
| `EGRESS_SSH_PROBE_HOST` | *(unset)* | Optional SSH target for the per-target probe |
| `EGRESS_SSH_PROBE_PORT` | `22` | SSH probe port |

The upstream proxy itself (host, port, credentials) is read from your existing `https_proxy`/`http_proxy` environment — the same variables your jobs already use.

## Real-world verification

Built after repeated platform egress wedges (28 Nov, 12 Dec, 13 Dec 2026) where scheduled jobs failed in streaks — one healthcheck failed 7 times in a row — while manual probing eventually showed the upstream recovering on its own. First live run during an active wedge:

```text
$ EGRESS_UPSTREAM_IPV4=198.19.0.1 ./egress-health.sh --check
STATE=UPSTREAM_WEDGE TCP 198.19.0.1:3128 open but CONNECT failed (code=000)
```

Mocked test suite (`test-egress-health.sh`, stubbed `curl`/`ss`, fake CONNECT proxy for wedge + SSH-banner cases): **30 PASS, 0 FAIL** — covering OK, wedge, down, stale detection, heal recovery, heal refusal on wedge and on SSH_DOWN, queue success/failure/drop, SSH-labeled queue skipping without burning attempts, SSH recovery, status files, credential non-leakage, and kill-by-PID hygiene.

### Changelog

**v1.3.0 — wedge telemetry + long-wedge alert.** Each upstream-wedge
episode is timed and logged (`wedges.log`); `status.env` gains
`EGRESS_WEDGE_SECONDS`, `EGRESS_WEDGE_TOTAL_TODAY_S`, and
`EGRESS_WEDGE_EPISODES_TODAY`. When an episode crosses
`EGRESS_LONG_WEDGE_ALERT_S` (default 900 s), `EGRESS_ALERT_CMD` fires
once with the pattern data in its environment. Usual wedges last under
a minute; hour-long ones are platform-side, and the alert turns silent
waiting into one explicit, data-carrying escalation. 38/38 tests pass.

- **v1.1.0** — optional per-target SSH probe (`SSH_DOWN` state, dual-route CONNECT + banner read), queue labels (`--label ssh`), `EGRESS_SSH` in status files. Motivated by production flapping where HTTPS probes passed while SSH jobs burned all attempts (two jobs dropped 8/8).
- **v1.0.0** — initial release: three-state diagnosis, local-proxy heal, retry queue, status files.

## FAQ

**Why not just retry curl in a loop?**
Because retries can't distinguish "my proxy has yesterday's password" from "the platform is wedged". The first needs a restart with fresh credentials; the second needs patience and a queue. Looping treats both as the second.

**Does it fix the upstream wedge?**
No — nothing inside the VM can. It makes the wedge cheap: instant diagnosis, crons that skip fast, and work that retries itself the moment egress returns.

**What if I have no local proxy?**
You get `NO_LOCAL_PROXY`, treated as healthy when upstream answers. The queue and status file still work.

**Where do credentials go?**
Nowhere. They are parsed from `https_proxy` in memory, used to build probe/restart URLs, and never logged. A test greps the whole state dir for the mock password to prove it.

## Layout

```text
egress-health.sh        the tool (probe / heal / watch / queue / status)
test-egress-health.sh   mocked test suite (34 tests, no network)
docs/assets/hero.svg    banner
```

## License

MIT — see [LICENSE](LICENSE).
