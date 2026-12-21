#!/usr/bin/env bash
# Checks commit messages against Conventional Commits: a type, then an optional scope in brackets, an optional "!" for a breaking change, ": " and a short summary, such as "feat: add the week view" or "fix(security): escape event titles". Git's own merge messages, which start with "Merge ", are let through.
# Use it as: scripts/commit-message.sh <file holding the message>
# To check every commit in a range, use it as: scripts/commit-message.sh --range main..HEAD

set -uo pipefail

readonly types="feat|fix|docs|test|refactor|perf|ci|chore|build|style|revert"
readonly pattern="^($types)(\([a-z0-9-]+\))?!?: [^ ]"
readonly example='Start it with a type and a short summary, such as "feat: add the week view" or "fix(security): escape event titles". Types: feat, fix, docs, test, refactor, perf, ci, chore, build, style and revert.'

# follows_rule: succeeds when a message's first line has a type, or is git's own merge message.
# Use it as: follows_rule "<first line>"
follows_rule() {
  local subject=$1
  [[ $subject == "Merge "* || $subject =~ $pattern ]]
}

# first_line: prints the first line of a message file, skipping git's "#" comment lines and blank lines, as git does when it saves the message.
# Use it as: first_line "<file>"
first_line() {
  local file=$1
  sed -n '/^#/d; /[^[:space:]]/{p;q;}' "$file"
}

# check_file: fails, with an example, when the message in the file has no type.
# Use it as: check_file "<file>"
check_file() {
  local file=$1 subject
  subject=$(first_line "$file")
  follows_rule "$subject" && return 0
  echo "The commit message \"$subject\" has no type. $example" >&2
  return 1
}

# bad_commits: prints each commit in the range whose message has no type, as "<short hash> <first line>".
# Use it as: bad_commits "<range>"
bad_commits() {
  local range=$1 hash subject
  git log --format='%h %s' "$range" | while read -r hash subject; do
    follows_rule "$subject" || echo "$hash $subject"
  done
}

# check_range: fails, naming each commit whose message has no type, when the range holds any.
# Use it as: check_range "<range>"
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
