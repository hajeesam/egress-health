#!/usr/bin/env bash
# egress-health — tell apart a stale local proxy from an upstream egress wedge,
# heal only the local proxy, and retry queued jobs when egress recovers.
#
# States:
#   OK                  upstream + local proxy both answer
#   LOCAL_PROXY_STALE   upstream answers directly, local proxy does not -> healable
#   UPSTREAM_WEDGE      TCP to proxy opens but CONNECT hangs/fails everywhere -> wait
#   EGRESS_DOWN         cannot even open TCP to the proxy
#   NO_LOCAL_PROXY      no local proxy configured/listening (upstream judged alone)
#   SSH_DOWN            HTTPS fine, but the optional SSH probe fails (per-target
#                       flapping: web works, SSH banner never arrives). SSH-labeled
#                       queued jobs wait; HTTPS jobs still run.
#
# Credentials are read from the https_proxy/http_proxy environment at runtime
# and are never written to disk or logs.
set -u

STATE_DIR="${EGRESS_HEALTH_STATE_DIR:-$HOME/.egress-health}"
PROBE_URL="${EGRESS_PROBE_URL:-https://example.com}"
PROBE_TIMEOUT="${EGRESS_PROBE_TIMEOUT:-8}"
LOCAL_PROXY_PORT="${EGRESS_LOCAL_PROXY_PORT:-8888}"
LOCAL_PROXY_CMD="${EGRESS_LOCAL_PROXY_CMD:-}"
UPSTREAM_IPV4="${EGRESS_UPSTREAM_IPV4:-}"
WATCH_INTERVAL="${EGRESS_WATCH_INTERVAL:-55}"
MAX_ATTEMPTS_DEFAULT="${EGRESS_QUEUE_MAX_ATTEMPTS:-5}"
JOB_TIMEOUT="${EGRESS_JOB_TIMEOUT:-600}"
SSH_PROBE_HOST="${EGRESS_SSH_PROBE_HOST:-}"
SSH_PROBE_PORT="${EGRESS_SSH_PROBE_PORT:-22}"
LONG_WEDGE_ALERT_S="${EGRESS_LONG_WEDGE_ALERT_S:-900}"
ALERT_CMD="${EGRESS_ALERT_CMD:-}"

STATUS_JSON="$STATE_DIR/status.json"
STATUS_ENV="$STATE_DIR/status.env"
WEDGE_LOG="$STATE_DIR/wedges.log"
WEDGE_STATE_FILE="$STATE_DIR/wedge-state"
QUEUE_DIR="$STATE_DIR/queue"
LOG_FILE="$STATE_DIR/egress-health.log"
WATCH_LOCK="$STATE_DIR/watch.lock"

mkdir -p "$STATE_DIR" "$QUEUE_DIR"

now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }
log() { printf '%s %s\n' "$(now_iso)" "$*" >>"$LOG_FILE"; }

# --- proxy credential handling (never logged) ---------------------------------
# Parse https_proxy like http://user:pass@host:port into globals (values stay in memory).
PROXY_USER=""; PROXY_PASS=""; PROXY_HOST=""; PROXY_PORT=""
parse_proxy_env() {
  local raw="${https_proxy:-${HTTPS_PROXY:-${http_proxy:-${HTTP_PROXY:-}}}}"
  [ -n "$raw" ] || return 1
  local rest="${raw#*://}"
  local authpart="" hostport="$rest"
  case "$rest" in
    *@*) authpart="${rest%@*}"; hostport="${rest##*@}" ;;
  esac
  case "$authpart" in
    *:*) PROXY_USER="${authpart%%:*}"; PROXY_PASS="${authpart#*:}" ;;
    "") ;;
    *) PROXY_USER="$authpart" ;;
  esac
  PROXY_HOST="${hostport%%:*}"
  PROXY_PORT="${hostport##*:}"
  [ -n "$PROXY_HOST" ] && [ -n "$PROXY_PORT" ]
}

