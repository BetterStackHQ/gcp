#!/usr/bin/env bash
# Checks the log forwarder's Vector config that setup.sh and the Terraform modules generate:
#   1. setup.sh adds, replaces and removes sources in an existing config, and refuses one that is too large,
#   2. setup.sh and Terraform generate the same config, image and start command,
#   3. Vector accepts the config, and the parse transform passes test/vector_tests.yaml.
# Needs python3, jq, terraform and docker. Nothing here calls Google or Better Stack.
#
# Usage: test/vector_test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FORWARDER_TF="$ROOT/terraform/modules/forwarder/main.tf"
VECTOR_IMAGE="$(sed -n 's/^VECTOR_IMAGE="\(.*\)"$/\1/p' "$ROOT/setup.sh")"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/vector-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

eval "$(sed -n '/^forwarder_config() {$/,/^PY$/p' "$ROOT/setup.sh"; echo '}')"
# shellcheck disable=SC2034 # read by forwarder_config
BATCH_COUNT=100

fail() {
  echo "FAIL: $1"
  exit 1
}
decode() { printf '%s' "$1" | base64 -d | gunzip | jq -S .; }
sinks() { decode "$1" | jq -r '.sinks | keys | join(",")'; }

S1="add|s1|central|betterstack-logs-pull-s1|s1.eu-nbg-2.betterstackdata.com|abcdefghijklmnopqrstuvwx"
S2="add|s2|central|betterstack-logs-pull-s2|s2.us-west-2a.betterstackdata.com|bcdefghijklmnopqrstuvwxy"
S1_NEW_TOKEN="add|s1|central|betterstack-logs-pull-s1|s1.eu-nbg-2.betterstackdata.com|zzzzzzzzzzzzzzzzzzzzzzzz"

# --- 1. Changes to an existing config ---
ONE=$(forwarder_config "" "$S1")
TWO=$(forwarder_config "$ONE" "$S2")
[ "$(sinks "$TWO")" = "betterstack_s1,betterstack_s2" ] || fail "adding s2 to s1 gives $(sinks "$TWO")"
READDED=$(forwarder_config "$TWO" "$S1_NEW_TOKEN")
[ "$(sinks "$READDED")" = "betterstack_s1,betterstack_s2" ] || fail "adding s1 again gives $(sinks "$READDED")"
[ "$(decode "$READDED" | jq -r '.sinks.betterstack_s1.auth.token')" = "zzzzzzzzzzzzzzzzzzzzzzzz" ] ||
  fail "adding s1 again keeps its old token"
REMOVED=$(forwarder_config "$READDED" "remove|s1")
[ "$(sinks "$REMOVED")" = "betterstack_s2" ] || fail "removing s1 gives $(sinks "$REMOVED")"
[ -z "$(forwarder_config "$REMOVED" "remove|s2")" ] || fail "removing the last source leaves a config"
echo "ok: setup.sh adds, replaces and removes sources"

MANY=()
for i in $(seq 1 2000); do
  MANY+=("add|s$i|central|betterstack-logs-pull-s$i|s$i.eu-nbg-2.betterstackdata.com|$(openssl rand -hex 12)")
done
if forwarder_config "" "${MANY[@]}" > /dev/null 2>&1; then
  fail "a config of 2000 sources is not refused"
fi
echo "ok: setup.sh refuses a config over the size limit"

# --- 2. Same config, image and start command as Terraform ---
decode "$TWO" > "$WORK/setup.json"
cat > "$WORK/main.tf" <<EOF
module "v" {
  source      = "$ROOT/terraform/modules/vector-config"
  batch_count = 100
  forwards = {
    s1 = { project = "central", subscription = "betterstack-logs-pull-s1", ingesting_host = "s1.eu-nbg-2.betterstackdata.com", source_token = "abcdefghijklmnopqrstuvwx" }
    s2 = { project = "central", subscription = "betterstack-logs-pull-s2", ingesting_host = "s2.us-west-2a.betterstackdata.com", source_token = "bcdefghijklmnopqrstuvwxy" }
  }
}
EOF
terraform -chdir="$WORK" init -backend=false -input=false > /dev/null
echo 'nonsensitive(module.v.json)' | terraform -chdir="$WORK" console | jq -r . | jq -S . > "$WORK/terraform.json"
diff -u "$WORK/setup.json" "$WORK/terraform.json" || fail "setup.sh and Terraform generate different Vector configs"
echo "ok: setup.sh and Terraform generate the same Vector config"

TF_IMAGE="$(sed -n 's/^ *vector_image *= "\(.*\)"$/\1/p' "$FORWARDER_TF")"
SETUP_START="$(sed -n "s/^VECTOR_START='\(.*\)'$/\1/p" "$ROOT/setup.sh")"
TF_START="$(sed -n 's/^ *args *= \(\[.*\]\)$/\1/p' "$FORWARDER_TF" | jq -r '.[1]')"
[ "$TF_IMAGE" = "$VECTOR_IMAGE" ] || fail "setup.sh runs $VECTOR_IMAGE, Terraform $TF_IMAGE"
[ "$TF_START" = "$SETUP_START" ] || fail "setup.sh and Terraform start Vector differently"
echo "ok: setup.sh and Terraform run the same Vector image and start command"

# --- 3. Vector accepts the config, decoded the way the container decodes it ---
cp "$ROOT/test/vector_tests.yaml" "$WORK/"
docker run --rm -e BETTERSTACK_VECTOR_CONFIG="$TWO" -v "$WORK:/cfg:ro" --entrypoint sh "$VECTOR_IMAGE" -c \
  "${SETUP_START%%&& exec*} && vector validate --no-environment /tmp/vector.json && vector test /tmp/vector.json /cfg/vector_tests.yaml"
