#!/usr/bin/env bash
# Smoke suite for the ouroboros tooling: stamps scratch repos and asserts the
# hook, scanner, and doctor behave. Zero dependencies beyond git + bash.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# --- the target-blindness invariant --------------------------------------------
# Nothing stamped into a repo may reveal that this repo exists: no names, no
# version markers, no references to its scripts or docs.
if grep -rilE 'ouroboros|PATTERNS\.md|DECISIONS\.md|BLUEPRINT|init\.sh|doctor\.sh' templates/ global/; then
  fail "a template leaks this repo's existence (files above)"
fi

# --- stamp: scoped python repo ------------------------------------------------
git init -q "$tmp/repo"
./init.sh -s "all|agent" -l python -c "$tmp/repo" > /dev/null || fail "init.sh (scoped) errored"
for f in .githooks/commit-msg .githooks/pre-commit .githooks/secret-scan \
         .githooks/comment-scan AGENTS.md CLAUDE.md .editorconfig Makefile \
         ruff.toml mypy.ini pyrightconfig.json .python-version \
         .github/workflows/gate.yml .claude/skills/testing/SKILL.md; do
  [ -f "$tmp/repo/$f" ] || fail "stamp missing $f"
done
[ -x "$tmp/repo/.githooks/pre-commit" ] || fail "pre-commit not executable"
[ -x "$tmp/repo/.githooks/secret-scan" ] || fail "secret-scan not executable"
[ -x "$tmp/repo/.githooks/comment-scan" ] || fail "comment-scan not executable"
[ "$(git -C "$tmp/repo" config core.hooksPath)" = ".githooks" ] || fail "hooksPath not wired"

# --- commit-msg: scoped form --------------------------------------------------
msg() { printf '%s\n' "$1" > "$tmp/m"; "$tmp/repo/.githooks/commit-msg" "$tmp/m" > /dev/null 2>&1; }
msg 'feat(all): Good subject.' || fail "scoped hook rejected a good subject"
msg 'feat: Missing scope.' && fail "scoped hook accepted a scopeless subject"
msg 'feet(all): Wrong type.' && fail "hook accepted a wrong type"
msg 'garbage' && fail "hook accepted garbage"

# --- commit-msg: git-generated messages pass untouched --------------------------
msg 'fixup! feat(all): Anything at all' || fail "hook rejected a fixup! subject"
msg "Merge branch 'main' into feature" || fail "hook rejected a merge subject"
printf 'Revert "feat(all): Ok."\n\nThis reverts commit 123abc.\n' > "$tmp/m"
"$tmp/repo/.githooks/commit-msg" "$tmp/m" > /dev/null 2>&1 || fail "hook rejected a git-generated revert"

# --- commit-msg: cosmetic auto-fix ---------------------------------------------
msg 'feat(all): add user auth' || fail "hook rejected an auto-fixable subject"
[ "$(head -1 "$tmp/m")" = 'feat(all): Add user auth.' ] || fail "auto-fix produced: $(head -1 "$tmp/m")"
msg 'fix(all): Trailing space.   ' || fail "hook rejected a trailing-space subject"
[ "$(head -1 "$tmp/m")" = 'fix(all): Trailing space.' ] || fail "trailing-space fix produced: $(head -1 "$tmp/m")"
# shellcheck disable=SC2016  # the backtick is literal, not a substitution
msg 'feat(all): `init` stays idempotent.' || fail "hook rejected a subject opening with a backticked identifier"
msg 'feat(all): ' && fail "hook accepted an empty subject after prefix"
printf 'feat(all): Ok.\n\nA body.\n' > "$tmp/m"
"$tmp/repo/.githooks/commit-msg" "$tmp/m" > /dev/null 2>&1 && fail "hook accepted a body"

# --- commit-msg: scopeless form -----------------------------------------------
git init -q "$tmp/repo2"
./init.sh "$tmp/repo2" > /dev/null || fail "init.sh (scopeless) errored"
printf 'feat: Good subject.\n' > "$tmp/m"
"$tmp/repo2/.githooks/commit-msg" "$tmp/m" > /dev/null 2>&1 || fail "scopeless hook rejected a good subject"
printf 'feat(all): Scoped.\n' > "$tmp/m"
"$tmp/repo2/.githooks/commit-msg" "$tmp/m" > /dev/null 2>&1 && fail "scopeless hook accepted a scope"

# --- init.sh is idempotent and never overwrites -------------------------------
out=$(./init.sh -s "all|agent" -l python -c "$tmp/repo") || fail "init.sh rerun errored"
echo "$out" | grep -q "installed" && fail "rerun reinstalled something"
echo "$out" | grep -q "DIFFERS" && fail "rerun reported DIFFERS on an untouched stamp"
./init.sh -t 'feat,fix' "$tmp/repo" > /dev/null 2>&1 && fail "init.sh accepted a sed-unsafe -t value"

# --- doctor: clean on a fresh stamp, read-only --------------------------------
before=$(git -C "$tmp/repo" status --porcelain)
./doctor.sh "$tmp/repo" > /dev/null || fail "doctor failed on a freshly stamped repo"
after=$(git -C "$tmp/repo" status --porcelain)
[ "$before" = "$after" ] || fail "doctor mutated the target"
chmod -x "$tmp/repo/.githooks/pre-commit"
./doctor.sh "$tmp/repo" > /dev/null 2>&1 && fail "doctor passed a non-executable pre-commit"
chmod +x "$tmp/repo/.githooks/pre-commit"

# --- doctor: replays subjects from inside the target ---------------------------
# A hook that derives its scopes from its own repository must see that repository.
git init -q "$tmp/dyn"
./init.sh -l none "$tmp/dyn" > /dev/null || fail "init.sh (dyn) errored"
mkdir "$tmp/dyn/areas" && touch "$tmp/dyn/areas/core"
cat > "$tmp/dyn/.githooks/commit-msg" <<'HOOK'
#!/bin/sh
[ -f "$(git rev-parse --show-toplevel)/areas/core" ] || exit 1
HOOK
git -C "$tmp/dyn" add -A && git -C "$tmp/dyn" -c user.name=t -c user.email=t@t commit -qm "feat: Seed." --no-verify
out=$(./doctor.sh "$tmp/dyn" 2>&1)
echo "$out" | grep -q 'commit subjects all satisfy the hook' || fail "doctor replayed subjects outside the target"

