---
name: openclaw-release-watch
description: Use when the user wants to know if a new OpenClaw release is safe to install before running openclaw-update. Triggers on natural language like "is openclaw stable today", "should I update openclaw", "is there a new openclaw", "agent watch says", "stability score", "is it stable". Polls Agent Watch and IsItStable in parallel for the per-version stability score of every published OpenClaw release, combines the two scores under a conservative default (min), applies a CVE hard gate from IsItStable when present, picks the highest-scoring non-prerelease release newer than the running version, and maps the combined score to a decision (update / warn / hold / block / wait). Read-only by default; with explicit --apply hands off to openclaw-update for the actual install.
---

# OpenClaw Release Watch

Decide whether the latest OpenClaw release is safe to install — based on the Agent Watch stability score, not just the version number — before kicking off `openclaw-update`.

The hard rule: never auto-install on a bad release. The soft rule: don't make the user re-research Agent Watch every time they wonder "should I update?". This skill is the thin decision layer that lives between the user and `openclaw-update`; the apply pipeline itself stays where it is.

## Finding the repo root

**IMPORTANT:** The repo root is NOT your current working directory. It is the directory where the skill source checkout lives on disk. You must resolve it before reading or writing any `local/` path.

Run this command to find it:

```bash
REPO_ROOT=""
for d in \
  ~/.claude/skills/openclaw-release-watch \
  ~/.openclaw/skills/openclaw-release-watch \
  ~/.codex/skills/openclaw-release-watch \
  ~/src/openclaw-skills/skills/openclaw-release-watch; do
  if [ -e "$d" ]; then
    resolved="$(readlink "$d" 2>/dev/null || echo "$d")"
    candidate="$(cd "$resolved/../.." 2>/dev/null && pwd)"
    if [ -d "$candidate/local" ] && [ -d "$candidate/skills" ]; then
      REPO_ROOT="$candidate"
      break
    fi
  fi
done
echo "${REPO_ROOT:?Could not find openclaw-skills repo root}"
```

The result must contain both `local/` and `skills/` directories. Use `$REPO_ROOT` for all paths below.

## Quick start

