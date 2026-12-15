#!/usr/bin/env bash
# Mocked tests for egress-health.sh — no network, no real proxy touched.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
TOOL="$HERE/egress-health.sh"
FIXT="$(mktemp -d)"
trap 'rm -rf "$FIXT"; kill ${LISTENER_PID:-} 2>/dev/null' EXIT
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "PASS $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

mkdir -p "$FIXT/bin" "$FIXT/state"
export EGRESS_HEALTH_STATE_DIR="$FIXT/state"
export EGRESS_LOCAL_PROXY_PORT=8888
export EGRESS_PROBE_TIMEOUT=2

# --- stubs ---------------------------------------------------------------------
# curl stub: scenario from $FIXT/scenario; local heal marker $FIXT/healed
cat >"$FIXT/bin/curl" <<'EOF'
#!/usr/bin/env bash
proxy=""
while [ $# -gt 0 ]; do case "$1" in -x) proxy="$2"; shift 2;; *) shift;; esac; done
scen="$(cat "$MOCK_DIR/scenario" 2>/dev/null || echo ok)"
is_local=0; case "$proxy" in *127.0.0.1:8888*) is_local=1;; esac
code=000
case "$scen" in
  ok) code=200 ;;
  stale) if [ "$is_local" = 1 ]; then [ -f "$MOCK_DIR/healed" ] && code=200 || code=000; else code=200; fi ;;
  wedge) code=000 ;;
  down) code=000 ;;
esac
printf '%s' "$code"
EOF
# ss stub: pretend a listener on :8888 with pid 999999 (kill will no-op)
cat >"$FIXT/bin/ss" <<'EOF'
#!/usr/bin/env bash
# no_listener marker: nothing listening until the heal marker appears
if [ -f "$MOCK_DIR/no_listener" ] && [ ! -f "$MOCK_DIR/healed" ]; then exit 0; fi
echo 'LISTEN 0 511 127.0.0.1:8888 0.0.0.0:* users:(("node",pid=999999,fd=18))'
EOF
chmod +x "$FIXT/bin/curl" "$FIXT/bin/ss"
export MOCK_DIR="$FIXT"
export PATH="$FIXT/bin:/usr/bin:/bin"

# fake CONNECT proxy: tcp_open succeeds (wedge), SSH probe reads banner per mode file
cat >"$FIXT/fake_proxy.py" <<'PYEOF'
import socket, threading, os
mode_file = os.environ['MOCK_DIR'] + '/ssh_mode'
def handle(c):
    try:
        data = b''
        while b'\r\n\r\n' not in data:
            chunk = c.recv(4096)
            if not chunk: return
            data += chunk
        mode = open(mode_file).read().strip() if os.path.exists(mode_file) else 'ok'
        if mode == 'ok':
            c.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\nSSH-2.0-mock\r\n')
        elif mode == 'garbage':
            c.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\nHELLO\r\n')
        else:
            c.sendall(b'HTTP/1.1 502 Bad Gateway\r\n\r\n')
    except Exception:
        pass
    finally:
        c.close()
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('127.0.0.1', 18099)); s.listen(8)
while True:
    c, _ = s.accept()
    threading.Thread(target=handle, args=(c,), daemon=True).start()
PYEOF
MOCK_DIR="$FIXT" python3 "$FIXT/fake_proxy.py" &
LISTENER_PID=$!
sleep 1
export https_proxy="http://mockuser:mockpass@127.0.0.1:18099"
export http_proxy="$https_proxy"

run_tool() { bash "$TOOL" "$@" 2>&1; }

# 1. OK state
echo ok >"$FIXT/scenario"
out="$(run_tool --check)"; rc=$?
check "T1 check OK exit 0" "[ $rc -eq 0 ]"
check "T2 check OK state" "printf '%s' \"\$out\" | grep -q 'STATE=OK'"
check "T3 status.env OK" "grep -q 'EGRESS_STATE=OK' '$FIXT/state/status.env'"
check "T4 status.json has last_ok" "grep -q '\"last_ok\":\"20' '$FIXT/state/status.json'"

# 2. Wedge: TCP open, CONNECT 000 everywhere
echo wedge >"$FIXT/scenario"
out="$(run_tool --check)"; rc=$?
check "T5 wedge exit 1" "[ $rc -eq 1 ]"
check "T6 wedge state" "printf '%s' \"\$out\" | grep -q 'STATE=UPSTREAM_WEDGE'"
check "T7 status.env wedge (fast-skip)" "grep -q 'EGRESS_STATE=UPSTREAM_WEDGE' '$FIXT/state/status.env'"

