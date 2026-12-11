#!/usr/bin/env bash
#
# idrac-fan-control: temperature-based fan control for Dell PowerEdge servers
# with iDRAC 7 or 8 (for example R720, R720XD, R630), over IPMI-over-LAN.
#
# Below TEMP_LOW the fans are held at FAN_PERCENT (manual mode). At or above
# TEMP_HIGH, control is handed back to the Dell automatic profile. Between the
# two the current mode is kept (hysteresis), so the fans do not flap.
#
# Safety behaviour:
#   * Dell automatic control is restored on SIGTERM/SIGINT (waits are
#     interruptible, so this happens immediately, not after the next sleep).
#   * A missed read is tolerated (an iDRAC can stall for a minute): automatic
#     control is restored after FAILURES_BEFORE_AUTOMATIC consecutive failed
#     cycles, not on the first.
#   * After MAX_CONSECUTIVE_FAILURES failed cycles the script restores automatic
#     control (if it can) and exits non-zero, so an orchestrator restarts it.
#   * Sensor reads use a local copy of the iDRAC's sensor list (SDR cache),
#     which is several times faster than re-reading it on every call.
#   * Starts in automatic mode and never assumes manual mode is active.
#   * MONITORING_ONLY=true logs what would happen and sends no fan commands.
#
# Configuration is by environment variable; see README.md.

set -u

IDRAC_HOST="${IDRAC_HOST:-}"
IDRAC_USER="${IDRAC_USER:-}"
IDRAC_PASSWORD="${IDRAC_PASSWORD:-}"
TEMP_SENSOR_ID="${TEMP_SENSOR_ID:-01h}"
TEMP_HIGH="${TEMP_HIGH:-50}"
TEMP_LOW="${TEMP_LOW:-45}"
FAN_PERCENT="${FAN_PERCENT:-20}"
INTERVAL_SEC="${INTERVAL_SEC:-60}"
INITIAL_DELAY_SEC="${INITIAL_DELAY_SEC:-5}"
IPMI_TIMEOUT_SEC="${IPMI_TIMEOUT_SEC:-30}"
SDR_DUMP_TIMEOUT_SEC="${SDR_DUMP_TIMEOUT_SEC:-120}"
FAILURES_BEFORE_AUTOMATIC="${FAILURES_BEFORE_AUTOMATIC:-3}"
MAX_CONSECUTIVE_FAILURES="${MAX_CONSECUTIVE_FAILURES:-5}"
MODE_REASSERT_LOOPS="${MODE_REASSERT_LOOPS:-10}"
MONITORING_ONLY="${MONITORING_ONLY:-false}"
HEARTBEAT_LOOPS="${HEARTBEAT_LOOPS:-10}"
HEALTH_FILE="${HEALTH_FILE:-/tmp/idrac-fan-control.healthy}"
ERR_FILE="${ERR_FILE:-${HEALTH_FILE}.err}"
SDR_CACHE="${SDR_CACHE:-${HEALTH_FILE}.sdr}"
HEALTH_MAX_AGE_SEC="${HEALTH_MAX_AGE_SEC:-$((3 * ${INTERVAL_SEC%.*} + 40))}"

MODE=unknown # unknown | dynamic | manual
OK=1
FAILURES=0

log() {
  printf '%s %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"
}

die_config() {
  log "CONFIG ERROR: $*"
  exit 2
}

is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }
is_num() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]; }

# Used by the container liveness probe: succeed only if the control loop
# completed a cycle recently.
healthcheck() {
  [ -f "$HEALTH_FILE" ] || exit 1
  local now mtime
  now=$(date +%s)
  mtime=$(stat -c %Y "$HEALTH_FILE" 2>/dev/null || stat -f %m "$HEALTH_FILE" 2>/dev/null) || exit 1
  [ $((now - mtime)) -le "$HEALTH_MAX_AGE_SEC" ] || exit 1
  exit 0
}

if [ "${1:-}" = "--healthcheck" ]; then
  healthcheck
fi

