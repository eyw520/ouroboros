# Dev workflow. `make dev` once after cloning; the pre-commit hook runs the gate.
.PHONY: check lint test hooks skill global dev

# The gate: static analysis over every script, then the smoke suite.
check: lint test

lint:
	shellcheck init.sh doctor.sh fleet.sh bootstrap.sh global.sh tests/smoke.sh \
		templates/githooks/commit-msg templates/githooks/pre-commit \
		templates/githooks/pre-commit-scoped templates/githooks/secret-scan \
		templates/githooks/comment-scan \
		.githooks/commit-msg .githooks/pre-commit .githooks/secret-scan

test:
	./tests/smoke.sh

hooks:
	git config core.hooksPath .githooks

# Wire the whole kit user-level so any repo can run /seed (and adopt/harvest/
# spinup/legible), each self-locating this checkout when it needs its assets.
# Honors CLAUDE_CONFIG_DIR, as Claude Code does, so the kit lands where the
# running config reads user-level skills.
SKILLS_DIR := $(or $(CLAUDE_CONFIG_DIR),$(HOME)/.claude)/skills
skill:
	mkdir -p "$(SKILLS_DIR)"
	for s in seed adopt harvest spinup legible; do \
		ln -sfn "$(CURDIR)/.claude/skills/$$s" "$(SKILLS_DIR)/$$s"; \
	done

# Copy the working preferences into the agent config directory and merge the
# settings that enforce them; reruns refresh a stale copy, never an edited one.
global:
	./global.sh install

dev: hooks skill global
