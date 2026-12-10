# Decisions

The tooling verdicts behind the templates: what the standard prescribes, why, and how to migrate a repo that predates the verdict.
`doctor.sh` warns on superseded tooling; `/adopt` applies migrations; `/harvest` records a new verdict when a better convention proves out in the wild.
One entry per verdict, newest first — a verdict without a migration recipe is not done.

## Warnings as errors through the manifest setting (2026-12-10)

Verdict: a Swift package fails its build on any warning with `.treatAllWarnings(as: .error)` in a settings block every target shares; `.unsafeFlags(["-warnings-as-errors"])` is superseded.
Why: a package that declares unsafe flags cannot be consumed as a versioned dependency, and the raw flag is invisible to the package manager, while the setting is scoped to the package's own targets and leaves a dependency's warnings alone.
The trade is the manifest's tools version: the setting needs 6.2, so a package pinned below it raises its floor or keeps the flag until it can.
The same block carries the upcoming language rules (`ExistentialAny`, `InternalImportsByDefault`, `MemberImportVisibility`), so strictness is declared once and no target can opt out by omission.
Migrate:
1. Set `// swift-tools-version: 6.2` and copy the `strict` block from `templates/swift/Package.swift`, giving every target `swiftSettings: strict`.
2. Delete the `unsafeFlags` entry.
3. Build with the tests (`make types`) and fix what the upcoming rules reject: `any` on protocol types, `public import` where a public API exposes another module's type, and an explicit import for every module whose members a file uses.
4. Build once in release as well, since optimisation surfaces warnings a debug build does not.

## The toolchain's formatter as the Swift linter (2026-12-10)

Verdict: Swift repos format and lint with `swift format`, which ships with the toolchain, run as `swift format lint --strict` against a committed `.swift-format`; a separate linter is added only for a rule it lacks, and beside it, never instead.
Why: nothing to install or pin, so a fresh clone and CI run the same linter as the compiler they build with; one config file covers formatting and rules, and `make fmt` fixes most of what `make lint` reports.
Its default rule set is lenient, which is why the stamped config turns on the opt-in rules: no force unwrap, no force try, no implicitly unwrapped optional, early exits, and the others listed in `templates/swift/swift-format`.
The trade is coverage: it has no function-length or complexity rules, the one reason to add another linter.
Migrate:
1. Copy `templates/swift/swift-format` to `.swift-format` and the `lint` and `fmt` verbs from `templates/swift/Makefile`.
2. Run `make fmt`, then `make lint`, and fix by hand what remains; a force unwrap usually becomes a `guard` or a decoding that cannot fail.
3. Remove the other linter's config and its install step unless a rule in it has no counterpart, and then keep only those rules.

## Commits run the tests the change reaches (2026-11-25)

Verdict: the pre-commit gate runs `make check-staged` — lint and types in full, and only the tests the staged change reaches, selected by `pytest-testmon` — while CI runs the whole of `make check`.
Why: a suite admitted one test at a time grows with every commit, so a hook that runs all of it costs more each week until people reach for `--no-verify`, which drops the secret scan too; selection keeps the per-commit cost proportional to the change, not to the repo's age.
Selection by recorded coverage beats selection by import graph for the common case, since an edit inside one function reruns only the tests that executed it; a shared input (manifest, lockfile, pytest config, `conftest.py`, the policy plugin) runs everything, because no coverage record sees it.
The trade is local only: a test that reads a file without importing it is invisible to the selector, and CI's full run catches it.
Migrate:
1. `uv add --dev pytest-testmon` and gitignore `.testmondata`.
2. Copy the `check-staged`, `test-staged` and `budget` targets and the `SHARED_INPUTS` line from `templates/python/Makefile`, adding any repo file every test reads.
3. Re-stamp `.githooks/pre-commit` (it prefers `check-staged` when the Makefile defines it).
4. Run `make test-staged` once to build the coverage database, then edit one source function and confirm only its tests run.

## uv over poetry (2026-07-19)

Verdict: Python dependency management is `uv`; `poetry` is superseded.
Why: order-of-magnitude faster installs (CI minutes become seconds), one binary with no bootstrap step (the `pipx install poetry` CI dance disappears), `.python-version` honored natively by `uv python install`, and lockfile freshness is one read-only flag (`uv lock --check`).
The templates already assume it (`templates/python/Makefile`, the CI gate).
Migrate:
1. `uvx migrate-to-uv` in the repo root converts the poetry sections of `pyproject.toml` and writes `uv.lock` (manual fallback: rewrite `[tool.poetry]` as PEP 621 `[project]`, then `uv lock`).
2. Swap Makefile verbs from `poetry run` to `uv run`; `dev` becomes `hooks` + `uv sync`.
3. CI: drop `pipx install poetry` and `cache: poetry`; use `astral-sh/setup-uv` with `enable-cache: true`, then `uv python install` and `uv sync --frozen`.
4. Run the full gate before and after; delete `poetry.lock` (and `poetry.toml`) only once green.
`doctor.sh` reports which repos still lag this verdict — status lives there, not here.

## Committed .githooks over husky (2026-07-19)

Verdict: git hooks live in a committed `.githooks/` wired via `core.hooksPath`, never husky.
Why: zero dependencies, works in non-node repos, no package.json coupling, and the hooks are plain scripts the doctor can parse and replay (`types=`/`scopes=` are machine-readable).
Migrate: install the canonical hooks (`init.sh` or `/adopt`), port any custom hook logic into them, wire `core.hooksPath .githooks` (the `hooks` make verb), then delete `.husky/`, the husky dependency, and its `prepare` script.

## Uncached Prettier in the gate (2026-09-07)

Prettier's `--cache` can hold a stale "clean" verdict: a repo's local `make check` and pre-commit stayed green for eight consecutive commits while a cold CI rejected two unformatted files, and `--write --cache` had skipped the same files for the same reason.
Prettier was idempotent on those files, so the cache was wrong, not the formatter; and Prettier deletes its cache on any uncached run, which hides the evidence.
A check leg that can return a false pass breaks the rule that local and CI cannot drift, for a saving of about a second.
Verdict: `prettier --check .` and `prettier --write .` without `--cache`; eslint, tsc, and cspell keep theirs.
Recipe: `sed -i.bak -E 's/(prettier --(check|write))( --cache)?/\1/' package.json && rm package.json.bak`, then `make check` cold.