# 3. Heal must refuse on wedge (no local restart attempted)
out="$(EGRESS_LOCAL_PROXY_CMD="touch $FIXT/should-not-run" run_tool --heal)"; rc=$?
check "T8 heal refuses wedge" "[ $rc -eq 1 ] && [ ! -f '$FIXT/should-not-run' ]"

# 4. Stale local proxy -> heal restarts and recovers
echo stale >"$FIXT/scenario"; rm -f "$FIXT/healed"
out="$(run_tool --check)"; rc=$?
check "T9 stale detected" "printf '%s' \"\$out\" | grep -q 'STATE=LOCAL_PROXY_STALE'"
out="$(EGRESS_LOCAL_PROXY_CMD="touch $FIXT/healed" run_tool --heal)"; rc=$?
check "T10 heal recovers stale" "[ $rc -eq 0 ] && printf '%s' \"\$out\" | grep -q 'STATE=OK healed'"
check "T11 heal logged kill-by-pid" "grep -q 'killing stale local proxy pid=999999' '$FIXT/state/egress-health.log'"

# 5. Down: nothing listening at proxy port
export https_proxy="http://mockuser:mockpass@127.0.0.1:18098"
echo down >"$FIXT/scenario"
out="$(run_tool --check)"; rc=$?
check "T12 down state" "printf '%s' \"\$out\" | grep -q 'STATE=EGRESS_DOWN'"
export https_proxy="http://mockuser:mockpass@127.0.0.1:18099"

# 6. Queue: success removed, failure kept then dropped at max
echo ok >"$FIXT/scenario"
run_tool --queue-add goodjob --max 2 -- "true" >/dev/null
run_tool --queue-add badjob --max 2 -- "false" >/dev/null
out="$(run_tool --queue-list)"
check "T13 queue lists 2 jobs" "printf '%s' \"\$out\" | grep -c 'name=' | grep -q '^2$'"
out="$(run_tool --queue-run)"
check "T14 queue-run 1 ok 1 fail" "printf '%s' \"\$out\" | grep -q 'succeeded=1 failed=1 dropped=0'"
out="$(run_tool --queue-run)"
check "T15 queue-run drops at max" "printf '%s' \"\$out\" | grep -q 'dropped=1'"
out="$(run_tool --queue-list)"
check "T16 queue empty after drop" "printf '%s' \"\$out\" | grep -q 'queue empty'"

# 7. Credentials never in logs/status
check "T17 no credential leak in state dir" "! grep -rq 'mockpass' '$FIXT/state'"

# 8. Static hygiene: no pkill -f, kill by pid present
check "T18 no pkill command in tool" "! grep -Eq '^[[:space:]]*pkill' '$TOOL'"
check "T19 kill by pid present" "grep -q 'kill \"\$pid\"' '$TOOL'"

