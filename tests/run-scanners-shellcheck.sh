#!/usr/bin/env bash
# run-scanners.sh must pass every kind of shell script it knows to ShellCheck: *.sh, *.bash and
# *.command (the scripts macOS runs on a double-click). A script it leaves out is not reported as
# skipped, so the summary would look clean.
#
#   bash tests/run-scanners-shellcheck.sh [path/to/run-scanners.sh]
#
# Needs git, python3 and ShellCheck, no network. Nothing is kept outside the test's temporary folder.
# The flawed scripts and the sh -c snippet hold $1 in single quotes on purpose.
# shellcheck disable=SC2016
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="${1:-$here/../skills/appsec-review/scripts/run-scanners.sh}"
script="$(cd "$(dirname "$script")" && pwd)/$(basename "$script")"

tmp="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT

# Only ShellCheck on the PATH: the other scanners have their own tests, and some use the network.
mkdir -p "$tmp/bin"
for tool in git python3 shellcheck; do
  bin="$(command -v "$tool")" || { echo "$tool is needed" >&2; exit 2; }
  ln -s "$bin" "$tmp/bin/$tool"
done
export PATH="$tmp/bin:/usr/bin:/bin"

fails=0
check() { # description, command...
  local what="$1"; shift
  if "$@"; then echo "ok   $what"; else echo "FAIL $what"; fails=$((fails + 1)); fi
}
new_repo() { mkdir -p "$tmp/$1" && git init -q --template= "$tmp/$1"; }
scan() { bash "$script" "$tmp/$1" "$tmp/out-$1" --offline > "$tmp/summary-$1" 2>&1; }
flawed() { printf '#!/bin/bash\necho $1\n' > "$1"; } # unquoted expansion: SC2086
reported() { # repository, code, file
  python3 -I - "$tmp/out-$1/shellcheck.json" "$2" "$tmp/$1/$3" <<'EOF' 2>/dev/null
import json, sys
path, code, name = sys.argv[1:]
sys.exit(not any(c["code"] == int(code) and c["file"] == name for c in json.load(open(path))))
EOF
}
summary() { grep -qE "^shellcheck +$2" "$tmp/summary-$1"; } # repository, status

# .command files alone: nothing else in the repository makes ShellCheck run.
new_repo only
flawed "$tmp/only/deploy.command"
scan only
check "only a .command file: ShellCheck runs" summary only ran
check "only a .command file: its finding is reported" reported only 2086 deploy.command

# Every extension side by side, and names a shell could split or expand.
new_repo mixed
mkdir -p "$tmp/mixed/tools" "$tmp/mixed/node_modules/dep"
flawed "$tmp/mixed/a.sh"
flawed "$tmp/mixed/b.bash"
flawed "$tmp/mixed/tools/Start My App.command"
flawed "$tmp/mixed/node_modules/dep/c.command"
printf '#!/bin/zsh\necho $1\n' > "$tmp/mixed/z.command"
scan mixed
check ".sh reported" reported mixed 2086 a.sh
check ".bash reported" reported mixed 2086 b.bash
check ".command reported, spaces in its name" reported mixed 2086 "tools/Start My App.command"
check ".command written for zsh: ShellCheck says it cannot read it (SC1071)" reported mixed 1071 z.command
check "node_modules left out" sh -c '! grep -q node_modules "$1"' _ "$tmp/out-mixed/shellcheck.json"

# No shell script: said so, and no output that looks like a clean scan.
new_repo none
echo "no script here" > "$tmp/none/README.md"
scan none
check "no shell script: not relevant" summary none "not relevant"
check "no shell script: no output file" test ! -e "$tmp/out-none/shellcheck.json"

if [ "$fails" -ne 0 ]; then
  echo "$fails check(s) failed"
  echo "--- summaries"; cat "$tmp"/summary-*
  exit 1
fi
echo "all checks passed"
