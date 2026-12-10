#!/usr/bin/env bash
# Runs setup.sh against a fake gcloud and checks that it changes nothing when a lookup fails, keeps a source's
# existing subscription when it moves to a shared forwarder, and stops when another forwarder reads the source.
# Needs python3. Nothing here calls Google or Better Stack.
#
# Usage: test/setup_test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/setup-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/bin"

# Answers each call from the FAKE_* variables and logs it to $WORK/calls. FAKE_FAIL fails every call that contains it.
cat > "$WORK/bin/gcloud" <<'FAKE'
#!/usr/bin/env bash
echo "gcloud $*" >> "$WORK/calls"
# gcloud prints warnings on stderr even when a call succeeds, for example about filter keys.
echo "WARNING: a warning on stderr" >&2
if [ -n "${FAKE_FAIL:-}" ] && [[ "$*" == *"$FAKE_FAIL"* ]]; then
  echo "ERROR: fake failure" >&2
  exit 1
fi
if [ -n "${FAKE_NO_APIS:-}" ] && [[ "$1" =~ ^(pubsub|secrets|dataflow|run)$ ]]; then
  echo "ERROR: API not enabled" >&2
  exit 1
fi
case "$*" in
  "auth print-access-token") echo token ;;
  "services list "*) [ -z "${FAKE_NO_APIS:-}" ] || exit 0; sed -n 's/.*config.name=\([^ ]*\).*/\1/p' <<< "$*" ;;
  "secrets list "*) [ -z "${FAKE_CONFIG:-}" ] && [ ! -e "$WORK/secret" ] ||
    echo "projects/x/secrets/betterstack-logs-forwarder-config" ;;
  "secrets create "*) touch "$WORK/secret" ;;
  "secrets describe "*) [ -n "${FAKE_CONFIG:-}" ] ;;
  "secrets versions list "*) [ -z "${FAKE_CONFIG:-}" ] || echo "projects/x/secrets/betterstack-logs-forwarder-config/versions/1" ;;
  # FAKE_CONFIG_LATER is the config from the second read on, as if another setup deployed in between.
  "secrets versions access "*)
    if [ -e "$WORK/read" ] && [ -n "${FAKE_CONFIG_LATER:-}" ]; then echo "$FAKE_CONFIG_LATER"; else echo "$FAKE_CONFIG"; fi
    touch "$WORK/read" ;;
  "secrets versions add "*) cat > "$WORK/deployed"; echo "projects/x/secrets/betterstack-logs-forwarder-config/versions/2" ;;
  "logging sinks list "*) echo "${FAKE_SINK:-}" ;;
  "logging sinks describe "*destination*) echo "${FAKE_SINK:-}" ;;
  "logging sinks describe "*exclusions*) echo "${FAKE_EXCLUSIONS:-}" ;;
  "logging sinks describe "*) echo "serviceAccount:writer@logging.example.com" ;;
  "pubsub subscriptions list "*) [ -z "${FAKE_SINK:-}" ] || echo "projects/x/subscriptions/betterstack-logs-pull-s1" ;;
  "pubsub subscriptions get-iam-policy "*) echo "${FAKE_READER:-}" ;;
  "dataflow jobs list "*) echo "${FAKE_JOBS:-}" ;;
  "run worker-pools list "*) echo "${FAKE_REGION:-}" ;;
  "projects describe "*) echo 123 ;;
  "iam workload-identity-pools describe "*) echo ACTIVE ;;
esac
exit 0
FAKE
# Grants every permission asked for.
cat > "$WORK/bin/curl" <<'FAKE'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do [ "$1" = "-d" ] && { echo "$2"; exit 0; }; shift; done
FAKE
chmod +x "$WORK/bin/gcloud" "$WORK/bin/curl"