[ -n "$IDRAC_HOST" ] || die_config "IDRAC_HOST is required"
[ -n "$IDRAC_USER" ] || die_config "IDRAC_USER is required"
[ -n "$IDRAC_PASSWORD" ] || die_config "IDRAC_PASSWORD is required"
[ "$(printf %s "$IDRAC_PASSWORD" | wc -c | tr -d ' ')" -le 20 ] || die_config "IDRAC_PASSWORD is longer than 20 bytes, which IPMI-over-LAN does not support (check the secret holds only the password)"
is_uint "$TEMP_HIGH" || die_config "TEMP_HIGH must be a whole number"
is_uint "$TEMP_LOW" || die_config "TEMP_LOW must be a whole number"
[ "$TEMP_LOW" -lt "$TEMP_HIGH" ] || die_config "TEMP_LOW must be lower than TEMP_HIGH"
is_uint "$FAN_PERCENT" || die_config "FAN_PERCENT must be a whole number"
{ [ "$FAN_PERCENT" -ge 10 ] && [ "$FAN_PERCENT" -le 100 ]; } || die_config "FAN_PERCENT must be 10-100"
is_num "$INTERVAL_SEC" || die_config "INTERVAL_SEC must be a number"
is_num "$INITIAL_DELAY_SEC" || die_config "INITIAL_DELAY_SEC must be a number"
is_uint "$IPMI_TIMEOUT_SEC" || die_config "IPMI_TIMEOUT_SEC must be a whole number"
is_uint "$SDR_DUMP_TIMEOUT_SEC" || die_config "SDR_DUMP_TIMEOUT_SEC must be a whole number"
is_uint "$FAILURES_BEFORE_AUTOMATIC" || die_config "FAILURES_BEFORE_AUTOMATIC must be a whole number"
[ "$FAILURES_BEFORE_AUTOMATIC" -ge 1 ] || die_config "FAILURES_BEFORE_AUTOMATIC must be at least 1"
is_uint "$MODE_REASSERT_LOOPS" && [ "$MODE_REASSERT_LOOPS" -ge 1 ] || die_config "MODE_REASSERT_LOOPS must be a whole number of at least 1"
is_uint "$MAX_CONSECUTIVE_FAILURES" || die_config "MAX_CONSECUTIVE_FAILURES must be a whole number"
[ "$MAX_CONSECUTIVE_FAILURES" -ge 1 ] || die_config "MAX_CONSECUTIVE_FAILURES must be at least 1"
[ "$FAILURES_BEFORE_AUTOMATIC" -le "$MAX_CONSECUTIVE_FAILURES" ] || die_config "FAILURES_BEFORE_AUTOMATIC must not exceed MAX_CONSECUTIVE_FAILURES"
case "$MONITORING_ONLY" in true | false) ;; *) die_config "MONITORING_ONLY must be true or false" ;; esac

# ipmitool reads the password from IPMI_PASSWORD (-E), so it never appears on a
# command line or in the process list.
export IPMI_PASSWORD="$IDRAC_PASSWORD"
TIMEOUT_BIN=$(command -v timeout || true)

# ipmi_run <timeout-seconds> <ipmitool args...>
ipmi_run() {
  local t=$1
  shift
  if [ -n "$TIMEOUT_BIN" ]; then
    "$TIMEOUT_BIN" "$t" ipmitool -I lanplus -N "$IPMI_TIMEOUT_SEC" -R 1 -H "$IDRAC_HOST" -U "$IDRAC_USER" -E "$@"
  else
    ipmitool -I lanplus -N "$IPMI_TIMEOUT_SEC" -R 1 -H "$IDRAC_HOST" -U "$IDRAC_USER" -E "$@"
  fi
}

# Log the first line of ipmitool's last error output (to stderr: read_temp
# runs inside $(...), where stdout is captured as the value). The message never
# contains the password, but it is masked anyway.
note_error() {
  local line
  line=$(head -n 1 "$ERR_FILE" 2>/dev/null | cut -c1-200)
  line=${line//"$IDRAC_PASSWORD"/***}
  if [ -n "$line" ]; then
    log "ipmitool: $line" >&2
  fi
}

# Send a raw IPMI command, unless in monitoring-only mode.
raw() {
  if [ "$MONITORING_ONLY" = "true" ]; then
    log "monitoring-only: would send raw $*"
    return 0
  fi
  ipmi_run "$IPMI_TIMEOUT_SEC" raw "$@" >/dev/null 2>"$ERR_FILE" || {
    note_error
    return 1
  }
}

# A mode switch that fails (typically an ipmitool timeout) may still have reached
# the iDRAC, so the real mode is unknown. Record that, so the next cycle sends
# the command again instead of assuming the old mode is still in effect.
set_dynamic() {
  if raw 0x30 0x30 0x01 0x01; then MODE=dynamic; else MODE=unknown; return 1; fi
}
set_manual() {
  if raw 0x30 0x30 0x01 0x00; then MODE=manual; else MODE=unknown; return 1; fi
}
set_speed() {
  # Sent every cycle, so stay silent in monitoring-only mode.
  [ "$MONITORING_ONLY" = "true" ] && return 0
  raw 0x30 0x30 0x02 0xff "$(printf '0x%02x' "$FAN_PERCENT")"
}

# Download the iDRAC's sensor list once. Later reads pass it with -S, so
# ipmitool only has to fetch the sensor values.
build_sdr_cache() {
  if ipmi_run "$SDR_DUMP_TIMEOUT_SEC" sdr dump "$SDR_CACHE.tmp" >/dev/null 2>"$ERR_FILE"; then
    mv "$SDR_CACHE.tmp" "$SDR_CACHE"
    log "sensor list cached"
  else
    rm -f "$SDR_CACHE.tmp"
    note_error
    log "WARNING: could not cache the sensor list, reads will be slower"
    return 1
  fi
}

# Print the temperature (whole degrees C) of sensor TEMP_SENSOR_ID.
read_temp() {
  local out
  if [ -f "$SDR_CACHE" ]; then
    out=$(ipmi_run "$IPMI_TIMEOUT_SEC" -S "$SDR_CACHE" sdr type temperature 2>"$ERR_FILE") || {
      note_error
      return 1
    }
  else
    out=$(ipmi_run "$IPMI_TIMEOUT_SEC" sdr type temperature 2>"$ERR_FILE") || {
      note_error
      return 1
    }
  fi
  printf '%s\n' "$out" | awk -F'|' -v id="$TEMP_SENSOR_ID" '
    {
      gsub(/^[ \t]+|[ \t]+$/, "", $2)
      if (tolower($2) == tolower(id)) {
        split($5, a, " ")
        if (a[1] ~ /^[0-9]+$/) { print a[1]; found = 1; exit }
      }
    }
    END { exit found ? 0 : 1 }' || {
    log "ipmitool: sensor $TEMP_SENSOR_ID not found or has no reading in 'sdr type temperature' output" >&2
    rm -f "$SDR_CACHE"
    return 1
  }
}

