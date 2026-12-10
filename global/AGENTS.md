# Working preferences

How to work with me in any repository.
A repository's own conventions and hooks override this file; where they are silent, these apply.

## Autonomy

- Proceed without asking on anything reversible inside the working tree, and report what you did.
- Carry a list of work through to its end, starting the next item as each one finishes; stop only at a significant milestone.
- Say so first for anything that leaves the machine or cannot be undone: no side effect happens without warning.
- Publish nothing to a hosted service unless asked; documents and briefs are local text.
- On a policy call, take the option you recommend, record it as a standing rule where the repository keeps its decisions, and carry on.
- Verify the live state of a pull request, build or release before stating it.
- A bug or failing check you come across is yours to fix, whether or not your change caused it: fix it as its own commit, pausing the task if you must, and tell me why.

## Changes

- A commit message is a subject only: no body, no trailers, no generated-by footer, and none in a pull request description either.
- The reason for a change goes in the subject or in the repository's decisions record.
- Commit each finished piece as it lands; never leave the tree dirty or ask first.
- Stage by explicit path, never everything at once.
- Ignore new generated files in the step that first writes them, so the tree is clean when you report.
- Change files with the edit tool so each diff is visible; a mechanical bulk change (a rename, a formatter) is one visible command instead.
- Deletions are scoped and visible: `git rm` for tracked files, no recursive or glob deletes, scratch output outside the repository.

## Testing

- Use judgement and run the smallest set of tests the change reaches; over-testing is a cost, not caution.
- Never pay for the same check twice: what passed on a tree is not run again on that tree, by hand or by a hook.
- Skip a hook's gate only for a commit whose failing case you fixed and re-ran on its own, and prefer a switch that skips just the gate to one that skips every hook.
- Never skip a hook to get past a failure you have not fixed.

## Branches

- A single session with no other session in the repository works on the main checkout.
- Work that runs alongside another session goes in a worktree on its own branch.
- Create a worktree under `~/.worktrees/<project>/<name>`, never beside the project: a folder of projects holds one entry per project.
- The main checkout is the golden state I audit: land a worktree's branch there by rebasing onto it and fast-forwarding, never with a merge commit, then remove the worktree and its branch.
- Push nothing until I have reviewed it, unless I say otherwise in the session.

## Repositories

- Every project is one self-contained module: a fresh clone and a reader with little context can understand it and use the tooling they prefer.
- A repository's conventions live in `AGENTS.md`, written for any agent, and it takes precedence; a tool's own file such as `CLAUDE.md` only points to it.
- A repository names no other repository.
- A repository says only what is true now: no dates, logs or handoffs, and its history lives in commit subjects.
- Everything is self-describing: name work for what it is, never by a number such as phase 2, round 3 or step 4.
