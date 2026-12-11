#!/usr/bin/env bash
# Tests for idrac-fan-control.sh using a fake ipmitool. Needs only bash and
# coreutils; runs the same on Linux (CI) and macOS.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../idrac-fan-control.sh"
WORK=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin"
ln -s "$HERE/fake-ipmitool" "$WORK/bin/ipmitool"
export PATH="$WORK/bin:$PATH"

PASS=0
FAIL=0
PID=""

DYN="0x30 0x30 0x01 0x01"
MAN="0x30 0x30 0x01 0x00"
SPD="0x30 0x30 0x02 0xff 0x14"

ok() { PASS=$((PASS + 1)); echo "  ok: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check() { if "${@:2}"; then ok "$1"; else bad "$1"; fi; }

new_case() {
  export FAKE_DIR="$WORK/$1"
  rm -rf "$FAKE_DIR"
  mkdir -p "$FAKE_DIR"
  : >"$FAKE_DIR/log"
  echo "${2:-40}" >"$FAKE_DIR/temp"
  echo "== $1"
}

# Common environment for a run of the script.
start() {
  env IDRAC_HOST=192.0.2.1 IDRAC_USER=root IDRAC_PASSWORD=s3cretpw \
    INTERVAL_SEC=0.2 INITIAL_DELAY_SEC=0 HEALTH_FILE="$FAKE_DIR/healthy" \
    "$@" "$SCRIPT" >"$FAKE_DIR/out" 2>&1 &
  PID=$!
}

count() { grep -c -x -F -- "$1" "$FAKE_DIR/log" || true; }

# wait_for <seconds> <command...>: poll until the command succeeds.
wait_for() {
  local limit=$1 i=0
  shift
  while [ "$i" -lt $((limit * 10)) ]; do
    if "$@"; then return 0; fi
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

count_ge() { [ "$(count "$1")" -ge "$2" ]; }
alive() { kill -0 "$PID" 2>/dev/null; }
gone() { ! alive; }
last_is() { [ "$(tail -n 1 "$FAKE_DIR/log")" = "$1" ]; }

stop() {
  kill -TERM "$PID" 2>/dev/null
  wait_for 3 gone
  wait "$PID" 2>/dev/null
}

# ---------------------------------------------------------------------------
new_case hysteresis 40
start
check "starts in automatic mode" wait_for 3 count_ge "$DYN" 1
check "switches to manual and sets speed when cool" wait_for 3 count_ge "$MAN" 1
check "re-applies speed every cycle" wait_for 3 count_ge "$SPD" 3
echo 50 >"$FAKE_DIR/temp"
check "returns to automatic at the high threshold" wait_for 3 count_ge "$DYN" 2
echo 47 >"$FAKE_DIR/temp"
sleep 1
check "stays automatic between thresholds (hysteresis)" [ "$(count "$MAN")" -eq 1 ]
echo 44 >"$FAKE_DIR/temp"
check "goes manual again at the low threshold" wait_for 3 count_ge "$MAN" 2
stop

# ---------------------------------------------------------------------------
new_case unknown-mode-in-band 47
start
check "starts automatic" wait_for 3 count_ge "$DYN" 1
sleep 1
check "does not go manual in the band" [ "$(count "$MAN")" -eq 0 ]
stop

# ---------------------------------------------------------------------------
# A mode switch that fails (ipmitool timeout) may still have reached the iDRAC,
# so the real mode is unknown: the controller must send the manual command
# again once it can, not assume it is still in manual mode. Regression test for
# fans stuck at Dell automatic burst while the log said mode=manual (2026-12-11).
new_case failed-switch-is-retried 40
start MODE_REASSERT_LOOPS=1000 FAILURES_BEFORE_AUTOMATIC=50 MAX_CONSECUTIVE_FAILURES=50
check "manual before the failed switch" wait_for 3 count_ge "$MAN" 1
touch "$FAKE_DIR/fail_raw"
echo 50 >"$FAKE_DIR/temp"
check "failed switch to automatic is logged" wait_for 3 grep -q "failed to switch to automatic control" "$FAKE_DIR/out"
echo 44 >"$FAKE_DIR/temp"
sleep 0.7
rm -f "$FAKE_DIR/fail_raw"
check "sends the manual command again after the failure" wait_for 3 count_ge "$MAN" 2
stop

new_case manual-mode-is-reasserted 40
start MODE_REASSERT_LOOPS=3
check "re-sends the manual command periodically" wait_for 5 count_ge "$MAN" 3
stop

# ---------------------------------------------------------------------------
new_case sigterm-is-immediate 40
start INTERVAL_SEC=30
check "manual before signal" wait_for 3 count_ge "$MAN" 1
kill -TERM "$PID"
check "exits within 3s despite a 30s interval" wait_for 3 gone
wait "$PID"
rc=$?
check "exit code is 0" [ "$rc" -eq 0 ]
check "last command restores automatic control" last_is "$DYN"

# ---------------------------------------------------------------------------
new_case sensor-failure 40
start MAX_CONSECUTIVE_FAILURES=3 FAILURES_BEFORE_AUTOMATIC=1
check "manual before failure" wait_for 3 count_ge "$MAN" 1
touch "$FAKE_DIR/fail_sdr"
check "restores automatic control when sensor is unreadable" wait_for 3 count_ge "$DYN" 2
check "exits after consecutive failures" wait_for 5 gone
wait "$PID"
rc=$?
check "exit code is non-zero" [ "$rc" -eq 1 ]

# ---------------------------------------------------------------------------
new_case tolerates-a-missed-read 40
start FAILURES_BEFORE_AUTOMATIC=3 MAX_CONSECUTIVE_FAILURES=10
check "manual before the glitch" wait_for 3 count_ge "$MAN" 1
touch "$FAKE_DIR/fail_sdr"
check "first failed read is logged" wait_for 3 grep -q "could not read temperature sensor" "$FAKE_DIR/out"
rm -f "$FAKE_DIR/fail_sdr"
sleep 1
check "one missed read does not restore automatic control" [ "$(count "$DYN")" -eq 1 ]
check "controller is still running and back to normal" alive
stop

new_case restores-after-configured-failures 40
start FAILURES_BEFORE_AUTOMATIC=2 MAX_CONSECUTIVE_FAILURES=50
check "manual before failures" wait_for 3 count_ge "$MAN" 1
touch "$FAKE_DIR/fail_sdr"
check "restores automatic control after 2 failed cycles" wait_for 3 count_ge "$DYN" 2
check "keeps running (below the exit limit)" alive
stop

new_case sensor-list-cache 40
start
check "cache is built at start" wait_for 3 grep -q "sensor list cached" "$FAKE_DIR/out"
check "cache file exists" [ -f "$FAKE_DIR/healthy.sdr" ]
check "reads use the cache (-S)" wait_for 3 grep -q -- "-S $FAKE_DIR/healthy.sdr sdr type temperature" "$FAKE_DIR/argv"
stop

new_case cache-build-failure-falls-back 40
touch "$FAKE_DIR/fail_dump"
start
check "warns that the cache could not be built" wait_for 3 grep -q "could not cache the sensor list" "$FAKE_DIR/out"
check "still controls fans with uncached reads" wait_for 3 count_ge "$MAN" 1
stop

# ---------------------------------------------------------------------------
new_case error-is-visible 40
touch "$FAKE_DIR/fail_sdr"
start MAX_CONSECUTIVE_FAILURES=2 FAILURES_BEFORE_AUTOMATIC=1
check "exits after failures" wait_for 5 gone
wait "$PID"
check "ipmitool's error message is logged" grep -q "ipmitool: Error: Unable to establish IPMI v2" "$FAKE_DIR/out"

new_case missing-sensor 40
start TEMP_SENSOR_ID=99h MAX_CONSECUTIVE_FAILURES=2 FAILURES_BEFORE_AUTOMATIC=1
check "exits when the sensor does not exist" wait_for 5 gone
wait "$PID"
check "says which sensor was not found" grep -q "sensor 99h not found" "$FAKE_DIR/out"

# ---------------------------------------------------------------------------
new_case password-of-20-bytes-is-accepted 40
start IDRAC_PASSWORD=12345678901234567890
sleep 1
check "controller keeps running with a 20 byte password" alive
stop

# ---------------------------------------------------------------------------
new_case monitoring-only 40
start MONITORING_ONLY=true
sleep 1
check "logs what it would do" grep -q "monitoring-only: would send raw" "$FAKE_DIR/out"
check "sends no raw commands" [ ! -s "$FAKE_DIR/log" ]
stop

# ---------------------------------------------------------------------------
new_case password-not-on-command-line 40
start
check "ipmitool was invoked" wait_for 3 count_ge "$MAN" 1
check "password absent from command line" [ "$(grep -c "s3cretpw" "$FAKE_DIR/argv" || true)" -eq 0 ]
check "-P flag never used" [ "$(grep -c -E '(^| )-P( |$)' "$FAKE_DIR/argv" || true)" -eq 0 ]
check "uses -E (environment password)" grep -q -- " -E " "$FAKE_DIR/argv"
stop

# ---------------------------------------------------------------------------
new_case healthcheck 40
start
check "healthcheck passes while running" wait_for 3 env HEALTH_FILE="$FAKE_DIR/healthy" "$SCRIPT" --healthcheck
stop
touch -t 200001010000 "$FAKE_DIR/healthy"
check "healthcheck fails when stale" bash -c "! HEALTH_FILE='$FAKE_DIR/healthy' '$SCRIPT' --healthcheck"

# ---------------------------------------------------------------------------
echo "== config validation"
run_cfg() { env -i PATH="$PATH" FAKE_DIR="$WORK" "$@" "$SCRIPT" >/dev/null 2>&1; echo $?; }
check "missing host is a config error" [ "$(run_cfg IDRAC_USER=u IDRAC_PASSWORD=p)" -eq 2 ]
check "low >= high is a config error" [ "$(run_cfg IDRAC_HOST=h IDRAC_USER=u IDRAC_PASSWORD=p TEMP_LOW=50 TEMP_HIGH=50)" -eq 2 ]
check "fan below 10% is a config error" [ "$(run_cfg IDRAC_HOST=h IDRAC_USER=u IDRAC_PASSWORD=p FAN_PERCENT=5)" -eq 2 ]
check "password over 20 bytes is a config error" [ "$(run_cfg IDRAC_HOST=h IDRAC_USER=u IDRAC_PASSWORD=123456789012345678901)" -eq 2 ]
check "automatic-after exceeding the exit limit is a config error" [ "$(run_cfg IDRAC_HOST=h IDRAC_USER=u IDRAC_PASSWORD=p FAILURES_BEFORE_AUTOMATIC=6 MAX_CONSECUTIVE_FAILURES=5)" -eq 2 ]
check "bad monitoring flag is a config error" [ "$(run_cfg IDRAC_HOST=h IDRAC_USER=u IDRAC_PASSWORD=p MONITORING_ONLY=yes)" -eq 2 ]

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