proxy_url_for() { # $1 = host to use (hostname or IPv4)
  if [ -n "$PROXY_USER" ]; then
    printf 'http://%s:%s@%s:%s' "$PROXY_USER" "$PROXY_PASS" "$1" "$PROXY_PORT"
  else
    printf 'http://%s:%s' "$1" "$PROXY_PORT"
  fi
}

# --- probes --------------------------------------------------------------------
# http_code_via <proxy-url-or-empty> -> prints HTTP code (000 on failure)
http_code_via() {
  local proxy="$1" code
  if [ -n "$proxy" ]; then
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time "$PROBE_TIMEOUT" -x "$proxy" "$PROBE_URL" 2>/dev/null)" || code="000"
  else
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time "$PROBE_TIMEOUT" "$PROBE_URL" 2>/dev/null)" || code="000"
  fi
  printf '%s' "${code:-000}"
}

tcp_open() { # $1 host $2 port
  timeout "$PROBE_TIMEOUT" bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}

listener_pid() { # $1 port -> pid or empty (never pkill -f; kill by pid only)
  ss -tlnp 2>/dev/null | awk -v p=":$1" '$4 ~ p"$" {print $NF}' | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2
}

# --- SSH probe (optional, per-target) -------------------------------------------
# Egress can flap per target: HTTPS answers while SSH banner-exchange times out.
# The SSH probe issues a real CONNECT through the upstream proxy and reads the
# SSH banner. Both upstream routes are tried (hostname and explicit IPv4 when
# configured) because either route can work while the other hangs.
SSH_STATE="unconfigured"
ssh_probe_route() { # $1 = upstream proxy host to CONNECT through
  local host="$1" target="$SSH_PROBE_HOST:$SSH_PROBE_PORT"
  (
    exec 3<>"/dev/tcp/$host/$PROXY_PORT" 2>/dev/null || exit 1
    if [ -n "$PROXY_USER" ]; then
      local auth
      auth="$(printf '%s:%s' "$PROXY_USER" "$PROXY_PASS" | base64 | tr -d '\n')"
      printf 'CONNECT %s HTTP/1.1\r\nHost: %s\r\nProxy-Authorization: Basic %s\r\n\r\n' "$target" "$target" "$auth" >&3
    else
      printf 'CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n' "$target" "$target" >&3
    fi
    local status=""
    IFS= read -r -t "$PROBE_TIMEOUT" status <&3 || exit 1
    case "$status" in *" 200 "*) ;; *) exit 1 ;; esac
    local line=""
    while IFS= read -r -t "$PROBE_TIMEOUT" line <&3; do
      line="${line%$'\r'}"
      [ -z "$line" ] && break
    done
    local banner=""
    IFS= read -r -t "$PROBE_TIMEOUT" banner <&3 || exit 1
    case "$banner" in SSH-*) exit 0 ;; *) exit 1 ;; esac
  )
}
ssh_probe() { # sets SSH_STATE ok/down; returns 0 if ok
  SSH_STATE="down"
  local routes="$PROXY_HOST"
  if [ -n "$UPSTREAM_IPV4" ] && [ "$UPSTREAM_IPV4" != "$PROXY_HOST" ]; then
    routes="$PROXY_HOST $UPSTREAM_IPV4"
  fi
  local r
  for r in $routes; do
    if ssh_probe_route "$r"; then SSH_STATE="ok"; return 0; fi
  done
  return 1
}

# diagnose -> sets STATE, DETAIL, HTTPS_OK, SSH_STATE; returns 0 if fully OK
STATE="UNKNOWN"; DETAIL=""; HTTPS_OK=0
ssh_gate() { # after HTTPS success: optional SSH probe decides full OK vs SSH_DOWN
  if [ -z "$SSH_PROBE_HOST" ]; then SSH_STATE="unconfigured"; return 0; fi
  if ssh_probe; then
    DETAIL="$DETAIL; ssh probe $SSH_PROBE_HOST:$SSH_PROBE_PORT ok"
    return 0
  fi
  STATE="SSH_DOWN"
  DETAIL="https ok but ssh probe $SSH_PROBE_HOST:$SSH_PROBE_PORT failed (per-target flapping)"
  return 1
}

