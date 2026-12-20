#!/usr/bin/env bash
#
# Runs a scan review of every image the real stack (prod/) names, each pinned app image and its test image at the same version included, the test image for findings with a fix only. When the pipeline kept the report of a newer version of an app image or test image whose scan failed, in security/failed-scans/, the review takes that report in place of scanning the pinned version, as image cleanup has removed the failed version: it scans them with no exceptions, and updates the decisions file, security/exceptions.yaml, for a person to decide on each high and critical finding: upgrade, fix, replace, mitigate, mark it not affected, or accept it for now. It leaves out the app images.
#
#   Decisions file: security/exceptions.yaml, grouped by image, one entry per finding. A new finding is added as an undecided draft. A decided one keeps its decision, unless its packages or files changed, which makes it undecided again, keeping its reason, and its earlier action in previous_action until it is decided again. A finding that is gone is dropped.
#   Summary:        the entries added, reopened and dropped, and how many are kept and still undecided.
#
# It needs kubectl, yq, Trivy and the internet, but no cluster. It commits nothing.
#
# Use it as: ./scripts/scan-review.sh
# Its script conventions are in SCRIPTS.md.

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

# The kubectl, trivy and yq to use. KUBECTL, TRIVY and YQ can name other ones, such as copies that are not on the PATH.
readonly kubectl="${KUBECTL:-kubectl}"
readonly trivy="${TRIVY:-trivy}"
readonly yq="${YQ:-yq}"

readonly decisions="security/exceptions.yaml"
readonly work_dir="$(mktemp -d)"

IFS= read -r -d '' decisions_guide <<'GUIDE'
The scan review decisions: one entry per high or critical finding, grouped by image. ./scripts/scan-review.sh adds and drops entries and fills in the scan fields; a person fills in the decision fields; ./scripts/exceptions.sh then writes the exception files from the decided entries.

Scan fields:
image: the image, without its tag. version: its tag.
chart: the Helm chart that brings the image in, with its version; empty when no chart does, as for every image here, which the kustomize files name directly, so a fix changes the image tag.
finding: the ID of the finding, such as a CVE.
title: what the finding is: Trivy's title, or the first sentence of its description when Trivy's title is missing or cut off.
description: what the finding is, in full, as Trivy describes it; empty when Trivy gives none.
severity: HIGH or CRITICAL, as Trivy rates it.
packages: each vulnerable package by its full ID at its installed version, such as pkg:apk/alpine/busybox@1.37.0-r32. When these or the files change, a decided entry becomes undecided again.
files: for a program with the vulnerable library built in, the files in the image that hold it, such as usr/local/bin/traefik; empty for system packages. An accepted entry names these files in the allow list, or its packages when empty.
fixed_in: the versions with the fix, as Trivy reports them; empty when none exists yet.

Decision fields:
impact: what the finding could do here, such as a crash.
risk: how likely and how bad that is here, such as reachable only from inside the cluster.
action: undecided, upgrade, fix, replace, mitigate, not-affected or accept. not-affected writes a statement in vex.openvex.json, and accept an entry in .trivyignore.yaml; the others write no exception, so the scan still stops on the finding.
previous_action: the action a decided entry had before the review made it undecided again, as its packages or files changed, filled in by the review; empty once the entry is decided again.
reason: why the action fits. It becomes the impact_statement of the VEX statement, or the statement of the allow list entry.
justification: for not-affected only, an OpenVEX justification, such as vulnerable_code_not_in_execute_path.
until: for accept only, the date the allow list entry ends, after which the scan stops on the finding again.
reviewed: the date the decision was last reviewed.
GUIDE
readonly decisions_guide

source scripts/lib/registry.sh
source scripts/lib/images.sh
source scripts/lib/scan.sh

# check_tool: fails, with a message, when a tool the review needs can't be found.
# Use it as: check_tool "<name>" "<path>" "<setting>"
check_tool() {
  local name=$1 path=$2 setting=$3
  command -v "$path" > /dev/null && return 0
  echo "$name was not found at \"$path\". Install it, or name it in $setting (see README.md, Scan review)." >&2
  return 1
}

# check_tools: fails at the first tool the review needs that can't be found.
check_tools() {
  check_tool kubectl "$kubectl" KUBECTL && check_tool trivy "$trivy" TRIVY && check_tool yq "$yq" YQ
}