- **Read-only verdict.** Run `scripts/check.sh` (no flags). It prints a one-line decision (`update` / `warn` / `hold` / `block` / `wait`) and writes the full result to `$REPO_ROOT/local/state/last-check.json`. Use this as the entry point when the user asks "should I update?".
- **Dry-run + verdict.** Run `scripts/check.sh --dry-run-update` to also show what `openclaw update --dry-run` would do, without making any change.
- **Apply.** Run `scripts/check.sh --apply` to install only when the verdict is `update` (or `warn` if `OW_APPLY_ON_WARN=1`). The apply step delegates to `openclaw update --no-restart --yes` and the user is expected to restart the gateway themselves afterwards (matching `openclaw-update` Phase 5's hard rule about in-session restarts).
- **Auto-handoff to `openclaw-update`.** When both skills are present, the canonical end-to-end flow is: load `openclaw-release-watch` first → if verdict is `update`, load `openclaw-update` and let it run the 8-phase pipeline (preflight → release-notes pre-check → backup → update → restart → verify → highlights). The release-watch verdict is a *gate*, not a replacement: the safety phases of `openclaw-update` (backup, diff, highlights) still run.

## What it does

1. Calls **two** stability services in parallel: the Agent Watch JSON API at `https://agentwatch.aicompass.dev/api/projects/openclaw` and IsItStable at `https://isitstable.iclaw.digital/api/public`. Both return per-version scores for every published OpenClaw release, with overlapping but distinct signal (Agent Watch = impact-weighted issues + community ratings; IsItStable = risk gates + per-issue evidence + CVE status).
2. Reads the running `openclaw` version from `openclaw --version` (or `openclaw -V`).
3. Picks the candidate: the highest-scoring non-prerelease release strictly newer than the running version. If no release is newer, falls back to the most recent release as informational context.
4. **Combines the two scores** under `OW_SCORING_MODE` (default `conservative` = min). If the two services disagree, the lower score wins. See `playbooks/scoring.md` for the full mode table.
5. Applies a **CVE hard gate** from IsItStable: any release with `status: "skip-cve"` returns `block` regardless of combined score.
6. Maps the result to a decision (`update` / `warn` / `hold` / `block` / `wait`).
7. Writes the result to `$REPO_ROOT/local/state/last-check.json` so future sessions and cron jobs can diff against it. The state file includes per-source scores and the IsItStable reason string for audit. On every run the prior `last-check.json` is rotated to `$REPO_ROOT/local/state/previous-check.json` and the new state file carries `previous_candidate_tag` and `is_new_release` fields so a cron can gate on "real version change" without having to manage the rotation itself.

## Decision bands

Default thresholds (override per-run via env vars; see `playbooks/scoring.md`):

| Score range | Decision | Meaning |
|-------------|----------|---------|
| `>= 8.2`    | `update` | STABLE — safe to install. |
| `6.8 - 8.1` | `warn`   | MOSTLY STABLE — real issues exist, signal points away from broad breakage. |
| `5.2 - 6.7` | `hold`   | MIXED — check affected workflows first. |
| `3.5 - 5.1` | `block`  | RISKY — refuse to apply. |
| `< 3.5`     | `block`  | UNSTABLE — refuse to apply. |
| `null` / `COLLECTING_SIGNAL` | `wait` | Brand-new release; held neutral for ~3 hours. |

Override per-run:

```bash
OW_UPDATE_MIN_SCORE=7.5 OW_BLOCK_BELOW=2.0 \
  scripts/check.sh --apply --yes
```

## STOP — Always log the verdict

Before recommending action, run `scripts/check.sh` and quote the verdict line. Do not paraphrase, do not collapse it into a longer summary, do not skip it because the user "already knows". The state file is the audit trail — without it, a future session can't tell whether the decision was made on stale or current data.

## Do NOT write to Claude Code's memory system

State — last-check, upgrade decisions, raw Agent Watch payloads — lives ONLY in the skill repo's `local/` directory. Do NOT write release-watch data to Claude Code's memory system (`memory/`, `MEMORY.md`, or any workspace memory files). The skill writes to:

- `local/state/last-check.json` — most recent check (always overwritten)
- `local/state/previous-check.json` — copy of the prior check, written if a previous one exists (diff-friendly)
- `local/memory/upgrade-decisions.md` — append-only log of `apply` runs (future enhancement, not yet implemented)

`local/` is gitignored at the repo root, so nothing in it is ever pushed upstream.

## CLI

```
scripts/check.sh [--dry-run-update] [--apply] [--yes] [--json] [--quiet]

  (no flag)       Read-only verdict. Prints the multi-line summary.
  --dry-run-update  Also show what `openclaw update --dry-run` would do.
  --apply         Run `openclaw update --no-restart --yes` if verdict is update (or warn with OW_APPLY_ON_WARN=1).
  --yes           Skip the update confirmation prompt.
  --json          Print only the JSON state (for cron / agent consumption).
  --quiet         Print only the decision word (one line: `update` / `warn` / `hold` / `block` / `wait`).
```

Exit codes: `0` on a clean run that wrote state. Non-zero only on fetch failure or a refused apply.

## Override env vars

All thresholds are env-overridable for a single run:

```bash
OW_UPDATE_MIN_SCORE=7.5 \
OW_WARN_MIN_SCORE=6.0 \
OW_HOLD_MIN_SCORE=4.5 \
OW_BLOCK_BELOW=2.0 \
OW_APPLY_ON_WARN=1 \
OW_SKIP_PRERELEASE=0 \
  scripts/check.sh --apply --yes
```

## Reference map

Read only the file that matches the question you're trying to answer:

- `playbooks/scoring.md` — full threshold table, override env vars, multi-source combination rules, CVE hard gate, source attribution.
- `scripts/check.sh` — the entire skill in one shell script. Read it before changing the decision logic.
- `scripts/fetch_agentwatch.py` — Agent Watch HTTP fetch + JSON normalization.
- `scripts/fetch_isitstable.py` — IsItStable HTTP fetch + JSON normalization. The two fetchers are siblings; do not let one depend on the other.

## Quality rules

- **Never auto-install on `hold`, `block`, or `wait`.** Only `update` (and `warn` with `OW_APPLY_ON_WARN=1`) may proceed to `--apply`. The script enforces this; do not bypass it.
- **Always pass `--no-restart` to `openclaw update` when the apply path is used.** Same rule as `openclaw-update`. The skill's apply path is a thin wrapper and inherits the constraint.
- **Local CLI is runtime truth for the version check.** Use `openclaw --version` (or `openclaw -V`); do not parse release notes or `package.json` for the running version. If the binary disagrees with what you think is installed, the binary is right.
- **Prefer the local binary over the docs.** If Agent Watch's response shape changes, fix the parser; do not invent a fallback that hides the change.
- **Do not write to Claude Code's memory system.** All state goes to `$REPO_ROOT/local/`.
- **Cron hygiene.** If you wire this into a cron, do not message the user on every tick. The canonical cron recipe is: stay silent unless verdict is `update` AND `local/state/last-check.json` shows a release newer than the one in `local/state/previous-check.json`. Diff before notify.

## Tooling/fallback notes

- **Two sources, not one.** Agent Watch and IsItStable are polled in parallel. Either going down is non-fatal; the remaining source drives the verdict and the state file records the outage.
- **Conservative is the default.** `OW_SCORING_MODE=conservative` returns the min of the two scores. Switching to `average` or `max` weakens the gate; do not do that for the auto-apply path.
- **CVE hard gate.** If IsItStable reports `status: "skip-cve"` for the candidate, the verdict is forced to `block`. Agent Watch does not surface CVE status, so the IsItStable contribution here is unique.
- If both fetches fail (network, 5xx, timeout), the script exits non-zero and writes no state. Do not retry from the skill; let the cron handle backoff.
- If Agent Watch reports `state: "collecting_signal"` for the latest release (brand-new, < 3 hours old), the verdict is `wait` regardless of score. The script handles this; do not override the gate from outside.
- The shipped skill does not handle multi-gateway fan-out. The single-machine verdict is the right granularity for the decision layer; the apply layer (`openclaw-update`) is the one that does the multi-instance work.
- If `openclaw` is not on `PATH`, the script logs a warning and falls back to the most-recent-release candidate. The verdict is still printed, but the "newer than running" comparison is skipped.
