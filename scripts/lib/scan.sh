# shellcheck shell=bash
# The image scan step, shared by pipeline.sh and scan-review.sh.
# Source it from the repo folder, after setting trivy to the tool to use, and after sourcing scripts/lib/registry.sh.
: "${trivy:?}" "${registry:?}" "${app_prefix:?}"

# The folder where the pipeline keeps the report of each app image, or test image, that failed its scan, so the scan review can add its findings after image cleanup has removed the image. Git ignores it.
# Reason: ShellCheck reads this file on its own, and only the scripts that source it use kept_reports.
# shellcheck disable=SC2034
readonly kept_reports="security/failed-scans"

# image_findings: scans an image for high and critical findings, with any further Trivy options given, such as an allow list or an output file. An app image or test image is always read from the local image registry, so Trivy names it by its registry address, as the VEX statements do, even when this machine's Docker holds a copy under another name, such as an app pipeline's own build.
# Use it as: image_findings "<image>" [<Trivy options>...]
image_findings() {
  local image=$1
  shift
  if [[ "$image" == "$registry/$app_prefix"* ]]; then
    "$trivy" image --scanners vuln --severity HIGH,CRITICAL --image-src remote "$@" "$image"
  else
    "$trivy" image --scanners vuln --severity HIGH,CRITICAL "$@" "$image"
  fi
}
