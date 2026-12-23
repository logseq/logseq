---
name: logseq-debug-workflow
description: Debug Logseq bugs with the right runtime, concrete before/after evidence, and end-to-end reproduction steps.
---

# Logseq Debug Workflow

Use for any Logseq bug investigation.

## Core rule

Treat this as a debugging workflow, not a code-only change.

Before claiming a fix, you must:

1. Choose the correct runtime and say why:
   - web app for renderer, DOM, UI, frontend state
   - native LUI desktop host for desktop window, IPC, and app config
   - db-worker / db-worker-node for worker DB behavior, queries, transactions
   - CLI for `logseq` command behavior
2. Reproduce the bug in that runtime before editing code.
3. Capture concrete evidence from that runtime: REPL output, CLI output, logs, or a failing test that matches the real runtime path.
4. Check relevant logs early.
5. Apply the smallest justified fix.
6. Re-run the same reproduction flow after the fix and capture evidence again.
7. Include restart/reload/reopen verification when the bug involves settings, startup, persistence, window creation, or cross-process behavior.

## Do not conclude early

Do **not** say the bug is fixed if any of these is missing:

- pre-fix reproduction evidence
- relevant log evidence, or an explicit statement that checked logs had nothing useful
- post-fix evidence from the same runtime/path
- required end-to-end lifecycle verification

Unit tests alone are **not** enough when this skill applies, unless the bug is truly unit-level and you explicitly justify that.

If the environment blocks full verification, report:

- the blocker
- what you tried
- which evidence is still missing
- the strongest partial evidence you have

## Debugging tools

### General

- Add labeled `prn` checkpoints when helpful.
- Use small REPL/eval checks.
- Use targeted tests to confirm behavior.
- Inspect only relevant inputs, branches, transformed values, outputs, and errors.
- For async flows, inspect both sides of the async boundary.

### Runtime checks

Use unit tests, worker tests, CLI commands, browser checks, or the native desktop host. When the bug is in the web UI, also open the app in the browser and verify the behavior there.

### Logs

Logs are evidence. Check them early for CLI, worker, IPC, async, or persistence issues.

Common locations:
- `~/Library/Logs/Logseq/main.log`
- `~/Library/Logs/Logseq/main.old.log`
- `~/Library/Application Support/Logseq/configs.edn`
- graph-local `db-worker-node-<timestamp>.log`

### Logseq CLI

Before using `logseq`, load `logseq-cli` skill.

## Required final output

The final response must include these sections or an equivalent structure:

1. **Runtime chosen** — which *runtime REPL* you used and why
2. **Pre-fix reproduction** — reproduce bug in *runtime REPL*, exact steps and evidence
3. **Root cause** — concrete cause and relevant files/flow
4. **Fix applied** — short description of the change
5. **Post-fix verification** — same steps again with new evidence
6. **Additional verification** — tests/checks run, and what was not verified
7. **Gaps or blockers** — any missing evidence and why

## Mobile playback for UI pull requests

1. Record the same interaction before and after the fix. Compare the behavior with master and label each build accurately.
2. Use an MP4 with H.264 video, yuv420p pixel format and fast start (`-movflags +faststart`). Keep recordings outside Git. Avoid animated WebP.
3. Attach the MP4 directly to the GitHub PR description with `gh pr edit NUMBER --attach ./comparison.mp4` or the GitHub attachment control. Verify the published description.
4. Open the video from the PR in GitHub on iPhone. Check that it starts and seeks. Playback inside the chat app only verifies that delivery path.
5. If playback fails, inspect the final video response with `curl -sSL -D - -o /dev/null -H 'Range: bytes=0-1' "$VIDEO_URL"`. Expect HTTP 206, `Content-Type: video/mp4`, and `Content-Range: bytes 0-1/TOTAL`. A full HTTP 200 response with `Content-Disposition: attachment` can force a download. Keep signed URLs and response credentials private.
6. If uploads are blocked, share the MP4 directly in chat and report the GitHub upload error. Avoid substituting a chat download proxy in the PR. Mark mobile playback unverified until tested from GitHub on a phone.

## Quick checklist

Before ending, make sure the answer is yes to all:

- Did I reproduce the bug before fixing it?
- Did I show evidence, not just claim reproduction?
- Did I inspect relevant logs?
- Did I verify in the correct runtime?
- Did I rerun the same scenario after the fix?
- Did I include both before and after evidence in the final output?
- Did I avoid claiming completion if required evidence is missing?

## Verification reminders

- Never run tests, lint, build, or E2E verification in the background.
- Check logs before trusting REPL/CLI output alone.
- For performance bugs, compare `--profile` before/after on the same graph and command.
- For CLI bugs, reuse the same `--graph`, `--data-dir`, and output mode.
- For REPL debugging, verify against the intended runtime, not a stale one.

Common checks: `bb dev:test -v <namespace/testcase-name>`, `bb dev:lint-and-test`, `bb dev:cli-e2e`.
