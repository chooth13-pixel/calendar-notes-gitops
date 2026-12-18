# The image scan step, shared by pipeline.sh and scan-review.sh.
# Source it from the repo folder, after setting trivy to the tool to use.

# image_findings: scans an image for high and critical findings, with any further Trivy options given, such as an allow list or an output file.
# Use it as: image_findings "<image>" [<Trivy options>...]
image_findings() {
  local image=$1
  shift
  "$trivy" image --scanners vuln --severity HIGH,CRITICAL "$@" "$image"
}