eval "$(sed -n '/^forwarder_config() {$/,/^PY$/p' "$ROOT/setup.sh"; echo '}')"
# shellcheck disable=SC2034 # read by forwarder_config
BATCH_COUNT=100
OTHER="add|s2|central|betterstack-logs-pull-s2|s2.eu-nbg-2.betterstackdata.com|bcdefghijklmnopqrstuvwxy"
ADOPTED="add|s1|app|betterstack-logs-pull-s1|s1.eu-nbg-2.betterstackdata.com|abcdefghijklmnopqrstuvwx"
TWO_SOURCES=$(forwarder_config "" "$OTHER" "$ADOPTED")
APP_SINK="pubsub.googleapis.com/projects/app/topics/betterstack-logs-s1"
CENTRAL_SINK="pubsub.googleapis.com/projects/central/topics/betterstack-logs-s1"
OTHER_READER="serviceAccount:betterstack-vector@elsewhere.iam.gserviceaccount.com"
CENTRAL_READER="serviceAccount:betterstack-vector@central.iam.gserviceaccount.com"

fail() {
  echo "FAIL: $1"
  echo "--- output"; cat "$WORK/out"
  echo "--- gcloud calls"; cat "$WORK/calls"
  exit 1
}

# Runs setup.sh with the FAKE_* variables given, then the arguments. Teardown is confirmed.
run() {
  : > "$WORK/calls"; rm -f "$WORK/deployed" "$WORK/secret" "$WORK/read"
  local env=(WORK="$WORK" PATH="$WORK/bin:$PATH")
  while [[ "${1:-}" == FAKE_* ]]; do env+=("$1"); shift; done
  echo y | env "${env[@]}" "$ROOT/setup.sh" --project=app --region=europe-west3 \
    --ingesting-host=s1.eu-nbg-2.betterstackdata.com "$@" > "$WORK/out" 2>&1
}
SETUP=(--source-token=abcdefghijklmnopqrstuvwx --forwarder-project=central)
TEARDOWN=(--teardown --forwarder-project=central)
changed() { grep -E ' (enable|create|add-iam-policy-binding|deploy|delete|cancel|drain|update) ' "$WORK/calls"; }
decode() { printf '%s' "$1" | base64 -d | gunzip; }
deployed_sources() { decode "$(cat "$WORK/deployed")" | python3 -c 'import json,sys; print(",".join(sorted(json.load(sys.stdin)["sources"])))'; }

# --- A failed lookup stops before any change ---
for lookup in "secrets versions list" "secrets list" "dataflow jobs list" "logging sinks list" "subscriptions get-iam-policy"; do
  if run FAKE_CONFIG="$TWO_SOURCES" FAKE_SINK="$CENTRAL_SINK" FAKE_READER="$CENTRAL_READER" FAKE_FAIL="$lookup" \
    "${SETUP[@]}"; then
    fail "setup succeeds when '$lookup' fails"
  fi
  changed > /dev/null && fail "setup changes something when '$lookup' fails"
  if run FAKE_CONFIG="$TWO_SOURCES" FAKE_SINK="$CENTRAL_SINK" FAKE_READER="$CENTRAL_READER" FAKE_FAIL="$lookup" \
    "${TEARDOWN[@]}"; then
    fail "teardown succeeds when '$lookup' fails"
  fi
  changed > /dev/null && fail "teardown changes something when '$lookup' fails"
done

# --- Teardown of a source set up with --skip-log-forwarding, in a project without Pub/Sub, Dataflow or Secret Manager ---
run FAKE_NO_APIS=1 "${TEARDOWN[@]}" || fail "teardown without the log forwarding APIs fails"
grep -q 'Teardown complete' "$WORK/out" || fail "teardown without the log forwarding APIs doesn't complete"

# --- A Dataflow source moves to a shared forwarder without a gap ---
run FAKE_SINK="$APP_SINK" FAKE_JOBS="2026-01-01_00_00_00-1 us-east1" "${SETUP[@]}" || fail "setup of a Dataflow source fails"
grep -q 'subscriptions add-iam-policy-binding betterstack-logs-pull-s1 .*betterstack-vector@central.*--project=app' \
  "$WORK/calls" || fail "the forwarder doesn't get access to the subscription in app"
grep -q -- '--project=central' <(grep 'pubsub topics create\|subscriptions create' "$WORK/calls") &&
  fail "setup creates a topic or subscription in central for a source whose subscription is in app"
