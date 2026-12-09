# Dev workflow. `make dev` once after cloning; the pre-commit hook runs the gate.
# Cache where a stale entry cannot pass a failing check: eslint --cache, tsc --incremental
# (set "incremental": true in tsconfig; gitignore *.tsbuildinfo), cspell --cache. Prettier
# runs uncached: its cache has cleared unformatted files that a cold CI then rejected.
# lint runs eslint with --max-warnings 0: a warning that never fails never gets fixed.
.PHONY: check lint types test fmt hooks dev

# The gate: CI and the pre-commit hook run all of it.
check: types lint test

lint:
	npm run lint
	npm run format:check

types:
	npm run typecheck

test:
	npm test

# Auto-fix what the gate would flag: style, formatting.
fmt:
	npm run format

# Wire the repo's commit-message hook (dormant until core.hooksPath points at it).
# Node repos may prefer the npm `prepare` script: "prepare": "git config core.hooksPath .githooks"
hooks:
	git config core.hooksPath .githooks

# One-shot setup for a fresh clone: dependencies plus the commit hook.
dev: hooks
	npm install
