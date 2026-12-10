#!/usr/bin/env bash
set -euo pipefail

# Better Stack GCP Integration Setup
#
# Sets up metrics access and (optionally) log forwarding for a GCP project or whole organization.
#
# Org mode (--org-id provided): org-level IAM roles + org-level log sink (all projects)
# Project mode (no --org-id):   project-level IAM roles + project-level log sink
#
# Logs go through a Pub/Sub topic to one log forwarder (Vector on a Cloud Run worker pool) per forwarder project,
# which serves every source set up with it. --forwarder-project puts the topic and the forwarder in a central project.
#
# Run with --help for usage information.

# --- Defaults ---
REGION=""
BATCH_COUNT="100"
VECTOR_IMAGE="timberio/vector:0.63.0-debian"
# Worker pools can't mount secrets as files, so the config arrives gzipped and base64-encoded in
# $BETTERSTACK_VECTOR_CONFIG and is written out first. Compressed, the config of hundreds of sources fits the
# 32 KB limit of an environment variable.
# shellcheck disable=SC2016
VECTOR_START='printf "%s" "$BETTERSTACK_VECTOR_CONFIG" | base64 -d | gunzip > /tmp/vector.json && exec vector --config /tmp/vector.json'
FORWARDER_NAME="betterstack-logs-forwarder"
CONFIG_SECRET="betterstack-logs-forwarder-config"
BETTERSTACK_SA="gcp-integration@better-stack.iam.gserviceaccount.com"
ORG_ID=""
FORWARDER_PROJECT=""
TEARDOWN=false
SKIP_LOG_FORWARDING=false

# --- Supported regions (Cloud Run) ---
REGIONS=(
  asia-east1 asia-east2 asia-northeast1 asia-northeast2 asia-northeast3
  asia-south1 asia-south2 asia-southeast1 asia-southeast2
  australia-southeast1 australia-southeast2
  europe-central2 europe-north1 europe-southwest1
  europe-west1 europe-west2 europe-west3 europe-west4 europe-west6
  europe-west8 europe-west9 europe-west10 europe-west12
  me-central1 me-west1
  northamerica-northeast1 northamerica-northeast2
  southamerica-east1 southamerica-west1
  us-central1 us-east1 us-east4 us-east5 us-south1
  us-west1 us-west2 us-west3 us-west4
)

print_usage() {
  cat <<EOF
Better Stack GCP Integration Setup

Usage:
  $(basename "$0") --project=<id> --region=<region> --source-token=<token> --ingesting-host=<host> [options]
  $(basename "$0") --teardown --project=<id> --region=<region> --ingesting-host=<host> [--org-id=<id>] [--forwarder-project=<id>]
  $(basename "$0") --help

Required:
  --project=<id>             GCP project ID
  --region=<region>          Region for the log forwarder (run without to see supported values)
  --source-token=<token>     Better Stack source token
  --ingesting-host=<host>    Better Stack ingesting host

Optional:
  --org-id=<id>              Configure at organization level (covers all current and future projects)
  --forwarder-project=<id>   Project for the Pub/Sub topic and the log forwarder (default: --project). Use one
                             central project to forward the logs of many projects with a single forwarder.
  --betterstack-sa=<email>   Better Stack service account (default: ${BETTERSTACK_SA})
  --batch-count=<n>          Log entries per request to Better Stack (default: ${BATCH_COUNT})
  --skip-log-forwarding      Skip Pub/Sub, log sink, and log forwarder setup (metrics access only)
  --teardown                 Remove this source's resources. Resources other sources share stay until the last one goes.
  --help, -h                 Show this help and exit
EOF
}

# Prints the log forwarder's Vector config after applying changes to the current one. Both are JSON, gzipped and
# base64-encoded. Prints nothing when no source is left.
# Args: the current config (empty for none), then "add|source_id|project|subscription|ingesting_host|source_token"
# or "remove|source_id" for each change. Uses $BATCH_COUNT.
# terraform/modules/vector-config builds the same config; test/vector_test.sh fails if the two differ.
forwarder_config() {
  BATCH_COUNT="$BATCH_COUNT" python3 - "$@" <<'PY'
import base64, gzip, json, os, sys

PARSE_VRL = r"""parsed, err = parse_json(string!(.message))
if err == null && is_object(parsed) {
  . = object!(parsed)
}
if exists(.timestamp) {
  .dt = del(.timestamp)
}
if is_string(.logName) {
  name, err = parse_regex(string!(.logName), r'^[^/]+/(?P<project>[^/]+)/logs/(?P<type>.+)$')
  if err == null {
    .logProject = name.project
    .logType = decode_percent(string!(name.type))
  }
}
"""
# Cloud Run allows 32 KB per environment variable.
MAX_ENCODED_BYTES = 30000

current = sys.argv[1].strip()
try:
    config = json.loads(gzip.decompress(base64.b64decode(current))) if current else {}
except (ValueError, OSError) as e:
    sys.exit(f"Error: the current log forwarder config can't be read ({e}). Check the latest version of the "
             "secret betterstack-logs-forwarder-config; nothing was changed.")
for section in ("sources", "transforms", "sinks"):
    config.setdefault(section, {})

for change in sys.argv[2:]:
    action, sid, *rest = change.split("|")
    config["sources"].pop(f"pubsub_{sid}", None)
    config["transforms"].pop(f"parse_{sid}", None)
    config["sinks"].pop(f"betterstack_{sid}", None)
    if action != "add":
        continue
    project, subscription, host, token = rest
    config["sources"][f"pubsub_{sid}"] = {"type": "gcp_pubsub", "project": project, "subscription": subscription}
    config["transforms"][f"parse_{sid}"] = {"type": "remap", "inputs": [f"pubsub_{sid}"], "source": PARSE_VRL}
    config["sinks"][f"betterstack_{sid}"] = {
        "type": "http",
        "inputs": [f"parse_{sid}"],
        "method": "post",
        "uri": f"https://{host}",
        "encoding": {"codec": "json"},
        "compression": "gzip",
        "auth": {"strategy": "bearer", "token": token},
        "batch": {"max_events": int(os.environ["BATCH_COUNT"])},
        "acknowledgements": {"enabled": True},
    }

sources = len(config["sources"])
if sources == 0:
    sys.exit(0)
encoded = base64.b64encode(gzip.compress(json.dumps(config).encode())).decode()
if len(encoded) > MAX_ENCODED_BYTES:
    sys.exit(f"Error: the log forwarder config for {sources} sources is {len(encoded)} bytes encoded, "
             f"over the limit of {MAX_ENCODED_BYTES}. Use another --forwarder-project for further sources.")
print(encoded)
PY
}

