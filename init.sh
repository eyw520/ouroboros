#!/bin/sh
# Stamp the standard conventions into a target repo, or rerun to audit drift.
# Copies only files that are missing; existing files are never overwritten —
# a rerun reports DIFFERS for anything that drifted from the template.
set -e

usage() {
  echo "Usage: init.sh [-t types] [-s scopes] [-l python|node|swift|none] [-c] <target-repo>"
  echo "  -t  pipe-separated commit types   (default: feat|fix|docs|chore|clean|revert)"
  echo "  -s  pipe-separated commit scopes  (default: empty = scopeless '<type>: ...')"
  echo "  -l  language preset for Makefile and tool configs (default: none)"
  echo "  -c  install the CI gate workflow (.github/workflows/gate.yml)"
  exit 1
}

std_root=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tpl="$std_root/templates"

types="feat|fix|docs|chore|clean|revert"
scopes=""
lang="none"
ci=0

while getopts "t:s:l:c" opt; do
  case $opt in
    t) types="$OPTARG" ;;
    s) scopes="$OPTARG" ;;
    l) lang="$OPTARG" ;;
    c) ci=1 ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))

# The values are spliced into the hook via sed: anything outside this whitelist
# (',' '&' '\' regex metacharacters) would silently corrupt the generated hook.
case "$types|$scopes" in
  *[!A-Za-z0-9_|-]*)
    echo "ERROR: -t/-s accept only letters, digits, '_', '-', and '|'."
    exit 1 ;;
esac

target="$1"
[ -n "$target" ] || usage
[ -d "$target/.git" ] || { echo "ERROR: $target is not a git repository."; exit 1; }

install() {
  src="$1"; rel="$2"; dst="$target/$rel"
  mkdir -p "$(dirname "$dst")"
  if [ ! -f "$dst" ]; then
    cp "$src" "$dst"
    echo "installed  $rel"
  elif cmp -s "$src" "$dst"; then
    echo "up-to-date $rel"
  else
    echo "DIFFERS    $rel (left untouched; compare: diff \"$src\" \"$dst\")"
  fi
}

hook_tmp=$(mktemp)
sed -e "s,^types=.*,types=\"$types\"," \
    -e "s,^scopes=.*,scopes=\"$scopes\"," \
    "$tpl/githooks/commit-msg" > "$hook_tmp"
install "$hook_tmp" ".githooks/commit-msg"
chmod +x "$target/.githooks/commit-msg"
rm -f "$hook_tmp"

install "$tpl/githooks/pre-commit" ".githooks/pre-commit"
install "$tpl/githooks/secret-scan" ".githooks/secret-scan"
install "$tpl/githooks/comment-scan" ".githooks/comment-scan"
chmod +x "$target/.githooks/pre-commit" "$target/.githooks/secret-scan" "$target/.githooks/comment-scan"

install "$tpl/AGENTS.md" "AGENTS.md"
install "$tpl/CLAUDE.md" "CLAUDE.md"
install "$tpl/editorconfig" ".editorconfig"
install "$tpl/skills/testing/SKILL.md" ".claude/skills/testing/SKILL.md"

case "$lang" in
  python)
    install "$tpl/python/python-version" ".python-version"
    install "$tpl/python/Makefile" "Makefile"
    install "$tpl/python/ruff.toml" "ruff.toml"
    install "$tpl/python/mypy.ini" "mypy.ini"
    install "$tpl/python/pyrightconfig.json" "pyrightconfig.json"
    install "$tpl/python/tests/testing_policy.py" "tests/testing_policy.py"
    # pytest.ini silently overrides a [tool.pytest] or [pytest] section elsewhere, so it is
    # stamped only where no pytest config exists; an existing one takes the plugin line by hand.
    if [ -f "$target/pytest.ini" ] \
       || grep -qs '^\[tool\.pytest' "$target/pyproject.toml" \
       || grep -qs '^\[pytest\]' "$target/tox.ini" \
       || grep -qs '^\[tool:pytest\]' "$target/setup.cfg"; then
      [ -f "$target/pytest.ini" ] \
        || echo "kept       existing pytest config (add 'addopts = -p testing_policy' and 'pythonpath = tests' to it)"
    else
      install "$tpl/python/pytest.ini" "pytest.ini"
    fi
    ;;
  node)
    install "$tpl/node/Makefile" "Makefile"
    ;;
  swift)
    install "$tpl/swift/Makefile" "Makefile"
    install "$tpl/swift/swift-format" ".swift-format"
    # A manifest names the repo's own targets, so an existing one is never compared against the starter.
    if [ -f "$target/Package.swift" ]; then
      echo "kept       existing Package.swift (give every target the strict settings block from the starter manifest)"
    else
      install "$tpl/swift/Package.swift" "Package.swift"
    fi
    ;;
  none) ;;
  *) echo "ERROR: unknown language preset '$lang'."; usage ;;
esac

if [ "$ci" = 1 ]; then
  install "$tpl/github/workflows/gate.yml" ".github/workflows/gate.yml"
fi

git -C "$target" config core.hooksPath .githooks
echo "wired      core.hooksPath = .githooks"