diagnose() {
  HTTPS_OK=0
  if [ -n "$SSH_PROBE_HOST" ]; then SSH_STATE="unknown"; else SSH_STATE="unconfigured"; fi
  parse_proxy_env || { STATE="EGRESS_DOWN"; DETAIL="no proxy env (https_proxy unset)"; return 1; }

  local upstream_host="$PROXY_HOST"
  [ -n "$UPSTREAM_IPV4" ] && upstream_host="$UPSTREAM_IPV4"

  local direct_code local_code=""
  direct_code="$(http_code_via "$(proxy_url_for "$upstream_host")")"

  local local_pid=""
  local_pid="$(listener_pid "$LOCAL_PROXY_PORT")"
  if [ -n "$local_pid" ]; then
    local_code="$(http_code_via "http://127.0.0.1:$LOCAL_PROXY_PORT")"
  fi

  if [ "$direct_code" = "200" ]; then
    if [ -z "$local_pid" ]; then
      STATE="NO_LOCAL_PROXY"; DETAIL="upstream ok (200), nothing listening on :$LOCAL_PROXY_PORT"
      HTTPS_OK=1; ssh_gate; return $?
    fi
    if [ "$local_code" = "200" ]; then
      STATE="OK"; DETAIL="upstream 200, local proxy 200"
      HTTPS_OK=1; ssh_gate; return $?
    fi
    STATE="LOCAL_PROXY_STALE"; DETAIL="upstream direct 200, local proxy :$LOCAL_PROXY_PORT code=${local_code:-none} pid=$local_pid"
    return 1
  fi

  # Upstream failed. Distinguish wedge (TCP opens, CONNECT dies) from down (TCP fails).
  if tcp_open "$upstream_host" "$PROXY_PORT"; then
    STATE="UPSTREAM_WEDGE"; DETAIL="TCP $upstream_host:$PROXY_PORT open but CONNECT failed (code=$direct_code)"
  else
    STATE="EGRESS_DOWN"; DETAIL="TCP $upstream_host:$PROXY_PORT unreachable (code=$direct_code)"
  fi
  return 1
}

is_wedge_state() { case "$1" in UPSTREAM_WEDGE|EGRESS_DOWN) return 0 ;; *) return 1 ;; esac; }