# Runs an IAM binding command, retrying for up to a minute: a new service account takes a few seconds to
# be accepted in IAM policies. Only the last attempt prints its error.
bind_with_retry() {
  for _ in 1 2 3 4 5 6; do
    "$@" > /dev/null 2>&1 && return 0
    sleep 10
  done
  "$@" > /dev/null
}

# Prints the permissions from the list that the caller lacks on a resource ("projects/x" or "organizations/y").
missing_permissions() {
  local resource=$1 perms_json
  shift
  perms_json=$(printf '"%s",' "$@" | sed 's/,$//')
  curl -s -X POST \
    -H "Authorization: Bearer $TOKEN" \
    -H "Content-Type: application/json" \
    -d "{\"permissions\":[$perms_json]}" \
    "https://cloudresourcemanager.googleapis.com/v1/${resource}:testIamPermissions" |
    python3 -c 'import sys, json; granted = set(json.load(sys.stdin).get("permissions", [])); [print(p) for p in sys.argv[1:] if p not in granted]' "$@"
}

# Exits with the missing permissions listed, if any. Args: resource, hint, permissions.
require_permissions() {
  local resource=$1 hint=$2 missing
  shift 2
  missing=$(missing_permissions "$resource" "$@")
  if [ -n "$missing" ]; then
    echo ""
    echo "Error: Missing permissions on '$resource':"
    while IFS= read -r perm; do
      echo "  - $perm"
    done <<< "$missing"
    echo ""
    echo "$hint"
    exit 1
  fi
}

# The lookups below print nothing when what they look for doesn't exist, and fail on any other error: a failed
# lookup taken for "nothing there" drops sources from the forwarder, or deletes what other sources still use.

# Runs a gcloud command and prints its output, without the warnings gcloud prints on stderr. On failure, prints the
# error and fails. Args: what the command reads, then the command.
lookup() {
  local what=$1 out err
  shift
  err=$(mktemp)
  # No stdin: gcloud fails instead of asking, for example, whether to enable an API.
  if out=$("$@" 2> "$err" < /dev/null); then
    rm -f "$err"
    printf '%s' "$out"
    return 0
  fi
  echo "Error: can't read $what: $(cat "$err")" >&2
  rm -f "$err"
  return 1
}

# Prints the API's name if it is enabled in the project, or nothing. Args: project, API.
enabled_api() {
  lookup "the APIs of $1" gcloud services list --project="$1" --enabled --filter="config.name=$2" \
    --format='value(config.name)'
}

# Prints the log forwarder's current config, or nothing if it has none yet.
read_forwarder_config() {
  local out
  out=$(enabled_api "$FWD_PROJECT" secretmanager.googleapis.com) || return 1
  [ -n "$out" ] || return 0
  out=$(lookup "the secrets of $FWD_PROJECT" gcloud secrets list --project="$FWD_PROJECT" \
    --filter="name~/${CONFIG_SECRET}\$" --format='value(name)') || return 1
  [ -n "$out" ] || return 0
  out=$(lookup "the versions of $CONFIG_SECRET" gcloud secrets versions list "$CONFIG_SECRET" --project="$FWD_PROJECT" \
    --filter='state=ENABLED' --limit=1 --format='value(name)') || return 1
  [ -n "$out" ] || return 0
  lookup "$CONFIG_SECRET" gcloud secrets versions access latest --secret="$CONFIG_SECRET" --project="$FWD_PROJECT"
}

# Prints the project of the source's subscription in the forwarder config, or nothing. Args: the config.
config_source_project() {
  python3 -c 'import base64, gzip, json, sys
config = json.loads(gzip.decompress(base64.b64decode(sys.argv[1]))) if sys.argv[1].strip() else {}
print(config.get("sources", {}).get("pubsub_" + sys.argv[2], {}).get("project", ""))' "$1" "$SOURCE_ID"
}

# Prints the destination of the source's log sink, or nothing if there is no sink.
sink_destination() {
  lookup "the log sinks" gcloud logging sinks list "${SINK_SCOPE[@]}" --filter="name=$SINK_NAME" \
    --format='value(destination)'
}

