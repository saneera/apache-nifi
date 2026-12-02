#!/bin/bash
set -euo pipefail

#########################################
# rpg-check.sh - health check for NiFi Remote Process Groups (runs as a CronJob)
#
# For every RPG with connected ports it checks:
#   1. transmission is on
#   2. no authorization or validation problems
#   3. the remote ports still exist and are running on the other NiFi
#   4. data is not piling up in front of it while nothing is sent (stuck)
#
# AUTO_FIX=true      turn transmission back on for RPGs that are off (default)
# RESTART_STUCK=true stop + start transmission on stuck RPGs (default off)
#
# Exit code: 0 = all RPGs healthy (or fixed), 1 = problems left -> the Job shows as Failed
#########################################

#########################################
# CONFIG
#########################################

NIFI_URL="${NIFI_URL}"
NIFI_USER="${SINGLE_USER_CREDENTIALS_USERNAME:-${NIFI_ADMIN_USERNAME:-}}"
NIFI_PASSWORD="${SINGLE_USER_CREDENTIALS_PASSWORD:-${NIFI_ADMIN_PASSWORD:-}}"

CHECK_PG="${RPG_CHECK_PG:-root}"                         # check RPGs under this process group (and below)
# RPG_CHECK_DEBUG=true prints the start of NiFi's status response (to see its shape when something is off)
AUTO_FIX="${AUTO_FIX:-true}"
RESTART_STUCK="${RESTART_STUCK:-false}"
STUCK_QUEUE_THRESHOLD="${STUCK_QUEUE_THRESHOLD:-1}"      # queued FlowFiles in front of the RPG that count as stuck
STUCK_RECHECK_SECONDS="${STUCK_RECHECK_SECONDS:-60}"     # second look before calling an RPG stuck
FIX_WAIT_SECONDS="${FIX_WAIT_SECONDS:-30}"               # wait after a fix before checking again

#########################################
# Logging
#########################################

# If the script stops on an error, say so (the cause is logged just above)
on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "${RESULT_PRINTED:-false}" != "true" ]; then
    echo "[ERROR] $(date +"%Y-%m-%d %H:%M:%S")  RPG check stopped with an error (exit code $rc)${STEP:+ while $STEP}" >&2
  fi
}
trap on_exit EXIT

# Current date and time for log lines
timestamp() { date +"%Y-%m-%d %H:%M:%S"; }
# Log an info line
log_info()  { echo "[INFO]  $(timestamp)  $1"; }
# Log a warning line
log_warn()  { echo "[WARN]  $(timestamp)  $1"; }
# Log an error line (to stderr)
log_error() { echo "[ERROR] $(timestamp)  $1" >&2; }

# Print a section header in the log
log_section() {
  echo ""
  echo "=========================================================================="
  echo "[SECTION] $(timestamp)  $1"
  echo "=========================================================================="
}

#########################################
# HTTP helper
#########################################

# Call a NiFi REST endpoint; fail on HTTP errors and show the response
api() {
  local method="$1" url="$2"
  shift 2
  local out code
  if ! out=$(curl -k -sS -X "$method" -w $'\n%{http_code}' "$url" -H "$AUTH_HEADER" "$@"); then
    log_error "$method $url - connection failed"
    return 1
  fi
  code="${out##*$'\n'}"
  out="${out%$'\n'*}"
  if [ "$code" -ge 400 ]; then
    log_error "$method $url - HTTP $code: ${out:0:500}"
    return 1
  fi
  printf '%s' "$out"
}

#########################################
# NiFi
#########################################

# Log in to NiFi and keep the token
authenticate() {
  if [ -z "$NIFI_USER" ] || [ -z "$NIFI_PASSWORD" ]; then
    log_error "NiFi credentials missing (SINGLE_USER_CREDENTIALS_* or NIFI_ADMIN_USERNAME/PASSWORD)"
    exit 1
  fi
  local token
  if ! token=$(curl -k -sS -f -X POST "$NIFI_URL/nifi-api/access/token" \
      -H "Content-Type: application/x-www-form-urlencoded" \
      --data-urlencode "username=$NIFI_USER" --data-urlencode "password=$NIFI_PASSWORD") || [ -z "$token" ]; then
    log_error "Cannot log in to NiFi at $NIFI_URL"
    exit 1
  fi
  AUTH_HEADER="Authorization: Bearer $token"
}

# Status of everything under CHECK_PG: RPG send counts and connection queues
read_status() {
  api GET "$NIFI_URL/nifi-api/flow/process-groups/$CHECK_PG/status?recursive=true"
}

