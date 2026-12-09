#!/bin/sh
# Machine-level working preferences: one file every agent session loads, copied
# into each agent config directory, with the settings that enforce part of it.
# Usage: global.sh [install] [config-dir...]
#   (no verb)  Check: report each directory's copy as current, stale or
#              diverged, with its adapter, settings and line budget. Read-only;
#              exits nonzero if anything is missing.
#   install    Copy what is missing, refresh a STALE copy (a verbatim match of
#              an older shipped version, so nothing local is lost), and merge
#              the settings additively. A DIVERGED copy is never touched, nor
#              is AGENTS.local.md once it exists: that file holds the identity
#              and machine facts of one profile.
# Directories default to $CLAUDE_CONFIG_DIR, else ~/.claude.

std_root=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
src="$std_root/global"
budget=60

verb=check
if [ "$1" = install ]; then verb=install; shift; fi
case "$1" in -*) echo "Usage: global.sh [install] [config-dir...]"; exit 2 ;; esac
[ $# -gt 0 ] || set -- "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"

fails=0
pass() { echo "PASS  $1"; }
warn() { echo "WARN  $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

# Judged against this repo's own history, so an installed copy carries no marker.
copy_status() { # <installed-file>
  [ -f "$1" ] || { echo missing; return; }
  if cmp -s "$src/AGENTS.md" "$1"; then echo current; return; fi
  git -C "$std_root" rev-list HEAD -- global/AGENTS.md 2>/dev/null | {
    s=diverged
    while IFS= read -r c; do
      if git -C "$std_root" cat-file blob "$c:global/AGENTS.md" 2>/dev/null | cmp -s - "$1"; then
        s=stale
        break
      fi
    done
    echo "$s"
  }
}

# Adds what the fragment has and the settings lack: a list gains its missing
# entries, a missing key is set, and a key that already holds another value is
# kept and reported. Nothing is ever removed.
settings() { # <settings-file> <check|install>
  if ! command -v python3 >/dev/null 2>&1; then
    warn "$1 unchecked (python3 unavailable)"
    return 0
  fi
  python3 - "$src/settings.json" "$1" "$2" <<'PY'
import json, os, sys

fragment_path, path, verb = sys.argv[1:]
with open(fragment_path) as f:
    fragment = json.load(f)
have = {}
if os.path.exists(path):
    try:
        with open(path) as f:
            have = json.load(f)
    except ValueError as e:
        print(f"FAIL  {path} is not valid JSON ({e}); left untouched")
        sys.exit(1)
missing, kept = [], []

def merge(want, got, trail):
    for key, value in want.items():
        here = f"{trail}{key}"
        if isinstance(value, dict):
            if not isinstance(got.setdefault(key, {}), dict):
                kept.append(here)
            else:
                merge(value, got[key], here + ".")
        elif isinstance(value, list):
            if not isinstance(got.setdefault(key, []), list):
                kept.append(here)
                continue
            for item in value:
                if item not in got[key]:
                    got[key].append(item)
                    missing.append(f"{here}: {item}")
        elif key not in got:
            got[key] = value
            missing.append(here)
        elif got[key] != value:
            kept.append(here)

merge(fragment, have, "")
for k in kept:
    print(f"WARN  {path} sets {k} to its own value; kept")
if not missing:
    print(f"PASS  {path} carries the enforcing settings")
elif verb == "install":
    with open(path, "w") as f:
        json.dump(have, f, indent=2)
        f.write("\n")
    for m in missing:
        print(f"added      {m}")
else:
    for m in missing:
        print(f"FAIL  {path} lacks {m}")
    sys.exit(1)
PY
}

for dir in "$@"; do
  echo "== working preferences: $dir =="
  copy="$dir/AGENTS.md"
  local_file="$dir/AGENTS.local.md"
  adapter="$dir/CLAUDE.md"
  state=$(copy_status "$copy")

  if [ "$verb" = install ]; then
    mkdir -p "$dir"
    case "$state" in
      missing)  cp "$src/AGENTS.md" "$copy"; echo "installed  AGENTS.md" ;;
      stale)    cp "$src/AGENTS.md" "$copy"; echo "refreshed  AGENTS.md" ;;
      current)  echo "up-to-date AGENTS.md" ;;
      *)        echo "DIFFERS    AGENTS.md (left untouched; compare: diff \"$src/AGENTS.md\" \"$copy\")" ;;
    esac
    if [ -f "$local_file" ]; then
      echo "kept       AGENTS.local.md"
    else
      printf '# Local overrides\n\nIdentity and machine facts for this profile only.\n' > "$local_file"
      echo "installed  AGENTS.local.md"
    fi
    if [ ! -f "$adapter" ]; then
      cp "$src/CLAUDE.md" "$adapter"
      echo "installed  CLAUDE.md"
    else
      while IFS= read -r import; do
        grep -qxF "$import" "$adapter" && continue
        printf '%s\n' "$import" >> "$adapter"
        echo "added      $import to CLAUDE.md"
      done < "$src/CLAUDE.md"
    fi
    settings "$dir/settings.json" install || fails=$((fails + 1))
    continue
  fi

  case "$state" in
    current)  pass "AGENTS.md is current" ;;
    stale)    warn "AGENTS.md is a stale copy — global.sh install refreshes it" ;;
    missing)  fail "no AGENTS.md — global.sh install copies it" ;;
    *)        warn "AGENTS.md diverged from every shipped version — reconcile by hand (diff \"$src/AGENTS.md\" \"$copy\")" ;;
  esac
  [ -f "$local_file" ] || fail "no AGENTS.local.md"
  while IFS= read -r import; do
    grep -qxFs "$import" "$adapter" || fail "CLAUDE.md does not import $import"
  done < "$src/CLAUDE.md"
  total=0
  for f in "$copy" "$local_file"; do
    [ -f "$f" ] && total=$((total + $(grep -vc '^[[:space:]]*$' "$f")))
  done
  if [ "$total" -le "$budget" ]; then
    pass "within the line budget ($total/$budget non-blank lines)"
  else
    warn "over the line budget ($total/$budget non-blank lines) — every session loads these"
  fi
  settings "$dir/settings.json" check || fails=$((fails + 1))
done

[ "$fails" -eq 0 ]
