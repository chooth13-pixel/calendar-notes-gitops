#!/usr/bin/env bash
# Lints the repo's own shell scripts with ShellCheck and checks their layout with shfmt, with the settings in .shellcheckrc and .editorconfig. bats and its helpers, which come as git submodules, are left out. It fails when a script has a finding or a layout change, and shows each one. When either tool is missing, it skips with a warning and passes, unless REQUIRE_SHELL_TOOLS is 1, as every pipeline sets it, or it was asked to fix: then it fails.
# Use it as: ./scripts/shell-checks.sh
# In a pipeline, use it as: REQUIRE_SHELL_TOOLS=1 ./scripts/shell-checks.sh
# To fix the layout in place, use it as: ./scripts/shell-checks.sh --fix
# Name the tools in SHELLCHECK and SHFMT when they are not on the PATH.

cd "$(dirname "$0")/.." || exit 1

trap 'exit 130' INT

readonly shellcheck="${SHELLCHECK:-shellcheck}"
readonly shfmt="${SHFMT:-shfmt}"

# check_tool: fails, with a message, when a tool can't be found.
# Use it as: check_tool "<name>" "<command>" "<setting>"
check_tool() {
  local name=$1 tool=$2 setting=$3
  command -v "$tool" > /dev/null && return 0
  echo "$name was not found at \"$tool\". Install it, or name it in $setting (see README.md, Pipeline)." >&2
  return 1
}

# shell_files: prints the shell scripts among the files read from standard input, one per line. shfmt knows a script by its .sh or .bash name, or by its first line.
shell_files() {
  local file
  while IFS= read -r file; do
    [ -f "$file" ] && "$shfmt" -f "$file"
  done
  return 0
}

tools_found=1
check_tool ShellCheck "$shellcheck" SHELLCHECK || tools_found=0
check_tool shfmt "$shfmt" SHFMT || tools_found=0
if [ "$tools_found" = 0 ]; then
  [ "${REQUIRE_SHELL_TOOLS:-}" != 1 ] && [ "${1:-}" != --fix ] || exit 1
  echo "WARNING: the shell checks were skipped. Install the missing tool to turn them on." >&2
  exit 0
fi

files=()
while IFS= read -r file; do files+=("$file"); done < <(git ls-files --cached --others --exclude-standard | shell_files)
[ ${#files[@]} -gt 0 ] || exit 0

[ "${1:-}" != --fix ] || exec "$shfmt" -w "${files[@]}"

result=0
"$shellcheck" "${files[@]}" || result=1
"$shfmt" -d "${files[@]}" || result=1
exit "$result"