# Prints the project whose log forwarder reads the source's subscription, or nothing. The forwarder's service account
# is the subscription's only Vector subscriber, so this tells which forwarder owns the source. Args: subscription project.
subscription_reader() {
  local out
  out=$(enabled_api "$1" pubsub.googleapis.com) || return 1
  [ -n "$out" ] || return 0
  out=$(lookup "the Pub/Sub subscriptions of $1" gcloud pubsub subscriptions list --project="$1" \
    --filter="name~/${SUB_NAME}\$" --format='value(name)') || return 1
  [ -n "$out" ] || return 0
  out=$(lookup "who reads $SUB_NAME in $1" gcloud pubsub subscriptions get-iam-policy "$SUB_NAME" --project="$1" \
    --flatten='bindings[].members' --filter='bindings.role=roles/pubsub.subscriber' \
    --format='value(bindings.members)') || return 1
  sed -n 's/^serviceAccount:betterstack-vector@\([^.]*\)\.iam\.gserviceaccount\.com$/\1/p' <<< "$out" | head -n 1
}

# Prints "job_id region" for each active legacy Dataflow job of the source, in any region. If a region is down, its
# jobs are missing: they keep running, and the next setup or teardown drains them.
legacy_jobs() {
  local out
  out=$(enabled_api "$PROJECT" dataflow.googleapis.com) || return 1
  [ -n "$out" ] || return 0
  lookup "the Dataflow jobs of $PROJECT" gcloud dataflow jobs list --project="$PROJECT" --status=active \
    --filter="name~^${LEGACY_JOB_PREFIX}" --format='value(id,location)'
}

# Prints the latest forwarder config with this source added. Args: the project of the source's subscription.
config_with_source() {
  local current
  current=$(read_forwarder_config) || return 1
  forwarder_config "$current" "add|${SOURCE_ID}|$1|${SUB_NAME}|${INGESTING_HOST}|${SOURCE_TOKEN}"
}

# Prints the region the log forwarder runs in, or nothing if there is none.
forwarder_region() {
  local out run_api
  run_api=$(enabled_api "$FWD_PROJECT" run.googleapis.com) || return 1
  [ -n "$run_api" ] || return 0  # No Cloud Run, so no forwarder.
  for _ in 1 2; do
    lookup "the Cloud Run worker pools in $FWD_PROJECT" gcloud run worker-pools list --project="$FWD_PROJECT" \
      --filter="metadata.name=$FORWARDER_NAME" --format='value(metadata.labels."cloud.googleapis.com/location")' \
      2> /dev/null && return 0
    sleep 5
  done
  lookup "the Cloud Run worker pools in $FWD_PROJECT" gcloud run worker-pools list --project="$FWD_PROJECT" \
    --filter="metadata.name=$FORWARDER_NAME" --format='value(metadata.labels."cloud.googleapis.com/location")'
}

# Stores a new config version and deploys a revision that reads exactly that version: a revision that restarts
# keeps its own config, even after a later version. Args: region, encoded config.
deploy_forwarder() {
  local version
  version=$(printf '%s' "$2" | gcloud secrets versions add "$CONFIG_SECRET" --project="$FWD_PROJECT" --data-file=- \
    --format='value(name)')
  local deploy=(gcloud run worker-pools deploy "$FORWARDER_NAME"
    --image="$VECTOR_IMAGE"
    --region="$1" --project="$FWD_PROJECT"
    --service-account="$VECTOR_SA_EMAIL"
    --instances=1 --cpu=1 --memory=512Mi
    --set-secrets="BETTERSTACK_VECTOR_CONFIG=${CONFIG_SECRET}:${version##*/}"
    --command=sh
    --args="-c,${VECTOR_START}"
    --quiet)
  # In a project where the Cloud Run API was just turned on, the first deploys fail with an internal error.
  for _ in 1 2 3 4; do
    "${deploy[@]}" && return 0
    echo "  Deploy failed. Retrying in 30 seconds..."
    sleep 30
  done
  "${deploy[@]}"
}

print_regions() {
  echo "Supported regions:"
  for r in "${REGIONS[@]}"; do
    echo "  $r"
  done
}

# --- Parse arguments ---
while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) print_usage; echo ""; print_regions; exit 0 ;;
    --project=*) PROJECT="${1#*=}"; shift ;;
    --project) PROJECT="$2"; shift 2 ;;
    --org-id=*) ORG_ID="${1#*=}"; shift ;;
    --org-id) ORG_ID="$2"; shift 2 ;;
    --forwarder-project=*) FORWARDER_PROJECT="${1#*=}"; shift ;;
    --forwarder-project) FORWARDER_PROJECT="$2"; shift 2 ;;
    --source-token=*) SOURCE_TOKEN="${1#*=}"; shift ;;
    --source-token) SOURCE_TOKEN="$2"; shift 2 ;;
    --ingesting-host=*) INGESTING_HOST="${1#*=}"; shift ;;
    --ingesting-host) INGESTING_HOST="$2"; shift 2 ;;
    --betterstack-sa=*) BETTERSTACK_SA="${1#*=}"; shift ;;
    --betterstack-sa) BETTERSTACK_SA="$2"; shift 2 ;;
    --region=*) REGION="${1#*=}"; shift ;;
    --region) REGION="$2"; shift 2 ;;
    --batch-count=*) BATCH_COUNT="${1#*=}"; shift ;;
    --batch-count) BATCH_COUNT="$2"; shift 2 ;;
    --skip-log-forwarding) SKIP_LOG_FORWARDING=true; shift ;;
    --teardown) TEARDOWN=true; shift ;;
    *) echo "Unknown argument: $1"; echo "Run with --help for usage."; exit 1 ;;
  esac
done

# --- Validate region (required for both setup and teardown) ---
if [ -z "$REGION" ]; then
  echo "Error: --region is required."
  echo ""
  print_regions
  echo ""
  echo "Re-run with --region=<region>. See --help for full usage."
  exit 1
