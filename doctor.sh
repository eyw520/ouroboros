#!/bin/sh
# Read-only conformance audit of a target repo against the standard.
# Usage: doctor.sh <target-repo>
# Prints PASS/WARN/FAIL per check, a config suggestion derived from commit
# history, and exits nonzero only on FAIL. Never mutates the target.

std_root=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
tpl="$std_root/templates"

target="$1"
[ -n "$target" ] || { echo "Usage: doctor.sh <target-repo>"; exit 2; }
[ -d "$target/.git" ] || { echo "ERROR: $target is not a git repository."; exit 2; }

fails=0
warns=0
pass() { echo "PASS  $1"; }
warn() { echo "WARN  $1"; warns=$((warns + 1)); }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

# --- Template drift classification --------------------------------------------
# A target's copy of a stamped file is CURRENT (matches the template as it
# stands), STALE (matches an older shipped version verbatim — safe to re-stamp),
# or DIVERGED (matches no version ever shipped — deliberate; reconcile by hand).
# Judged against this repo's own git history so targets carry no version
# markers; a shallow or history-less copy of this repo degrades stale to diverged.
norm_copy() { # $1 = strip: drop per-repo config lines; backfill: drop the BACKFILL set; anything else: pass through
  case "$1" in
    strip) grep -v -e '^types="' -e '^scopes="' ;;
    backfill) awk '/^BACKFILL: / { skip = ($0 !~ /(set\(\)|\})$/); next } skip { skip = ($0 !~ /^\}/); next } { print }' ;;
    *) cat ;;
  esac
}
block_in() { # $1 appears as a contiguous block inside $2?
  awk 'FNR==NR { t[++n]=$0; next } { tgt[++m]=$0 }
    END { if (n == 0 || n > m) exit 1
      for (i = 1; i+n-1 <= m; i++) { ok=1
        for (j = 1; j <= n; j++) if (tgt[i+j-1] != t[j]) { ok=0; break }
        if (ok) exit 0 }
      exit 1 }' "$1" "$2"
}
# AGENTS.md carries repo-specific sections below the shared block, so its drift
# is judged by containment rather than whole-file identity.
block_status() { # <target-file> <template-rel-path>
  if block_in "$std_root/$2" "$1"; then
    echo current
    return
  fi
  git -C "$std_root" rev-list HEAD -- "$2" 2>/dev/null | {
    s=diverged
    while IFS= read -r c; do
      bs_tmp=$(mktemp)
      if git -C "$std_root" cat-file blob "$c:$2" 2>/dev/null > "$bs_tmp" && block_in "$bs_tmp" "$1"; then
        s=stale
        rm -f "$bs_tmp"
        break
      fi
      rm -f "$bs_tmp"
    done
    echo "$s"
  }
}
template_status() { # <target-file> <template-rel-path> [strip]
  ts_tmp=$(mktemp)
  norm_copy "${3:-plain}" < "$1" > "$ts_tmp"
  if norm_copy "${3:-plain}" < "$std_root/$2" | cmp -s - "$ts_tmp"; then
    rm -f "$ts_tmp"
    echo current
    return
  fi
  git -C "$std_root" rev-list HEAD -- "$2" 2>/dev/null | {
    s=diverged
    while IFS= read -r c; do
      if git -C "$std_root" cat-file blob "$c:$2" 2>/dev/null | norm_copy "${3:-plain}" | cmp -s - "$ts_tmp"; then
        s=stale
        break
      fi
    done
    echo "$s"
  }
  rm -f "$ts_tmp"
}

echo "== ouroboros doctor: $target =="

