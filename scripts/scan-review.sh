#!/usr/bin/env bash
# Use it as: ./scripts/scan-review.sh

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

readonly kubectl="${KUBECTL:-kubectl}"
readonly trivy="${TRIVY:-trivy}"
readonly yq="${YQ:-yq}"

readonly decisions="security/exceptions.yaml"
work_dir="$(mktemp -d)"
readonly work_dir

IFS= read -r -d '' decisions_guide << 'GUIDE'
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

check_tool() {
  local name=$1 path=$2 setting=$3
  command -v "$path" > /dev/null && return 0
  echo "$name was not found at \"$path\". Install it, or name it in $setting (see README.md, Scan review)." >&2
  return 1
}

check_tools() {
  check_tool kubectl "$kubectl" KUBECTL && check_tool trivy "$trivy" TRIVY && check_tool yq "$yq" YQ
}

list_images() {
  local images
  images=$(third_party_images) || return 1
  [ -n "$images" ] || {
    echo "No third-party images found in prod/." >&2; return 1
  }
  app_images || return 1
  printf '%s\n' "$images"
}

for_each_image() {
  local step=$1 image count=0
  while read -r image; do
    count=$((count + 1))
    "$step" "$image" "$count" || return 1
  done < "$work_dir/images"
}

kept_report() {
  local repository=${1%:*} report
  for report in "$kept_reports"/*.json; do
    [ -f "$report" ] || continue
    [ "$("$yq" -p json -o yaml '.ArtifactName | sub(":[^:/]*$"; "")' "$report")" = "$repository" ] && {
      echo "$report"; return 0
    }
  done
  return 0
}

write_image_report() {
  local image=$1 number=$2 kept
  kept=$(kept_report "$image")
  if [ -n "$kept" ]; then
    echo "Using the report kept after a failed scan, $kept, in place of $image."
    cp "$kept" "$work_dir/$number.json"
    return
  fi
  image_findings "$image" --quiet --format json --output "$work_dir/$number.json"
}

# Reason: Trivy's title for a Go library's finding is its description cut off at about 70 characters.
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

current_findings() {
  local report
  for_each_image write_image_report || return 1
  for report in "$work_dir"/*.json; do finding_rows "$report" || return 1; done > "$work_dir/rows.jsonl"
  group_findings "$work_dir/rows.jsonl" > "$work_dir/now.yaml"
}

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

entry_counts() {
  local merged=$1
  "$yq" '
    [.images[].findings[]]
    | (map(select(.review_status == "kept")) | length | tostring) + " kept, "
      + (map(select(.action == "undecided")) | length | tostring) + " undecided"
  ' "$merged"
}

write_decisions() {
  local merged=$1
  GUIDE="$decisions_guide" "$yq" 'del(.images[].findings[].review_status) | . head_comment = strenv(GUIDE)' "$merged" > "$decisions"
}

previous_decisions() {
  [ -f "$decisions" ] && cat "$decisions" && return 0
  printf 'images: []\n'
}

update_decisions() {
  previous_decisions > "$work_dir/old.yaml" || return 1
  merge_decisions "$work_dir/now.yaml" "$work_dir/old.yaml" > "$work_dir/merged.yaml" || return 1
  dropped_entries "$work_dir/now.yaml" "$work_dir/old.yaml" && changed_entries "$work_dir/merged.yaml" && entry_counts "$work_dir/merged.yaml" || return 1
  write_decisions "$work_dir/merged.yaml"
}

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