# --- secret-scan: staged and tracked ------------------------------------------
printf 'key=AKIAABCDEFGHIJKLMNOP\n' > "$tmp/repo/leak.txt"
git -C "$tmp/repo" add leak.txt
(cd "$tmp/repo" && ./.githooks/secret-scan > /dev/null 2>&1) && fail "staged secret passed the scan"
(cd "$tmp/repo" && ./.githooks/secret-scan --tracked > /dev/null 2>&1) && fail "tracked secret passed the scan"
./doctor.sh "$tmp/repo" > /dev/null 2>&1 && fail "doctor passed a repo with a staged secret"
git -C "$tmp/repo" rm -q --cached leak.txt && rm "$tmp/repo/leak.txt"
(cd "$tmp/repo" && ./.githooks/secret-scan --tracked > /dev/null 2>&1) || fail "clean repo failed the scan"

# --- secret-scan: newer providers, and output never re-leaks the value ---------
# Fixture values are assembled at runtime so no scanner (ours or a forge's)
# ever sees a contiguous credential-shaped literal in this file.
printf 'g=%s\ns=%s\n' "AIzaSyA$(printf '1234567890abcdefghijklmnopqrstuv')" \
  "sk_live_$(printf 'abcdefghijklmnopqrstuvwx')" > "$tmp/repo/leak2.txt"
(cd "$tmp/repo" && ./.githooks/secret-scan leak2.txt > /dev/null 2>&1) && fail "scan missed google/stripe-shaped keys"
out=$( (cd "$tmp/repo" && ./.githooks/secret-scan leak2.txt) 2>&1 || true)
echo "$out" | grep -q 'AIzaSyA1234567890' && fail "scan output re-leaked the secret value"
echo "$out" | grep -q 'redacted' || fail "scan did not report the redacted hit"
rm "$tmp/repo/leak2.txt"

# --- secret-scan: precision — placeholders and URL slugs never trip ------------
printf 'BOT=xoxb-your-bot-token\nURL=https://x.test/news/tradingview:c12b2e0666314:abcdefghijklmnopqrstuvwxyz0123456789abcd/\n' > "$tmp/repo/fp.txt"
(cd "$tmp/repo" && ./.githooks/secret-scan fp.txt > /dev/null 2>&1) || fail "scan flagged placeholder or URL-slug false positives"
rm "$tmp/repo/fp.txt"
printf 'a=%s\nb=%s\n' "123456789:$(printf 'AAbbCCddEEffGGhhIIjjKKllMMnnOOppQQrr')" \
  "xoxb-$(printf '123456789012-123456789012-abcdefghijklmnopqrstuvwx')" > "$tmp/repo/leak3.txt"
(cd "$tmp/repo" && ./.githooks/secret-scan leak3.txt > /dev/null 2>&1) && fail "scan missed real-shaped slack/telegram tokens"
rm "$tmp/repo/leak3.txt"

# --- pre-commit gate cache -----------------------------------------------------
# A scratch repo whose gate logs each run: two commits of the same tree must run
# the gate once; changing the tree must run it again; a worktree that diverges
# from the index must never be trusted as a cache hit.
printf 'check:\n\t@echo ran >> gate.log\n' > "$tmp/repo2/Makefile"
printf 'gate.log\n' > "$tmp/repo2/.gitignore"
printf 'v1\n' > "$tmp/repo2/f.txt"
git -C "$tmp/repo2" add Makefile .gitignore f.txt
(cd "$tmp/repo2" && ./.githooks/pre-commit > /dev/null 2>&1) || fail "gate-cache: first run failed"
[ "$(wc -l < "$tmp/repo2/gate.log")" -eq 1 ] || fail "gate-cache: first run did not run the gate"
(cd "$tmp/repo2" && ./.githooks/pre-commit > /dev/null 2>&1) || fail "gate-cache: cached run failed"
[ "$(wc -l < "$tmp/repo2/gate.log")" -eq 1 ] || fail "gate-cache: identical tree reran the gate"
printf 'v2\n' > "$tmp/repo2/f.txt"
git -C "$tmp/repo2" add f.txt
(cd "$tmp/repo2" && ./.githooks/pre-commit > /dev/null 2>&1) || fail "gate-cache: changed-tree run failed"
[ "$(wc -l < "$tmp/repo2/gate.log")" -eq 2 ] || fail "gate-cache: changed tree skipped the gate"
printf 'v3-unstaged\n' > "$tmp/repo2/f.txt"
(cd "$tmp/repo2" && ./.githooks/pre-commit > /dev/null 2>&1) || fail "gate-cache: dirty-worktree run failed"
[ "$(wc -l < "$tmp/repo2/gate.log")" -eq 3 ] || fail "gate-cache: dirty worktree was trusted as a cache hit"

# --- pre-commit: SKIP_GATE skips the gate alone, never the scan or the cache ----
printf 'v4\n' > "$tmp/repo2/f.txt"
git -C "$tmp/repo2" add f.txt
(cd "$tmp/repo2" && SKIP_GATE=1 ./.githooks/pre-commit > /dev/null 2>&1) || fail "skip-gate: hook failed"
[ "$(wc -l < "$tmp/repo2/gate.log")" -eq 3 ] || fail "skip-gate: the gate ran anyway"
(cd "$tmp/repo2" && ./.githooks/pre-commit > /dev/null 2>&1) || fail "skip-gate: follow-up run failed"
[ "$(wc -l < "$tmp/repo2/gate.log")" -eq 4 ] || fail "skip-gate: a skipped gate was cached as green"
printf 'k=%s\n' "xoxb-$(printf '123456789012-123456789012-abcdefghijklmnopqrstuvwx')" > "$tmp/repo2/leak.txt"
git -C "$tmp/repo2" add leak.txt
(cd "$tmp/repo2" && SKIP_GATE=1 ./.githooks/pre-commit > /dev/null 2>&1) && fail "skip-gate: the secret scan was skipped too"
git -C "$tmp/repo2" rm -q -f --cached leak.txt
rm "$tmp/repo2/leak.txt"

