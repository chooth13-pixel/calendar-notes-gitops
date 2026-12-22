#!/usr/bin/env bash

set -uo pipefail

readonly types="feat|fix|docs|test|refactor|perf|ci|chore|build|style|revert"
readonly pattern="^($types)(\([a-z0-9-]+\))?!?: [^ ]"
readonly example='Start it with a type and a short summary, such as "feat: add the week view" or "fix(security): escape event titles". Types: feat, fix, docs, test, refactor, perf, ci, chore, build, style and revert.'

has_type() {
  local subject=$1
  [[ $subject == "Merge "* || $subject =~ $pattern ]]
}

first_line() {
  local file=$1
  sed -n '/^#/d; /[^[:space:]]/{p;q;}' "$file"
}

check_file() {
  local file=$1 subject
  subject=$(first_line "$file")
  has_type "$subject" && return 0
  echo "The commit message \"$subject\" has no type. $example" >&2
  return 1
}

bad_commits() {
  local range=$1 hash subject
  git log --format='%h %s' "$range" | while read -r hash subject; do
    has_type "$subject" || echo "$hash $subject"
  done
}

check_range() {
  local range=$1 bad
  bad=$(bad_commits "$range")
  [ -z "$bad" ] && echo "Every commit message has a type." && return 0
  printf '%s\n' "These commits have no type in their message:" "$bad" "Reword each one. $example"
  return 1
}

case ${1:-} in
  --range) check_range "${2:?Give the range, such as main..HEAD.}" ;;
  "")
    echo "Use it as: scripts/commit-message.sh <file holding the message>, or --range <range>" >&2; exit 2
    ;;
  *) check_file "$1" ;;
esac
