#!/bin/bash
set -euo pipefail
# set +e

#########################################
# deployer.sh — NiFi flow deployment (runs as the flow-deployer Kubernetes Job)
#
# Changes from the previous version:
#  1. PARAM_ handling: works with zero PARAM_ variables, keeps values that contain "=",
#     escapes values properly (built with jq). Names are used as-is: PARAM_mq-exchange-name -> mq-exchange-name
#  2. inject_parameters: values are now really written into the flow that is uploaded
#     (handles the flow-definition format {name,value} as well as {parameter:{name,value}}; never sensitive ones)
#  3. update_parameter_contexts: only the parameter context bound to the deployed process group,
#     only changed non-sensitive values, through NiFi's update-request API (waits for completion).
#     Also runs for UNCHANGED flows, so a PARAM_ change is applied without a new flow version.
#  4. log_error is defined; every NiFi/Registry call fails the job on HTTP >= 400 (with the response shown)
#  5. Hash = sha256 of the flow file — the same as the Flow Deployer wizard, so both agree on "unchanged".
#     (Parameters are no longer part of the hash; they are applied by step 3.)
#     NOTE: the first run after this change re-uploads each flow once (old hash format in the Registry).
#  6. find_or_create_bucket: REGISTRY_BUCKET_ID, or BUCKET_NAME (found or created in the Registry)
#  7. Process-group positions with decimals no longer break the arithmetic
#  8. ensure_registry_client: works on a fresh NiFi — REGISTRY_ID is optional; if it is empty or no longer
#     exists, an existing NiFi Registry client for the same URL is used, or one is created
#  9. PARAM_ names match NiFi parameter names ignoring -/_/. differences
# 10. New process groups are placed in the same row as the right-most existing group (POSITION_X/Y to override)
# 11. Version-control check BEFORE uploading: a process group with local changes (edited in the NiFi UI), not under
#     version control, or tracking another flow/bucket now fails with a clear message and nothing uploaded
#     (previously NiFi answered HTTP 409 after the new version was already in the Registry).
#     REVERT_LOCAL_CHANGES=true reverts the local changes and deploys instead.
# 12. A process group that is behind the Registry (e.g. after a failed run) is upgraded, not skipped
# 13. Registry versions get the deploy time (not the dev export's timestamp), author DEPLOY_AUTHOR and a comment
#     (file name, hash, GIT_COMMIT if set)
# 14. Remote Process Groups are set to TRANSMITTING after the flow starts (ENABLE_RPG_TRANSMISSION, RPG_WAIT_SECONDS)
# 15. After RPG transmission is on, a deployed flow is stopped (waiting for running work to finish) and started again
#     (RESTART_FLOW)
# 16. After a deployment, RPG transmission is only (re)started once NiFi has refreshed each RPG from the remote NiFi.
#     The flow file comes from dev, so its RPG ports still point at the dev remote ports until that refresh matches
#     them by name; starting before it left FlowFiles stuck in front of the RPG until a manual stop/start.
#     Afterwards each RPG port is checked and logged (RPG_REFRESH_WAIT_SECONDS)
#########################################

#########################################
# CONFIG
#########################################

NIFI_USER="${SINGLE_USER_CREDENTIALS_USERNAME}"
NIFI_PASSWORD="${SINGLE_USER_CREDENTIALS_PASSWORD}"

REG_CLIENT_ID="${REGISTRY_ID:-}"             # optional: found or created when empty/unknown (ensure_registry_client)
REGISTRY_CLIENT_NAME="${REGISTRY_CLIENT_NAME:-NiFi Registry}"
REGISTRY_CLIENT_URL="${REGISTRY_CLIENT_URL:-}"   # Registry URL as NiFi reaches it (default: REGISTRY_URL)
REGISTRY_SSL_CONTEXT_SERVICE_ID="${REGISTRY_SSL_CONTEXT_SERVICE_ID:-}"   # only for an https Registry
BUCKET_ID="${REGISTRY_BUCKET_ID:-}"          # set this, or BUCKET_NAME
BUCKET_NAME="${BUCKET_NAME:-}"               # used when REGISTRY_BUCKET_ID is empty (found or created)
BUCKET_DESC="${BUCKET_DESC:-Created by NiFi flow deployer}"

TARGET_RPG_URL="${TARGET_RPG_URL}"

NIFI_URL="${NIFI_URL}"
REGISTRY_URL="${REGISTRY_URL}"

START_FLOW="${START_FLOW:-false}"
ENABLE_RPG_TRANSMISSION="${ENABLE_RPG_TRANSMISSION:-true}"   # turn on Remote Process Groups when the flow starts
RPG_WAIT_SECONDS="${RPG_WAIT_SECONDS:-120}"                 # how long to keep trying (remote NiFi may still be starting)
RESTART_FLOW="${RESTART_FLOW:-true}"                         # stop the flow, then start it, after each deployment
FLOW_STOP_WAIT_SECONDS="${FLOW_STOP_WAIT_SECONDS:-120}"      # how long to wait for running work to finish when stopping
RPG_REFRESH_WAIT_SECONDS="${RPG_REFRESH_WAIT_SECONDS:-180}"  # how long to wait for NiFi to refresh RPGs after a deployment

POSITION_STEP="${POSITION_STEP:-400}"   # horizontal gap between new process groups

FLOWS_DIR="${FLOWS_DIR:-/flows}"
POLL_SECONDS="${POLL_SECONDS:-5}"
DEPLOY_AUTHOR="${DEPLOY_AUTHOR:-flow-deployer}"   # author shown on Registry versions
REVERT_LOCAL_CHANGES="${REVERT_LOCAL_CHANGES:-false}"   # true: discard UI changes on a deployed PG

#########################################
# Logging
#########################################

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

# Which flow failed, if the script stops because of an error (the cause is logged just above it)
CURRENT_FLOW=""
# On failure, log which flow was being processed
on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    log_error "Deployment FAILED${CURRENT_FLOW:+ while processing $CURRENT_FLOW} (exit code $rc)"
  fi
}
trap on_exit EXIT

# Safe whole number from an API value: "7" -> 7; empty, null or anything else -> fallback (default 0)
to_int() {
  local val="$1"
  local fallback="${2:-0}"
  # Strip all whitespace
  val=$(echo "$val" | tr -d '[:space:]')
  # If empty or non-numeric, use fallback
  if ! echo "$val" | grep -qE '^[0-9]+$'; then
    echo "$fallback"
    return
  fi
  # Force through arithmetic to guarantee clean integer
  echo $(( val + 0 ))
}

#########################################
# HTTP helper
#########################################

