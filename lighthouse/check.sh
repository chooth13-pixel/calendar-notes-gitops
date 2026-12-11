#!/usr/bin/env bash
#
# Checks the web app's load-time budget, inside the Lighthouse image built from the Dockerfile here: Lighthouse loads the page a few times on its phone-like slow network, then each budgeted number's middle result is shown next to its limit, then it fails when any number is over its limit.
# The pipeline runs it with this folder mounted at /budget.
# Use it as: /budget/check.sh <address>
#
# The steps run one by one, with no upload, so the reports stay in the container and go with it. lhci autorun would upload them to a public server when an upload target is set.

set -euo pipefail

readonly address=$1
readonly config=/budget/web.json

lhci collect --config="$config" --url="$address"
node /budget/summary.js "$config"
lhci assert --config="$config"