# --- pre-commit: the gate runs without git's own environment -------------------
git init -q "$tmp/env"
./init.sh -l none "$tmp/env" > /dev/null || fail "init.sh (env) errored"
cat > "$tmp/env/Makefile" <<'MAKEFILE'
check:
	@echo "index=$${GIT_INDEX_FILE-unset} staged=$$STAGED_FILES" > gate.log
MAKEFILE
git -C "$tmp/env" add Makefile
(cd "$tmp/env" && GIT_INDEX_FILE="$PWD/.git/index" ./.githooks/pre-commit > /dev/null 2>&1) || fail "env: hook run failed"
grep -q 'index=unset staged=Makefile' "$tmp/env/gate.log" || fail "env: the gate inherited git's environment or lost the staged names"

# --- pre-commit: a Makefile with check-staged gets the scoped gate --------------
# The hook runs `make check-staged` when the Makefile defines it, else `make check`.
git init -q "$tmp/cs2"
./init.sh "$tmp/cs2" > /dev/null || fail "init.sh errored on cs2"
printf 'check:\n\t@echo full >> gate.log\ncheck-staged:\n\t@echo staged >> gate.log\n' > "$tmp/cs2/Makefile"
printf 'gate.log\n' > "$tmp/cs2/.gitignore"
git -C "$tmp/cs2" add Makefile .gitignore
(cd "$tmp/cs2" && ./.githooks/pre-commit > /dev/null 2>&1) || fail "check-staged: hook run failed"
grep -q staged "$tmp/cs2/gate.log" || fail "check-staged: hook did not run the scoped gate"
grep -q full "$tmp/cs2/gate.log" && fail "check-staged: hook ran the whole gate as well"
printf 'check:\n\t@echo full >> gate.log\n' > "$tmp/cs2/Makefile"
git -C "$tmp/cs2" add Makefile
(cd "$tmp/cs2" && ./.githooks/pre-commit > /dev/null 2>&1) || fail "check-staged: fallback run failed"
grep -q full "$tmp/cs2/gate.log" || fail "check-staged: hook did not fall back to the whole gate"

# --- check-staged: a commit that stages nothing a check reads runs no gate ------
git init -q "$tmp/inert"
./init.sh -l python "$tmp/inert" > /dev/null || fail "init.sh (inert) errored"
echo "Notes." > "$tmp/inert/NOTES.md" && git -C "$tmp/inert" add NOTES.md
(cd "$tmp/inert" && make check-staged 2>&1) | grep -q 'nothing staged that a check reads' || fail "check-staged ran the gate for a commit of documents alone"
echo "x = 1" > "$tmp/inert/x.py" && git -C "$tmp/inert" add x.py
(cd "$tmp/inert" && make -n check-staged 2>&1) | grep -q 'nothing staged that a check reads' && fail "check-staged skipped the gate for staged code"

# --- doctor: template drift classification ------------------------------------
# A locally extended secret-scan reads DIVERGED; a copy matching an older shipped
# template reads STALE (skipped when history is shallow or the template never changed).
echo '# local extension' >> "$tmp/repo/.githooks/secret-scan"
out=$(./doctor.sh "$tmp/repo") || fail "doctor errored on a diverged secret-scan"
echo "$out" | grep -q 'secret-scan diverged' || fail "doctor missed the diverged secret-scan"
first=$(git rev-list HEAD -- templates/AGENTS.md | tail -1)
if [ -n "$first" ] && ! git cat-file blob "$first:templates/AGENTS.md" 2>/dev/null | cmp -s - templates/AGENTS.md; then
  git cat-file blob "$first:templates/AGENTS.md" > "$tmp/repo/AGENTS.md"
  out=$(./doctor.sh "$tmp/repo") || fail "doctor errored on a stale AGENTS.md"
  echo "$out" | grep -q 'AGENTS.md is a stale template copy' || fail "doctor missed the stale AGENTS.md"
fi

# --- doctor: AGENTS.md drift is judged by containment of the shared block ------
# Repo-specific sections appended below the shared conventions are not drift.
cp templates/AGENTS.md "$tmp/repo/AGENTS.md"
printf '\n# Repo specifics\n\nAn invariant of this repo.\n' >> "$tmp/repo/AGENTS.md"
out=$(./doctor.sh "$tmp/repo") || fail "doctor errored on AGENTS.md with repo sections"
echo "$out" | grep -qE 'AGENTS.md (is a stale|diverged)' && fail "doctor flagged appended repo sections as drift"

# --- fleet: sweep is read-only, stamp fixes stale and refuses diverged ---------
git init -q "$tmp/f1"
git init -q "$tmp/f2"
./init.sh "$tmp/f1" > /dev/null || fail "init.sh errored on f1"
./init.sh "$tmp/f2" > /dev/null || fail "init.sh errored on f2"
printf '%s\n%s\n' "$tmp/f1" "$tmp/f2" > "$tmp/fleet.txt"
out=$(FLEET_FILE="$tmp/fleet.txt" ./fleet.sh) || fail "fleet sweep errored on healthy repos"
{ echo "$out" | grep -q 'f1' && echo "$out" | grep -q 'f2'; } || fail "fleet sweep missed a repo"
echo '# junk' >> "$tmp/f1/.githooks/secret-scan"
old=$(git rev-list HEAD -- templates/githooks/pre-commit | tail -1)
if [ -n "$old" ] && ! git cat-file blob "$old:templates/githooks/pre-commit" 2>/dev/null | cmp -s - templates/githooks/pre-commit; then
  git cat-file blob "$old:templates/githooks/pre-commit" > "$tmp/f2/.githooks/pre-commit"
  out=$(FLEET_FILE="$tmp/fleet.txt" ./fleet.sh) || fail "fleet sweep errored on a drifted fleet"
  echo "$out" | grep 'f2' | grep -q 'stale: pre-commit' || fail "fleet sweep missed a stale pre-commit"
  FLEET_FILE="$tmp/fleet.txt" ./fleet.sh stamp > /dev/null || fail "fleet stamp errored"
  cmp -s templates/githooks/pre-commit "$tmp/f2/.githooks/pre-commit" || fail "fleet stamp did not restamp the stale pre-commit"
  [ -x "$tmp/f2/.githooks/pre-commit" ] || fail "fleet stamp lost the executable bit"