# Wedge episode tracking (v1.3.0): record each upstream-wedge episode with
# its duration, keep daily totals, and fire EGRESS_ALERT_CMD once per
# episode when it crosses EGRESS_LONG_WEDGE_ALERT_S (default 900s). Usual
# wedges last under a minute; hour-long ones are platform-side and worth
# one explicit alert with pattern data instead of silent waiting.
track_wedge() { # $1 prev_state; sets WEDGE_SECONDS, WEDGE_TOTAL_TODAY, WEDGE_EPISODES_TODAY
  local prev_state="$1" now_epoch; now_epoch="$(date +%s)"
  local today; today="$(date -u +%Y-%m-%d)"
  local w_start="" w_alerted="" w_day="" w_total=0 w_eps=0
  if [ -f "$WEDGE_STATE_FILE" ]; then
    # shellcheck disable=SC1090
    . "$WEDGE_STATE_FILE" 2>/dev/null || true
    w_start="${WEDGE_START:-}"; w_alerted="${WEDGE_ALERTED:-}"; w_day="${WEDGE_DAY:-}"
    w_total="${WEDGE_TOTAL:-0}"; w_eps="${WEDGE_EPISODES:-0}"
  fi
  if [ "$w_day" != "$today" ]; then w_total=0; w_eps=0; w_day="$today"; fi
  WEDGE_SECONDS=0
  if is_wedge_state "$STATE"; then
    if ! is_wedge_state "$prev_state" || [ -z "$w_start" ]; then
      w_start="$now_epoch"; w_alerted=""; w_eps=$((w_eps + 1))
      log "wedge: episode started (state=$STATE)"
    fi
    WEDGE_SECONDS=$((now_epoch - w_start))
    if [ "$WEDGE_SECONDS" -ge "$LONG_WEDGE_ALERT_S" ] && [ -z "$w_alerted" ]; then
      w_alerted=1
      log "wedge: LONG episode ${WEDGE_SECONDS}s (threshold ${LONG_WEDGE_ALERT_S}s); episodes_today=$w_eps total_today_s=$((w_total + WEDGE_SECONDS))"
      if [ -n "$ALERT_CMD" ]; then
        EGRESS_WEDGE_SECONDS="$WEDGE_SECONDS" EGRESS_WEDGE_EPISODES_TODAY="$w_eps"         EGRESS_WEDGE_TOTAL_TODAY_S="$((w_total + WEDGE_SECONDS))" EGRESS_STATE="$STATE"           timeout 60 bash -c "$ALERT_CMD" >>"$LOG_FILE" 2>&1 || log "wedge: alert cmd failed"
      fi
    fi
  else
    if is_wedge_state "$prev_state" && [ -n "$w_start" ]; then
      local dur=$((now_epoch - w_start))
      w_total=$((w_total + dur))
      printf '%s %s %ss %s->%s\n' "$(date -u -d "@$w_start" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "$w_start")" "$(now_iso)" "$dur" "$prev_state" "$STATE" >>"$WEDGE_LOG"
      log "wedge: episode ended after ${dur}s (total_today_s=$w_total episodes_today=$w_eps)"
    fi
    w_start=""; w_alerted=""
  fi
  WEDGE_TOTAL_TODAY=$((w_total + WEDGE_SECONDS))
  WEDGE_EPISODES_TODAY="$w_eps"
  {
    printf 'WEDGE_START=%s\n' "$w_start"
    printf 'WEDGE_ALERTED=%s\n' "$w_alerted"
    printf 'WEDGE_DAY=%s\n' "$w_day"
    printf 'WEDGE_TOTAL=%s\n' "$w_total"
    printf 'WEDGE_EPISODES=%s\n' "$w_eps"
  } >"$WEDGE_STATE_FILE"
}