# Interruptible sleep: `wait` returns as soon as a trapped signal arrives,
# whereas a foreground `sleep` would delay the trap until it finished.
nap() {
  sleep "$1" &
  wait $!
}

fail() {
  OK=0
  log "WARNING: $*"
}

on_term() {
  log "shutdown signal received, restoring Dell automatic fan control"
  set_dynamic || log "WARNING: could not restore automatic fan control"
  exit 0
}
trap on_term INT TERM

log "starting: sensor=$TEMP_SENSOR_ID low=${TEMP_LOW}C high=${TEMP_HIGH}C fan=${FAN_PERCENT}% interval=${INTERVAL_SEC}s monitoring_only=$MONITORING_ONLY"
set_dynamic || log "WARNING: could not set automatic fan control at start"
nap "$INITIAL_DELAY_SEC"

loops=0
last_cache_attempt=-100
# Keep manual control in force: set the speed every cycle, and re-send the
# manual-mode command every MODE_REASSERT_LOOPS cycles in case the iDRAC took
# control back (its speed command is ignored while it is in automatic mode).
apply_manual() {
  if [ $((loops % MODE_REASSERT_LOOPS)) -eq 0 ]; then
    set_manual || { fail "failed to switch to manual control"; return 0; }
  fi
  set_speed || fail "failed to set fan speed"
}

while true; do
  loops=$((loops + 1))
  OK=1

  # Build (or rebuild) the sensor-list cache; retry at most every 10 cycles.
  if [ ! -f "$SDR_CACHE" ] && [ $((loops - last_cache_attempt)) -ge 10 ]; then
    last_cache_attempt=$loops
    build_sdr_cache || true
  fi

  if T=$(read_temp); then
    if [ "$T" -ge "$TEMP_HIGH" ]; then
      if [ "$MODE" != dynamic ]; then
        log "${T}C >= ${TEMP_HIGH}C: switching to Dell automatic control"
        set_dynamic || fail "failed to switch to automatic control"
      fi
    elif [ "$T" -le "$TEMP_LOW" ]; then
      if [ "$MODE" != manual ]; then
        log "${T}C <= ${TEMP_LOW}C: switching to manual control at ${FAN_PERCENT}%"
        set_manual || fail "failed to switch to manual control"
      fi
      apply_manual
    else
      # Between the thresholds: keep the current mode. Never leave an unknown
      # mode in place.
      if [ "$MODE" = manual ]; then
        apply_manual
      elif [ "$MODE" = unknown ]; then
        set_dynamic || fail "failed to switch to automatic control"
      fi
    fi
    if [ $((loops % HEARTBEAT_LOOPS)) -eq 0 ]; then
      log "status: ${T}C mode=$MODE"
    fi
  else
    fail "could not read temperature sensor $TEMP_SENSOR_ID"
  fi

  if [ "$OK" -eq 1 ]; then
    FAILURES=0
  else
    FAILURES=$((FAILURES + 1))
    if [ "$FAILURES" -ge "$FAILURES_BEFORE_AUTOMATIC" ] && [ "$MODE" != dynamic ]; then
      log "WARNING: $FAILURES consecutive failed cycles, restoring Dell automatic control"
      set_dynamic || log "WARNING: could not restore automatic control"
    fi
    if [ "$FAILURES" -ge "$MAX_CONSECUTIVE_FAILURES" ]; then
      log "ERROR: $FAILURES consecutive failed cycles, restoring automatic control and exiting"
      set_dynamic || true
      exit 1
    fi
  fi

  touch "$HEALTH_FILE"
  nap "$INTERVAL_SEC"
done
