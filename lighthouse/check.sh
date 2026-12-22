#!/usr/bin/env bash
# Use it as: /budget/check.sh <address>

# Reason: "lhci autorun" would upload the reports to a public server when an upload target is set, so the steps run one by one, with no upload.

set -euo pipefail

readonly address=$1
readonly config=/budget/web.json

lhci collect --config="$config" --url="$address"
node /budget/summary.js "$config"
lhci assert --config="$config"