fi
cmp -s templates/githooks/secret-scan "$tmp/f1/.githooks/secret-scan" && fail "fleet stamp overwrote a diverged file"
old_a=$(git rev-list HEAD -- templates/AGENTS.md | tail -1)
if [ -n "$old_a" ] && ! git cat-file blob "$old_a:templates/AGENTS.md" 2>/dev/null | cmp -s - templates/AGENTS.md; then
  { git cat-file blob "$old_a:templates/AGENTS.md"; printf '\n# Repo specifics\n\nKeep me.\n'; } > "$tmp/f2/AGENTS.md"
  FLEET_FILE="$tmp/fleet.txt" ./fleet.sh stamp > /dev/null || fail "fleet stamp errored on a stale AGENTS.md block"
  grep -q '^Keep me.$' "$tmp/f2/AGENTS.md" || fail "fleet stamp lost the repo sections while splicing AGENTS.md"
  head -n "$(wc -l < templates/AGENTS.md)" "$tmp/f2/AGENTS.md" | cmp -s - templates/AGENTS.md || fail "fleet stamp did not splice the current shared block"
  ./doctor.sh "$tmp/f2" | grep -qE 'AGENTS.md (is a stale|diverged)' && fail "spliced AGENTS.md still reads as drift"
fi
printf '%s\n%s\n' "$tmp/nonexistent" "$tmp/f2" > "$tmp/fleet.txt"
out=$(FLEET_FILE="$tmp/fleet.txt" ./fleet.sh) && fail "fleet sweep exited zero with a broken repo path"
echo "$out" | grep -q 'f2' || fail "fleet sweep stopped at the broken repo"

# --- make skill: the whole kit is wired user-level, resolves, and reruns -------
# The caller's CLAUDE_CONFIG_DIR would aim every install below at a real config.
unset CLAUDE_CONFIG_DIR
HOME="$tmp/home" make -s skill || fail "make skill errored"
for s in seed adopt harvest spinup legible; do
  [ -L "$tmp/home/.claude/skills/$s" ] || fail "make skill did not link $s"
  [ -f "$tmp/home/.claude/skills/$s/SKILL.md" ] || fail "$s symlink does not resolve to SKILL.md"
done
HOME="$tmp/home" make -s skill || fail "make skill rerun errored"
CLAUDE_CONFIG_DIR="$tmp/cfg" HOME="$tmp/home2" make -s skill || fail "make skill errored under CLAUDE_CONFIG_DIR"
[ -f "$tmp/cfg/skills/seed/SKILL.md" ] || fail "make skill ignored CLAUDE_CONFIG_DIR"
[ -e "$tmp/home2/.claude/skills" ] && fail "make skill wrote to ~/.claude despite CLAUDE_CONFIG_DIR"

# --- ambient coherence: skills that use the checkout can self-locate it -------
# Ambient (no /add-dir) hinges on each skill resolving the checkout through its
# own symlink; one that needs the checkout and lacks that line breaks silently.
for s in seed adopt harvest spinup; do   # legible works only inside its target
  grep -qF "readlink \"\${CLAUDE_CONFIG_DIR:-\$HOME/.claude}/skills/$s\"" ".claude/skills/$s/SKILL.md" \
    || fail "$s SKILL.md lacks the self-locate line (ambient use would break)"
done

# --- bootstrap.sh: in-checkout wires; clone path clones-then-wires; needs a url -
HOME="$tmp/bh" ./bootstrap.sh > /dev/null 2>&1 || fail "bootstrap (in-checkout) errored"
[ -f "$tmp/bh/.claude/skills/seed/SKILL.md" ] || fail "bootstrap (in-checkout) did not wire the kit"
# A local snapshot of the working tree stands in for the remote; bootstrap run
# from outside any checkout must clone it and wire the clone.
mkdir -p "$tmp/src/.claude"
cp Makefile bootstrap.sh global.sh "$tmp/src/"
cp -R templates global "$tmp/src/"
cp -R .claude/skills "$tmp/src/.claude/"
git init -q "$tmp/src"
git -C "$tmp/src" add -A
git -C "$tmp/src" -c user.email=t@t.test -c user.name=t commit -q -m "snapshot"
cp bootstrap.sh "$tmp/bootstrap.sh"   # run from $tmp so `self` is not a checkout
HOME="$tmp/ch" sh "$tmp/bootstrap.sh" "$tmp/dest" "$tmp/src" > /dev/null 2>&1 \
  || fail "bootstrap (clone) errored"
[ -d "$tmp/dest/.git" ] || fail "bootstrap (clone) did not clone the checkout"
[ -f "$tmp/ch/.claude/skills/spinup/SKILL.md" ] || fail "bootstrap (clone) did not wire the kit"
[ -f "$tmp/ch/.claude/AGENTS.md" ] || fail "bootstrap (clone) did not install the working preferences"
HOME="$tmp/ch" sh "$tmp/bootstrap.sh" "$tmp/dest" "$tmp/src" > /dev/null 2>&1 \
  || fail "bootstrap (clone) rerun errored on an existing checkout"
HOME="$tmp/ch2" sh "$tmp/bootstrap.sh" "$tmp/dest2" > /dev/null 2>&1 \
  && fail "bootstrap cloned with no remote given"

