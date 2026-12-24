#!/usr/bin/env bash
# gitleaks, Semgrep and Checkov have no option that turns off the settings files of the scanned
# repository, so run-scanners.sh gives them a copy without these files. The repository must not be
# able to keep a settings file in front of the scanner by the way it lays out its folders: a folder
# nobody can read, a read-only folder, a file name that differs only by its case. An unreadable
# folder must not make a scanner look irrelevant either.
#
#   bash tests/run-scanners-hidden-settings.sh [path/to/run-scanners.sh]
#
# Uses stand-in scanners that only say whether they could open a settings file, the way the real
# ones do: by its exact name, on the same file system. Needs git and python3, no network. Nothing is
# kept outside the test's temporary folder. The different-case checks only mean something on a file
# system that ignores case (macOS and Windows by default): elsewhere they are skipped.
# The stand-ins and the sh -c snippets hold their variables in single quotes on purpose.
# shellcheck disable=SC2016
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="${1:-$here/../skills/appsec-review/scripts/run-scanners.sh}"
script="$(cd "$(dirname "$script")" && pwd)/$(basename "$script")"
[ "$(id -u)" -ne 0 ] || { echo "run it as a normal user: root reads every folder" >&2; exit 2; }

tmp="$(cd "$(mktemp -d)" && pwd -P)"
trap 'chmod -R u+rwX "$tmp"; rm -rf "$tmp"' EXIT

# --- Stand-in scanners ------------------------------------------------------------------------
mkdir -p "$tmp/bin" "$tmp/bin-nochmod" "$tmp/home"
for tool in git python3; do
  bin="$(command -v "$tool")" || { echo "$tool is needed" >&2; exit 2; }
  ln -s "$bin" "$tmp/bin/$tool"
