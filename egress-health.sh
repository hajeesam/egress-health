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

STATUS_JSON="$STATE_DIR/status.json"
STATUS_ENV="$STATE_DIR/status.env"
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

# diagnose -> sets STATE, DETAIL; returns 0 if OK else 1
STATE="UNKNOWN"; DETAIL=""
diagnose() {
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
      return 0
    fi
    if [ "$local_code" = "200" ]; then
      STATE="OK"; DETAIL="upstream 200, local proxy 200"
      return 0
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

write_status() {
  local prev_state="" since=""
  if [ -f "$STATUS_JSON" ]; then
    prev_state="$(grep -o '"state":"[^"]*"' "$STATUS_JSON" | head -1 | cut -d'"' -f4)"
    since="$(grep -o '"since":"[^"]*"' "$STATUS_JSON" | head -1 | cut -d'"' -f4)"
  fi
  local now; now="$(now_iso)"
  if [ "$STATE" != "$prev_state" ] || [ -z "$since" ]; then since="$now"; fi
  local last_ok=""
  if [ -f "$STATUS_JSON" ]; then
    last_ok="$(grep -o '"last_ok":"[^"]*"' "$STATUS_JSON" | head -1 | cut -d'"' -f4)"
  fi
  case "$STATE" in OK|NO_LOCAL_PROXY) last_ok="$now" ;; esac
  cat >"$STATUS_JSON" <<EOF
{"state":"$STATE","since":"$since","last_probe":"$now","last_ok":"$last_ok","detail":"$DETAIL","probe_url":"$PROBE_URL","local_proxy_port":$LOCAL_PROXY_PORT}
EOF
  cat >"$STATUS_ENV" <<EOF
EGRESS_STATE=$STATE
EGRESS_SINCE=$since
EGRESS_LAST_OK=$last_ok
EGRESS_LAST_PROBE=$now
EOF
}

# --- self-heal: local proxy only ------------------------------------------------
heal_local_proxy() {
  if [ "$STATE" != "LOCAL_PROXY_STALE" ]; then
    log "heal skipped: state=$STATE (only LOCAL_PROXY_STALE is healable locally)"
    return 1
  fi
  if [ -z "$LOCAL_PROXY_CMD" ]; then
    log "heal skipped: EGRESS_LOCAL_PROXY_CMD unset"
    echo "LOCAL_PROXY_STALE but EGRESS_LOCAL_PROXY_CMD is unset; cannot restart local proxy" >&2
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
  log "heal: restarting local proxy (upstream host=$up_host port=$PROXY_PORT)"
  setsid nohup env https_proxy="$fresh" http_proxy="$fresh" HTTPS_PROXY="$fresh" HTTP_PROXY="$fresh" \
    bash -c "$LOCAL_PROXY_CMD" >>"$STATE_DIR/local-proxy.log" 2>&1 &
  sleep 2
  diagnose; write_status
  if [ "$STATE" = "OK" ]; then
    log "heal: local proxy recovered, state=OK"
    return 0
  fi
  log "heal: restart did not recover (state=$STATE detail=$DETAIL)"
  return 1
}

# --- retry queue ------------------------------------------------------------------
queue_add() { # queue_add <name> <max_attempts> <cmd...>
  local name="$1" max="$2"; shift 2
  local safe; safe="$(printf '%s' "$name" | tr -c 'A-Za-z0-9._-' '_')"
  local f="$QUEUE_DIR/$safe.job"
  {
    printf 'name=%s\n' "$safe"
    printf 'max_attempts=%s\n' "$max"
    printf 'attempts=0\n'
    printf 'added=%s\n' "$(now_iso)"
    printf 'cmd=%s\n' "$*"
  } >"$f"
  log "queue: added job '$safe' (max_attempts=$max)"
  echo "queued: $safe"
}

queue_run() {
  local ran=0 failed=0 dropped=0
  shopt -s nullglob
  local f
  for f in "$QUEUE_DIR"/*.job; do
    local name="" max="$MAX_ATTEMPTS_DEFAULT" attempts=0 cmd=""
    while IFS='=' read -r k v; do
      case "$k" in
        name) name="$v" ;; max_attempts) max="$v" ;; attempts) attempts="$v" ;; cmd) cmd="$v" ;;
      esac
    done <"$f"
    [ -n "$cmd" ] || { log "queue: dropping malformed job $f"; rm -f "$f"; continue; }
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
  echo "queue-run: succeeded=$ran failed=$failed dropped=$dropped"
}

queue_list() {
  shopt -s nullglob
  local f count=0
  for f in "$QUEUE_DIR"/*.job; do
    count=$((count + 1))
    grep -E '^(name|attempts|max_attempts|added)=' "$f" | tr '\n' ' '; echo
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
    if diagnose; then
      write_status
      if [ "$prev" != "OK" ] && [ "$prev" != "NO_LOCAL_PROXY" ] && [ -n "$prev" ]; then
        log "watch: egress recovered ($prev -> $STATE); running queue"
        queue_run
      fi
    else
      write_status
      if [ "$STATE" = "LOCAL_PROXY_STALE" ]; then
        heal_local_proxy || true
        if [ "$STATE" = "OK" ]; then
          log "watch: healed local proxy; running queue"
          queue_run
        fi
      fi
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
  egress-health.sh --heal             Probe; if LOCAL_PROXY_STALE, restart local proxy.
  egress-health.sh --watch            Loop: probe, heal local proxy, run queue on recovery.
  egress-health.sh --queue-add NAME [--max N] -- CMD...
                                      Queue a job to run when egress is OK.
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
      if [ "$STATE" = "OK" ] || [ "$STATE" = "NO_LOCAL_PROXY" ]; then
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
      local max="$MAX_ATTEMPTS_DEFAULT"
      if [ "${1:-}" = "--max" ]; then max="$2"; shift 2; fi
      [ "${1:-}" = "--" ] && shift
      [ "$#" -gt 0 ] || { echo "no command given" >&2; exit 2; }
      queue_add "$name" "$max" "$@"
      ;;
    --queue-run) queue_run ;;
    --queue-list) queue_list ;;
    --status) cat "$STATUS_JSON" 2>/dev/null || echo '{"state":"UNKNOWN","detail":"no status yet; run --check"}' ;;
    -h|--help|"") usage ;;
    *) echo "unknown command: $cmd" >&2; usage >&2; exit 2 ;;
  esac
}

main "$@"
