#!/usr/bin/env bash
# Checks the Vector config that setup.sh and the Terraform module generate:
#   1. both generators give the same config,
#   2. Vector accepts it,
#   3. the parse transform passes test/vector_tests.yaml.
# Needs python3, jq, terraform and docker. Nothing here calls Google or Better Stack.
#
# Usage: test/vector_test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VECTOR_IMAGE="$(sed -n 's/^VECTOR_IMAGE="\(.*\)"$/\1/p' "$ROOT/setup.sh")"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/vector-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

FORWARD="s1|my-project|betterstack-logs-pull-s1|s1.eu-nbg-2.betterstackdata.com|abcdefghijklmnopqrstuvwx"

eval "$(sed -n '/^vector_config() {$/,/^PY$/p' "$ROOT/setup.sh"; echo '}')"
BATCH_COUNT=100 vector_config "$FORWARD" | jq -S . >"$WORK/setup.json"

IFS='|' read -r SID PROJECT SUB HOST TOKEN <<<"$FORWARD"
cat >"$WORK/main.tf" <<EOF
module "v" {
  source      = "$ROOT/terraform/modules/vector-config"
  batch_count = 100
  forwards = {
    $SID = { project = "$PROJECT", subscription = "$SUB", ingesting_host = "$HOST", source_token = "$TOKEN" }
  }
}
EOF
terraform -chdir="$WORK" init -backend=false -input=false >/dev/null
echo 'nonsensitive(module.v.json)' | terraform -chdir="$WORK" console | jq -r . | jq -S . >"$WORK/terraform.json"

if ! diff -u "$WORK/setup.json" "$WORK/terraform.json"; then
  echo "FAIL: setup.sh and Terraform generate different Vector configs"
  exit 1
fi
echo "ok: setup.sh and Terraform generate the same Vector config"

TF_IMAGE="$(sed -n 's/^ *vector_image *= "\(.*\)"$/\1/p' "$ROOT/terraform/main.tf")"
SETUP_START="$(sed -n "s/^VECTOR_START='\(.*\)'$/\1/p" "$ROOT/setup.sh")"
TF_START="$(sed -n 's/^ *args *= \(\[.*\]\)$/\1/p' "$ROOT/terraform/main.tf" | jq -r '.[1]')"
if [ "$TF_IMAGE" != "$VECTOR_IMAGE" ] || [ "$TF_START" != "$SETUP_START" ]; then
  echo "FAIL: setup.sh and Terraform run a different Vector image or start command"
  exit 1
fi
echo "ok: setup.sh and Terraform run the same Vector image and start command"

cp "$ROOT/test/vector_tests.yaml" "$WORK/"
docker run --rm -v "$WORK:/cfg:ro" "$VECTOR_IMAGE" validate --no-environment /cfg/setup.json
docker run --rm -v "$WORK:/cfg:ro" "$VECTOR_IMAGE" test /cfg/setup.json /cfg/vector_tests.yaml
