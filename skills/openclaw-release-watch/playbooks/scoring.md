# Scoring reference

OpenClaw release-watch combines two independent scoring services and a CVE hard gate. Defaults are conservative; the design intent is that the gate says no unless the evidence is clear.

## Sources

- **Agent Watch** — `https://agentwatch.aicompass.dev/api/projects/openclaw`. Per-version `stability.score` (0-10) and `stability.grade`. Score is the impact-weighted issue signal blended with signed-in community ratings.
- **IsItStable** — `https://isitstable.iclaw.digital/api/public`. Per-version `score` (0-10), `band` (`solid` / `ok` / `caution` / `weak` / `skip` / `wait`), `status` (`eligible` / `skip-cve` / ...), and a free-text `reason` string ("latest — stood 2.3d with no hotfix, 2 betas baked, net-fixing visible bugs"). Carries a CVE flag that Agent Watch does not.

## Combining the two scores

Three modes are supported; default is `conservative`:

| Mode          | Behavior                                      | Use when |
|---------------|-----------------------------------------------|----------|
| `conservative`| `min(agentwatch_score, isitstable_score)`     | Gate skills (default). One source disagreeing is enough to hold. |
| `average`     | `(aw + is) / 2` when both available           | Single-number dashboards, when the two sources are weighted equally. |
| `max`         | `max(aw, is)`                                 | "Best case" advisory only. Do not use for auto-apply. |

Override per-run: `OW_SCORING_MODE=conservative|average|max`.

On the current latest release the two sources disagree on score (Agent Watch 8.4, IsItStable 9.4) and the conservative combined score is 8.4 — still above the `update` threshold of 8.2, so the verdict is `update`. If a future release is rated stable by one source and risky by the other, the conservative combined score will reflect the lower of the two and the verdict will drop to `warn` or `hold` accordingly.

## Decision bands

After combining, the score is mapped to a decision word:

| Combined score | Decision | Meaning |
|----------------|----------|---------|
| `>= 8.2`       | `update` | STABLE — safe to install. |
| `6.8 - 8.1`    | `warn`   | MOSTLY STABLE — real issues exist, signal points away from broad breakage. |
| `5.2 - 6.7`    | `hold`   | MIXED — check affected workflows first. |
| `3.5 - 5.1`    | `block`  | RISKY — refuse to apply. |
| `< 3.5`        | `block`  | UNSTABLE — refuse to apply. |
| `null`         | `wait`   | No numeric score available; one source may be down. |
| `state = collecting_signal` (Agent Watch) | `wait` | Brand-new release; held neutral for ~3 hours. |
| `status = skip-cve` (IsItStable)        | `block`| **Hard gate**: vulnerable to a known CVE; do not install regardless of score. |

The CVE hard gate is a separate override; a release with `status: "skip-cve"` always returns `block`, even if the combined score would otherwise be `update`.

## Override env vars

All thresholds and source behavior are env-overridable for a single run:

```bash
OW_SCORING_MODE=conservative   # default
OW_UPDATE_MIN_SCORE=7.5        # default 8.2
OW_WARN_MIN_SCORE=6.0          # default 6.8
OW_HOLD_MIN_SCORE=4.5          # default 5.2
OW_BLOCK_BELOW=2.0             # default 3.5
OW_APPLY_ON_WARN=1             # default 0
OW_SKIP_PRERELEASE=0           # default 1
OW_OW_DISABLE_ISITSTABLE=1     # default 0 (use Agent Watch only; isitstable becomes a no-op)
scripts/check.sh --apply --yes
```

## Source-attribution

- Agent Watch "How it works" — https://agentwatch.aicompass.dev/
- IsItStable "What this score means" — embedded on the per-package detail page

## Known limitations

- The decision rules do not re-classify issues or call GitHub. They are a thin layer over what the two services publish.
- The apply path (`scripts/check.sh --apply`) is a thin wrapper around `openclaw update`. For full safety phases (preflight inventory, backup, post-update gates, highlights), load `openclaw-update` and let it run the 8-phase pipeline.
- If only one of the two sources is reachable, the other is treated as missing and the combine falls back to the available one. The state file records which source was used and any error from the missing one.
- IsItStable exposes 10 releases of history; Agent Watch has more. The candidate picker is bounded by the smaller of the two windows.