# 9. SSH probe (per-target): ok / down / garbage / queue labels
echo ok >"$FIXT/scenario"
out="$(run_tool --check)"
check "T20 ssh unconfigured by default" "printf '%s' \"\$out\" | grep -q 'STATE=OK' && grep -q '\"ssh\":\"unconfigured\"' '$FIXT/state/status.json'"
export EGRESS_SSH_PROBE_HOST="vps.example"
echo ok >"$FIXT/ssh_mode"
out="$(run_tool --check)"; rc=$?
check "T21 ssh ok keeps STATE=OK" "[ \$rc -eq 0 ] && printf '%s' \"\$out\" | grep -q 'ssh probe vps.example:22 ok'"
check "T22 status.json ssh ok" "grep -q '\"ssh\":\"ok\"' '$FIXT/state/status.json'"
echo down >"$FIXT/ssh_mode"
out="$(run_tool --check)"; rc=$?
check "T23 ssh down -> SSH_DOWN exit 1" "[ \$rc -eq 1 ] && printf '%s' \"\$out\" | grep -q 'STATE=SSH_DOWN'"
check "T24 status.env EGRESS_SSH=down" "grep -q 'EGRESS_SSH=down' '$FIXT/state/status.env'"
run_tool --queue-add httpsjob --max 3 -- "true" >/dev/null
run_tool --queue-add sshjob --max 3 --label ssh -- "true" >/dev/null
out="$(run_tool --queue-run)"
check "T25 https job runs, ssh job skipped" "printf '%s' \"\$out\" | grep -q 'succeeded=1 failed=0 dropped=0 skipped=1'"
check "T26 ssh skip burns no attempt" "grep -q '^attempts=0' '$FIXT/state/queue/sshjob.job'"
echo garbage >"$FIXT/ssh_mode"
out="$(run_tool --check)"
check "T27 non-SSH banner -> SSH_DOWN" "printf '%s' \"\$out\" | grep -q 'STATE=SSH_DOWN'"
echo ok >"$FIXT/ssh_mode"
out="$(run_tool --queue-run)"
check "T28 ssh recovery runs ssh job" "printf '%s' \"\$out\" | grep -q 'succeeded=1' && [ ! -f '$FIXT/state/queue/sshjob.job' ]"
echo down >"$FIXT/ssh_mode"
out="$(EGRESS_LOCAL_PROXY_CMD="touch $FIXT/should-not-run2" run_tool --heal)"; rc=$?
check "T29 heal refuses SSH_DOWN" "[ \$rc -eq 1 ] && [ ! -f '$FIXT/should-not-run2' ]"
check "T30 no credential leak after ssh probe" "! grep -rq 'mockpass' '$FIXT/state'"
unset EGRESS_SSH_PROBE_HOST

# 10. NO_LOCAL_PROXY (post-VM-replacement): heal starts the proxy
echo ok >"$FIXT/scenario"; rm -f "$FIXT/healed"; touch "$FIXT/no_listener"
out="$(run_tool --check)"; rc=$?
check "T31 NO_LOCAL_PROXY detected" "[ $rc -eq 0 ] && printf '%s' \"\$out\" | grep -q 'STATE=NO_LOCAL_PROXY'"
out="$(run_tool --heal)"; rc=$?
check "T32 heal without cmd does not start" "[ $rc -eq 0 ] && [ ! -f '$FIXT/healed' ]"
out="$(EGRESS_LOCAL_PROXY_CMD="touch $FIXT/healed" run_tool --heal)"; rc=$?
check "T33 heal starts missing proxy" "[ $rc -eq 0 ] && [ -f '$FIXT/healed' ] && printf '%s' \"\$out\" | grep -q 'STATE=OK healed'"
check "T34 heal logged start (not restart)" "grep -q 'starting local proxy (none was listening' '$FIXT/state/egress-health.log'"
rm -f "$FIXT/no_listener"

# 11. wedge telemetry + long-wedge alert (v1.3.0)
echo wedge >"$FIXT/scenario"
rm -f "$FIXT/state/wedge-state" "$FIXT/state/wedges.log" "$FIXT/alerted"
out="$(EGRESS_LONG_WEDGE_ALERT_S=0 EGRESS_ALERT_CMD="touch $FIXT/alerted" run_tool --check)"; rc=$?
check "T35 wedge episode started + alert fired at threshold 0" "[ $rc -eq 1 ] && [ -f '$FIXT/alerted' ] && grep -q 'EGRESS_WEDGE_EPISODES_TODAY=1' '$FIXT/state/status.env'"
out="$(EGRESS_LONG_WEDGE_ALERT_S=0 EGRESS_ALERT_CMD="touch $FIXT/alerted2" run_tool --check)"; rc=$?
check "T36 alert fires once per episode" "[ ! -f '$FIXT/alerted2' ]"
echo ok >"$FIXT/scenario"
out="$(run_tool --check)"; rc=$?
check "T37 episode end logged + totals kept" "[ $rc -eq 0 ] && grep -q 'UPSTREAM_WEDGE->OK' '$FIXT/state/wedges.log' && grep -q 'EGRESS_WEDGE_SECONDS=0' '$FIXT/state/status.env'"
echo wedge >"$FIXT/scenario"
out="$(run_tool --check)"; rc=$?
check "T38 second episode counted" "grep -q 'EGRESS_WEDGE_EPISODES_TODAY=2' '$FIXT/state/status.env'"
echo ok >"$FIXT/scenario"; run_tool --check >/dev/null

echo "RESULT: $PASS PASS, $FAIL FAIL"
[ "$FAIL" -eq 0 ]
