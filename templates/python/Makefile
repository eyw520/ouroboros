# Dev workflow. `make dev` once after cloning; the pre-commit hook runs the gate.
# ruff and mypy cache incrementally by default (.ruff_cache/.mypy_cache —
# gitignore them, never disable them): a warm no-change gate should cost seconds.
.PHONY: check check-staged lint types test test-staged budget fmt hooks dev

# Files every test can read without importing: a staged change to one runs the whole suite.
SHARED_INPUTS := ^(pyproject\.toml|uv\.lock|\.python-version|pytest\.ini|Makefile|.*conftest\.py|tests/testing_policy\.py)$$

# The gate: CI runs all of it, and the pre-commit hook runs it or `check-staged`.
check: lint types test

# The staged paths: from the hook when it ran the gate without git's own environment, else from the index.
STAGED = printf '%s\n' "$${STAGED_FILES-$$(git diff --cached --name-only)}"

# Paths no check reads: a commit that stages nothing else runs no gate. Anything unlisted runs it.
INERT := ^(\.gitignore|\.gitattributes|\.editorconfig|LICENSE[^/]*|\.github/.*|\.githooks/.*|.*\.md)$$

# The pre-commit gate: lint and types in full (each caches), and only the tests the staged change can reach.
check-staged:
	@if ! $(STAGED) | grep -qvE '$(INERT)'; then echo "check-staged: nothing staged that a check reads"; \
	else $(MAKE) lint types test-staged; fi

lint:
	uv run ruff check .
	uv run ruff format --check .

types:
	uv run mypy .

test:
	uv run pytest -q

# Only the tests a change can reach: pytest-testmon selects by the code each test last ran (`uv add --dev
# pytest-testmon` and gitignore `.testmondata` once the suite is slow enough to matter); without it, everything runs.
test-staged:
	@if $(STAGED) | grep -qE '$(SHARED_INPUTS)'; then \
	  echo "test-staged: a shared input changed; running every test"; $(MAKE) test; \
	elif uv run python -c 'import testmon' 2>/dev/null; then uv run pytest -q --testmon; \
	else echo "test-staged: pytest-testmon not installed; running every test"; $(MAKE) test; fi

# Every test within one second of setup and call, measured cold, so warm caches do not hide what a test costs.
budget:
	uv run pytest -q -p no:cacheprovider --budget 1

# Auto-fix what the gate would flag: import order, style, formatting.
fmt:
	uv run ruff check . --fix
	uv run ruff format .

# Wire the repo's commit-message hook (dormant until core.hooksPath points at it).
hooks:
	git config core.hooksPath .githooks

# One-shot setup for a fresh clone: dependencies plus the commit hook.
dev: hooks
	uv sync