# --- Commit hook -------------------------------------------------------------
hook="$target/.githooks/commit-msg"
if [ -f "$hook" ]; then
  pass ".githooks/commit-msg exists"
  if [ -x "$hook" ]; then pass "hook is executable"; else fail "hook is not executable (chmod +x)"; fi
  types=$(sed -n 's/^types="\(.*\)"$/\1/p' "$hook")
  scopes=$(sed -n 's/^scopes="\(.*\)"$/\1/p' "$hook")
  if [ -n "$types" ]; then
    pass "hook is canonical-shaped (types=\"$types\" scopes=\"$scopes\")"
    case "$(template_status "$hook" "templates/githooks/commit-msg" strip)" in
      current) pass "hook matches the current template (config aside)" ;;
      stale)   warn "hook is a stale template copy (config aside) — re-stamp from the template" ;;
      *)       warn "hook diverged from every shipped template version — deliberate? reconcile by hand" ;;
    esac
  else
    warn "hook is not the canonical template (no types= variable); its regex is still the source of truth"
  fi
else
  fail "no .githooks/commit-msg (init.sh installs one; derive types/scopes from the histogram below)"
fi

if [ -f "$target/.githooks/pre-commit" ]; then
  if [ -x "$target/.githooks/pre-commit" ]; then
    pass ".githooks/pre-commit exists (gate-green-before-commit is enforced)"
  else
    fail ".githooks/pre-commit is not executable — git silently skips it (chmod +x)"
  fi
  case "$(template_status "$target/.githooks/pre-commit" "templates/githooks/pre-commit")" in
    current) : ;;
    stale)   warn "pre-commit is a stale template copy — re-stamp from the template" ;;
    *)       warn "pre-commit diverged from every shipped template version — deliberate (scoped variant)? keep it reconciled" ;;
  esac
else
  warn "no .githooks/pre-commit — gate-green-before-commit is prose only (init.sh installs one)"
fi
if [ -x "$target/.githooks/secret-scan" ]; then
  pass ".githooks/secret-scan exists"
  case "$(template_status "$target/.githooks/secret-scan" "templates/githooks/secret-scan")" in
    current) : ;;
    stale)   warn "secret-scan is a stale template copy — upstream patterns are newer; re-stamp and re-apply local exemptions" ;;
    *)       warn "secret-scan diverged from every shipped template version — local extensions are fine, but fold in upstream pattern updates" ;;
  esac
else
  warn "no .githooks/secret-scan (init.sh installs it; pre-commit and doctor call it)"
fi

hookspath=$(git -C "$target" config core.hooksPath)
if [ "$hookspath" = ".githooks" ]; then
  pass "core.hooksPath wired to .githooks"
else
  fail "core.hooksPath is '${hookspath:-unset}' — the hook never runs (make hooks / init.sh wires it)"
fi

# --- Empirical conformance: replay recent subjects through the hook ----------
if [ -f "$hook" ] && [ -x "$hook" ] && [ "$(git -C "$target" rev-list --count HEAD 2>/dev/null || echo 0)" -gt 0 ]; then
  tmp_subj=$(mktemp)
  tmp_list=$(mktemp)
  git -C "$target" log --format=%s -20 > "$tmp_list"
  bad=0
  while IFS= read -r s; do
    printf '%s\n' "$s" > "$tmp_subj"
    (cd "$target" && ./.githooks/commit-msg "$tmp_subj") >/dev/null 2>&1 || bad=$((bad + 1))
  done < "$tmp_list"
  rm -f "$tmp_subj" "$tmp_list"
  if [ "$bad" -eq 0 ]; then
    pass "last 20 commit subjects all satisfy the hook"
  else
    warn "$bad of the last 20 commit subjects fail the hook (drift between hook and practice — reconcile toward observed history)"
  fi
fi

# --- Docs --------------------------------------------------------------------
if [ -f "$target/AGENTS.md" ]; then
  case "$(block_status "$target/AGENTS.md" "templates/AGENTS.md")" in
    current) pass "AGENTS.md carries the current shared conventions (repo sections aside)" ;;
    stale)   warn "AGENTS.md is a stale template copy (shared block) — re-sync from templates/AGENTS.md" ;;
    *)       warn "AGENTS.md diverged from every shipped template version (diff \"$tpl/AGENTS.md\" \"$target/AGENTS.md\")" ;;
  esac