grep -q 'sinks create\|sinks update.*--destination' "$WORK/calls" && ! grep -q "sinks create betterstack-logs-sink-s1 $APP_SINK" "$WORK/calls" &&
  fail "setup points the sink somewhere else"
[ "$(decode "$(cat "$WORK/deployed")" | python3 -c 'import json,sys; print(json.load(sys.stdin)["sources"]["pubsub_s1"]["project"])')" = app ] ||
  fail "the forwarder doesn't read the subscription in app"
grep -q 'dataflow jobs drain 2026-01-01_00_00_00-1 --region=us-east1' "$WORK/calls" ||
  fail "setup doesn't drain the Dataflow job in its own region"

# --- Setup again with the same forwarder goes on ---
run FAKE_CONFIG="$TWO_SOURCES" FAKE_SINK="$APP_SINK" FAKE_READER="$CENTRAL_READER" "${SETUP[@]}" ||
  fail "setup again with the same forwarder fails"

# --- A source another forwarder reads stops setup and teardown ---
for args in "--source-token=abcdefghijklmnopqrstuvwx --forwarder-project=central" "--source-token=abcdefghijklmnopqrstuvwx" \
  "--teardown --forwarder-project=central"; do
  # shellcheck disable=SC2086 # word splitting intended
  if run FAKE_CONFIG="$TWO_SOURCES" FAKE_SINK="$APP_SINK" FAKE_READER="$OTHER_READER" $args; then
    fail "'$args' succeeds when the forwarder in elsewhere reads the source"
  fi
  grep -q 'elsewhere' "$WORK/out" || fail "'$args' doesn't name the forwarder that reads the source"
  changed > /dev/null && fail "'$args' changes something when the forwarder in elsewhere reads the source"
done

# --- Teardown removes the subscription where the source's config says it is ---
run FAKE_CONFIG="$TWO_SOURCES" FAKE_SINK="$APP_SINK" FAKE_READER="$CENTRAL_READER" FAKE_JOBS="j1 asia-east1" "${TEARDOWN[@]}" ||
  fail "teardown of an adopted source fails"
grep -q 'pubsub subscriptions delete betterstack-logs-pull-s1 --project=app' "$WORK/calls" ||
  fail "teardown doesn't delete the subscription in app"
grep -q 'dataflow jobs cancel j1 --region=asia-east1' "$WORK/calls" || fail "teardown doesn't cancel the job in its own region"
[ "$(deployed_sources)" = pubsub_s2 ] ||
  fail "teardown doesn't keep the other source in the forwarder"

# --- A source another setup adds while this one runs stays in the forwarder ---
ONE_SOURCE=$(forwarder_config "" "$OTHER")
LATER=$(forwarder_config "" "$OTHER" "add|s3|central|betterstack-logs-pull-s3|s3.eu-nbg-2.betterstackdata.com|cdefghijklmnopqrstuvwxyz")
run FAKE_CONFIG="$ONE_SOURCE" FAKE_CONFIG_LATER="$LATER" FAKE_SINK="$CENTRAL_SINK" FAKE_READER="$CENTRAL_READER" \
  "${SETUP[@]}" || fail "setup while another setup adds a source fails"
[ "$(deployed_sources)" = pubsub_s1,pubsub_s2,pubsub_s3 ] || fail "setup drops the source another setup added"

# --- The exclusion is added once, and a failure to add it is reported ---
run FAKE_SINK="$CENTRAL_SINK" FAKE_EXCLUSIONS="exclude-betterstack-vector" "${SETUP[@]}" || fail "setup with the exclusion fails"
grep -q 'add-exclusion' "$WORK/calls" && fail "setup adds the exclusion again"
run FAKE_SINK="$CENTRAL_SINK" FAKE_FAIL="add-exclusion" "${SETUP[@]}" || fail "setup stops when the exclusion can't be added"
grep -q 'WARNING: Failed to add the exclusion' "$WORK/out" || fail "setup doesn't report a failed exclusion"
grep -q 'Exclusion: logs of' "$WORK/out" && fail "setup reports a failed exclusion as added"

echo "PASS: setup.sh stops on failed lookups and keeps a moved source's subscription"