# Call a NiFi/Registry REST endpoint; fail on HTTP errors and show the response
api() {
  local method="$1" url="$2"
  shift 2
  local out code
  if ! out=$(curl -k -sS -X "$method" -w $'\n%{http_code}' "$url" "$@"); then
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
# Wait for NiFi
#########################################

# Wait until the NiFi API answers
wait_for_nifi() {
  log_section "Waiting for NiFi API"

  until curl -k -s -f -o /dev/null -X POST \
    "$NIFI_URL/nifi-api/access/token" \
    -H "Content-Type: application/x-www-form-urlencoded" \
    --data-urlencode "username=$NIFI_USER" \
    --data-urlencode "password=$NIFI_PASSWORD"
  do sleep 5; done

  log_info "NiFi API is ready"
}

#########################################
# Authenticate
#########################################

# Log in to NiFi and keep the token
authenticate() {
  TOKEN=$(api POST "$NIFI_URL/nifi-api/access/token" \
    -H "Content-Type: application/x-www-form-urlencoded" \
    --data-urlencode "username=$NIFI_USER" \
    --data-urlencode "password=$NIFI_PASSWORD")

  if [ -z "$TOKEN" ]; then
    log_error "NiFi returned an empty access token"
    exit 1
  fi

  AUTH_HEADER="Authorization: Bearer $TOKEN"
}

#########################################
# Root PG
#########################################

# Get the id of the root process group
get_root_pg() {
  ROOT_PG=$(api GET "$NIFI_URL/nifi-api/flow/process-groups/root" \
    -H "$AUTH_HEADER" |
    jq -r '.processGroupFlow.id')
}

#########################################
# Position
#########################################

# Work out where to place a new process group on the canvas
get_next_position() {
  # New process groups go in the SAME ROW as the right-most existing group, one step to its right
  # (previously Y was always 300, which put them far below groups that sit elsewhere on the canvas).
  # Set POSITION_X / POSITION_Y to place new groups at a fixed spot instead.
  RIGHTMOST=$(api GET "$NIFI_URL/nifi-api/flow/process-groups/$ROOT_PG" \
    -H "$AUTH_HEADER" |
    jq -c '[.processGroupFlow.flow.processGroups[].position] | max_by(.x)
           | if . == null then empty else {x: (.x | floor), y: (.y | floor)} end')

  if [ -z "$RIGHTMOST" ]; then
    MAX_X="none"
    POS_X=0
    POS_Y=0
  else
    MAX_X=$(echo "$RIGHTMOST" | jq '.x')
    POS_X=$((MAX_X + POSITION_STEP))
    POS_Y=$(echo "$RIGHTMOST" | jq '.y')
  fi

  POS_X="${POSITION_X:-$POS_X}"
  POS_Y="${POSITION_Y:-$POS_Y}"

  echo "MAX_X=$MAX_X"
  echo "POS_X=$POS_X POS_Y=$POS_Y"
}

#########################################
# Registry client (NiFi -> NiFi Registry connection)
#########################################

# Find or create the NiFi Registry client in NiFi
ensure_registry_client() {
  log_section "Registry client"
  local client_url="${REGISTRY_CLIENT_URL:-$REGISTRY_URL}"
  client_url="${client_url%/}"

  if [ -n "$REG_CLIENT_ID" ]; then
    local code
    code=$(curl -k -s -o /dev/null -w '%{http_code}' \
      "$NIFI_URL/nifi-api/controller/registry-clients/$REG_CLIENT_ID" -H "$AUTH_HEADER")
    if [ "$code" = "200" ]; then
      log_info "Using registry client from REGISTRY_ID: $REG_CLIENT_ID"
      return 0
    fi
    log_warn "REGISTRY_ID $REG_CLIENT_ID not found in this NiFi (HTTP $code) - looking for / creating one"
    REG_CLIENT_ID=""
  fi

  CLIENTS=$(api GET "$NIFI_URL/nifi-api/controller/registry-clients" -H "$AUTH_HEADER")
  REG_CLIENT_ID=$(echo "$CLIENTS" | jq -r --arg url "$client_url" --arg name "$REGISTRY_CLIENT_NAME" '
    [ .registries[]
      | select(.component.type | endswith("NifiRegistryFlowRegistryClient"))
      | select(((.component.properties.url // "") | rtrimstr("/")) == $url or .component.name == $name)
      | .id ][0] // empty')

  if [ -n "$REG_CLIENT_ID" ]; then
    log_info "Found existing NiFi Registry client: $REG_CLIENT_ID"
  else
    log_info "No NiFi Registry client for $client_url - creating '$REGISTRY_CLIENT_NAME'"

    TYPE=$(api GET "$NIFI_URL/nifi-api/controller/registry-types" -H "$AUTH_HEADER" |
      jq -c '[.flowRegistryClientTypes[] | select(.type | endswith("NifiRegistryFlowRegistryClient"))][0] // empty')
    if [ -z "$TYPE" ]; then
      log_error "This NiFi has no NiFi Registry client type available"
      exit 1
    fi

    local ssl_id=""
    case "$client_url" in
      https://*)
        ssl_id="$REGISTRY_SSL_CONTEXT_SERVICE_ID"
        if [ -z "$ssl_id" ]; then
          ssl_id=$(api GET "$NIFI_URL/nifi-api/flow/controller/controller-services" -H "$AUTH_HEADER" |
            jq -r '[.controllerServices[] | select(.component.type | test("SSLContextService")) | .id][0] // empty')
        fi
        if [ -z "$ssl_id" ]; then
          log_error "Registry is https but NiFi has no controller-level SSL Context Service. Create one (Controller Settings > Management Controller Services) or set REGISTRY_SSL_CONTEXT_SERVICE_ID"
          exit 1
        fi
        ;;
    esac

    PAYLOAD=$(jq -n --argjson t "$TYPE" --arg name "$REGISTRY_CLIENT_NAME" --arg url "$client_url" --arg ssl "$ssl_id" '
      {revision: {version: 0},
       component: {name: $name, type: $t.type, bundle: $t.bundle,
                   properties: ({url: $url} + (if $ssl == "" then {} else {"ssl-context-service": $ssl} end))}}')

    REG_CLIENT_ID=$(api POST "$NIFI_URL/nifi-api/controller/registry-clients" \
      -H "$AUTH_HEADER" -H "Content-Type: application/json" -d "$PAYLOAD" | jq -r '.id')
    log_info "Created NiFi Registry client: $REG_CLIENT_ID -> $client_url"
  fi

  ERRORS=$(api GET "$NIFI_URL/nifi-api/controller/registry-clients/$REG_CLIENT_ID" -H "$AUTH_HEADER" |
    jq -r '(.component.validationErrors // []) | join("; ")')
  if [ -n "$ERRORS" ]; then
    log_error "Registry client $REG_CLIENT_ID is invalid: $ERRORS"
    exit 1
  fi
  log_info "Registry client ready: $REG_CLIENT_ID"
}

#########################################
# Registry
#########################################

# Find the Registry bucket by name, or create it
find_or_create_bucket() {
  if [ -n "$BUCKET_ID" ]; then
    log_info "Bucket ID (REGISTRY_BUCKET_ID): $BUCKET_ID"
    return 0
  fi
  if [ -z "$BUCKET_NAME" ]; then
    log_error "Set REGISTRY_BUCKET_ID or BUCKET_NAME"
    exit 1
  fi

  log_section "Resolving bucket: $BUCKET_NAME"
  BUCKET_ID=$(api GET "$REGISTRY_URL/nifi-registry-api/buckets" |
    jq -r --arg n "$BUCKET_NAME" '[.[] | select(.name==$n) | .identifier][0] // empty')

  if [ -z "$BUCKET_ID" ]; then
    log_info "Bucket not found - creating"
    BUCKET_ID=$(api POST "$REGISTRY_URL/nifi-registry-api/buckets" \
      -H "Content-Type: application/json" \
      -d "$(jq -n --arg n "$BUCKET_NAME" --arg d "$BUCKET_DESC" '{name:$n, description:$d}')" |
      jq -r '.identifier // empty')
  fi

  [ -n "$BUCKET_ID" ] && [ "$BUCKET_ID" != "null" ] || { log_error "Bucket resolve failed"; exit 1; }
  log_info "Bucket ID: $BUCKET_ID"
}

# Load the flows that are already in the bucket
cache_registry_flows() {
  REGISTRY_FLOW_META=$(api GET "$REGISTRY_URL/nifi-registry-api/buckets/$BUCKET_ID/flows")
}

#########################################
# PARAMS
#########################################

# Collect the PARAM_ settings into JSON
build_param_json() {
  PARAM_JSON=$(jq -nc 'env | with_entries(select(.key | startswith("PARAM_")) | .key |= ltrimstr("PARAM_"))')
  log_info "PARAM overrides: $(echo "$PARAM_JSON" | jq -r 'keys | if length == 0 then "(none)" else join(", ") end')"
}

# Write the PARAM_ values into the flow file before upload
inject_parameters() {
  TMP="${FLOW_FILE%.json}.params.json"

  jq --argjson params "$PARAM_JSON" '
  # exact name first, then ignoring -/_/. differences (PARAM_fragment_manager_url matches fragment-manager-url)
  def norm: gsub("[-._]"; "_");
  ($params | with_entries(.key |= norm)) as $pn
  | def val($n): ($params[$n] // $pn[$n | norm]);
  (.. | objects | select(has("parameters") and (.parameters | type) == "array") | .parameters) |=
  map(
    if (.parameter? | type) == "object" then
      # NiFi API shape: {parameter:{name,value,sensitive}}
      if ((.parameter.sensitive // false) | not) and val(.parameter.name) != null
      then .parameter.value = val(.parameter.name) else . end
    elif (.name? | type) == "string" then
      # flow-definition export shape: {name,value,sensitive}
      if ((.sensitive // false) | not) and val(.name) != null
      then .value = val(.name) else . end
    else . end
  )
  ' "$FLOW_FILE" > "$TMP"

  FLOW_FILE="$TMP"
}

#########################################
# Flow Prep
#########################################

# Copy the flow file and point Remote Process Groups at TARGET_RPG_URL
prepare_flow() {
  log_info "Prepare flow"
  TMP="/tmp/$(basename "$1")"

  jq --arg url "$TARGET_RPG_URL" '
  (.flowContents.remoteProcessGroups[]?.targetUris)=$url
  ' "$1" > "$TMP"

  FLOW_FILE="$TMP"
}

#########################################
# Hash
#########################################

# Hash of the flow file, used to detect changes
calculate_hash() {
  log_info "Calculate Hash"
  LOCAL_HASH=$(sha256sum "$ORIGINAL_FLOW" | cut -d' ' -f1)
}

#########################################
# Registry ops
#########################################

# Find this flow in the bucket (FLOW_ID)
lookup_registry_flow() {
  FLOW_ID=$(echo "$REGISTRY_FLOW_META" |
    jq -r --arg n "$FLOW_NAME" '[.[] | select(.name==$n) | .identifier][0] // empty')
}

# Hash stored with the flow in the Registry
get_registry_hash() {
  REG_HASH=$(echo "$REGISTRY_FLOW_META" |
    jq -r --arg id "$FLOW_ID" '[.[] | select(.identifier==$id) | (.description // "") | sub("flow-hash:";"")][0] // empty')
}

# Create the flow in the bucket
create_registry_flow() {

  log_info "Creating new registry flow"

  FLOW_ID=$(api POST "$REGISTRY_URL/nifi-registry-api/buckets/$BUCKET_ID/flows" \
    -H "Content-Type: application/json" \
    -d "$(jq -n --arg n "$FLOW_NAME" --arg d "flow-hash:$LOCAL_HASH" '{name:$n, description:$d}')" |
    jq -r '.identifier')

}

# Latest version number in the Registry (0 if none)
get_latest_version() {
  # 404 = the flow has no versions yet
  local out code
  out=$(curl -k -sS -w $'\n%{http_code}' \
    "$REGISTRY_URL/nifi-registry-api/buckets/$BUCKET_ID/flows/$FLOW_ID/versions/latest")
  code="${out##*$'\n'}"
  out="${out%$'\n'*}"

  if [ "$code" = "404" ]; then
    REG_VERSION=0
  elif [ "$code" -ge 400 ]; then
    log_error "GET versions/latest - HTTP $code: ${out:0:500}"
    return 1
  else
    REG_VERSION=$(to_int "$(echo "$out" | jq '.snapshotMetadata.version')" 0)
  fi

  NEXT_VERSION=$((REG_VERSION+1))
}

# Upload the flow as a new Registry version
upload_registry_version() {
  # Timestamp/author/comments are set here: the exported file still carries the dev export's timestamp,
  # and the Registry keeps whatever it is sent (all versions showed the same old date).
  local NOW_MS COMMENT
  NOW_MS=$(( $(date +%s) * 1000 ))
  COMMENT="Deployed by flow-deployer from $(basename "$ORIGINAL_FLOW") | hash:${LOCAL_HASH:0:12}"
  [ -n "${GIT_COMMIT:-}" ] && COMMENT="$COMMENT | git:$GIT_COMMIT"

  PAYLOAD=$(jq \
    --arg bucket "$BUCKET_ID" \
    --arg flow "$FLOW_ID" \
    --argjson version "$NEXT_VERSION" \
    --argjson ts "$NOW_MS" \
    --arg author "$DEPLOY_AUTHOR" \
    --arg comments "$COMMENT" \
    '.snapshotMetadata.bucketIdentifier=$bucket |
     .snapshotMetadata.flowIdentifier=$flow |
     .snapshotMetadata.version=$version |
     .snapshotMetadata.timestamp=$ts |
     .snapshotMetadata.author=$author |
     .snapshotMetadata.comments=$comments' "$FLOW_FILE")

  RESPONSE=$(api POST "$REGISTRY_URL/nifi-registry-api/buckets/$BUCKET_ID/flows/$FLOW_ID/versions" \
    -H "Content-Type: application/json" \
    -d "$PAYLOAD")
}

# Store the new hash on the Registry flow
update_registry_hash() {
  api PUT "$REGISTRY_URL/nifi-registry-api/buckets/$BUCKET_ID/flows/$FLOW_ID" \
    -H "Content-Type: application/json" \
    -d "$(jq -n --arg id "$FLOW_ID" --arg n "$FLOW_NAME" --arg d "flow-hash:$LOCAL_HASH" \
          '{identifier:$id, name:$n, description:$d}')" > /dev/null
}

#########################################
# PG
#########################################

# Find the process group with this flow name in NiFi
find_pg() {
  PG_ID=$(api GET "$NIFI_URL/nifi-api/flow/process-groups/$ROOT_PG" \
    -H "$AUTH_HEADER" |
    jq -r --arg n "$FLOW_NAME" '[.processGroupFlow.flow.processGroups[]
    | select(.component.name==$n) | .component.id][0] // empty')
}

#########################################
# Version control state of an existing process group
#########################################

# Check the process group can be upgraded (not changed in NiFi, same flow)
check_pg_version_control() {
  local VCI STATE PG_FLOW PG_BUCKET
  VCI=$(api GET "$NIFI_URL/nifi-api/versions/process-groups/$PG_ID" -H "$AUTH_HEADER" |
    jq -c '.versionControlInformation // empty')

  if [ -z "$VCI" ]; then
    log_error "Process group '$FLOW_NAME' ($PG_ID) exists but is NOT under version control."
    log_error "Fix: in NiFi, delete or rename that process group (or put it under version control in bucket '${BUCKET_NAME:-$BUCKET_ID}'), then re-run."
    exit 1
  fi

  STATE=$(echo "$VCI" | jq -r '.state // "UNKNOWN"')
  PG_VERSION=$(to_int "$(echo "$VCI" | jq -r '.version // 0')" 0)
  PG_FLOW=$(echo "$VCI" | jq -r '.flowId // empty')
  PG_BUCKET=$(echo "$VCI" | jq -r '.bucketId // empty')
  log_info "Process group : version $PG_VERSION, state $STATE"

  if [ "$PG_BUCKET" != "$BUCKET_ID" ] || { [ -n "$FLOW_ID" ] && [ "$PG_FLOW" != "$FLOW_ID" ]; }; then
    log_error "Process group '$FLOW_NAME' ($PG_ID) tracks a different Registry flow:"
    log_error "  process group: bucket $PG_BUCKET, flow $PG_FLOW"
    log_error "  this deploy  : bucket $BUCKET_ID, flow ${FLOW_ID:-<new>}"
    log_error "Fix: point BUCKET_NAME/REGISTRY_BUCKET_ID at the bucket that group uses, or in NiFi stop version control on / delete that group, then re-run."
    exit 1
  fi

  case "$STATE" in
    LOCALLY_MODIFIED|LOCALLY_MODIFIED_AND_STALE)
      log_warn "Process group '$FLOW_NAME' has local changes made in NiFi since its last version:"
      api GET "$NIFI_URL/nifi-api/process-groups/$PG_ID/local-modifications" -H "$AUTH_HEADER" |
        jq -r '.componentDifferences[]? | "  - \(.componentType // "component") \(.componentName // .componentId): \([.differences[]?.description] | join("; "))"' |
        head -40 >&2 || true
      if [ "$REVERT_LOCAL_CHANGES" = "true" ]; then
        revert_local_changes "$VCI"
      else
        log_error "NiFi will not change the version of a locally modified process group (HTTP 409). Nothing was uploaded."
        log_error "Fix: revert the changes in NiFi (right-click the group > Version > Revert local changes),"
        log_error "     or commit them to the Registry and export the flow into Git, or set REVERT_LOCAL_CHANGES=true."
        exit 1
      fi
      ;;
    SYNC_FAILURE)
      log_warn "NiFi reports SYNC_FAILURE for this group (it could not reach the Registry); trying anyway" ;;
  esac
}

# Undo changes made in the NiFi UI to the process group
revert_local_changes() {
  local VCI="$1" REVISION PAYLOAD REQUEST_ID STATUS COMPLETE FAILURE
  log_info "REVERT_LOCAL_CHANGES=true - reverting local changes of $FLOW_NAME"
  REVISION=$(api GET "$NIFI_URL/nifi-api/process-groups/$PG_ID" -H "$AUTH_HEADER" | jq -r '.revision.version')
  PAYLOAD=$(jq -n --argjson rev "$REVISION" --argjson vci "$VCI" \
    '{processGroupRevision:{version:$rev}, versionControlInformation:$vci}')
  REQUEST_ID=$(api POST "$NIFI_URL/nifi-api/versions/revert-requests/process-groups/$PG_ID" \
    -H "$AUTH_HEADER" -H "Content-Type: application/json" -d "$PAYLOAD" | jq -r '.request.requestId')
  while true; do
    STATUS=$(api GET "$NIFI_URL/nifi-api/versions/revert-requests/$REQUEST_ID" -H "$AUTH_HEADER")
    COMPLETE=$(echo "$STATUS" | jq -r '.request.complete')
    FAILURE=$(echo "$STATUS" | jq -r '.request.failureReason // empty')
    if [ "$COMPLETE" = "true" ]; then
      api DELETE "$NIFI_URL/nifi-api/versions/revert-requests/$REQUEST_ID" -H "$AUTH_HEADER" > /dev/null || true
      if [ -n "$FAILURE" ]; then
        log_error "Reverting local changes failed: $FAILURE"
        exit 1
      fi
      log_info "Local changes reverted"
      return 0
    fi
    log_info "Waiting for revert..."
    sleep "$POLL_SECONDS"
  done
}

#########################################
# Import
#########################################

# Create the process group from the Registry version
import_flow() {

  DEPLOY_TIME=$(date +"%Y-%m-%d %H:%M:%S")
  COMMENTS="version:$NEXT_VERSION | hash:$LOCAL_HASH | deployed:$DEPLOY_TIME"

  echo "COMMENTS $COMMENTS"

  PAYLOAD=$(jq -n \
    --arg name "$FLOW_NAME" \
    --arg comments "$COMMENTS" \
    --arg registry "$REG_CLIENT_ID" \
    --arg bucket "$BUCKET_ID" \
    --arg flow "$FLOW_ID" \
    --argjson version "$NEXT_VERSION" \
    --argjson x "$POS_X" \
    --argjson y "$POS_Y" \
    '
    {
    revision:{version:0},
    component:{
     name:$name,
     comments:$comments,
     position:{x:$x,y:$y},
     versionControlInformation:{
      registryId:$registry,
      bucketId:$bucket,
      flowId:$flow,
      version:$version
     }
    }
    }')

  RESPONSE=$(api POST "$NIFI_URL/nifi-api/process-groups/root/process-groups" \
    -H "$AUTH_HEADER" \
    -H "Content-Type: application/json" \
    -d "$PAYLOAD")

  POS_X=$((POS_X + POSITION_STEP))
}

#########################################
# Update version
#########################################

# Move the existing process group to the new version
update_flow_version() {

  REVISION=$(api GET "$NIFI_URL/nifi-api/process-groups/$PG_ID" \
    -H "$AUTH_HEADER" | jq -r '.revision.version')

  PAYLOAD=$(jq -n \
    --argjson rev "$REVISION" \
    --arg reg "$REG_CLIENT_ID" \
    --arg bucket "$BUCKET_ID" \
    --arg flow "$FLOW_ID" \
    --arg pgId "$PG_ID" \
    --argjson version "$NEXT_VERSION" \
    '
    {
    processGroupRevision:{version:$rev},
    versionControlInformation:{
     registryId:$reg,
     bucketId:$bucket,
     groupId:$pgId,
     flowId:$flow,
     version:$version
    }
    }')

  RESPONSE=$(api POST "$NIFI_URL/nifi-api/versions/update-requests/process-groups/$PG_ID" \
    -H "$AUTH_HEADER" \
    -H "Content-Type: application/json" \
    -d "$PAYLOAD")

  REQUEST_ID=$(echo "$RESPONSE" | jq -r '.request.requestId')

  log_info "Version update request id: $REQUEST_ID"

  while true
  do
    STATUS_RESPONSE=$(api GET "$NIFI_URL/nifi-api/versions/update-requests/$REQUEST_ID" \
      -H "$AUTH_HEADER")

    COMPLETE=$(echo "$STATUS_RESPONSE" | jq -r '.request.complete')
    FAILURE=$(echo "$STATUS_RESPONSE" | jq -r '.request.failureReason // empty')

    if [ "$COMPLETE" = "true" ]; then
      api DELETE "$NIFI_URL/nifi-api/versions/update-requests/$REQUEST_ID" -H "$AUTH_HEADER" > /dev/null || true
      if [ -n "$FAILURE" ]; then
        log_error "Flow version update failed: $FAILURE"
        exit 1
      fi

      log_info "Flow version update completed successfully"
      break
    fi

    log_info "Waiting for flow version update..."
    sleep "$POLL_SECONDS"
  done
}

#########################################
# Update comments (not called — kept for reference)
#########################################

# Set the process group comments (not used)
update_pg_comments() {

  DEPLOY_TIME=$(date +"%Y-%m-%d %H:%M:%S")
  COMMENTS="version:$NEXT_VERSION | hash:$LOCAL_HASH | deployed:$DEPLOY_TIME"

  REVISION=$(api GET "$NIFI_URL/nifi-api/process-groups/$PG_ID" \
    -H "$AUTH_HEADER" | jq -r '.revision.version')

  PAYLOAD=$(jq -n \
    --argjson rev "$REVISION" \
    --arg id "$PG_ID" \
    --arg name "$FLOW_NAME" \
    --arg comments "$COMMENTS" \
    '{ revision:{ version:$rev }, component:{ id:$id, name:$name, comments:$comments } }')

  RESPONSE=$(api PUT "$NIFI_URL/nifi-api/process-groups/$PG_ID" \
    -H "$AUTH_HEADER" \
    -H "Content-Type: application/json" \
    -d "$PAYLOAD")
}

#########################################
# Remote Process Group refresh / port check
#########################################

# RPG ids inside this process group (also inside child groups)
list_rpg_ids() {
  api GET "$NIFI_URL/nifi-api/flow/process-groups/$PG_ID/status?recursive=true" -H "$AUTH_HEADER" |
    jq -r '[.. | objects | .remoteProcessGroupStatusSnapshots? // empty | .[]
            | (.remoteProcessGroupStatusSnapshot.id // .id) | select(type == "string")] | unique | .[]'
}

# When NiFi last refreshed one RPG from the remote NiFi ("" if never)
rpg_refreshed_at() {
  api GET "$NIFI_URL/nifi-api/remote-process-groups/$1" -H "$AUTH_HEADER" | jq -r '.component.flowRefreshed // ""'
}

# Remember each RPG's last refresh time before the deployment changes the flow
remember_rpg_refresh() {
  local id
  RPG_REFRESH_BEFORE="{}"
  [ -n "${PG_ID:-}" ] || return 0
  for id in $(list_rpg_ids 2>/dev/null || true); do
    RPG_REFRESH_BEFORE=$(jq -c --arg id "$id" --arg t "$(rpg_refreshed_at "$id" 2>/dev/null || true)" \
      '. + {($id): $t}' <<< "$RPG_REFRESH_BEFORE")
  done
}

# Wait until NiFi has refreshed every RPG of this flow from the remote NiFi after the deployment
# (that refresh is what points the RPG ports at the right remote ports)
wait_for_rpg_refresh() {
  local ids id t before pending waited=0 step
  step=$(( POLL_SECONDS > 0 ? POLL_SECONDS : 1 ))
  ids=$(list_rpg_ids)
  log_info "Waiting for NiFi to refresh $(echo "$ids" | grep -c . || true) RPG(s) from $TARGET_RPG_URL before starting transmission"
  while true; do
    pending=0
    for id in $ids; do
      t=$(rpg_refreshed_at "$id" 2>/dev/null || true)
      before=$(jq -r --arg id "$id" '.[$id] // ""' <<< "$RPG_REFRESH_BEFORE")
      if [ -z "$t" ] || [ "$t" = "$before" ]; then pending=$((pending + 1)); fi
    done
    if [ "$pending" -eq 0 ]; then
      log_info "RPGs refreshed from the remote NiFi (after ${waited}s)"
      return 0
    fi
    if [ "$waited" -ge "$RPG_REFRESH_WAIT_SECONDS" ]; then
      log_warn "$pending RPG(s) not refreshed after ${RPG_REFRESH_WAIT_SECONDS}s - starting transmission anyway (check the RPG in NiFi)"
      return 0
    fi
    log_info "Still waiting for $pending RPG(s) to refresh... (${waited}s/${RPG_REFRESH_WAIT_SECONDS}s)"
    sleep "$POLL_SECONDS"
    waited=$((waited + step))
  done
}

# Log every RPG port of this flow (exists on the remote NiFi, transmitting) and warn about the ones that won't send
check_rpg_ports() {
  local id rpg bad=0
  for id in $(list_rpg_ids); do
    rpg=$(api GET "$NIFI_URL/nifi-api/remote-process-groups/$id" -H "$AUTH_HEADER")
    log_info "RPG $(echo "$rpg" | jq -r '.component.name // .component.targetUris') -> $(echo "$rpg" | jq -r '.component.targetUris // ""'): transmitting=$(echo "$rpg" | jq -r '.component.transmitting // false')"
    while IFS= read -r line; do
      [ -n "$line" ] && log_info "    $line"
    done <<< "$(echo "$rpg" | jq -r '[.component.contents.inputPorts[]?, .component.contents.outputPorts[]?]
                                     | map(select(.connected == true))[]
                                     | "port \(.name): exists=\(.exists) transmitting=\(.transmitting)"')"
    if echo "$rpg" | jq -e '(.component.transmitting // false) == false
          or ([.component.contents.inputPorts[]?, .component.contents.outputPorts[]?]
              | map(select(.connected == true and (.exists == false or .transmitting != true))) | length > 0)' > /dev/null; then
      bad=$((bad + 1))
    fi
  done
  if [ "$bad" -gt 0 ]; then
    log_warn "$bad RPG(s) of $FLOW_NAME are not fully transmitting - check them in NiFi (bulletins on the RPG)"
  else
    log_info "All RPG ports of $FLOW_NAME are transmitting"
  fi
}

#########################################
# Remote Process Group transmission
#########################################

# Turn on transmission for every Remote Process Group in the flow (starting the group doesn't do it)
enable_rpg_transmission() {
  local RPG_COUNT PAYLOAD ERR waited=0 step="${RPG_RETRY_SECONDS:-10}"
  if [ "$START_FLOW" != "true" ] || [ "$ENABLE_RPG_TRANSMISSION" != "true" ]; then
    log_info "RPG transmission not changed (START_FLOW=$START_FLOW, ENABLE_RPG_TRANSMISSION=$ENABLE_RPG_TRANSMISSION)"
    return 0
  fi

  RPG_COUNT=$(jq '[.. | objects | .remoteProcessGroups? // empty | .[]] | length' "$FLOW_FILE")
  RPG_COUNT=$(to_int "$RPG_COUNT" 0)
  if [ "$RPG_COUNT" -eq 0 ]; then
    log_info "$FLOW_NAME has no Remote Process Groups - nothing to enable"
    return 0
  fi

  # After a deployment: wait for NiFi to refresh the RPGs from the remote NiFi, then stop transmission so the
  # start below uses the refreshed (correct) remote ports
  if [ "${RPG_JUST_DEPLOYED:-false}" = "true" ]; then
    wait_for_rpg_refresh
    log_info "Stopping RPG transmission before starting it with the refreshed remote ports"
    api PUT "$NIFI_URL/nifi-api/remote-process-groups/process-group/$PG_ID/run-status" \
      -H "$AUTH_HEADER" -H "Content-Type: application/json" \
      -d '{"revision":{"version":0},"state":"STOPPED","disconnectedNodeAcknowledged":false}' > /dev/null 2>&1 || true
    sleep "$POLL_SECONDS"
  fi

  log_info "Enabling transmission on $RPG_COUNT Remote Process Group(s) -> $TARGET_RPG_URL"
  PAYLOAD='{"revision":{"version":0},"state":"TRANSMITTING","disconnectedNodeAcknowledged":false}'

  # A new RPG first has to fetch the remote NiFi's ports, so the first attempts can be refused: retry for a while
  while true; do
    if ERR=$(api PUT "$NIFI_URL/nifi-api/remote-process-groups/process-group/$PG_ID/run-status" \
         -H "$AUTH_HEADER" -H "Content-Type: application/json" -d "$PAYLOAD" 2>&1 >/dev/null); then
      log_info "Remote Process Groups are transmitting"
      return 0
    fi
    if [ "$waited" -ge "$RPG_WAIT_SECONDS" ]; then
      log_warn "Could not enable RPG transmission after ${RPG_WAIT_SECONDS}s - the flow is deployed, but check its RPGs in NiFi."
      log_warn "Usual causes: remote NiFi ($TARGET_RPG_URL) not reachable from this NiFi, or this NiFi not allowed"
      log_warn "to send to it (site-to-site policies / certificates). Last error: ${ERR//\[ERROR\] /}"
      return 0
    fi
    sleep "$step"
    waited=$((waited + (step > 0 ? step : 1)))
    log_info "RPG not ready yet - retrying (${waited}s/${RPG_WAIT_SECONDS}s)"
  done
}

#########################################
# Start / Stop PG
#########################################

# Stop the process group and wait until nothing in it is still running
stop_pg_and_wait() {
  local threads waited=0 step
  step=$(( POLL_SECONDS > 0 ? POLL_SECONDS : 1 ))

  log_info "Stopping $FLOW_NAME before starting it again"
  api PUT "$NIFI_URL/nifi-api/flow/process-groups/$PG_ID" \
    -H "$AUTH_HEADER" \
    -H "Content-Type: application/json" \
    -d "$(jq -n --arg id "$PG_ID" '{id:$id,state:"STOPPED"}')" > /dev/null

  # Processors finish the work they are doing before they stop; starting before that is refused by NiFi
  while true; do
    threads=$(to_int "$(api GET "$NIFI_URL/nifi-api/flow/process-groups/$PG_ID/status" -H "$AUTH_HEADER" |
      jq '.processGroupStatus.aggregateSnapshot.activeThreadCount // 0')" 0)
    if [ "$threads" -eq 0 ]; then
      log_info "$FLOW_NAME stopped (no work running, waited ${waited}s)"
      return 0
    fi
    if [ "$waited" -ge "$FLOW_STOP_WAIT_SECONDS" ]; then
      log_warn "$FLOW_NAME still has $threads active thread(s) after ${FLOW_STOP_WAIT_SECONDS}s - starting it anyway"
      return 0
    fi
    log_info "Waiting for $threads active thread(s) to finish..."
    sleep "$POLL_SECONDS"
    waited=$((waited + step))
  done
}

# Restart the flow (stop, wait, start) - done last, after RPG transmission is on
restart_flow() {
  if [ "$START_FLOW" != "true" ]; then
    log_info "Restart of $FLOW_NAME skipped (START_FLOW=false)"
    return 0
  fi
  if [ "$RESTART_FLOW" != "true" ]; then
    log_info "Restart of $FLOW_NAME skipped (RESTART_FLOW=false)"
    return 0
  fi
  log_info "Restarting $FLOW_NAME (stop -> wait -> start)"
  stop_pg_and_wait
  control_pg_state
  log_info "Restart of $FLOW_NAME done"
}

# Start or stop the process group
control_pg_state() {

  if [ "$START_FLOW" = "true" ]; then
    STATE="RUNNING"
  else
    STATE="STOPPED"
  fi

  log_info "Setting process group state: $STATE"

  PAYLOAD=$(jq -n \
    --arg id "$PG_ID" \
    --arg state "$STATE" \
    '{id:$id,state:$state}')

  # NiFi refuses (HTTP 409) to start a processor that is still finishing work from a stop or a version change:
  # keep trying for up to FLOW_STOP_WAIT_SECONDS before giving up
  local waited=0 step ERR
  step=$(( POLL_SECONDS > 0 ? POLL_SECONDS : 1 ))
  while true; do
    if ERR=$(api PUT "$NIFI_URL/nifi-api/flow/process-groups/$PG_ID" \
        -H "$AUTH_HEADER" \
        -H "Content-Type: application/json" \
        -d "$PAYLOAD" 2>&1 >/dev/null); then
      if [ "$waited" -gt 0 ]; then
        log_info "$FLOW_NAME is now $STATE (after ${waited}s of retries)"
      else
        log_info "$FLOW_NAME is now $STATE"
      fi
      return 0
    fi
    if [ "$STATE" != "RUNNING" ] || ! echo "$ERR" | grep -q "HTTP 409" || [ "$waited" -ge "$FLOW_STOP_WAIT_SECONDS" ]; then
      echo "$ERR" >&2
      log_error "Could not set $FLOW_NAME to $STATE (tried for ${waited}s)"
      exit 1
    fi
    log_info "$FLOW_NAME is still finishing work - start retried in ${POLL_SECONDS}s"
    sleep "$POLL_SECONDS"
    waited=$((waited + step))
  done
}

#########################################
# Parameter contexts
#########################################

# Apply changed PARAM_ values to the flow's parameter context
update_parameter_contexts() {

  if [ "$PARAM_JSON" = "{}" ]; then
    log_info "No PARAM_ overrides - parameter context unchanged"
    return 0
  fi

  PC_ID=$(api GET "$NIFI_URL/nifi-api/process-groups/$PG_ID" \
    -H "$AUTH_HEADER" | jq -r '.component.parameterContext.id // empty')

  if [ -z "$PC_ID" ]; then
    log_info "$FLOW_NAME has no parameter context - skipping"
    return 0
  fi

  CURRENT=$(api GET "$NIFI_URL/nifi-api/parameter-contexts/$PC_ID" \
    -H "$AUTH_HEADER")

  CHANGES=$(echo "$CURRENT" | jq -c --argjson p "$PARAM_JSON" '
    def norm: gsub("[-._]"; "_");
    ($p | with_entries(.key |= norm)) as $pn
    | [ .component.parameters[]?.parameter
        | select((.sensitive // false) | not)
        | (($p[.name] // $pn[.name | norm])) as $v
        | select($v != null and .value != $v)
        | {parameter: {name: .name, value: $v, sensitive: false}} ]')

  if [ "$CHANGES" = "[]" ]; then
    log_info "Parameter context $(echo "$CURRENT" | jq -r '.component.name') already up to date"
    return 0
  fi

  log_info "Updating parameters: $(echo "$CHANGES" | jq -r '[.[].parameter.name] | join(", ")')"

  PAYLOAD=$(echo "$CURRENT" | jq -c --argjson changes "$CHANGES" \
    '{id: .id, revision: .revision, component: {id: .id, parameters: $changes}}')

  REQ=$(api POST "$NIFI_URL/nifi-api/parameter-contexts/$PC_ID/update-requests" \
    -H "$AUTH_HEADER" \
    -H "Content-Type: application/json" \
    -d "$PAYLOAD")
  REQ_ID=$(echo "$REQ" | jq -r '.request.requestId')

  for i in $(seq 1 120); do
    ST=$(api GET "$NIFI_URL/nifi-api/parameter-contexts/$PC_ID/update-requests/$REQ_ID" \
      -H "$AUTH_HEADER")
    if [ "$(echo "$ST" | jq -r '.request.complete')" = "true" ]; then
      FAILURE=$(echo "$ST" | jq -r '.request.failureReason // empty')
      api DELETE "$NIFI_URL/nifi-api/parameter-contexts/$PC_ID/update-requests/$REQ_ID" \
        -H "$AUTH_HEADER" > /dev/null || true
      if [ -n "$FAILURE" ]; then
        log_error "Parameter context update failed: $FAILURE"
        return 1
      fi
      log_info "Parameter context updated"
      return 0
    fi
    log_info "Waiting for parameter context update... ($i)"
    sleep "$POLL_SECONDS"
  done

  log_error "Timed out waiting for parameter context update"
  return 1
}

#########################################
# Enable controller services
#########################################
# Enable the controller services and wait until they are enabled
enable_controller_services() {
  log_info "Enabling controller services for $FLOW_NAME..."

  SERVICES=$(api GET "$NIFI_URL/nifi-api/flow/process-groups/$PG_ID/controller-services" \
    -H "$AUTH_HEADER")

  RAW_COUNT=$(echo "$SERVICES" | jq '.controllerServices | length')
  SERVICE_COUNT=$(to_int "$RAW_COUNT" 0)
  log_info "Found $SERVICE_COUNT controller service(s)"

  if [ "$SERVICE_COUNT" = "0" ]; then
    log_info "No controller services to enable - skipping"
    return 0
  fi

  # Bulk enable all services in PG
  PAYLOAD=$(jq -n \
    --arg id "$PG_ID" \
    '{
      id: $id,
      state: "ENABLED",
      disconnectedNodeAcknowledged: false
    }')

  api PUT "$NIFI_URL/nifi-api/flow/process-groups/$PG_ID/controller-services" \
    -H "$AUTH_HEADER" \
    -H "Content-Type: application/json" \
    -d "$PAYLOAD" > /dev/null

  log_info "Enable request sent - polling..."

  for i in $(seq 1 30); do
    CURRENT=$(api GET "$NIFI_URL/nifi-api/flow/process-groups/$PG_ID/controller-services" \
      -H "$AUTH_HEADER")

    TOTAL=$(to_int "$(echo "$CURRENT"    | jq '.controllerServices | length')" 0)
    ENABLED=$(to_int "$(echo "$CURRENT"  | jq '[.controllerServices[] | select(.component.state == "ENABLED")]  | length')" 0)
    DISABLED=$(to_int "$(echo "$CURRENT" | jq '[.controllerServices[] | select(.component.state == "DISABLED")] | length')" 0)
    ENABLING=$(to_int "$(echo "$CURRENT" | jq '[.controllerServices[] | select(.component.state == "ENABLING")] | length')" 0)

    log_info "Poll $i/30: enabled=$ENABLED enabling=$ENABLING disabled=$DISABLED total=$TOTAL"

    if [ "$ENABLED" = "$TOTAL" ]; then
      log_info "All controller services enabled"
      return 0
    fi

    # Stuck - nothing is enabling but some still disabled after 3 polls
    if [ "$ENABLING" = "0" ] && [ "$DISABLED" != "0" ] && [ "$i" -gt 3 ]; then
      log_warn "Some services stuck in DISABLED - listing:"
      echo "$CURRENT" | jq -r \
        '.controllerServices[] | select(.component.state == "DISABLED") | "  - " + .component.name'
      log_warn "Check NiFi bulletin board for errors"
      return 1
    fi

    sleep 3
  done

  log_warn "Timed out waiting for controller services to enable"
  return 1
}

#########################################
# Flow files
#########################################

# Stop before deploying anything if two files contain the same flow name: they would overwrite each other
# in the Registry and in NiFi, and a new version would be uploaded on every run
check_duplicate_flow_names() {
  local f DUPS
  log_info "Flow files in $FLOWS_DIR:"
  for f in "$FLOWS_DIR"/*.json; do
    [ -e "$f" ] || continue
    log_info "  $(basename "$f") -> $(jq -r '.flowContents.name // .header.flowName // "?"' "$f")"
  done
  DUPS=$(for f in "$FLOWS_DIR"/*.json; do
           [ -e "$f" ] || continue
           jq -r --arg file "$(basename "$f")" '[(.flowContents.name // .header.flowName // "?"), $file] | @tsv' "$f"
         done | awk -F'\t' '{ files[$1] = files[$1] (files[$1] ? ", " : "") $2; n[$1]++ }
                            END { for (k in n) if (n[k] > 1) print k ": " files[k] }')
  if [ -n "$DUPS" ]; then
    log_error "These files contain the SAME flow name, so they would overwrite each other (new version every run):"
    while IFS= read -r line; do log_error "  $line"; done <<< "$DUPS"
    log_error "Fix: keep one file per flow, or re-export the wrong one from its own process group. Nothing was deployed."
    exit 1
  fi
}

#########################################
# Main
#########################################

log_section "NiFi Deployment Started"
log_info "NIFI_URL   : $NIFI_URL"
log_info "REGISTRY   : $REGISTRY_URL"
log_info "BUCKET     : ${BUCKET_ID:-$BUCKET_NAME}"
log_info "START_FLOW : $START_FLOW"

SKIPPED_FLOWS=0
DEPLOYED_FLOWS=0
TOTAL_FLOWS=0


wait_for_nifi
authenticate
ensure_registry_client
find_or_create_bucket
get_root_pg
get_next_position
cache_registry_flows
build_param_json

check_duplicate_flow_names

for ORIGINAL_FLOW in "$FLOWS_DIR"/*.json; do

  [ -e "$ORIGINAL_FLOW" ] || continue

  FLOW_NAME=$(jq -r '.flowContents.name // .header.flowName' "$ORIGINAL_FLOW")
  CURRENT_FLOW="$FLOW_NAME"
  RPG_JUST_DEPLOYED=false

  TOTAL_FLOWS=$(( TOTAL_FLOWS + 1 ))

  log_section "Processing $FLOW_NAME ($(basename "$ORIGINAL_FLOW"))"

  prepare_flow "$ORIGINAL_FLOW"
  inject_parameters
  calculate_hash
  lookup_registry_flow
  get_registry_hash
  find_pg

  log_info "Local hash    : $LOCAL_HASH"
  log_info "Registry hash : $REG_HASH"

  PG_VERSION=0
  if [ -n "$PG_ID" ]; then
    check_pg_version_control            # fails here, before uploading, if NiFi would refuse the upgrade
  fi

  if [ -n "$FLOW_ID" ]; then
    get_latest_version                  # REG_VERSION
  else
    REG_VERSION=0
  fi

  if [ "$LOCAL_HASH" = "$REG_HASH" ] && [ "$REG_VERSION" -gt 0 ]; then
    if [ -n "$PG_ID" ] && [ "$PG_VERSION" -eq "$REG_VERSION" ]; then
      log_info "No changes detected - skipping new version of $FLOW_NAME"
      update_parameter_contexts          # PARAM_ changes still applied without a new version
      enable_rpg_transmission            # also fixes RPGs left off by an earlier deployment
      SKIPPED_FLOWS=$(( SKIPPED_FLOWS + 1 ))
      continue
    fi
    # Registry already has this file, but NiFi is not on it (e.g. an earlier run failed after uploading)
    log_info "Registry already has this flow as version $REG_VERSION - deploying it without a new upload"
    NEXT_VERSION=$REG_VERSION
  else
    if [ -z "$FLOW_ID" ]; then
      create_registry_flow
      REG_VERSION=0
    fi
    NEXT_VERSION=$((REG_VERSION + 1))
    log_info "Uploading version $NEXT_VERSION to the Registry"
    upload_registry_version
    update_registry_hash
  fi

  remember_rpg_refresh               # RPG refresh times before this deployment changes them
  RPG_JUST_DEPLOYED=true

  if [ -z "$PG_ID" ]; then
    import_flow
    find_pg
  else
    log_info "Updating process group from version $PG_VERSION to $NEXT_VERSION"
    update_flow_version
    # update_pg_comments
  fi

  enable_controller_services
  update_parameter_contexts
  log_info "Step 1/3: start $FLOW_NAME"
  control_pg_state
  log_info "Step 2/3: RPG transmission for $FLOW_NAME"
  enable_rpg_transmission
  log_info "Step 3/3: restart $FLOW_NAME"
  restart_flow
  if [ "$START_FLOW" = "true" ] && [ "$ENABLE_RPG_TRANSMISSION" = "true" ] && \
     [ "$(jq '[.. | objects | .remoteProcessGroups? // empty | .[]] | length' "$FLOW_FILE")" != "0" ]; then
    log_info "Check: RPG ports of $FLOW_NAME"
    check_rpg_ports
  fi

  DEPLOYED_FLOWS=$(( DEPLOYED_FLOWS + 1 ))

  log_info "Done: $FLOW_NAME"

done

CURRENT_FLOW=""

# Summary
#########################################

log_section "Deployment Summary"
log_info "Total    : $TOTAL_FLOWS"
log_info "Deployed : $DEPLOYED_FLOWS"
log_info "Skipped  : $SKIPPED_FLOWS"


log_section "All flows deployed"