write_status() {
  local prev_state="" since=""
  if [ -f "$STATUS_JSON" ]; then
    prev_state="$(grep -o '"state":"[^"]*"' "$STATUS_JSON" | head -1 | cut -d'"' -f4)"
    since="$(grep -o '"since":"[^"]*"' "$STATUS_JSON" | head -1 | cut -d'"' -f4)"
  fi
  local now; now="$(now_iso)"
  if [ "$STATE" != "$prev_state" ] || [ -z "$since" ]; then since="$now"; fi
  track_wedge "$prev_state"
  local last_ok=""
  if [ -f "$STATUS_JSON" ]; then
    last_ok="$(grep -o '"last_ok":"[^"]*"' "$STATUS_JSON" | head -1 | cut -d'"' -f4)"
  fi
  case "$STATE" in OK|NO_LOCAL_PROXY) last_ok="$now" ;; esac
  cat >"$STATUS_JSON" <<EOF
{"state":"$STATE","since":"$since","last_probe":"$now","last_ok":"$last_ok","detail":"$DETAIL","probe_url":"$PROBE_URL","local_proxy_port":$LOCAL_PROXY_PORT,"ssh":"$SSH_STATE","wedge_seconds":$WEDGE_SECONDS,"wedge_total_today_s":$WEDGE_TOTAL_TODAY,"wedge_episodes_today":$WEDGE_EPISODES_TODAY}
EOF
  cat >"$STATUS_ENV" <<EOF
EGRESS_STATE=$STATE
EGRESS_SINCE=$since
EGRESS_LAST_OK=$last_ok
EGRESS_LAST_PROBE=$now
EGRESS_SSH=$SSH_STATE
EGRESS_WEDGE_SECONDS=$WEDGE_SECONDS
EGRESS_WEDGE_TOTAL_TODAY_S=$WEDGE_TOTAL_TODAY
EGRESS_WEDGE_EPISODES_TODAY=$WEDGE_EPISODES_TODAY
EOF
}

# --- self-heal: local proxy only ------------------------------------------------
heal_local_proxy() {
  # Healable states: LOCAL_PROXY_STALE (restart) and NO_LOCAL_PROXY (start).
  # NO_LOCAL_PROXY happens after every VM replacement: the platform kills
  # the local proxy process, nothing listens, upstream is fine. Starting
  # it is the same heal minus the kill step.
  if [ "$STATE" != "LOCAL_PROXY_STALE" ] && [ "$STATE" != "NO_LOCAL_PROXY" ]; then
    log "heal skipped: state=$STATE (only LOCAL_PROXY_STALE/NO_LOCAL_PROXY are healable locally)"
    return 1
  fi
  if [ -z "$LOCAL_PROXY_CMD" ]; then
    log "heal skipped: EGRESS_LOCAL_PROXY_CMD unset"
    echo "$STATE but EGRESS_LOCAL_PROXY_CMD is unset; cannot start local proxy" >&2
    return 1
  fi
  local pid; pid="$(listener_pid "$LOCAL_PROXY_PORT")"
  if [ -n "$pid" ]; then
    log "heal: killing stale local proxy pid=$pid on :$LOCAL_PROXY_PORT"
    kill "$pid" 2>/dev/null || true
    sleep 1
    if kill -0 "$pid" 2>/dev/null; then kill -9 "$pid" 2>/dev/null || true; fi
  fi
  # Fresh credentials + explicit IPv4 upstream for the restarted proxy.
  parse_proxy_env || return 1
  local up_host="$PROXY_HOST"; [ -n "$UPSTREAM_IPV4" ] && up_host="$UPSTREAM_IPV4"
  local fresh; fresh="$(proxy_url_for "$up_host")"
  if [ "$STATE" = "NO_LOCAL_PROXY" ]; then
    log "heal: starting local proxy (none was listening; upstream host=$up_host port=$PROXY_PORT)"
  else
    log "heal: restarting local proxy (upstream host=$up_host port=$PROXY_PORT)"
  fi
  setsid nohup env https_proxy="$fresh" http_proxy="$fresh" HTTPS_PROXY="$fresh" HTTP_PROXY="$fresh" \
    bash -c "$LOCAL_PROXY_CMD" >>"$STATE_DIR/local-proxy.log" 2>&1 &
  sleep 2
  diagnose; write_status
  if [ "$HTTPS_OK" = "1" ]; then
    log "heal: local proxy recovered, state=$STATE"
    return 0
  fi
  log "heal: restart did not recover (state=$STATE detail=$DETAIL)"
  return 1
}

# --- retry queue ------------------------------------------------------------------
queue_add() { # queue_add <name> <max_attempts> <label> <cmd...>
  local name="$1" max="$2" label="${3:-https}"; shift 3
  local safe; safe="$(printf '%s' "$name" | tr -c 'A-Za-z0-9._-' '_')"
  local f="$QUEUE_DIR/$safe.job"
  {
    printf 'name=%s\n' "$safe"
    printf 'max_attempts=%s\n' "$max"
    printf 'attempts=0\n'
    printf 'label=%s\n' "$label"
    printf 'added=%s\n' "$(now_iso)"
    printf 'cmd=%s\n' "$*"
  } >"$f"
  log "queue: added job '$safe' (max_attempts=$max label=$label)"
  echo "queued: $safe (label=$label)"
}

queue_run() {
  # Uses HTTPS_OK / SSH_STATE from the last diagnose(). SSH-labeled jobs are
  # skipped (without burning an attempt) while the SSH probe fails; when no
  # SSH probe is configured they fall back to HTTPS-OK.
  local ran=0 failed=0 dropped=0 skipped=0
  shopt -s nullglob
  local f
  for f in "$QUEUE_DIR"/*.job; do
    local name="" max="$MAX_ATTEMPTS_DEFAULT" attempts=0 cmd="" label="https"
    while IFS='=' read -r k v; do
      case "$k" in
        name) name="$v" ;; max_attempts) max="$v" ;; attempts) attempts="$v" ;; cmd) cmd="$v" ;; label) label="$v" ;;
      esac
    done <"$f"
    [ -n "$cmd" ] || { log "queue: dropping malformed job $f"; rm -f "$f"; continue; }
    if [ "$HTTPS_OK" != "1" ]; then
      skipped=$((skipped + 1)); continue
    fi
    if [ "$label" = "ssh" ] && [ -n "$SSH_PROBE_HOST" ] && [ "$SSH_STATE" != "ok" ]; then
      log "queue: '$name' (ssh) skipped, ssh probe=$SSH_STATE (attempt not burned)"
      skipped=$((skipped + 1)); continue
    fi
    attempts=$((attempts + 1))
    log "queue: running '$name' attempt $attempts/$max"
    if timeout "$JOB_TIMEOUT" bash -c "$cmd" >>"$STATE_DIR/queue-$name.log" 2>&1; then
      log "queue: '$name' succeeded on attempt $attempts"
      rm -f "$f"; ran=$((ran + 1))
    else
      failed=$((failed + 1))
      if [ "$attempts" -ge "$max" ]; then
        log "queue: '$name' dropped after $attempts attempts (max $max)"
        rm -f "$f"; dropped=$((dropped + 1))
      else
        sed -i "s/^attempts=.*/attempts=$attempts/" "$f"
        log "queue: '$name' failed attempt $attempts/$max, kept for next recovery"
      fi
    fi
  done
  echo "queue-run: succeeded=$ran failed=$failed dropped=$dropped skipped=$skipped"
}

queue_list() {
  shopt -s nullglob
  local f count=0
  for f in "$QUEUE_DIR"/*.job; do
    count=$((count + 1))
    grep -E '^(name|attempts|max_attempts|added|label)=' "$f" | tr '\n' ' '; echo
  done
  [ "$count" -eq 0 ] && echo "queue empty"
}

# --- watch loop ---------------------------------------------------------------------
watch_loop() {
  exec 9>"$WATCH_LOCK"
  if ! flock -n 9; then
    echo "another egress-health --watch is already running" >&2
    exit 1
  fi
  log "watch: started (interval=${WATCH_INTERVAL}s probe=$PROBE_URL)"
  local prev=""
  while true; do
    diagnose || true
    write_status
    if [ "$STATE" = "LOCAL_PROXY_STALE" ] || { [ "$STATE" = "NO_LOCAL_PROXY" ] && [ -n "$LOCAL_PROXY_CMD" ]; }; then
      heal_local_proxy || true
    fi
    if [ "$HTTPS_OK" = "1" ]; then
      if [ "$prev" != "$STATE" ] && [ -n "$prev" ]; then
        log "watch: state $prev -> $STATE (ssh=$SSH_STATE); running queue"
      fi
      queue_run >/dev/null
    fi
    prev="$STATE"
    sleep "$WATCH_INTERVAL"
  done
}

usage() {
  cat <<'EOF'
egress-health — diagnose egress, heal a stale local proxy, retry queued jobs on recovery.

Usage:
  egress-health.sh --check            Probe once, write status file, print state.
                                      Exit 0 = OK/NO_LOCAL_PROXY, 1 = stale/wedge/down.
  egress-health.sh --heal             Probe; if LOCAL_PROXY_STALE restart local proxy; if NO_LOCAL_PROXY (and EGRESS_LOCAL_PROXY_CMD set) start it.
  egress-health.sh --watch            Loop: probe, heal local proxy, run queue on recovery.
  egress-health.sh --queue-add NAME [--max N] [--label https|ssh] -- CMD...
                                      Queue a job. Label ssh jobs run only when the
                                      SSH probe passes (skipped attempts are not burned).
  egress-health.sh --queue-run        Run queued jobs now (call only when egress OK).
  egress-health.sh --queue-list       List queued jobs.
  egress-health.sh --status           Print status.json (fast-skip source for other crons).

Environment:
  EGRESS_PROBE_URL            URL to probe (default https://example.com)
  EGRESS_PROBE_TIMEOUT        Per-probe timeout seconds (default 8)
  EGRESS_LOCAL_PROXY_PORT     Local proxy port (default 8888)
  EGRESS_LOCAL_PROXY_CMD      Command that starts your local proxy (for --heal)
  EGRESS_UPSTREAM_IPV4        Explicit IPv4 for upstream proxy (avoids bad DNS order)
  EGRESS_WATCH_INTERVAL       Watch probe interval seconds (default 55)
  EGRESS_QUEUE_MAX_ATTEMPTS   Default max attempts per queued job (default 5)
  EGRESS_JOB_TIMEOUT          Per-job timeout seconds (default 600)
  EGRESS_HEALTH_STATE_DIR     State dir (default ~/.egress-health)
  EGRESS_SSH_PROBE_HOST       Optional SSH target host for the per-target probe
  EGRESS_SSH_PROBE_PORT       SSH probe port (default 22)
  EGRESS_LONG_WEDGE_ALERT_S   Fire EGRESS_ALERT_CMD once per wedge episode at
                              this many seconds (default 900)
  EGRESS_ALERT_CMD            Command run on a long wedge (env carries
                              EGRESS_WEDGE_SECONDS / _EPISODES_TODAY /
                              _TOTAL_TODAY_S / EGRESS_STATE)

Wedge telemetry (status.env): EGRESS_WEDGE_SECONDS (current episode age),
EGRESS_WEDGE_TOTAL_TODAY_S, EGRESS_WEDGE_EPISODES_TODAY; finished episodes
are appended to wedges.log in the state dir.

Fast-skip from another cron:
  . ~/.egress-health/status.env
  [ "$EGRESS_STATE" = "OK" ] || exit 0   # egress wedged; skip without burning work
EOF
}

main() {
  local cmd="${1:-}"
  case "$cmd" in
    --check)
      if diagnose; then write_status; echo "STATE=$STATE $DETAIL"; exit 0;
      else write_status; echo "STATE=$STATE $DETAIL"; exit 1; fi
      ;;
    --heal)
      diagnose || true; write_status
      if [ "$STATE" = "OK" ] || { [ "$STATE" = "NO_LOCAL_PROXY" ] && [ -z "$LOCAL_PROXY_CMD" ]; }; then
        echo "STATE=$STATE nothing to heal"; exit 0
      fi
      if heal_local_proxy; then echo "STATE=$STATE healed"; exit 0;
      else echo "STATE=$STATE not healed: $DETAIL"; exit 1; fi
      ;;
    --watch) watch_loop ;;
    --queue-add)
      shift
      local name="${1:-}"; [ -n "$name" ] || { echo "usage: --queue-add NAME [--max N] -- CMD..." >&2; exit 2; }
      shift
      local max="$MAX_ATTEMPTS_DEFAULT" label="https"
      while [ $# -gt 0 ]; do
        case "$1" in
          --max) max="$2"; shift 2 ;;
          --label) label="$2"; shift 2 ;;
          --) shift; break ;;
          *) break ;;
        esac
      done
      case "$label" in https|ssh) ;; *) echo "label must be https or ssh" >&2; exit 2 ;; esac
      [ "$#" -gt 0 ] || { echo "no command given" >&2; exit 2; }
      queue_add "$name" "$max" "$label" "$@"
      ;;
    --queue-run) diagnose || true; write_status; echo "STATE=$STATE ssh=$SSH_STATE"; queue_run ;;
    --queue-list) queue_list ;;
    --status) cat "$STATUS_JSON" 2>/dev/null || echo '{"state":"UNKNOWN","detail":"no status yet; run --check"}' ;;
    -h|--help|"") usage ;;
    *) echo "unknown command: $cmd" >&2; usage >&2; exit 2 ;;
  esac
}

main "$@"
