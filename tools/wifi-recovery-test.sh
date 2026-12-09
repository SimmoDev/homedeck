#!/usr/bin/env bash
# Checks the Wi-Fi outage and recovery behaviour of a flashed Tab5 by cutting
# and restoring its network and watching the radio and the device's own
# endpoints. Scenarios:
#
#   short     an outage below the 40-attempt threshold (30 s): the device
#             reconnects by itself and never offers the recovery access point.
#   recovery  a long outage: the open recovery access point appears and its
#             form answers; a client joined to it holds the device's reconnect
#             attempts after the network returns; once the client leaves the
#             device reconnects and the access point goes away. Runs twice in
#             one pass, since the second outage proves a successful reconnect
#             re-arms the offer.
#
# Usage: HOMEDECK_PASSWORD=... tools/wifi-recovery-test.sh [options]
#   --host HOST           device address, default $HOMEDECK_HOST or homedeck.local
#                         (an IP avoids depending on mDNS across the outage)
#   --scenario NAME       short, recovery or all (default)
#   --loops N             repeat the selected scenarios N times (default 1)
#   --iface NAME          Wi-Fi interface used to join the recovery access point
#                         (default: the first Wi-Fi device NetworkManager lists)
#   --prompt-tap          also ask for a tap on the device: Deny a request for a
#                         decoy network, and (with HOMEDECK_WIFI_SSID and
#                         HOMEDECK_WIFI_PASSWORD set) Allow a request carrying the
#                         device's own credentials, which must reconnect it
#   --skip-smoke-test     do not run tools/device-smoke-test/smoke_test.py after
#                         each recovery
#
# Cutting the network: HOMEDECK_NET_DOWN and HOMEDECK_NET_UP are shell commands
# run to switch the device's access point off and on. For an OpenWrt router:
#   export HOMEDECK_NET_DOWN="ssh root@192.168.1.1 'wifi down radio0'"
#   export HOMEDECK_NET_UP="ssh root@192.168.1.1 'wifi up radio0'"
# Without them the script asks you to do it by hand.
#
# The machine running this needs a route to the device that does not use the
# Wi-Fi interface (a wired LAN), because joining the recovery access point
# takes that interface off its usual network. The interface's previous
# connection is restored on exit. Needs curl, jq, nmcli and python3. A
# recovery pass takes about 8 minutes.
set -uo pipefail

for tool in curl jq nmcli python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "$tool is required." >&2; exit 1; }
done
: "${HOMEDECK_PASSWORD:?set HOMEDECK_PASSWORD to the Web UI admin password}"

HOST="${HOMEDECK_HOST:-homedeck.local}"
SCENARIO=all
LOOPS=1
IFACE=""
PROMPT_TAP=0
RUN_SMOKE=1
while [ $# -gt 0 ]; do
  case "$1" in
    --host) HOST="${2:?--host needs a value}"; shift 2 ;;
    --scenario) SCENARIO="${2:?--scenario needs a value}"; shift 2 ;;
    --loops) LOOPS="${2:?--loops needs a value}"; shift 2 ;;
    --iface) IFACE="${2:?--iface needs a value}"; shift 2 ;;
    --prompt-tap) PROMPT_TAP=1; shift ;;
    --skip-smoke-test) RUN_SMOKE=0; shift ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done
case "$SCENARIO" in short|recovery|all) ;; *) echo "--scenario must be short, recovery or all." >&2; exit 1 ;; esac
case "$LOOPS" in ''|*[!0-9]*|0) echo "--loops must be a positive integer." >&2; exit 1 ;; esac

BASE="http://$HOST"
AP_GATEWAY=192.168.4.1
AP_URL="http://$AP_GATEWAY:8080"
AP_SSID_PREFIX="HomeDeck-"
SHORT_OUTAGE_S=30
# 40 attempts at about 2.9 s each, plus slack.
AP_APPEARS_WITHIN_S=300
# Longer than two of the 30 s retry intervals the device uses once the access
# point is up.
HOLD_S=75
# One 30 s retry interval, plus a DHCP lease that can be slow.
RECONNECT_WITHIN_S=300
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JAR="$(mktemp)"
BODY="$(mktemp)"
JOINED_SSID=""
PREVIOUS_CONNECTION=""
FAILURES=0
NETWORK_CUT=0

pass() { echo "  PASS  $1"; }
fail() { echo "  FAIL  $1${2:+ - $2}"; FAILURES=$((FAILURES + 1)); }
check() { # check "name" command...
  local name="$1"; shift
  if "$@"; then pass "$name"; else fail "$name"; fi
}