fi

FWD_PROJECT="${FORWARDER_PROJECT:-${PROJECT:-}}"
SA_EMAIL="betterstack-integration@${PROJECT:-unknown}.iam.gserviceaccount.com"
SOURCE_ID="${INGESTING_HOST:+${INGESTING_HOST%%.*}}"
SINK_NAME="${SOURCE_ID:+betterstack-logs-sink-${SOURCE_ID}}"
TOPIC_NAME="${SOURCE_ID:+betterstack-logs-${SOURCE_ID}}"
TOPIC_DEADLETTER="${SOURCE_ID:+betterstack-logs-deadletter-${SOURCE_ID}}"
SUB_NAME="${SOURCE_ID:+betterstack-logs-pull-${SOURCE_ID}}"
VECTOR_SA_EMAIL="betterstack-vector@${FWD_PROJECT:-unknown}.iam.gserviceaccount.com"
# Before Vector, a Dataflow job named betterstack-logs-<source>-<time> forwarded the logs.
# Setup drains it and teardown removes it.
LEGACY_JOB_PREFIX="${SOURCE_ID:+betterstack-logs-${SOURCE_ID}-}"
LEGACY_DATAFLOW_SA_EMAIL="betterstack-dataflow@${PROJECT:-unknown}.iam.gserviceaccount.com"

ROLES=(
  roles/monitoring.viewer
  roles/compute.viewer
  roles/cloudasset.viewer
  roles/browser
  roles/logging.configWriter
  roles/logging.viewer
  roles/pubsub.editor
)

if [ -n "$ORG_ID" ]; then
  MODE="org"
  SINK_SCOPE=(--organization="$ORG_ID")
else
  MODE="project"
  SINK_SCOPE=(--project="${PROJECT:-unknown}")
fi

TEARDOWN_CMD="./setup.sh --teardown --project=${PROJECT:-} --region=$REGION --ingesting-host=${INGESTING_HOST:-}"
[ -n "$ORG_ID" ] && TEARDOWN_CMD="$TEARDOWN_CMD --org-id=$ORG_ID"
[ "$FWD_PROJECT" != "${PROJECT:-}" ] && TEARDOWN_CMD="$TEARDOWN_CMD --forwarder-project=$FWD_PROJECT"

