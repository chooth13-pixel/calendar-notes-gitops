#!/usr/bin/env bash
# Use it as: ./scripts/exceptions.sh [--check]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

readonly yq="${YQ:-yq}"

readonly decisions="security/exceptions.yaml"
readonly allow_list=".trivyignore.yaml"
readonly vex_file="vex.openvex.json"
work_dir="$(mktemp -d)"
readonly work_dir

readonly allow_list_guide='Made by ./scripts/exceptions.sh from security/exceptions.yaml: edit that file, not this one.
The allow list of the third-party image scan: high or critical findings whose risky code does run here, reviewed and accepted for now. Trivy skips each one until its end date, after which it stops the run again. Each entry names the files in the image (paths) for a program'"'"'s own libraries, or the packages (purls) for system packages, so the same finding elsewhere still stops the run.'

# Reason: an allow list entry is not tied to an image, so it would also skip the finding in another image before anyone decided on it there.
allow_list_entries() {
  GUIDE="$allow_list_guide" "$yq" '
    [
      .images[].findings[]
      | select(.action != "accept" and .action != "not-affected")
      | {"finding": .finding, "items": (.packages + .files)}
    ] as $open
    | [
      .images[].findings[]
      | select(.action == "accept" and (.until // "" | tostring) != "")
      | . as $entry
      | [$open[] | select(.finding == $entry.finding) | .items[]] as $others
      | select(($others - ($entry.packages + $entry.files) | length) == ($others | length))
      | {"id": .finding, "statement": .reason}
        + (if (.files | length) > 0 then {"paths": .files} else {"purls": .packages} end)
        + {"expired_at": (.until | tostring | . tag = "!!timestamp")}
    ]
    | {"vulnerabilities": .}
    | .. style = ""
    | . head_comment = strenv(GUIDE)
  ' "$decisions"
}

vex_statements() {
  "$yq" -o json '
    [
      .images[]
      | .image as $image
      | (
          $image
          | (if test("^[^/]*[.:][^/]*/") then . else "docker.io/" + . end)
          | sub("^docker[.]io/([^/]*)$"; "docker.io/library/${1}")
          | sub("^docker[.]io/"; "index.docker.io/")
        ) as $repository
      | .findings[]
      | select(.action == "not-affected" and (.justification // "") != "")
      | {
          "vulnerability": {"name": .finding},
          "products": [
            {
              "@id": "pkg:oci/" + ($repository | sub(".*/"; "")) + "?repository_url=" + $repository,
              "subcomponents": (.packages | map({"@id": .}))
            }
          ],
          "status": "not_affected",
          "justification": .justification,
          "impact_statement": .reason
        }
    ] as $statements
    | [.images[].findings[] | select(.action == "not-affected" and (.justification // "") != "") | .reviewed // "" | tostring | select(. != "")] | sort as $dates
    | {
        "@context": "https://openvex.dev/ns/v0.2.0",
        "@id": "urn:calendar-notes-gitops:vex:third-party-images",
        "author": "calendar-notes-gitops maintainers",
        "tooling": "scripts/exceptions.sh"
      }
    + (if ($dates | length) > 0 then {"timestamp": $dates[-1] + "T00:00:00Z"} else {} end)
    + {"version": 1, "statements": $statements}
  ' "$decisions"
}

write_exceptions() {
  local folder=$1
  allow_list_entries > "$folder/$allow_list" && vex_statements > "$folder/$vex_file"
}

check_exceptions() {
  local file result=0
  write_exceptions "$work_dir" || return 1
  for file in "$allow_list" "$vex_file"; do
    diff -u --label "$file" --label "$file, from $decisions" "$file" "$work_dir/$file" || result=1
  done
  [ "$result" = 0 ] && return 0
  echo "The scan exceptions don't match $decisions. Run ./scripts/exceptions.sh, and commit the files it writes." >&2
  return 1
}

main() {
  if [ "${1:-}" = "--check" ]; then
    check_exceptions || exit 1
    echo "The scan exceptions match $decisions."
    return 0
  fi
  mkdir "$work_dir/new" && write_exceptions "$work_dir/new" || exit 1
  mv "$work_dir/new/$allow_list" "$work_dir/new/$vex_file" . || exit 1
  echo "Wrote $allow_list and $vex_file from $decisions."
}

trap 'rm -rf "$work_dir"' EXIT
trap 'exit 130' INT
main "$@"