if [ -z "$IFACE" ]; then
  IFACE="$(nmcli -t -f DEVICE,TYPE device | awk -F: '$2 == "wifi" { print $1; exit }')"
fi
[ -n "$IFACE" ] || { echo "No Wi-Fi interface found; pass --iface." >&2; exit 1; }
PREVIOUS_CONNECTION="$(nmcli -t -g GENERAL.CONNECTION device show "$IFACE" 2>/dev/null || true)"

leave_ap() {
  if [ -n "$JOINED_SSID" ]; then
    nmcli connection down id "$JOINED_SSID" >/dev/null 2>&1 || true
    nmcli connection delete id "$JOINED_SSID" >/dev/null 2>&1 || true
    JOINED_SSID=""
  fi
}

# Always hand the Wi-Fi interface back, and switch the network on again, even
# when a step fails or the run is interrupted.
cleanup() {
  leave_ap
  if [ -n "$PREVIOUS_CONNECTION" ] && [ "$PREVIOUS_CONNECTION" != "--" ]; then
    nmcli connection up id "$PREVIOUS_CONNECTION" ifname "$IFACE" >/dev/null 2>&1 || true
  fi
  rm -f "$JAR" "$BODY"
}
trap cleanup EXIT
trap 'echo; [ "$NETWORK_CUT" -eq 1 ] && echo "Interrupted with the network off; switch it back on (HOMEDECK_NET_UP)." >&2; exit 130' INT TERM

run_or_ask() { # run_or_ask "$command" "instruction shown when there is no command"
  if [ -n "$1" ]; then
    bash -c "$1"
  else
    read -r -p "$2 Then press Enter. " _ </dev/tty
  fi
}
net_down() { NETWORK_CUT=1; echo "-- network off"; run_or_ask "${HOMEDECK_NET_DOWN:-}" "Switch the device's Wi-Fi network OFF."; }
net_up() { echo "-- network on"; run_or_ask "${HOMEDECK_NET_UP:-}" "Switch the device's Wi-Fi network back ON."; NETWORK_CUT=0; }
ask() { read -r -p "$1 Then press Enter. " _ </dev/tty; }

api_up() { curl -sf --max-time 3 "$BASE/api/auth/status" >/dev/null 2>&1; }
api_down() { ! api_up; }

wait_until() { # wait_until SECONDS command...
  local deadline=$((SECONDS + $1)); shift
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 3
  done
}

login() {
  jq -n --arg password "$HOMEDECK_PASSWORD" '{password: $password}' |
    curl -sSf --max-time 15 -c "$JAR" -X POST "$BASE/api/auth/login" \
      -H "Content-Type: application/json" -d @- >/dev/null
}
diagnostics() { curl -sSf --max-time 15 -b "$JAR" "$BASE/api/diagnostics"; }

# The first matching access point name, or nothing.
recovery_ssid() {
  nmcli -t -f SSID device wifi list ifname "$IFACE" --rescan yes 2>/dev/null |
    grep -m1 "^$AP_SSID_PREFIX" || true
}
recovery_ssid_visible() { [ -n "$(recovery_ssid)" ]; }
recovery_ssid_gone() { [ -z "$(recovery_ssid)" ]; }

join_ap() { # join_ap SSID
  nmcli device wifi connect "$1" ifname "$IFACE" >/dev/null 2>&1 || return 1
  JOINED_SSID="$1"
}

# The device is expected to stay up, not reboot: a crash shows as a changed
# reset reason or a core dump that was not there before the run.
BASELINE_RESET=""
BASELINE_DUMP=""
device_healthy() {
  login 2>/dev/null || return 1
  local diag; diag="$(diagnostics)" || return 1
  [ "$(jq -r .resetReason <<<"$diag")" = "$BASELINE_RESET" ] && [ "$(jq -r .hasCoreDump <<<"$diag")" = "$BASELINE_DUMP" ]
}

post_form() { # post_form SSID PASSWORD -> prints the HTTP status, body in $BODY
  curl -s -o "$BODY" -w '%{http_code}' --max-time 15 \
    --data-urlencode "ssid=$1" --data-urlencode "password=$2" "$AP_URL/connect"
}

smoke_test() {
  [ "$RUN_SMOKE" -eq 1 ] || return 0
  HOMEDECK_HOST="$HOST" "$SCRIPT_DIR/device-smoke-test/smoke_test.py" --wait 90
}

scenario_short() {
  echo "== short outage (${SHORT_OUTAGE_S} s)"
  net_down
  sleep "$SHORT_OUTAGE_S"
  check "no recovery access point below the threshold" recovery_ssid_gone
  net_up
  check "device reconnects by itself" wait_until "$RECONNECT_WITHIN_S" api_up
  check "device did not reset or crash" device_healthy
}