else
  fail "no AGENTS.md (init.sh installs it)"
fi

if [ -f "$target/CLAUDE.md" ]; then
  if grep -q '^@AGENTS.md$' "$target/CLAUDE.md"; then
    pass "CLAUDE.md imports @AGENTS.md"
  else
    warn "CLAUDE.md does not import @AGENTS.md (add the import near the top, then dedupe overlapping conventions)"
  fi
  if grep -qn 'Commit messages:' "$target/CLAUDE.md"; then
    echo "INFO  CLAUDE.md documents a commit format — verify it matches the hook exactly:"
    grep -n 'Commit messages:' "$target/CLAUDE.md" | head -2 | sed 's/^/      /'
  fi
else
  warn "no CLAUDE.md (templates/CLAUDE.md is the skeleton)"
fi

# --- Context budget: keep the always-loaded docs lean ------------------------
# CLAUDE.md and everything it @-imports load into agent context every session;
# unbounded growth is runaway context. One-sentence-per-line house style makes
# the non-blank line count a faithful proxy for prose volume. WARN, not FAIL:
# a budget is a nudge to trim, not a wall (density beats a hard line ceiling).
context_budget=150
if [ -f "$target/CLAUDE.md" ]; then
  loaded="CLAUDE.md"
  total=$(grep -vc '^[[:space:]]*$' "$target/CLAUDE.md")
  # Direct @-imports (one level): a line starting with @ names a path to pull in.
  imp_list=$(mktemp)
  sed -n 's/^@\([^[:space:]]*\).*/\1/p' "$target/CLAUDE.md" > "$imp_list"
  while IFS= read -r imp; do
    [ -f "$target/$imp" ] || continue
    total=$((total + $(grep -vc '^[[:space:]]*$' "$target/$imp")))
    loaded="$loaded + $imp"
  done < "$imp_list"
  rm -f "$imp_list"
  if [ "$total" -le "$context_budget" ]; then
    pass "always-loaded docs within context budget ($total/$context_budget non-blank lines: $loaded)"
  else
    warn "always-loaded docs over context budget ($total/$context_budget non-blank lines: $loaded) — trim CLAUDE.md; it loads every session"
  fi
fi

if [ -f "$target/.editorconfig" ]; then pass ".editorconfig present"; else warn "no .editorconfig (init.sh installs it)"; fi

# --- Makefile verb contract --------------------------------------------------
mk=""
for f in Makefile makefile; do [ -f "$target/$f" ] && mk="$target/$f" && break; done
if [ -n "$mk" ]; then
  for v in check fmt hooks dev; do
    if grep -qE "^$v:" "$mk"; then
      pass "make $v exists"
    else
      warn "make $v missing (verb contract: check/fmt/hooks/dev, mapped onto the repo's real toolchain)"
    fi
  done
  if grep -qE "^test:" "$mk"; then
    pass "make test exists"
  else
    warn "make test missing — if check already runs tests, alias it; if the repo has no tests, that is the real gap"
  fi
else
  warn "no Makefile — map the verb contract onto the repo's toolchain (templates/python|node|swift/Makefile)"
fi

# --- Testing policy ------------------------------------------------------------
# The testing skill is stamped everywhere; the pytest plugin, its layer suffixes,
# and the scoped pre-commit apply wherever python tests exist.
skill="$target/.claude/skills/testing/SKILL.md"
if [ -f "$skill" ]; then
  case "$(template_status "$skill" "templates/skills/testing/SKILL.md")" in
    current) pass "testing skill matches the current template" ;;
    stale)   warn "testing-skill is a stale template copy — re-stamp from the template" ;;
    *)       warn "testing-skill diverged from every shipped template version — repo specifics belong in AGENTS.md" ;;
  esac
else
  warn "no .claude/skills/testing/SKILL.md — agents choose tests without the admission bar (init.sh installs it)"