# list_images: prints each pinned app image by its version and its test image, followed by " --ignore-unfixed", then every third-party image the real stack names, once each. It fails when a file does not build, or when no third-party image is found, because the real stack always names some.
list_images() {
  local images
  images=$(third_party_images) || return 1
  [ -n "$images" ] || { echo "No third-party images found in prod/." >&2; return 1; }
  app_images || return 1
  printf '%s\n' "$images"
}

# for_each_image: runs a step for each image in the work folder's image list, numbered in order, with the Trivy option that follows the image, if any.
# Use it as: for_each_image <step>, which is called as: <step> "<image>" "<number>" ["<Trivy option>"]
for_each_image() {
  local step=$1 image extra count=0
  while read -r image extra; do
    count=$((count + 1))
    "$step" "$image" "$count" ${extra:+"$extra"} || return 1
  done < "$work_dir/images"
}

# kept_report: prints the path of the report the pipeline kept for an image's repository after a failed scan, or nothing when there is none.
# Use it as: kept_report "<image>"
kept_report() {
  local repository=${1%:*} report
  for report in "$kept_reports"/*.json; do
    [ -f "$report" ] || continue
    [ "$("$yq" -p json -o yaml '.ArtifactName | sub(":[^:/]*$"; "")' "$report")" = "$repository" ] && { echo "$report"; return 0; }
  done
  return 0
}

# findings_step: writes one image's findings, with no allow list or VEX file, to the work folder as a Trivy report, or copies the report the pipeline kept for its repository after a failed scan.
# Use it as: findings_step "<image>" "<number>" ["<Trivy option>"]
findings_step() {
  local image=$1 number=$2 extra=${3:-} kept
  kept=$(kept_report "$image")
  if [ -n "$kept" ]; then
    echo "Using the report kept after a failed scan, $kept, in place of $image."
    cp "$kept" "$work_dir/$number.json"
    return
  fi
  image_findings "$image" --quiet --format json --output "$work_dir/$number.json" ${extra:+"$extra"}
}

# finding_rows: prints one JSON line per finding and package in a Trivy report, with its image, finding, title (Trivy's, or the first sentence of the description when Trivy's is missing or cut off with " ..."), description, severity, package (its full ID, without qualifiers such as the distro, or name@version when Trivy gives no full ID), fixed version, and, for a program's own libraries, the file in the image.
# Reason: Trivy's title for a Go library's finding is its description cut off at about 70 characters.
# Use it as: finding_rows "<Trivy report>"
finding_rows() {
  local report=$1
  "$yq" -p json -o json -I0 '
    .ArtifactName as $image
    | [
        .Results[]
        | .Target as $target
        | .Class as $class
        | (.Vulnerabilities // [])[]
        | {
            "image": $image,
            "finding": .VulnerabilityID,
            "title": (if ((.Title // "") == "" or ((.Title // "") | test(" \\.\\.\\.$"))) then ((.Description // "") | split("\n") | (.[0] // "") | sub("\\. .*$"; ".")) else .Title end),
            "description": (.Description // ""),
            "severity": .Severity,
            "package": ((.PkgIdentifier.PURL // (.PkgName + "@" + .InstalledVersion)) | sub("\\?.*$"; "")),
            "fixed": (.FixedVersion // ""),
            "file": (if $class == "lang-pkgs" then $target else "" end)
          }
      ]
    | .[]
  ' "$report"
}

# group_findings: reads finding rows, as finding_rows prints them, and prints them in the decisions file's layout: one group per image, with an empty chart, as no chart brings in any image here, one entry per finding, with sorted lists, and no decisions yet.
# Use it as: group_findings "<file of finding rows>"
group_findings() {
  local rows=$1
  "$yq" -p json -o yaml eval-all '
    [.]
    | group_by(.image)
    | map({
        "image": (.[0].image | sub(":[^:/]*$"; "")),
        "version": (.[0].image | capture(":(?<v>[^:/]*)$").v),
        "chart": "",
        "findings": (
          group_by(.finding)
          | map({
              "finding": .[0].finding,
              "title": .[0].title,
              "description": .[0].description,
              "severity": .[0].severity,
              "packages": (map(.package) | unique | sort),
              "files": (map(.file) | map(select(. != "")) | unique | sort),
              "fixed_in": (map(.fixed) | map(select(. != "")) | unique | sort)
            })
        )
      })
    | {"images": .}
  ' "$rows"
}

# current_findings: scans every image, and writes today's findings, in the decisions file's layout, to the work folder.
current_findings() {
  local report
  for_each_image findings_step || return 1
  for report in "$work_dir"/*.json; do finding_rows "$report" || return 1; done > "$work_dir/rows.jsonl"
  group_findings "$work_dir/rows.jsonl" > "$work_dir/now.yaml"
}

# merge_decisions: prints today's findings, each with its decision from the previous decisions file, and a review_status: added (a new undecided entry), kept, or reopened (undecided again, as its packages or files changed, keeping its reason, with its earlier action in previous_action).
# Use it as: merge_decisions "<today's findings>" "<previous decisions file>"
merge_decisions() {
  local now=$1 previous=$2
  PREVIOUS="$previous" "$yq" '
    load(strenv(PREVIOUS)) as $old
    | .images[] |= (
        .image as $image
        | .findings[] |= (
            . as $entry
            | [
                ($old.images // [])[]
                | select(.image == $image)
                | .findings[]
                | select(.finding == $entry.finding)
              ] as $match
            | (
                if ($match | length) == 0 then
                  {"impact": "", "risk": "", "action": "undecided", "previous_action": "", "reason": "", "justification": "", "until": "", "reviewed": "", "review_status": "added"}
                else
                  ($match[0] | pick(["impact", "risk", "action", "previous_action", "reason", "justification", "until", "reviewed"]))
                  + (
                      if $match[0].action != "undecided" and (($match[0].packages | sort | join(",")) != ($entry.packages | sort | join(",")) or (($match[0].files // []) | sort | join(",")) != ($entry.files | sort | join(","))) then
                        {"action": "undecided", "previous_action": $match[0].action, "review_status": "reopened"}
                      else
                        {"previous_action": (if $match[0].action == "undecided" then ($match[0].previous_action // "") else "" end), "review_status": "kept"}
                      end
                    )
                end
              ) as $decision
            | $entry + $decision
          )
      )
  ' "$now"
}

# dropped_entries: prints each entry of the previous decisions file whose finding is gone today, as "dropped <image> <finding>".
# Use it as: dropped_entries "<today's findings>" "<previous decisions file>"
dropped_entries() {
  local now=$1 previous=$2
  PREVIOUS="$previous" "$yq" '
    load(strenv(PREVIOUS)) as $old
    | [.images[] | .image as $image | .findings[] | $image + " " + .finding] as $today
    | [($old.images // [])[] | .image as $image | .findings[] | $image + " " + .finding] - $today
    | .[]
    | "dropped " + .
  ' "$now"
}

# changed_entries: prints each merged entry that was added or reopened, as "<review_status> <image> <finding>".
# Use it as: changed_entries "<merged decisions>"
changed_entries() {
  local merged=$1
  "$yq" '
    .images[]
    | .image as $image
    | .findings[]
    | select(.review_status != "kept")
    | .review_status + " " + $image + " " + .finding
  ' "$merged"
}

# entry_counts: prints how many merged entries are kept, and how many are still undecided, as "<n> kept, <m> undecided".
# Use it as: entry_counts "<merged decisions>"
entry_counts() {
  local merged=$1
  "$yq" '
    [.images[].findings[]]
    | (map(select(.review_status == "kept")) | length | tostring) + " kept, "
      + (map(select(.action == "undecided")) | length | tostring) + " undecided"
  ' "$merged"
}

# write_decisions: writes the merged decisions as the decisions file, without their review_status, and with the guide as its head comment.
# Use it as: write_decisions "<merged decisions>"
write_decisions() {
  local merged=$1
  GUIDE="$decisions_guide" "$yq" 'del(.images[].findings[].review_status) | . head_comment = strenv(GUIDE)' "$merged" > "$decisions"
}

# previous_decisions: prints the decisions file, or an empty one before the first review.
previous_decisions() {
  [ -f "$decisions" ] && cat "$decisions" && return 0
  printf 'images: []\n'
}

# update_decisions: gives today's findings their decisions, prints the summary, and writes the decisions file.
update_decisions() {
  previous_decisions > "$work_dir/old.yaml" || return 1
  merge_decisions "$work_dir/now.yaml" "$work_dir/old.yaml" > "$work_dir/merged.yaml" || return 1
  dropped_entries "$work_dir/now.yaml" "$work_dir/old.yaml" && changed_entries "$work_dir/merged.yaml" && entry_counts "$work_dir/merged.yaml" || return 1
  write_decisions "$work_dir/merged.yaml"
}

# review: scans every image and updates the decisions file.
review() {
  list_images > "$work_dir/images" && current_findings && update_decisions
}

main() {
  check_tools || exit 1
  mkdir -p security
  review || exit 1
  echo "Updated $decisions."
}

trap 'rm -rf "$work_dir"' EXIT
trap 'exit 130' INT
main