# All RPGs from a status response: id, name, sent (last 5 min), transmission status
rpgs_from_status() {
  jq -c '[.. | objects | .remoteProcessGroupStatusSnapshots? // empty | .[]
          | .remoteProcessGroupStatusSnapshot
          | select(type == "object" and (.id | type) == "string")
          | {id, name, targetUri, sent: ((.flowFilesSent // 0) | tonumber? // 0), status: (.transmissionStatus // "")}]
         | unique_by(.id)'
}

# Queued FlowFiles per connection destination, from a status response
queues_from_status() {
  jq -c '[.. | objects | .connectionStatusSnapshots? // empty | .[]
          | (.connectionStatusSnapshot // .)
          | select(type == "object" and (.destinationId | type) == "string")
          | {d: .destinationId, q: ((.flowFilesQueued // 0) | tonumber? // 0)}]
         | group_by(.d) | map({key: .[0].d, value: (map(.q) | add)}) | from_entries'
}

# Full details of one RPG (transmitting, ports, issues, bulletins)
read_rpg() {
  api GET "$NIFI_URL/nifi-api/remote-process-groups/$1"
}

# Set an RPG to TRANSMITTING or STOPPED
set_rpg_state() {
  local id="$1" state="$2" rev
  rev=$(read_rpg "$id" | jq -c '.revision')
  api PUT "$NIFI_URL/nifi-api/remote-process-groups/$id/run-status" \
    -H "Content-Type: application/json" \
    -d "$(jq -n --argjson rev "$rev" --arg s "$state" \
          '{revision: $rev, state: $s, disconnectedNodeAcknowledged: false}')" > /dev/null
}

# Problems of one RPG as text lines (empty = healthy)
rpg_problems() {
  echo "$1" | jq -r '
    .component as $c
    | ([$c.contents.inputPorts[]?, $c.contents.outputPorts[]?] | map(select(.connected == true))) as $ports
    | (if ($c.transmitting // false) | not then "NOT_TRANSMITTING: transmission is off" else empty end),
      ($c.authorizationIssues[]? | "AUTHORIZATION: \(.)"),
      ($c.validationErrors[]?    | "INVALID: \(.)"),
      ($ports[] | select(.exists == false)        | "REMOTE_PORT_MISSING: port \"\(.name)\" no longer exists on the remote NiFi"),
      ($ports[] | select(.exists != false and .targetRunning == false)
                                                  | "REMOTE_PORT_STOPPED: port \"\(.name)\" is stopped on the remote NiFi"),
      ($ports[] | select(($c.transmitting // false) and .exists != false and .transmitting == false)
                                                  | "PORT_NOT_TRANSMITTING: port \"\(.name)\"")'
}

# Recent warning/error bulletins of one RPG (shown to help find the cause)
rpg_bulletins() {
  echo "$1" | jq -r '[.bulletins[]? | .bulletin // . | select(.level == "ERROR" or .level == "WARNING")
                      | "\(.timestamp // "") \(.level): \(.message)"] | .[-3:][]'
}

#########################################
# Main
#########################################

log_section "Remote Process Group check"
log_info "NIFI_URL      : $NIFI_URL"
log_info "Checking under: $CHECK_PG   AUTO_FIX=$AUTO_FIX  RESTART_STUCK=$RESTART_STUCK"

STEP="logging in"
authenticate

STEP="reading the status of $CHECK_PG"
STATUS1=$(read_status)
if [ "${RPG_CHECK_DEBUG:-false}" = "true" ]; then
  log_info "Status response (first 3000 chars): ${STATUS1:0:3000}"
fi
STEP="reading RPGs from the status"
RPGS=$(echo "$STATUS1" | rpgs_from_status)
HIDDEN=$(echo "$STATUS1" | jq '[.. | objects | .remoteProcessGroupStatusSnapshots? // empty | .[]
                                | select(.remoteProcessGroupStatusSnapshot == null)] | length')
if [ "$HIDDEN" -gt 0 ]; then
  log_warn "$HIDDEN RPG(s) can't be read by this NiFi user and are not checked (give it 'view the component')"
fi
STEP="reading connection queues from the status"
QUEUES1=$(echo "$STATUS1" | queues_from_status)
COUNT=$(echo "$RPGS" | jq 'length')
log_info "Remote Process Groups found: $COUNT"

if [ "$COUNT" -eq 0 ]; then
  log_section "Result: no Remote Process Groups - nothing to check"
  RESULT_PRINTED=true
  exit 0
fi

# Read each RPG's details. If data is waiting in front of one and nothing was sent in the last 5 minutes,
# take a second look later before calling it stuck (data may have only just arrived)
QUEUES2="{}"
NEED_RECHECK=false
DETAILS="{}"
STEP="reading RPG details"
while read -r id; do
  rpg=$(read_rpg "$id")
  DETAILS=$(jq -c --arg id "$id" --argjson r "$rpg" '. + {($id): $r}' <<< "$DETAILS")
  queued=$(jq -n --argjson r "$rpg" --argjson q "$QUEUES1" '[$r.component.contents.inputPorts[]?.id | $q[.] // 0] | add // 0')
  sent=$(echo "$RPGS" | jq --arg id "$id" '.[] | select(.id == $id) | .sent')
  if [ "$queued" -ge "$STUCK_QUEUE_THRESHOLD" ] && [ "$sent" -eq 0 ]; then NEED_RECHECK=true; fi
done < <(echo "$RPGS" | jq -r '.[].id')

if [ "$NEED_RECHECK" = "true" ]; then
  log_info "Data is waiting in front of an RPG with nothing sent - looking again in ${STUCK_RECHECK_SECONDS}s"
  sleep "$STUCK_RECHECK_SECONDS"
  STATUS2=$(read_status)
  QUEUES2=$(echo "$STATUS2" | queues_from_status)
  RPGS=$(echo "$STATUS2" | rpgs_from_status)
else
  QUEUES2="$QUEUES1"
fi

OK=0
FIXED=0
BAD=0
STEP="checking RPGs"

while read -r id; do
  rpg=$(jq -c --arg id "$id" '.[$id]' <<< "$DETAILS")
  name=$(echo "$rpg" | jq -r '.component.name // .component.targetUris // "?"')
  target=$(echo "$rpg" | jq -r '.component.targetUris // .component.targetUri // "?"')
  connected=$(echo "$rpg" | jq '[.component.contents.inputPorts[]?, .component.contents.outputPorts[]? | select(.connected == true)] | length')

  if [ "$connected" -eq 0 ]; then
    log_info "SKIP     $name ($target): no connected ports"
    continue
  fi

  # queued in front of the RPG now, and sent in the last 5 minutes
  queued1=$(jq -n --argjson r "$rpg" --argjson q "$QUEUES1" '[$r.component.contents.inputPorts[]?.id | $q[.] // 0] | add // 0')
  queued2=$(jq -n --argjson r "$rpg" --argjson q "$QUEUES2" '[$r.component.contents.inputPorts[]?.id | $q[.] // 0] | add // 0')
  sent=$(echo "$RPGS" | jq --arg id "$id" '[.[] | select(.id == $id) | .sent][0] // 0')

  PROBLEMS=$(rpg_problems "$rpg")
  STUCK=false
  if [ "$NEED_RECHECK" = "true" ] && [ "$queued1" -ge "$STUCK_QUEUE_THRESHOLD" ] \
     && [ "$queued2" -ge "$STUCK_QUEUE_THRESHOLD" ] && [ "$sent" -eq 0 ] \
     && [ "$(echo "$rpg" | jq '.component.transmitting // false')" = "true" ]; then
    STUCK=true
    PROBLEMS="${PROBLEMS:+$PROBLEMS$'\n'}STUCK: $queued2 FlowFile(s) waiting and nothing sent in the last 5 minutes"
  fi

  if [ -z "$PROBLEMS" ]; then
    log_info "OK       $name -> $target (sent last 5 min: $sent, queued: $queued1)"
    OK=$((OK + 1))
    continue
  fi

  # Fixes: only when the cause is on this side (off, or stuck); missing/stopped remote ports and auth need a person
  ACTION=""
  if [ "$AUTO_FIX" = "true" ] && echo "$PROBLEMS" | grep -q '^NOT_TRANSMITTING' \
     && ! echo "$PROBLEMS" | grep -qE '^(AUTHORIZATION|INVALID|REMOTE_PORT_MISSING)'; then
    ACTION="enable"
  elif [ "$RESTART_STUCK" = "true" ] && [ "$STUCK" = "true" ]; then
    ACTION="restart"
  fi

  if [ -n "$ACTION" ]; then
    log_warn "FIXING   $name -> $target: $(echo "$PROBLEMS" | head -1)"
    if [ "$ACTION" = "restart" ]; then
      set_rpg_state "$id" STOPPED || true
      sleep 5
    fi
    if set_rpg_state "$id" TRANSMITTING; then
      sleep "$FIX_WAIT_SECONDS"
      rpg=$(read_rpg "$id")
      PROBLEMS=$(rpg_problems "$rpg")
      if [ -z "$PROBLEMS" ]; then
        log_info "FIXED    $name -> $target: transmission $([ "$ACTION" = restart ] && echo restarted || echo turned on)"
        FIXED=$((FIXED + 1))
        continue
      fi
    fi
  fi

  log_error "PROBLEM  $name -> $target"
  while IFS= read -r p; do log_error "           - $p"; done <<< "$PROBLEMS"
  while IFS= read -r b; do [ -n "$b" ] && log_error "           bulletin: $b"; done <<< "$(rpg_bulletins "$rpg")"
  BAD=$((BAD + 1))
done < <(echo "$DETAILS" | jq -r 'keys[]')

log_section "Result: OK=$OK  FIXED=$FIXED  PROBLEMS=$BAD"
RESULT_PRINTED=true
if [ "$BAD" -gt 0 ]; then
  log_error "$BAD Remote Process Group(s) need attention - see PROBLEM lines above"
  exit 1
fi
exit 0
