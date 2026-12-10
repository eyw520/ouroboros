# Dev workflow. `make dev` once after cloning; the pre-commit hook runs the gate.
# Every tool here ships with the Swift toolchain, so a fresh clone installs nothing.
# The build is incremental (`.build/` — gitignore it, never delete it by hand): a warm no-change gate should cost
# seconds. A checkout that was moved or renamed carries stale paths in it; `swift package clean` clears them.
.PHONY: check lint types test fmt hooks dev

SWIFT_FILES := Package.swift Sources Tests

# A toolchain installed without the full IDE keeps the test macros outside the default plugin search path.
# It also ships no SwiftUI macro plugin: `@State` does not compile there, so view state lives in `@Observable` objects.
TEST_PLUGINS := $(shell xcode-select -p 2>/dev/null)/usr/lib/swift/host/plugins/testing
TEST_FLAGS := $(if $(wildcard $(TEST_PLUGINS)),-Xswiftc -plugin-path -Xswiftc $(TEST_PLUGINS))

# The gate: CI and the pre-commit hook run all of it, cheapest check first.
check: lint types test

# Formatting and the rules in `.swift-format`; --strict fails on a finding, since a warning that never fails never gets fixed.
# The two documentation rules stay off: a comment on every public declaration contradicts keeping only comments code cannot replace.
lint:
	swift format lint --strict --recursive $(SWIFT_FILES)

# Compiles every target, tests included, under the strict settings in `Package.swift`: any warning fails.
types:
	swift build --build-tests $(TEST_FLAGS)

test:
	swift test $(TEST_FLAGS)

# Auto-fix what the gate would flag: formatting and the rules that can rewrite.
fmt:
	swift format format --in-place --recursive $(SWIFT_FILES)

# Wire the repo's commit-message hook (dormant until core.hooksPath points at it).
hooks:
	git config core.hooksPath .githooks

# One-shot setup for a fresh clone: the commit hook plus a first build.
# Find a built binary with `swift build --show-bin-path`; its location differs between build backends.
dev: hooks
	swift build