fi

pytests=$(git -C "$target" ls-files | grep -E '(^|/)test_[^/]*\.py$' || true)
if [ -n "$pytests" ]; then
  plugin="$target/tests/testing_policy.py"
  if [ -f "$plugin" ]; then
    case "$(template_status "$plugin" "templates/python/tests/testing_policy.py" backfill)" in
      current) pass "tests/testing_policy.py matches the current template (BACKFILL aside)" ;;
      stale)   warn "testing-policy is a stale template copy (BACKFILL aside) — re-stamp from the template" ;;
      *)       warn "testing-policy diverged from every shipped template version — deliberate? reconcile by hand" ;;
    esac
    backlog=$(awk '/^BACKFILL: / { on = ($0 !~ /(set\(\)|\})$/); next } on && /^\}/ { on = 0 } on' "$plugin" | grep -c '"' || true)
    [ "$backlog" -gt 0 ] && echo "INFO  $backlog test module(s) still on BACKFILL, awaiting their opening strings"
    if grep -qs 'testing_policy' "$target/pytest.ini" "$target/pyproject.toml" "$target/setup.cfg" \
         "$target/tox.ini" "$target/conftest.py" "$target/tests/conftest.py"; then
      pass "pytest loads the testing policy plugin"
    else
      warn "tests/testing_policy.py exists but no pytest config loads it (addopts = -p testing_policy, pythonpath = tests)"
    fi
  else
    warn "python tests but no tests/testing_policy.py — layers, opening strings and the time budget go unenforced (init.sh -l python installs it)"
  fi
  loose=$(printf '%s\n' "$pytests" | grep -vE '_(unit|integration|feature|sweep|live)\.py$' || true)
  if [ -n "$loose" ]; then
    warn "$(printf '%s\n' "$loose" | grep -c .) test module(s) name no layer (_unit, _integration, _feature, _sweep, _live) (first 5):"
    printf '%s\n' "$loose" | head -5 | sed 's/^/      /'
  else
    pass "every test module names its layer"
  fi
  pins=$(printf '%s\n' "$pytests" | grep -E '_unit\.py$' | while IFS= read -r f; do
    grep -oE "[\"'][0-9a-f]{16,}[\"']" "$target/$f" 2>/dev/null | grep -q '[a-f]' && printf '%s\n' "$f"
  done)
  if [ -n "$pins" ]; then
    warn "unit tests pin a digest of output — assert a property instead, keep digests in a sweep (first 5):"
    printf '%s\n' "$pins" | head -5 | sed 's/^/      /'
  fi
  if [ -n "$mk" ] && ! grep -qE '^check-staged:' "$mk"; then
    warn "make check-staged missing — every commit runs the whole suite instead of the tests the change reaches"
  fi
  if [ -n "$mk" ] && ! grep -qE '^budget:' "$mk"; then
    warn "make budget missing — no cold per-test time cap (pytest --budget 1 -p no:cacheprovider)"
  fi
fi

# --- Lockfile freshness --------------------------------------------------------
if [ -f "$target/uv.lock" ]; then
  if command -v uv >/dev/null 2>&1; then
    if (cd "$target" && uv lock --check >/dev/null 2>&1) || (cd "$target" && uv lock --locked >/dev/null 2>&1); then
      pass "uv.lock is fresh against pyproject.toml"
    else
      warn "uv.lock is STALE against pyproject.toml — a fresh checkout fails; refresh as its own commit"
    fi
  else
    echo "INFO  uv.lock present but uv unavailable; freshness unchecked"
  fi
fi
if [ -f "$target/poetry.lock" ]; then
  warn "poetry is superseded by uv (DECISIONS.md has the migration recipe)"
  if command -v poetry >/dev/null 2>&1; then
    if (cd "$target" && poetry check --lock >/dev/null 2>&1); then
      pass "poetry.lock is fresh against pyproject.toml"
    else
      warn "poetry.lock is STALE against pyproject.toml — a fresh checkout fails; refresh as its own commit"
    fi
  else
    echo "INFO  poetry.lock present but poetry unavailable; freshness unchecked"
  fi