# --- global.sh: working preferences install additively and never clobber -------
gp="$tmp/profile"
./global.sh "$gp" > /dev/null 2>&1 && fail "global check passed on an empty profile"
mkdir -p "$gp"
printf '{"theme": "dark", "permissions": {"deny": ["Read(./.env)"]}}\n' > "$gp/settings.json"
printf 'Mine.\n' > "$gp/CLAUDE.md"
./global.sh install "$gp" > /dev/null || fail "global install errored"
cmp -s global/AGENTS.md "$gp/AGENTS.md" || fail "global install did not copy the preferences"
grep -qx 'Mine.' "$gp/CLAUDE.md" || fail "global install lost the profile's own CLAUDE.md lines"
grep -qx '@AGENTS.md' "$gp/CLAUDE.md" || fail "global install did not import the preferences"
grep -q '"theme": "dark"' "$gp/settings.json" || fail "global install dropped an existing setting"
grep -qF 'Read(./.env)' "$gp/settings.json" || fail "global install dropped an existing deny rule"
grep -q '"commit": ""' "$gp/settings.json" || fail "global install did not turn attribution off"
./global.sh "$gp" > /dev/null || fail "global check failed on a fresh install"
printf 'Branch prefix: me/\n' >> "$gp/AGENTS.local.md"
cp "$gp/settings.json" "$tmp/settings.before"
./global.sh install "$gp" > /dev/null || fail "global install rerun errored"
cmp -s "$tmp/settings.before" "$gp/settings.json" || fail "global install rerun rewrote the settings"
grep -q 'Branch prefix: me/' "$gp/AGENTS.local.md" || fail "global install overwrote the local overrides"
[ "$(grep -cx '@AGENTS.md' "$gp/CLAUDE.md")" -eq 1 ] || fail "global install rerun duplicated the import"
printf 'An edit of my own.\n' >> "$gp/AGENTS.md"
out=$(./global.sh install "$gp") || fail "global install errored on a diverged copy"
echo "$out" | grep -q 'DIFFERS    AGENTS.md' || fail "global install did not report a diverged copy"
grep -q 'An edit of my own.' "$gp/AGENTS.md" || fail "global install overwrote a diverged copy"
old_g=$(git rev-list HEAD -- global/AGENTS.md | tail -1)
if [ -n "$old_g" ] && ! git cat-file blob "$old_g:global/AGENTS.md" | cmp -s - global/AGENTS.md; then
  git cat-file blob "$old_g:global/AGENTS.md" > "$gp/AGENTS.md"
  out=$(./global.sh "$gp") || fail "global check failed on a stale copy (it must only WARN)"
  echo "$out" | grep -q 'stale copy' || fail "global check missed a stale copy"
  ./global.sh install "$gp" > /dev/null || fail "global install errored on a stale copy"
  cmp -s global/AGENTS.md "$gp/AGENTS.md" || fail "global install did not refresh a stale copy"
fi
CLAUDE_CONFIG_DIR="$tmp/gcfg" HOME="$tmp/ghome" make -s global > /dev/null || fail "make global errored under CLAUDE_CONFIG_DIR"
[ -f "$tmp/gcfg/AGENTS.md" ] || fail "make global ignored CLAUDE_CONFIG_DIR"
[ -e "$tmp/ghome/.claude" ] && fail "make global wrote to ~/.claude despite CLAUDE_CONFIG_DIR"

# --- pre-commit: gate dormant without a Makefile, wakes when one lands ---------
git init -q "$tmp/gm"
./init.sh "$tmp/gm" > /dev/null || fail "init.sh errored on gm"
printf 'hello\n' > "$tmp/gm/f.txt"
git -C "$tmp/gm" add f.txt AGENTS.md CLAUDE.md
git -C "$tmp/gm" -c user.email=t@t.test -c user.name=t commit -q -m 'feat: Commit without a toolchain.' \
  || fail "dormant gate blocked a toolchain-less commit"
printf 'check:\n\t@exit 1\n' > "$tmp/gm/Makefile"
git -C "$tmp/gm" add Makefile
git -C "$tmp/gm" -c user.email=t@t.test -c user.name=t commit -q -m 'feat: Add a failing gate.' > /dev/null 2>&1 \
  && fail "gate stayed dormant after a Makefile landed"

# --- comment-scan: flags interior runs, exempts headers, doctor only WARNs -----
git init -q "$tmp/cs"
./init.sh "$tmp/cs" > /dev/null || fail "init.sh errored on cs"
cat > "$tmp/cs/mc.py" <<'EOF'
#!/usr/bin/env python3
# leading header line two
# leading header line three

x = 1
# a one-liner is fine
y = 2
# a two-line comment
# is tolerated by default
z = 3
# but three consecutive
# comment lines are
# narration, flagged
w = 4
EOF
cat > "$tmp/cs/mc.js" <<'EOF'
// leading header
let a = 1
/* a block comment
   spanning three
   lines */
let b = 2
EOF
out=$( (cd "$tmp/cs" && ./.githooks/comment-scan mc.py mc.js) ) && fail "comment-scan passed files with comment blocks"
echo "$out" | grep -q 'mc.py:11-13' || fail "comment-scan missed the 3-line hash run (got: $out)"
echo "$out" | grep -q 'mc.js:3-5' || fail "comment-scan missed the 3-line /* */ block (got: $out)"
echo "$out" | grep -q 'mc.py:1-3' && fail "comment-scan flagged the exempt leading header"
echo "$out" | grep -q 'mc.py:8' && fail "comment-scan flagged a 2-line run at the default threshold"
[ "$(echo "$out" | grep -c 'comment block$')" -eq 2 ] || fail "comment-scan flagged more than the two fixtures: $out"
out=$( (cd "$tmp/cs" && COMMENT_RUN_MAX=1 ./.githooks/comment-scan mc.py) ) && fail "strict comment-scan passed a 2-line run"
echo "$out" | grep -q 'mc.py:8-9' || fail "COMMENT_RUN_MAX=1 did not flag the 2-line run"
git -C "$tmp/cs" add .
out=$( (cd "$tmp/cs" && ./.githooks/comment-scan --tracked) ) && fail "tracked comment-scan passed a repo with comment blocks"
echo "$out" | grep -q '^\.githooks/' && fail "comment-scan did not exempt .githooks/"
out=$(./doctor.sh "$tmp/cs") || fail "doctor FAILed on comment blocks (advisory: must WARN, not FAIL)"
echo "$out" | grep -q 'multi-line comment block' || fail "doctor did not surface the comment-scan warning"
git -C "$tmp/cs" rm -q --cached mc.py mc.js
(cd "$tmp/cs" && ./.githooks/comment-scan --tracked > /dev/null) || fail "comment-scan failed a clean tracked set"

