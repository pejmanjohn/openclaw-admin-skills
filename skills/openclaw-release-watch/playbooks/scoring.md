# Scoring reference

Agent Watch grades every OpenClaw and Hermes Agent release on a 0-10 real-world stability scale. The mapping the skill uses mirrors the published bands exactly:

| Agent Watch band | Score range | Skill decision | Meaning |
|------------------|-------------|----------------|---------|
| STABLE           | 8.2 - 10    | `update`       | Low observed release risk; safe to install. |
| MOSTLY STABLE    | 6.8 - 8.1   | `warn`         | Real issues exist but signal points away from broad breakage. |
| MIXED            | 5.2 - 6.7   | `hold`         | Enough risk signal to check affected workflows first. |
| RISKY            | 3.5 - 5.1   | `block`        | Core or broad failures present in the issue stream. |
| UNSTABLE         | 0 - 3.4     | `block`        | Severe / broad / core signals dominate. |
| COLLECTING SIGNAL| 5.0 (held)  | `wait`         | Brand-new release; held neutral for the first 3 hours. |

Source: Agent Watch "How it works" — https://agentwatch.aicompass.dev/

## Override env vars

All thresholds are env-overridable for a single run:

```bash
OW_UPDATE_MIN_SCORE=7.5   # lower the bar for "update" (default 8.2)
OW_WARN_MIN_SCORE=6.0     # lower the bar for "warn"
OW_HOLD_MIN_SCORE=4.5     # lower the bar for "hold"
OW_BLOCK_BELOW=2.0        # stricter block threshold
OW_APPLY_ON_WARN=1        # --apply will also apply on 'warn'
OW_SKIP_PRERELEASE=0      # consider beta/rc/dev tags
scripts/check.sh --apply --yes
```

## Inputs Agent Watch uses

- Each GitHub issue is classified for: sentiment, severity, impact scope, affected functionality, estimated affected user share, duplicate clustering, workaround status.
- Core CLI / gateway / agent failures weigh more than niche adapter or provider-specific issues.
- The score starts from impact-weighted issue risk, discounts confirmed workarounds and duplicate clusters, then blends in signed-in community ratings.
- Brand-new releases sit at neutral 5 for the first 3 hours.
- Once the next 3 versions ship, older scores are frozen against the latest input change.
- Updated every 20 minutes.

## Known limitations

- Only Agent Watch is polled. `isitstable.iclaw.digital` is a client-side SPA with no public API endpoint; including it would require headless rendering.
- The decision rules are a thin layer over Agent Watch's published bands. They do not re-classify issues or call GitHub.
- The skill does not parse the release-notes body for breaking changes; `openclaw-update` Phase 2 (release-notes pre-check) covers that.
- The apply path (`scripts/check.sh --apply`) is a thin wrapper around `openclaw update`. For full safety phases (preflight inventory, backup, post-update gates, highlights), load `openclaw-update` and let it run the 8-phase pipeline.