fi

# --- CI ----------------------------------------------------------------------
remote=$(git -C "$target" remote get-url origin 2>/dev/null)
gate="$target/.github/workflows/gate.yml"
if [ -f "$gate" ]; then
  if grep -q 'make check' "$gate"; then
    pass "CI gate runs make check"
  else
    warn "CI gate exists but does not run make check (CI must run the gate, nothing else)"
  fi
else
  case "$remote" in
    *github.com*) warn "GitHub remote but no .github/workflows/gate.yml (templates/github/workflows/gate.yml)" ;;
    *) echo "INFO  no GitHub remote; CI not applicable" ;;
  esac
fi

# --- Security ----------------------------------------------------------------
leaks=$(git -C "$target" ls-files | grep -E '\.pem$|\.key$|(^|/)id_rsa|(^|/)secrets\.(env|json)$' || true)
if [ -n "$leaks" ]; then
  fail "credential-shaped FILENAMES are tracked (flag to the operator; do not rewrite history unilaterally):"
  echo "$leaks" | sed 's/^/      /'
else
  pass "no credential-shaped tracked filenames"
fi

scanner="$target/.githooks/secret-scan"
[ -x "$scanner" ] || scanner="$tpl/githooks/secret-scan"
if (cd "$target" && "$scanner" --tracked >/dev/null 2>&1); then
  pass "content secret scan clean ($(basename "$(dirname "$scanner")")/secret-scan --tracked)"
else
  fail "content secret scan found credential-shaped VALUES — rerun for redacted locations: (cd $target && $scanner --tracked)"
fi

# --- Comment discipline --------------------------------------------------------
# Advisory (WARN): the one-line-comment principle, mechanized. Heuristic by
# nature, so it nudges rather than gates.
cscan="$target/.githooks/comment-scan"
[ -x "$cscan" ] || cscan="$tpl/githooks/comment-scan"
if cs_out=$( (cd "$target" && "$cscan" --tracked) 2>/dev/null ); then
  pass "no multi-line comment blocks in tracked sources"
else
  n=$(printf '%s\n' "$cs_out" | grep -c 'comment block$')
  warn "$n multi-line comment block(s) in tracked sources — code self-describes; comments are one line (first 5):"
  printf '%s\n' "$cs_out" | grep 'comment block$' | head -5 | sed 's/^/      /'
fi

# --- ESLint strictness ---------------------------------------------------------
for pj in "$target"/package.json "$target"/*/package.json; do
  [ -f "$pj" ] || continue
  lint_line=$(grep -E '"lint": *"[^"]*eslint' "$pj") || continue
  rel=${pj#"$target"/}
  case "$lint_line" in
    *--max-warnings*) pass "$rel lint runs eslint with --max-warnings" ;;
    *) warn "$rel lint runs eslint without --max-warnings 0 — a warning that never fails never gets fixed" ;;
  esac
done

# --- Prettier cache ------------------------------------------------------------
for pj in "$target"/package.json "$target"/*/package.json; do
  [ -f "$pj" ] || continue
  if grep -qE '"format(:check)?": *"[^"]*prettier[^"]*--cache' "$pj"; then
    warn "${pj#"$target"/} runs prettier with --cache, whose stale entries can pass a failing check (DECISIONS.md has the recipe)"
  fi
done