# --- doctor: context budget warns on runaway always-loaded docs ----------------
# A fresh stamp (small CLAUDE.md + @AGENTS.md) is within budget; padding
# CLAUDE.md past the ceiling WARNs but never FAILs.
git init -q "$tmp/cb"
./init.sh "$tmp/cb" > /dev/null || fail "init.sh errored on cb"
out=$(./doctor.sh "$tmp/cb") || fail "doctor FAILed on a fresh stamp"
echo "$out" | grep -q 'always-loaded docs within context budget' || fail "fresh stamp should be within context budget"
i=0; while [ "$i" -lt 200 ]; do printf 'Filler sentence number %s for the context budget test.\n' "$i" >> "$tmp/cb/CLAUDE.md"; i=$((i + 1)); done
out=$(./doctor.sh "$tmp/cb") || fail "doctor FAILed on over-budget docs (budget should only WARN)"
echo "$out" | grep -q 'always-loaded docs over context budget' || fail "doctor did not warn on over-budget docs"


# --- pre-commit-scoped: shared inputs force every area -------------------------
# A source change runs only its own area; a manifest change runs all of them,
# because every leg can read it.
git init -q "$tmp/sc"
mkdir -p "$tmp/sc/.githooks"
cp templates/githooks/pre-commit-scoped "$tmp/sc/.githooks/pre-commit"
chmod +x "$tmp/sc/.githooks/pre-commit"
printf 'lint-check-python:\n\t@echo py >> ran.log\nlint-check-ts:\n\t@echo ts >> ran.log\ntypecheck-python:\n\t@echo py >> ran.log\ntypecheck-ts:\n\t@echo ts >> ran.log\n' > "$tmp/sc/Makefile"
printf 'x = 1\n' > "$tmp/sc/a.py"
git -C "$tmp/sc" add a.py
(cd "$tmp/sc" && ./.githooks/pre-commit > /dev/null 2>&1) || fail "scoped: python-only run failed"
grep -q py "$tmp/sc/ran.log" || fail "scoped: a python-only change skipped the python legs"
grep -q ts "$tmp/sc/ran.log" && fail "scoped: a python-only change ran the ts legs"
git -C "$tmp/sc" reset -q
rm -f "$tmp/sc/ran.log"
printf '{}\n' > "$tmp/sc/package.json"
git -C "$tmp/sc" add package.json
(cd "$tmp/sc" && ./.githooks/pre-commit > /dev/null 2>&1) || fail "scoped: manifest-only run failed"
if ! grep -q py "$tmp/sc/ran.log" || ! grep -q ts "$tmp/sc/ran.log"; then fail "scoped: a manifest change did not run every area"; fi

# --- vercel ignore step: exit 0 skips, 1 builds --------------------------------
# A missing or unknown previous sha must build, a docs-only range must skip, and
# a multi-commit push whose earlier commit touched the root must build.
cmd=$(sed -n 's/.*"ignoreCommand": *"\(.*\)".*/\1/p' templates/vercel/vercel.json | sed 's/\\"/"/g')
[ -n "$cmd" ] || fail "vercel: no ignoreCommand in the template"
git init -q "$tmp/vc"
mkdir -p "$tmp/vc/app"
vc_commit() { git -C "$tmp/vc" add . && git -C "$tmp/vc" -c user.email=t@t.test -c user.name=t commit -q -m "$1" && git -C "$tmp/vc" rev-parse HEAD; }
vc_ignore() { (cd "$tmp/vc/app" && VERCEL_GIT_PREVIOUS_SHA="$1" VERCEL_GIT_COMMIT_SHA="$2" sh -c "$cmd" > /dev/null 2>&1); }
printf 'a\n' > "$tmp/vc/app/f"
printf 'r\n' > "$tmp/vc/README"
one=$(vc_commit 'feat: One.')
printf 'b\n' > "$tmp/vc/app/f"
two=$(vc_commit 'feat: Two.')
printf 'r2\n' > "$tmp/vc/README"
three=$(vc_commit 'feat: Three.')
vc_ignore "" "$three" && fail "vercel: first deploy (no previous sha) was skipped"
vc_ignore deadbeef "$three" && fail "vercel: unknown previous sha was skipped"
vc_ignore "$two" "$three" || fail "vercel: a docs-only range was built"
vc_ignore "$one" "$three" && fail "vercel: a multi-commit push touching app/ was skipped"
printf '{"ignoreCommand":"git diff --quiet HEAD^ HEAD -- ."}\n' > "$tmp/vc/app/vercel.json"
git -C "$tmp/vc" add app/vercel.json
out=$(./doctor.sh "$tmp/vc" || true)
echo "$out" | grep -q 'diffs HEAD^' || fail "doctor missed a HEAD^ Vercel ignore step"
cp templates/vercel/vercel.json "$tmp/vc/app/vercel.json"
out=$(./doctor.sh "$tmp/vc" || true)
echo "$out" | grep -q 'diffs against the last deployment' || fail "doctor did not pass the template Vercel ignore step"

# --- doctor: eslint without --max-warnings 0 is flagged, root and one level down -
git init -q "$tmp/nd"
./init.sh -l node "$tmp/nd" > /dev/null || fail "init.sh (node) errored"
printf '{"scripts":{"lint":"eslint ."}}\n' > "$tmp/nd/package.json"
out=$(./doctor.sh "$tmp/nd" || true)
echo "$out" | grep -q 'without --max-warnings' || fail "doctor missed a lenient eslint lint script"
printf '{"scripts":{"lint":"eslint --max-warnings 0 ."}}\n' > "$tmp/nd/package.json"
out=$(./doctor.sh "$tmp/nd" || true)
echo "$out" | grep -q 'without --max-warnings' && fail "doctor flagged a strict eslint lint script"
mkdir -p "$tmp/nd/web"
printf '{"scripts":{"lint":"eslint ."}}\n' > "$tmp/nd/web/package.json"
out=$(./doctor.sh "$tmp/nd" || true)
echo "$out" | grep -q 'web/package.json lint runs eslint without' || fail "doctor missed a lenient eslint script one level down"

