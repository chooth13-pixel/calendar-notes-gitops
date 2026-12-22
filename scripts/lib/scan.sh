# shellcheck shell=bash
: "${trivy:?}" "${registry:?}" "${app_prefix:?}"

# Reason: ShellCheck reads this file on its own, and only the scripts that source it use kept_reports.
# shellcheck disable=SC2034
readonly kept_reports="security/failed-scans"

image_findings() {
  local image=$1
  shift
  # Reason: without "--image-src remote", Trivy could read this machine's copy of an app image, and name it by another address than the VEX statements do.
  if [[ "$image" == "$registry/$app_prefix"* ]]; then
    "$trivy" image --scanners vuln --severity HIGH,CRITICAL --image-src remote "$@" "$image"
  else
    "$trivy" image --scanners vuln --severity HIGH,CRITICAL "$@" "$image"
  fi
}