# --- Teardown ---
if [ "$TEARDOWN" = true ]; then
  MISSING=()
  [ -z "${PROJECT:-}" ] && MISSING+=("--project")
  [ -z "${INGESTING_HOST:-}" ] && MISSING+=("--ingesting-host")
  if [ ${#MISSING[@]} -gt 0 ]; then
    echo "Error: Missing required arguments for teardown: ${MISSING[*]}"
    exit 1
  fi

  echo "This will remove source $SOURCE_ID from Better Stack's GCP integration:"
  echo "  Project:           $PROJECT"
  echo "  Mode:              $MODE"
  [ -n "$ORG_ID" ] && echo "  Org:               $ORG_ID"
  echo "  Forwarder project: $FWD_PROJECT"
  echo "Resources other sources still use stay."
  echo ""
  read -p "Are you sure? (y/N) " -n 1 -r
  echo ""
  [ "$REPLY" = "y" ] || { echo "Aborted."; exit 0; }

  LEGACY_DATAFLOW_ROLES=(roles/dataflow.worker roles/storage.objectAdmin roles/pubsub.subscriber roles/pubsub.viewer)
  ERRORS=0
  warn() {
    echo "  WARNING: $1"
    ERRORS=$((ERRORS + 1))
  }

  # Read everything first: a lookup that fails stops the teardown before it removes anything.
  CURRENT_CONFIG=$(read_forwarder_config)
  CURRENT_DESTINATION=$(sink_destination)
  # The source's topic and subscription are where the forwarder config says, else where its sink sends logs.
  TOPIC_PROJECT=$(config_source_project "$CURRENT_CONFIG")
  [ -n "$TOPIC_PROJECT" ] ||
    TOPIC_PROJECT=$(sed -n 's|^pubsub.googleapis.com/projects/\([^/]*\)/topics/.*|\1|p' <<< "$CURRENT_DESTINATION")
  [ -n "$TOPIC_PROJECT" ] || TOPIC_PROJECT=$FWD_PROJECT
  READER=$(subscription_reader "$TOPIC_PROJECT")
  if [ -n "$READER" ] && [ "$READER" != "$FWD_PROJECT" ]; then
    echo "Error: the log forwarder in $READER reads source $SOURCE_ID's logs, not the one in $FWD_PROJECT."
    echo "Run the teardown again with --forwarder-project=$READER. Nothing was changed."
    exit 1
  fi
  JOBS=$(legacy_jobs)

  echo ""
  echo "Removing source $SOURCE_ID from the log forwarder..."
  if [ -n "$CURRENT_CONFIG" ]; then
    NEW_CONFIG=$(forwarder_config "$CURRENT_CONFIG" "remove|${SOURCE_ID}")
    FORWARDER_REGION=$(forwarder_region)
    if [ -n "$NEW_CONFIG" ]; then
      deploy_forwarder "${FORWARDER_REGION:-$REGION}" "$NEW_CONFIG" > /dev/null 2>&1 ||
        warn "Failed to redeploy the log forwarder without $SOURCE_ID"
      echo "  The forwarder keeps running for its other sources."
    else
      echo "  $SOURCE_ID was the forwarder's last source. Deleting the forwarder..."
      if [ -n "$FORWARDER_REGION" ]; then
        gcloud run worker-pools delete "$FORWARDER_NAME" --region="$FORWARDER_REGION" --project="$FWD_PROJECT" --quiet 2>&1 ||
          warn "Failed to delete Cloud Run worker pool $FORWARDER_NAME"
      fi
      gcloud secrets delete "$CONFIG_SECRET" --project="$FWD_PROJECT" --quiet 2>&1 || warn "Failed to delete secret $CONFIG_SECRET"
      if gcloud iam service-accounts describe "$VECTOR_SA_EMAIL" --project="$FWD_PROJECT" > /dev/null 2>&1; then
        gcloud iam service-accounts delete "$VECTOR_SA_EMAIL" --project="$FWD_PROJECT" --quiet 2>&1 ||
          warn "Failed to delete service account $VECTOR_SA_EMAIL"
      fi
    fi
  else
    echo "  No log forwarder config in $FWD_PROJECT"
  fi

  echo "Cancelling legacy Dataflow jobs..."
  if [ -n "$JOBS" ]; then
    while read -r JOB_ID JOB_REGION; do
      echo "  Cancelling $JOB_ID in $JOB_REGION..."
      gcloud dataflow jobs cancel "$JOB_ID" --region="$JOB_REGION" --project="$PROJECT" 2>&1 ||
        warn "Failed to cancel Dataflow job $JOB_ID"
    done <<< "$JOBS"
  else
    echo "  No active Dataflow jobs found"
  fi

  echo "Deleting Pub/Sub subscription in $TOPIC_PROJECT..."
  gcloud pubsub subscriptions delete "$SUB_NAME" --project="$TOPIC_PROJECT" --quiet 2>&1 ||
    warn "Failed to delete Pub/Sub subscription"

  echo "Deleting Pub/Sub topics in $TOPIC_PROJECT..."
  for topic in "$TOPIC_NAME" "$TOPIC_DEADLETTER"; do
    gcloud pubsub topics delete "$topic" --project="$TOPIC_PROJECT" --quiet 2>&1 ||
      warn "Failed to delete Pub/Sub topic $topic"
  done

  echo "Deleting log sink..."
  gcloud logging sinks delete "$SINK_NAME" "${SINK_SCOPE[@]}" --quiet 2>&1 || warn "Failed to delete $MODE log sink"

  # The service accounts, IAM roles and WIF pool below serve every source set up for this project or org.
  OTHER_SINKS=$(gcloud logging sinks list "${SINK_SCOPE[@]}" --filter="name:betterstack-logs-sink-" \
    --format='value(name)' 2>/dev/null | grep -c . || true)
  if [ "$OTHER_SINKS" -gt 0 ]; then
    echo "Keeping the integration service account, IAM roles and WIF pool: $OTHER_SINKS other source(s) use them."
  else
    echo "Deleting WIF pool (cascades providers)..."
    gcloud iam workload-identity-pools delete betterstack-pool \
      --location=global --project="$PROJECT" --quiet 2>&1 || warn "Failed to delete WIF pool"

    echo "Removing IAM bindings..."
    for role in "${ROLES[@]}"; do
      if [ "$MODE" = "org" ]; then
        gcloud organizations remove-iam-policy-binding "$ORG_ID" \
          --member="serviceAccount:${SA_EMAIL}" --role="$role" --quiet > /dev/null 2>&1 || true
      else
        gcloud projects remove-iam-policy-binding "$PROJECT" \
          --member="serviceAccount:${SA_EMAIL}" --role="$role" --quiet > /dev/null 2>&1 || true
      fi
    done
    for role in "${LEGACY_DATAFLOW_ROLES[@]}"; do
      gcloud projects remove-iam-policy-binding "$PROJECT" \
        --member="serviceAccount:${LEGACY_DATAFLOW_SA_EMAIL}" --role="$role" --quiet > /dev/null 2>&1 || true
    done
    echo "  IAM bindings removed."

    echo "Deleting service accounts..."
    for sa in "$SA_EMAIL" "$LEGACY_DATAFLOW_SA_EMAIL"; do
      if gcloud iam service-accounts describe "$sa" --project="$PROJECT" > /dev/null 2>&1; then
        gcloud iam service-accounts delete "$sa" --project="$PROJECT" --quiet 2>&1 ||
          warn "Failed to delete service account $sa"
      fi
    done
  fi

  echo ""
  if [ "$ERRORS" -gt 0 ]; then
    echo "Teardown completed with $ERRORS warning(s). Review output above."
  else
    echo "Teardown complete."
  fi
  exit 0
fi

# --- Validate required arguments ---
MISSING=()
[ -z "${PROJECT:-}" ] && MISSING+=("--project")
[ -z "${SOURCE_TOKEN:-}" ] && MISSING+=("--source-token")
[ -z "${INGESTING_HOST:-}" ] && MISSING+=("--ingesting-host")
if [ ${#MISSING[@]} -gt 0 ]; then
  echo "Error: Missing required arguments: ${MISSING[*]}"
  echo ""
  echo "Usage:"
  echo "  ./setup.sh \\"
  echo "    --project=CUSTOMER_PROJECT \\"
  echo "    [--org-id=ORG_ID] \\"
  echo "    --source-token=SOURCE_TOKEN \\"
  echo "    --ingesting-host=INGESTING_HOST \\"
  echo "    --region=europe-west1"
  exit 1
fi

echo "Better Stack GCP Integration Setup"
echo "==================================="
echo ""
echo "  Project:           $PROJECT"
echo "  Mode:              $MODE"
[ -n "$ORG_ID" ] && echo "  Organization:      $ORG_ID"
[ "$SKIP_LOG_FORWARDING" = false ] && echo "  Forwarder project: $FWD_PROJECT"
echo "  Region:            $REGION"
echo "  Ingesting host:    $INGESTING_HOST"
echo "  Better Stack SA:   $BETTERSTACK_SA"
echo ""

# --- Step 0: Pre-flight checks ---
echo "Checking permissions..."

TOKEN=$(gcloud auth print-access-token)
OWNER_HINT="You likely need roles/owner on the project. roles/editor cannot change IAM policies."

PROJECT_PERMS=(
  iam.serviceAccounts.create
  iam.serviceAccounts.setIamPolicy
  serviceusage.services.enable
)
[ "$MODE" = "project" ] && PROJECT_PERMS+=(resourcemanager.projects.setIamPolicy)
[ "$SKIP_LOG_FORWARDING" = false ] && [ "$MODE" = "project" ] && PROJECT_PERMS+=(logging.sinks.create)

FORWARDER_PERMS=(
  serviceusage.services.enable
  iam.serviceAccounts.create
  iam.serviceAccounts.actAs
  pubsub.topics.create
  pubsub.topics.setIamPolicy
  pubsub.subscriptions.create
  pubsub.subscriptions.setIamPolicy
  run.workerpools.create
  secretmanager.secrets.create
  secretmanager.secrets.setIamPolicy
)

if [ "$SKIP_LOG_FORWARDING" = false ] && [ "$FWD_PROJECT" = "$PROJECT" ]; then
  require_permissions "projects/$PROJECT" "$OWNER_HINT" "${PROJECT_PERMS[@]}" "${FORWARDER_PERMS[@]}"
else
  require_permissions "projects/$PROJECT" "$OWNER_HINT" "${PROJECT_PERMS[@]}"
  if [ "$SKIP_LOG_FORWARDING" = false ]; then
    require_permissions "projects/$FWD_PROJECT" "You likely need roles/owner on the forwarder project." "${FORWARDER_PERMS[@]}"
  fi
fi

if [ "$MODE" = "org" ]; then
  ORG_PERMS=(resourcemanager.organizations.setIamPolicy)
  [ "$SKIP_LOG_FORWARDING" = false ] && ORG_PERMS+=(logging.sinks.create)
  require_permissions "organizations/$ORG_ID" "You likely need roles/resourcemanager.organizationAdmin and roles/logging.configWriter on the organization." "${ORG_PERMS[@]}"
fi

echo "  All permissions verified."

if [ "$SKIP_LOG_FORWARDING" = false ]; then
  # A source set up before keeps its topic and subscription, wherever they are: the forwarder reads them there, so
  # no log is lost in the switch. A source another forwarder reads moves only through teardown.
  TOPIC_PROJECT=$FWD_PROJECT
  CURRENT_DESTINATION=$(sink_destination)
  if [ -n "$CURRENT_DESTINATION" ]; then
    TOPIC_PROJECT=$(sed -n "s|^pubsub.googleapis.com/projects/\([^/]*\)/topics/${TOPIC_NAME}\$|\1|p" <<< "$CURRENT_DESTINATION")
    if [ -z "$TOPIC_PROJECT" ]; then
      echo ""
      echo "Error: the log sink $SINK_NAME sends logs to $CURRENT_DESTINATION, not to a Better Stack topic."
      echo "Delete the sink, then run this setup again. Nothing was changed."
      exit 1
    fi
    READER=$(subscription_reader "$TOPIC_PROJECT")
    if [ -n "$READER" ] && [ "$READER" != "$FWD_PROJECT" ]; then
      OLD_TEARDOWN="./setup.sh --teardown --project=$PROJECT --region=$REGION --ingesting-host=$INGESTING_HOST"
      [ -n "$ORG_ID" ] && OLD_TEARDOWN="$OLD_TEARDOWN --org-id=$ORG_ID"
      [ "$READER" != "$PROJECT" ] && OLD_TEARDOWN="$OLD_TEARDOWN --forwarder-project=$READER"
      echo ""
      echo "Error: the log forwarder in $READER already forwards source $SOURCE_ID."
      echo "To move it to $FWD_PROJECT, remove it first, then run this setup again:"
      echo "  $OLD_TEARDOWN"
      echo "Logs written between the two runs are not forwarded. Nothing was changed."
      exit 1
    fi
    if [ "$TOPIC_PROJECT" != "$FWD_PROJECT" ]; then
      require_permissions "projects/$TOPIC_PROJECT" "The source's subscription is in $TOPIC_PROJECT. $OWNER_HINT" \
        pubsub.topics.setIamPolicy pubsub.subscriptions.setIamPolicy
    fi
  fi
  DESTINATION="pubsub.googleapis.com/projects/${TOPIC_PROJECT}/topics/${TOPIC_NAME}"
  LEGACY_JOBS=$(legacy_jobs)
  # Build the config before any change: a config that can't be read or is too large stops setup here.
  config_with_source "$TOPIC_PROJECT" > /dev/null

  # One forwarder per forwarder project: a second one in another region would double the cost.
  FORWARDER_REGION=$(forwarder_region)
  if [ -n "$FORWARDER_REGION" ] && [ "$FORWARDER_REGION" != "$REGION" ]; then
    echo ""
    echo "Error: the log forwarder in $FWD_PROJECT runs in $FORWARDER_REGION. Run again with --region=$FORWARDER_REGION."
    exit 1
  fi
fi
echo ""

# --- Step 1: Enable APIs ---
echo "Step 1: Enabling APIs..."

# Better Stack checks the connection through Cloud Resource Manager, which bills the call to this project.
APIS=(serviceusage iam logging monitoring compute cloudasset iamcredentials cloudresourcemanager)
FORWARDER_APIS=(serviceusage iam pubsub run secretmanager)
for api in "${APIS[@]}"; do
  gcloud services enable "${api}.googleapis.com" --project="$PROJECT" --quiet
done
if [ "$SKIP_LOG_FORWARDING" = false ]; then
  for api in "${FORWARDER_APIS[@]}"; do
    gcloud services enable "${api}.googleapis.com" --project="$FWD_PROJECT" --quiet
  done
fi

echo "  APIs enabled."
echo ""

# --- Step 2: Create service accounts + IAM roles ---
echo "Step 2: Creating service accounts and granting IAM roles ($MODE mode)..."

# Integration SA (for metrics access + log sink management, impersonated by Better Stack)
gcloud iam service-accounts create betterstack-integration \
  --project="$PROJECT" \
  --display-name="Better Stack Integration" 2>/dev/null || true

if [ "$SKIP_LOG_FORWARDING" = false ]; then
  # Log forwarder SA: gets access only to the subscriptions and the config secret it reads (Step 6)
  gcloud iam service-accounts create betterstack-vector \
    --project="$FWD_PROJECT" \
    --display-name="Better Stack Vector log forwarder" 2>/dev/null || true

  echo "  Log forwarder SA: $VECTOR_SA_EMAIL"
fi

for role in "${ROLES[@]}"; do
  if [ "$MODE" = "org" ]; then
    bind_with_retry gcloud organizations add-iam-policy-binding "$ORG_ID" \
      --member="serviceAccount:${SA_EMAIL}" \
      --role="$role" --condition=None --quiet
  else
    bind_with_retry gcloud projects add-iam-policy-binding "$PROJECT" \
      --member="serviceAccount:${SA_EMAIL}" \
      --role="$role" --condition=None --quiet
  fi
done
echo "  Roles granted at $MODE level."

echo "  Service account: $SA_EMAIL"
echo ""

# --- Step 3: Workload Identity Federation ---
echo "Step 3: Setting up Workload Identity Federation..."

PROJECT_NUMBER=$(gcloud projects describe "$PROJECT" --format='value(projectNumber)')

# Create WIF pool (undelete first if it was soft-deleted)
POOL_STATE=$(gcloud iam workload-identity-pools describe betterstack-pool \
  --location=global --project="$PROJECT" --format='value(state)' 2>/dev/null || true)
if [ "$POOL_STATE" = "DELETED" ]; then
  gcloud iam workload-identity-pools undelete betterstack-pool \
    --location=global --project="$PROJECT"
elif [ "$POOL_STATE" != "ACTIVE" ]; then
  gcloud iam workload-identity-pools create betterstack-pool \
    --location=global --project="$PROJECT" \
    --display-name="Better Stack Integration"
fi

# Create or update OIDC provider (issuer is Google, locked to our SA email)
WIF_PROVIDER_ARGS=(
  --workload-identity-pool=betterstack-pool
  --location=global --project="$PROJECT"
  --issuer-uri="https://accounts.google.com"
  --attribute-mapping="google.subject=assertion.sub,attribute.sa_email=assertion.email"
  --attribute-condition="assertion.email=='${BETTERSTACK_SA}'"
  --allowed-audiences="https://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/betterstack-pool/providers/betterstack-provider"
)
if gcloud iam workload-identity-pools providers describe betterstack-provider \
  --workload-identity-pool=betterstack-pool --location=global --project="$PROJECT" > /dev/null 2>&1; then
  gcloud iam workload-identity-pools providers update-oidc betterstack-provider "${WIF_PROVIDER_ARGS[@]}" 2>/dev/null || true
else
  gcloud iam workload-identity-pools providers create-oidc betterstack-provider "${WIF_PROVIDER_ARGS[@]}" 2>/dev/null || true
fi

# Grant WIF principal Workload Identity User on customer SA
gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
  --project="$PROJECT" \
  --member="principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/betterstack-pool/attribute.sa_email/${BETTERSTACK_SA}" \
  --role="roles/iam.workloadIdentityUser" --quiet > /dev/null

echo "  WIF pool: betterstack-pool"
echo "  Provider: betterstack-provider (locked to $BETTERSTACK_SA)"
echo "  $BETTERSTACK_SA can now impersonate $SA_EMAIL via WIF"
echo ""

if [ "$SKIP_LOG_FORWARDING" = false ]; then
  # --- Step 4: Pub/Sub resources ---
  echo "Step 4: Creating Pub/Sub resources in $TOPIC_PROJECT..."

  gcloud pubsub topics create "$TOPIC_NAME" --project="$TOPIC_PROJECT" 2>/dev/null || true
  gcloud pubsub subscriptions create "$SUB_NAME" \
    --topic="$TOPIC_NAME" --project="$TOPIC_PROJECT" \
    --ack-deadline=60 2>/dev/null || true
  gcloud pubsub topics create "$TOPIC_DEADLETTER" --project="$TOPIC_PROJECT" 2>/dev/null || true

  echo "  Topic: $TOPIC_NAME"
  echo "  Subscription: $SUB_NAME"
  echo "  Deadletter topic: $TOPIC_DEADLETTER"
  echo ""

  # --- Step 5: Log sink ---
  echo "Step 5: Creating log sink ($MODE mode)..."

  SINK_EXCLUSION_FILTER='resource.type="dataflow_step" AND resource.labels.job_name=~"^betterstack-logs-"'
  SINK_CREATE_ARGS=("${SINK_SCOPE[@]}")
  [ "$MODE" = "org" ] && SINK_CREATE_ARGS+=(--include-children)

  gcloud logging sinks create "$SINK_NAME" "$DESTINATION" "${SINK_CREATE_ARGS[@]}" \
    --exclusion="name=exclude-betterstack-dataflow,filter=${SINK_EXCLUSION_FILTER}" \
    --quiet 2>/dev/null || true
  WRITER=$(gcloud logging sinks describe "$SINK_NAME" "${SINK_SCOPE[@]}" --format='value(writerIdentity)')

  if [ "$MODE" = "org" ]; then
    echo "  Sink: $SINK_NAME (org-level, all projects)"
  else
    echo "  Sink: $SINK_NAME (project-level)"
  fi
  # Keeps the forwarder's own logs out of the sink. Added separately so sinks made before Vector get it too.
  FORWARDER_EXCLUSION_FILTER='resource.type="cloud_run_worker_pool" AND resource.labels.worker_pool_name=~"^betterstack-logs-"'
  if [[ "$(gcloud logging sinks describe "$SINK_NAME" "${SINK_SCOPE[@]}" --format='value(exclusions[].name)')" != \
    *exclude-betterstack-vector* ]]; then
    gcloud logging sinks update "$SINK_NAME" "${SINK_SCOPE[@]}" \
      --add-exclusion="name=exclude-betterstack-vector,filter=${FORWARDER_EXCLUSION_FILTER}" --quiet > /dev/null ||
      EXCLUSION_FAILED=true
  fi
  if [ "${EXCLUSION_FAILED:-}" = true ]; then
    echo "  WARNING: Failed to add the exclusion. Until it's added, the forwarder's own logs reach Better Stack."
  else
    echo "  Exclusion: logs of the betterstack-logs-* forwarders"
  fi

  # The logging service account may take a moment to propagate after sink creation
  for i in 1 2 3 4 5; do
    if gcloud pubsub topics add-iam-policy-binding "$TOPIC_NAME" \
      --member="$WRITER" --role=roles/pubsub.publisher \
      --project="$TOPIC_PROJECT" --quiet > /dev/null 2>&1; then
      break
    fi
    echo "  Waiting for logging service account to propagate (attempt $i/5)..."
    sleep 10
  done

  echo "  Writer: $WRITER"
  echo ""

  # --- Step 6: Log forwarder ---
  echo "Step 6: Adding the source to the log forwarder (Vector on Cloud Run) in $FWD_PROJECT..."

  bind_with_retry gcloud pubsub subscriptions add-iam-policy-binding "$SUB_NAME" \
    --member="serviceAccount:${VECTOR_SA_EMAIL}" --role=roles/pubsub.subscriber \
    --project="$TOPIC_PROJECT" --quiet

  # The config holds the source tokens, so it goes to Secret Manager, not to an environment variable.
  # Stored in $REGION only: orgs with a resource location policy refuse automatic replication.
  if ! gcloud secrets describe "$CONFIG_SECRET" --project="$FWD_PROJECT" > /dev/null 2>&1; then
    gcloud secrets create "$CONFIG_SECRET" --project="$FWD_PROJECT" \
      --replication-policy=user-managed --locations="$REGION" --quiet > /dev/null
  fi
  bind_with_retry gcloud secrets add-iam-policy-binding "$CONFIG_SECRET" \
    --member="serviceAccount:${VECTOR_SA_EMAIL}" --role=roles/secretmanager.secretAccessor \
    --project="$FWD_PROJECT" --quiet

  # Read the config again right before the deploy, so a source another setup added since the checks stays.
  NEW_CONFIG=$(config_with_source "$TOPIC_PROJECT")
  # Until the new revision starts, the current one keeps forwarding.
  deploy_forwarder "$REGION" "$NEW_CONFIG"

  echo "  Worker pool: $FORWARDER_NAME ($REGION)"

  # Drain, not cancel: Dataflow then sends what it already took from the subscription.
  if [ -n "$LEGACY_JOBS" ]; then
    while read -r JOB_ID JOB_REGION; do
      echo "  Draining legacy Dataflow job $JOB_ID in $JOB_REGION..."
      gcloud dataflow jobs drain "$JOB_ID" --region="$JOB_REGION" --project="$PROJECT" > /dev/null ||
        echo "  WARNING: Failed to drain Dataflow job $JOB_ID. Drain it in the Google Cloud console."
    done <<< "$LEGACY_JOBS"
  fi

  echo ""
else
  echo "Skipping log forwarding (--skip-log-forwarding): no Pub/Sub, log sink, or log forwarder."
  echo ""
fi

# --- Summary ---
echo "==================================="
echo "Setup complete!"
echo "==================================="
echo ""
echo "  Project:          $PROJECT"
echo "  Service account:  $SA_EMAIL"
echo "  Impersonated by:  $BETTERSTACK_SA"
if [ "$SKIP_LOG_FORWARDING" = false ]; then
  if [ "$MODE" = "org" ]; then
    echo "  Log sink:         $SINK_NAME (org-level, all projects)"
  else
    echo "  Log sink:         $SINK_NAME (project-level)"
  fi
  echo "  Log forwarder:    $FORWARDER_NAME (Cloud Run worker pool in $FWD_PROJECT, $REGION)"
else
  echo "  Log forwarding:   skipped (--skip-log-forwarding)"
fi
echo ""
echo "Configure in Better Stack with:"
echo "  Project ID:     $PROJECT"
echo "  Project Number: $PROJECT_NUMBER"
echo ""
echo "To remove this source:"
echo "  $TEARDOWN_CMD"