# --- doctor: prettier --cache in a format script is flagged ---------------------
printf '{"scripts":{"lint":"eslint --max-warnings 0 .","format:check":"prettier --check --cache ."}}\n' > "$tmp/nd/package.json"
out=$(./doctor.sh "$tmp/nd" || true)
echo "$out" | grep -q 'prettier with --cache' || fail "doctor missed a cached prettier check"
printf '{"scripts":{"lint":"eslint --max-warnings 0 .","format:check":"prettier --check ."}}\n' > "$tmp/nd/package.json"
out=$(./doctor.sh "$tmp/nd" || true)
echo "$out" | grep -q 'prettier with --cache' && fail "doctor flagged an uncached prettier check"

# --- testing policy: the stamped plugin holds tests to their layer and opening -------
# Needs pytest, which uv supplies without touching the machine; skipped with a reason when uv is absent.
if command -v uv > /dev/null 2>&1; then
  git init -q "$tmp/tp"
  ./init.sh -l python "$tmp/tp" > /dev/null || fail "init.sh (python) errored on tp"
  [ -f "$tmp/tp/pytest.ini" ] || fail "testing policy: pytest.ini not stamped where no pytest config existed"
  [ -f "$tmp/tp/tests/testing_policy.py" ] || fail "testing policy: plugin not stamped"
  (cd templates/python && uv run -q --no-project --with ruff ruff check --no-cache tests/testing_policy.py > /dev/null \
    && uv run -q --no-project --with ruff ruff format --no-cache --check tests/testing_policy.py > /dev/null) \
    || fail "testing policy: the plugin fails the stamped ruff config"
  tp() { (cd "$tmp/tp" && uv run -q --no-project --with pytest pytest -q -p no:cacheprovider "$@" > "$tmp/tp.out" 2>&1); }
  cat > "$tmp/tp/tests/test_add_unit.py" <<'PY'
def test_adds():
    """Input: 1 and 2. Output: 3.
    Catches: an adder that drops its second operand."""
    assert 1 + 2 == 3
PY
  cat > "$tmp/tp/tests/test_whole_sweep.py" <<'PY'
def test_whole():
    """Input: every case. Output: no failure.
    Catches: a regression only a whole run shows."""
    assert True
PY
  tp || fail "testing policy: a conforming suite failed: $(cat "$tmp/tp.out")"
  grep -q '1 passed, 1 deselected' "$tmp/tp.out" || fail "testing policy: the gate did not leave the sweep out: $(cat "$tmp/tp.out")"
  grep -q 'serial test time' "$tmp/tp.out" || fail "testing policy: no serial test time printed"
  tp -m sweep || fail "testing policy: -m sweep did not run the sweep"
  grep -q '1 passed' "$tmp/tp.out" || fail "testing policy: -m sweep selected the wrong tests"
  printf 'def test_bare():\n    assert True\n' > "$tmp/tp/tests/test_bare_unit.py"
  tp && fail "testing policy: a test without its opening string was collected"
  grep -q 'test_bare_unit.py::test_bare: opens without' "$tmp/tp.out" || fail "testing policy: missing opening not named"
  rm "$tmp/tp/tests/test_bare_unit.py"
  printf 'def test_x():\n    """Input: a. Output: b.\n    Catches: c."""\n' > "$tmp/tp/tests/test_loose.py"
  tp && fail "testing policy: a module naming no layer was collected"
  grep -q 'names no layer' "$tmp/tp.out" || fail "testing policy: missing layer suffix not named"
  rm "$tmp/tp/tests/test_loose.py"
  printf 'import time\n\n\ndef test_slow():\n    """Input: a pause. Output: nothing.\n    Catches: nothing; it only spends time."""\n    time.sleep(0.3)\n' > "$tmp/tp/tests/test_slow_unit.py"
  tp --budget 0.1 && fail "testing policy: a test over budget passed --budget"
  grep -q 'test_slow_unit.py::test_slow' "$tmp/tp.out" || fail "testing policy: the over-budget test was not named"
  tp || fail "testing policy: a slow test failed without --budget"
  git init -q "$tmp/tp2"
  printf '[tool.pytest.ini_options]\naddopts = "-q"\n' > "$tmp/tp2/pyproject.toml"
  out=$(./init.sh -l python "$tmp/tp2") || fail "init.sh errored on a repo with its own pytest config"
  [ -f "$tmp/tp2/pytest.ini" ] && fail "testing policy: pytest.ini stamped over an existing pyproject pytest config"
  echo "$out" | grep -q 'kept       existing pytest config' || fail "testing policy: existing pytest config not reported"
else
  echo "SKIP  testing policy: uv not installed, so pytest cannot run the stamped plugin"
fi