done
# Each one appends what it could see to $SEEN: "<scanner> obeyed" or "<scanner> clean".
cat > "$tmp/bin/semgrep" <<'EOF'
#!/bin/bash
target="${!#}"
while [ $# -gt 0 ]; do [ "$1" = --output ] && printf '{"results": []}\n' > "$2"; shift; done
state=clean
while IFS= read -r d; do [ -f "$d/.semgrepignore" ] && state=obeyed; done < <(find "$target" -type d 2>/dev/null)
echo "semgrep $state" >> "$SEEN"
EOF
cat > "$tmp/bin/checkov" <<'EOF'
#!/bin/bash
target=.
while [ $# -gt 0 ]; do [ "$1" = -d ] && target="$2"; shift; done
state=clean
for f in "$target"/.checkov.yaml "$target"/.checkov.yml ./.checkov.yaml ./.checkov.yml; do [ -f "$f" ] && state=obeyed; done
echo "checkov $state" >> "$SEEN"
echo '[]'
EOF
cat > "$tmp/bin/gitleaks" <<'EOF'
#!/bin/bash
state=clean
[ -f ./.gitleaksignore ] && state=obeyed
echo "gitleaks $state" >> "$SEEN"
EOF
printf '#!/bin/bash\necho "[]"\n' > "$tmp/bin/shellcheck"
chmod +x "$tmp/bin/semgrep" "$tmp/bin/checkov" "$tmp/bin/gitleaks" "$tmp/bin/shellcheck"
# A chmod that does nothing: the copy keeps its read-only folders, so the clean-up cannot work.
printf '#!/bin/bash\nexit 0\n' > "$tmp/bin-nochmod/chmod"
chmod +x "$tmp/bin-nochmod/chmod"

fails=0
check() { # description, command...
  local what="$1"; shift
  if "$@"; then echo "ok   $what"; else echo "FAIL $what"; fails=$((fails + 1)); fi
}
new_repo() { # name
  mkdir -p "$tmp/$1/app" && git init -q --template= "$tmp/$1"
  printf 'locals {}\n' > "$tmp/$1/main.tf"
}
scan() { # name, folder put first on the PATH (optional)
  SEEN="$tmp/seen-$1" HOME="$tmp/home" PATH="${2:+$2:}$tmp/bin:/usr/bin:/bin" \
    bash "$script" "$tmp/$1" "$tmp/out-$1" > "$tmp/summary-$1" 2>&1
}
clean() { grep -qx "$2 clean" "$tmp/seen-$1" && ! grep -qx "$2 obeyed" "$tmp/seen-$1"; } # name, scanner
never_obeyed() { ! grep -qs "$2 obeyed" "$tmp/seen-$1"; }                                # name, scanner
summary() { grep -qE "^$2 +$3" "$tmp/summary-$1"; }                                       # name, scanner, status
untouched() { test -z "$(git -C "$tmp/$1" status --porcelain)"; }
commit() { git -C "$tmp/$1" add -A && git -C "$tmp/$1" -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false commit -q -m init; }
settings() { # name: plain settings files at the root
  printf 'main.tf\n' > "$tmp/$1/.semgrepignore"
  printf 'skip-check:\n  - CKV_AWS_24\n' > "$tmp/$1/.checkov.yaml"
  printf 'main.tf:rule:1\n' > "$tmp/$1/.gitleaksignore"
}
# Unreadable folders at every level down to the last one, so that a search meets some of them
# before what it looks for, whatever the order the file system lists them in.
closed_folders() { # folder, depth
  local d="$1" level i
  for ((level = 0; level < $2; level++)); do
    for i in 1 2 3 4 5 6 7 8; do mkdir -p "$d/$i.closed" && chmod 000 "$d/$i.closed"; done
    d="$d/sub"; mkdir -p "$d"
  done
}

# --- The plain case, as a control -------------------------------------------------------------
new_repo plain; settings plain; commit plain
scan plain
for s in semgrep checkov gitleaks; do check "plain settings files: $s does not see them" clean plain "$s"; done
check "plain settings files: the repository is left untouched" untouched plain

# --- Unreadable folders -----------------------------------------------------------------------
new_repo closed; settings closed
closed_folders "$tmp/closed" 4
printf 'main.tf\n' > "$tmp/closed/sub/sub/sub/sub/.semgrepignore"
printf '#!/bin/sh\n' > "$tmp/closed/sub/sub/sub/sub/deploy.sh"
scan closed
for s in semgrep checkov gitleaks; do check "unreadable folders: $s does not see the settings files" clean closed "$s"; done
check "unreadable folders: a shell script behind them is still found" summary closed shellcheck ran

# --- Read-only folder -------------------------------------------------------------------------
new_repo readonly; settings readonly
printf 'main.tf\n' > "$tmp/readonly/app/.semgrepignore"
commit readonly
chmod 555 "$tmp/readonly/app"
scan readonly
check "read-only folder: semgrep does not see its settings file" clean readonly semgrep
check "read-only folder: no working copy left behind" test ! -e "$tmp/out-readonly/.semgrep-work"
check "read-only folder: the repository keeps its rights" test ! -w "$tmp/readonly/app"
check "read-only folder: the repository is left untouched" untouched readonly

# --- When the settings file cannot be removed from the copy, the scanner must not run ---------
rm -f "$tmp/seen-readonly"
scan readonly "$tmp/bin-nochmod"
check "clean-up impossible: semgrep never sees the settings file" never_obeyed readonly semgrep
check "clean-up impossible: the summary says NOT RUN" summary readonly semgrep "NOT RUN"

# --- A folder that has the name of a settings file is code, not settings ----------------------
new_repo folder
mkdir "$tmp/folder/.semgrepignore" && printf 'x = 1\n' > "$tmp/folder/.semgrepignore/hidden.py"
printf 'main.tf\n' > "$tmp/folder/app/.semgrepignore"
commit folder
mkdir "$tmp/bin-look"
printf '#!/bin/bash\n[ -f "${!#}/.semgrepignore/hidden.py" ] && echo "folder kept" >> "$SEEN"\n' > "$tmp/bin-look/semgrep"
chmod +x "$tmp/bin-look/semgrep"
scan folder "$tmp/bin-look"
check "a folder named .semgrepignore is still scanned" grep -qx "folder kept" "$tmp/seen-folder"

# --- Links: what they point to, outside the repository, must keep its rights and its files -------
mkdir "$tmp/outside" && printf 'main.tf\n' > "$tmp/outside/.semgrepignore"
printf 'mine\n' > "$tmp/outside/file" && chmod 400 "$tmp/outside/file"
new_repo links; settings links
ln -s "$tmp/outside" "$tmp/links/app/folder" && ln -s "$tmp/outside/file" "$tmp/links/app/file"
rm "$tmp/links/.semgrepignore" && ln -s "$tmp/outside/.semgrepignore" "$tmp/links/.semgrepignore"
chmod 555 "$tmp/outside"
scan links
check "links: semgrep does not see the settings file one points to" clean links semgrep
check "links: the file outside is still there" test -f "$tmp/outside/.semgrepignore"
check "links: the folder and file outside are still read-only" sh -c '! [ -w "$1" ] && ! [ -w "$1/file" ]' _ "$tmp/outside"

# --- Names that differ only for the script, not for the file system ---------------------------
: > "$tmp/CaseProbe"
if [ -e "$tmp/caseprobe" ]; then
  new_repo case
  printf 'main.tf\n' > "$tmp/case/.SemgrepIgnore"
  printf 'main.tf\n' > "$tmp/case/app/.SEMGREPIGNORE"
  printf 'skip-check:\n  - CKV_AWS_24\n' > "$tmp/case/.CHECKOV.YAML"
  printf 'main.tf:rule:1\n' > "$tmp/case/.GitleaksIgnore"
  commit case
  scan case
  for s in semgrep checkov gitleaks; do check "names in another case: $s does not see them" clean case "$s"; done
  check "names in another case: Checkov's are listed for the reviewer" grep -q '\.CHECKOV\.YAML$' "$tmp/out-case/checkov-repo-settings.txt"
  check "names in another case: gitleaks' are listed for the reviewer" grep -q '\.GitleaksIgnore$' "$tmp/out-case/gitleaks-repo-settings.txt"
  check "names in another case: the repository is left untouched" untouched case

  # Some file systems also treat a few non-ASCII letters as their ASCII look-alike: U+212A, the
  # Kelvin sign, as k, and U+017F, the long s, as s.
  kelvin="$(printf '\342\204\252')"; long_s="$(printf '\305\277')"
  : > "$tmp/probe-k"
  if [ -e "$tmp/probe-$kelvin" ]; then
    new_repo fold
    printf 'skip-check:\n  - CKV_AWS_24\n' > "$tmp/fold/.chec${kelvin}ov.yaml"
    printf 'main.tf\n' > "$tmp/fold/.${long_s}emgrepignore"
    printf 'main.tf:rule:1\n' > "$tmp/fold/.gitlea${kelvin}signore"
    scan fold
    for s in semgrep checkov gitleaks; do check "look-alike letters: $s does not see them" clean fold "$s"; done
  else
    echo "skip look-alike letters (this file system tells them apart)"
  fi
else
  echo "skip names in another case (this file system tells them apart)"
fi

if [ "$fails" -ne 0 ]; then
  echo "$fails check(s) failed"
  exit 1
fi
echo "all checks passed"