# Takes the network down until the recovery access point is offered and
# checks its form. Leaves the client joined and the network down.
outage_until_recovery_offered() {
  net_down
  echo "-- waiting up to ${AP_APPEARS_WITHIN_S} s for the recovery access point"
  if ! wait_until "$AP_APPEARS_WITHIN_S" recovery_ssid_visible; then
    fail "recovery access point appears after a long outage"
    return 1
  fi
  pass "recovery access point appears after a long outage"
  local ssid; ssid="$(recovery_ssid)"
  echo "-- joining $ssid on $IFACE"
  if ! join_ap "$ssid"; then
    fail "join the recovery access point"
    return 1
  fi
  pass "join the recovery access point"
  check "setup form is served" bash -c "curl -sf --max-time 10 '$AP_URL/' | grep -q 'action=\"/connect\"'"
  local status
  status="$(post_form "" "")"
  if [ "$status" = 400 ]; then
    pass "empty network name is rejected"
  else
    fail "empty network name is rejected" "HTTP $status"
  fi
  return 0
}

submit_decoy_request() {
  local status
  status="$(post_form "homedeck-recovery-test-decoy" "decoy-password")"
  if [ "$status" = 200 ] && grep -q "Waiting for approval" "$BODY"; then
    pass "a request is held for approval, not applied"
  else
    fail "a request is held for approval, not applied" "HTTP $status"
  fi
  if [ "$PROMPT_TAP" -eq 1 ]; then
    ask "The device should show a request for 'homedeck-recovery-test-decoy'. Tap DENY."
  fi
}

# Joined client, network back: the device must keep off its network, then, once
# either the client leaves or an approved request applies, reconnect.
scenario_recovery_once() {
  outage_until_recovery_offered || { leave_ap; net_up; wait_until "$RECONNECT_WITHIN_S" api_up; return; }
  submit_decoy_request
  net_up
  echo "-- holding ${HOLD_S} s with the client joined"
  local deadline=$((SECONDS + HOLD_S)) held=1
  while [ "$SECONDS" -lt "$deadline" ]; do
    api_up && { held=0; break; }
    sleep 5
  done
  if [ "$held" -eq 1 ]; then
    pass "device holds its reconnect attempts while a client is joined"
  else
    fail "device holds its reconnect attempts while a client is joined"
  fi

  if [ "$PROMPT_TAP" -eq 1 ] && [ -n "${HOMEDECK_WIFI_SSID:-}" ]; then
    post_form "$HOMEDECK_WIFI_SSID" "${HOMEDECK_WIFI_PASSWORD:-}" >/dev/null
    ask "The device should show a request for '$HOMEDECK_WIFI_SSID'. Tap ALLOW."
    check "an allowed request reconnects the device" wait_until "$RECONNECT_WITHIN_S" api_up
    JOINED_SSID=""  # the access point is gone and NetworkManager dropped it
  else
    [ "$PROMPT_TAP" -eq 1 ] && echo "-- HOMEDECK_WIFI_SSID not set; skipping the Allow step"
    leave_ap
    check "device reconnects after the last client leaves" wait_until "$RECONNECT_WITHIN_S" api_up
  fi
  check "recovery access point is gone after reconnecting" wait_until 60 recovery_ssid_gone
  check "device did not reset or crash" device_healthy
  check "smoke test" smoke_test
}

scenario_recovery() {
  echo "== recovery access point, first outage"
  scenario_recovery_once
  echo "== recovery access point, second outage after a successful reconnect"
  scenario_recovery_once
}

echo "Waiting for the device at $HOST"
wait_until 600 api_up || { echo "Device not reachable." >&2; exit 2; }
login || { echo "Login failed; check HOMEDECK_PASSWORD." >&2; exit 2; }
BASELINE="$(diagnostics)"
BASELINE_RESET="$(jq -r .resetReason <<<"$BASELINE")"
BASELINE_DUMP="$(jq -r .hasCoreDump <<<"$BASELINE")"
echo "Before starting: reset reason $BASELINE_RESET, core dump present: $BASELINE_DUMP"

for loop in $(seq 1 "$LOOPS"); do
  echo "#### loop $loop of $LOOPS"
  if [ "$SCENARIO" = short ] || [ "$SCENARIO" = all ]; then scenario_short; fi
  if [ "$SCENARIO" = recovery ] || [ "$SCENARIO" = all ]; then scenario_recovery; fi
done

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "All checks passed."
else
  echo "$FAILURES check(s) failed."
  exit 1
fi