# --- doctor: the testing policy -----------------------------------------------
# A fresh python stamp with a conforming test reads clean; a module without a layer,
# a pinned digest and a missing scoped gate each WARN, never FAIL. A plugin whose
# only change is its BACKFILL set reads current, and a stale one re-stamps keeping it.
git init -q "$tmp/dt"
./init.sh -l python "$tmp/dt" > /dev/null || fail "init.sh errored on dt"
printf 'def test_a():\n    """Input: a. Output: b.\n    Catches: c."""\n' > "$tmp/dt/tests/test_a_unit.py"
git -C "$tmp/dt" add -A
out=$(./doctor.sh "$tmp/dt") || fail "doctor FAILed on a fresh python stamp"
echo "$out" | grep -q 'testing skill matches the current template' || fail "doctor did not pass the stamped testing skill"
echo "$out" | grep -q 'pytest loads the testing policy plugin' || fail "doctor did not see the stamped plugin wired"
echo "$out" | grep -q 'every test module names its layer' || fail "doctor did not pass suffixed test modules"
echo "$out" | grep -qE 'check-staged missing|budget missing' && fail "doctor flagged verbs the python Makefile stamps"
printf 'def test_b():\n    """Input: a. Output: b.\n    Catches: c."""\n    assert "%s"\n' "$(printf '3f9a0c1b2d4e5f60')" > "$tmp/dt/tests/test_b.py"
printf 'def test_c():\n    """Input: a. Output: b.\n    Catches: c."""\n    assert digest() == "%s"\n' "$(printf '3f9a0c1b2d4e5f6071')" > "$tmp/dt/tests/test_c_unit.py"
printf 'def test_d():\n    """Input: a. Output: b.\n    Catches: c."""\n    assert n == "%s"\n' "$(printf '12345678901234567890')" > "$tmp/dt/tests/test_d_unit.py"
printf 'check:\n\t@true\n' > "$tmp/dt/Makefile"
git -C "$tmp/dt" add -A
out=$(./doctor.sh "$tmp/dt") || fail "doctor FAILed on testing-policy drift (it must only WARN)"
echo "$out" | grep -q '1 test module(s) name no layer' || fail "doctor missed a test module without a layer"
echo "$out" | grep -A2 'pin a digest' | grep -q 'test_c_unit.py' || fail "doctor missed a pinned digest"
echo "$out" | grep -A3 'pin a digest' | grep -q 'test_d_unit.py' && fail "doctor read an all-digit literal as a digest"
echo "$out" | grep -q 'check-staged missing' || fail "doctor missed a Makefile without check-staged"
sed 's/^BACKFILL: set\[str\] = set()/BACKFILL: set[str] = {\
    "tests\/test_a_unit.py",\
}/' templates/python/tests/testing_policy.py > "$tmp/dt/tests/testing_policy.py"
out=$(./doctor.sh "$tmp/dt") || fail "doctor errored on a backfilled plugin"
echo "$out" | grep -q 'testing_policy.py matches the current template (BACKFILL aside)' || fail "doctor read a BACKFILL list as drift"
echo "$out" | grep -q '1 test module(s) still on BACKFILL' || fail "doctor did not count the BACKFILL backlog"
old_p=$(git rev-list HEAD -- templates/python/tests/testing_policy.py | tail -1)
if [ -n "$old_p" ] && ! git cat-file blob "$old_p:templates/python/tests/testing_policy.py" | cmp -s - templates/python/tests/testing_policy.py; then
  git cat-file blob "$old_p:templates/python/tests/testing_policy.py" | sed 's/^BACKFILL: set\[str\] = set()/BACKFILL: set[str] = {"tests\/test_a_unit.py"}/' > "$tmp/dt/tests/testing_policy.py"
  printf '%s\n' "$tmp/dt" > "$tmp/fleet2.txt"
  FLEET_FILE="$tmp/fleet2.txt" ./fleet.sh | grep -q 'stale: testing-policy' || fail "fleet missed a stale testing policy"
  FLEET_FILE="$tmp/fleet2.txt" ./fleet.sh stamp > /dev/null || fail "fleet stamp errored on the testing policy"
  grep -q '"tests/test_a_unit.py"' "$tmp/dt/tests/testing_policy.py" || fail "fleet stamp lost the BACKFILL set"
  ./doctor.sh "$tmp/dt" | grep -q 'matches the current template (BACKFILL aside)' || fail "re-stamped plugin still reads as drift"
fi

# --- swift preset: stamp, keep an existing manifest, and the doctor's strictness checks -
# A fresh stamp with a conforming test reads clean; a lenient manifest, a lint without
# --strict, a test file without a layer and a test without its opening each WARN, never FAIL.
git init -q "$tmp/sw"
./init.sh -l swift "$tmp/sw" > /dev/null || fail "init.sh (swift) errored"
for f in Makefile .swift-format Package.swift; do
  [ -f "$tmp/sw/$f" ] || fail "swift stamp missing $f"
done
mkdir -p "$tmp/sw/Tests/AppTests"
printf 'import Testing\n\n@Test("Input: a. Output: b. Catches: c.")\nfunc a() {}\n' > "$tmp/sw/Tests/AppTests/A_unit.swift"
git -C "$tmp/sw" add -A
out=$(./doctor.sh "$tmp/sw") || fail "doctor FAILed on a fresh swift stamp"
echo "$out" | grep -q 'Package.swift fails the build on any warning' || fail "doctor did not pass the stamped manifest"
echo "$out" | grep -q 'swift format lint with --strict' || fail "doctor did not pass the stamped lint verb"
echo "$out" | grep -q 'every Swift test file names its layer' || fail "doctor did not pass a suffixed swift test"
echo "$out" | grep -q 'every Swift test names its input' || fail "doctor did not pass an opened swift test"
echo "$out" | grep -q 'no multi-line comment blocks' || fail "the swift templates trip the comment scan"
printf '// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: "Own")\n' > "$tmp/sw/Package.swift"
out=$(./init.sh -l swift "$tmp/sw") || fail "init.sh errored on a repo with its own manifest"
echo "$out" | grep -q 'kept       existing Package.swift' || fail "init.sh compared an existing manifest against the starter"
grep -q 'name: "Own"' "$tmp/sw/Package.swift" || fail "init.sh overwrote an existing manifest"
printf 'import Testing\n\n@Test func b() {}\n' > "$tmp/sw/Tests/AppTests/B.swift"
printf 'import Testing\n\n@Test("Input: a. Output: b. Catches: c.")\nfunc c() {}\n\n@Test func d() {}\n' > "$tmp/sw/Tests/AppTests/C_unit.swift"
printf 'func helper() {}\n' > "$tmp/sw/Tests/AppTests/Support.swift"
sed 's/ --strict//' templates/swift/Makefile > "$tmp/sw/Makefile"
git -C "$tmp/sw" add -A
out=$(./doctor.sh "$tmp/sw") || fail "doctor FAILed on swift drift (it must only WARN)"
echo "$out" | grep -q 'does not treat warnings as errors' || fail "doctor missed a lenient manifest"
echo "$out" | grep -q 'lint without --strict' || fail "doctor missed a lint without --strict"
echo "$out" | grep -q '1 Swift test file(s) name no layer' || fail "doctor missed a swift test without a layer, or counted a helper"
echo "$out" | grep -q '2 Swift test file(s) hold a test whose name lacks' || fail "doctor missed a swift test without its opening"
printf 'let flags = [.unsafeFlags(["-warnings-as-errors"])]\n' >> "$tmp/sw/Package.swift"
out=$(./doctor.sh "$tmp/sw") || fail "doctor FAILed on superseded swift flags (it must only WARN)"
echo "$out" | grep -q 'superseded by the manifest setting' || fail "doctor missed warnings-as-errors passed through unsafe flags"

echo "PASS  smoke: stamp, hooks, scanners, doctor, gate-cache, fleet, skill, bootstrap, global, swift"