# --- Swift strictness ----------------------------------------------------------
# No test plugin holds Swift tests to their layer and opening string, so the
# doctor reads both from the files; all of it applies wherever a manifest exists.
manifest="$target/Package.swift"
if [ -f "$manifest" ]; then
  if grep -q 'treatAllWarnings(as: *\.error)' "$manifest"; then
    pass "Package.swift fails the build on any warning"
  elif grep -q 'warnings-as-errors' "$manifest"; then
    warn "Package.swift passes -warnings-as-errors through unsafe flags, superseded by the manifest setting (DECISIONS.md has the recipe)"
  else
    warn "Package.swift does not treat warnings as errors — a warning that never fails never gets fixed (templates/swift/Package.swift has the settings block)"
  fi
  if [ -f "$target/.swift-format" ]; then
    pass ".swift-format present"
  else
    warn "no .swift-format — lint runs on the formatter's lenient defaults (init.sh -l swift installs it)"
  fi
  if [ -n "$mk" ]; then
    lint_cmd=$(grep -E 'swift[ -]format lint' "$mk" || true)
    case "$lint_cmd" in
      "") warn "Makefile never runs swift format lint — formatting and lint rules go unchecked (templates/swift/Makefile)" ;;
      *--strict*) pass "Makefile runs swift format lint with --strict" ;;
      *) warn "Makefile runs swift format lint without --strict — findings print and pass" ;;
    esac
  fi
  swift_tests=$(git -C "$target" ls-files | grep -E '(^|/)Tests/.*\.swift$' | while IFS= read -r f; do
    grep -qE '@Test|XCTestCase' "$target/$f" 2>/dev/null && printf '%s\n' "$f"
  done)
  if [ -n "$swift_tests" ]; then
    loose=$(printf '%s\n' "$swift_tests" | grep -vE '_(unit|integration|feature|sweep|live)\.swift$' || true)
    if [ -n "$loose" ]; then
      warn "$(printf '%s\n' "$loose" | grep -c .) Swift test file(s) name no layer (_unit, _integration, _feature, _sweep, _live) (first 5):"
      printf '%s\n' "$loose" | head -5 | sed 's/^/      /'
    else
      pass "every Swift test file names its layer"
    fi
    unopened=$(printf '%s\n' "$swift_tests" | while IFS= read -r f; do
      tests=$(grep -cE '^[[:space:]]*@Test' "$target/$f")
      [ "$(grep -c 'Input:' "$target/$f")" -ge "$tests" ] && [ "$(grep -c 'Catches:' "$target/$f")" -ge "$tests" ] \
        || printf '%s\n' "$f"
    done)
    if [ -n "$unopened" ]; then
      warn "$(printf '%s\n' "$unopened" | grep -c .) Swift test file(s) hold a test whose name lacks Input: or Catches: — put them in the @Test display name (first 5):"
      printf '%s\n' "$unopened" | head -5 | sed 's/^/      /'
    else
      pass "every Swift test names its input and the mistake it catches"
    fi
  fi
fi

# --- Vercel ignore step --------------------------------------------------------
for vj in $(git -C "$target" ls-files -- 'vercel.json' '*/vercel.json' 2>/dev/null); do
  grep -q '"ignoreCommand"' "$target/$vj" || continue
  if grep -q 'HEAD^' "$target/$vj"; then
    warn "$vj ignoreCommand diffs HEAD^, which misses earlier commits in a multi-commit push — diff VERCEL_GIT_PREVIOUS_SHA (templates/vercel/vercel.json)"
  else
    pass "$vj ignoreCommand diffs against the last deployment"
  fi
done

# --- Config suggestion from history ------------------------------------------
if [ "$(git -C "$target" rev-list --count HEAD 2>/dev/null || echo 0)" -gt 0 ]; then
  echo "== type(scope) histogram, last 100 subjects (derive -t/-s for init.sh from this) =="
  git -C "$target" log --format=%s -100 \
    | sed -E -e 's/^([a-z]+)\(([^)]*)\): .*/\1(\2)/' -e 't' \
             -e 's/^([a-z]+): .*/\1/' -e 't' \
             -e 's/.*/NONCONFORMING/' \
    | sort | uniq -c | sort -rn | head -10
fi

echo "== summary: $fails fail, $warns warn =="
[ "$fails" -eq 0 ]
