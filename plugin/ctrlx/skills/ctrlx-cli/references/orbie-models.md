# Orbie: Engine, Model and Effort Selection

Use this policy whenever launching a **new ordinary Agent**
(`ctrlx orbie agents delegate --title ...`) or a **fresh Workflow participant**
(`ctrlx orbie agents create ...`). Existing Agents keep their live session
configuration unless the user explicitly asks to change it.

## 1. Inspect live capabilities first

```bash
ctrlx orbie engines --models
ctrlx orbie engines --plugin-id codex --models
ctrlx orbie engines --plugin-id codex --provider-id custom-id --models --refresh
```

Never hardcode or guess stale model IDs. Check `modelLaunchVersion: 1` before
passing `--model` or `--effort`. Inspect each engine entry for:
- `autoRun`, `cliAvailable`, `cliVersion`, `launchIssue` — skip any engine with
  `autoRun: false`, `cliAvailable: false` or a non-null `launchIssue`.
- `supportsModelSelection` — pass `--model`/`--effort` only when `true`.
- `account` — optional built-in subscription quota summary (`authentication`,
  `availability`, `limitReached`, `lowestRemainingPercent`, `lowestWindow`,
  `resetsAt`, `detail`), present only when the effective Provider uses the
  Host's default built-in primary subscription pool. Omitted for custom API
  Providers or secondary/ambiguous pools. Quota fields (`limitReached`,
  `lowestRemainingPercent`, `lowestWindow`, `resetsAt`) are included only when
  current and complete; when absent (stale, window reset, or refresh failed),
  treat quota as **unknown** (neither exhausted nor confirmed healthy).
- `providers[]` — `id`, `name`, optional custom `defaultModel` / `defaultEffort`.
- `models[]` — `id`, `name`, `efforts[]`, `defaultEffort`, `contextWindowTokens`.

## 2. Priority order

1. **Explicit user choice wins.** Honor named engine, Provider, model or effort.
   If that choice has a `launchIssue`, or if its reported `account` (built-in
   subscription for that Provider) has `limitReached: true`, report the blocker
   and ask instead of silently switching. When `account` or its quota fields are
   absent (custom API Provider or unknown/unconfirmed quota), do not block an
   explicit choice based on stale or other-Provider subscription state.
2. **Readiness and quota health.** Exclude unavailable engines. Among healthy
   engines, prefer entries with confirmed healthy quota (`limitReached != true`
   and `lowestRemainingPercent > 15%`), or healthy custom API Providers when
   built-in subscription quota is critically low; treat unknown quota as
   unconfirmed (neither exhausted nor guaranteed healthy).
3. **Engine fit & Workflow diversity.**
   - Prefer the engine already used in the target repo/Room when healthy and
     well suited to the task.
   - Match engine capabilities to the task (disciplined shell/code/review
     strengths vs long-context/multimodal/design strengths).
   - For Workflows with separate Author and Reviewer/Verifier roles, when
     creating fresh participants and multiple healthy engines exist, **prefer a
     different engine (or distinct model family) for the Reviewer/Verifier** to
     reduce shared blind spots.
4. **Model capability tier** (classify dynamically from live `models[]`):
   - **Fast / lightweight:** copy/doc tweaks, formatting, quick lookup scripts,
     trivial 1-file edits with obvious steps.
   - **Standard / balanced:** routine well-scoped features, single-module
     bugfixes, research/comparison pages, unit tests.
   - **Flagship / deep reasoning:** multi-file architecture/design, concurrency,
     state/protocol/security bugs, core refactors, thorough code reviews,
     release verification.
5. **Effort tier** (clamp to the chosen model's advertised `efforts[]`; pass
   `--model` whenever passing `--effort`, or omit both to inherit Host defaults):
   - `low` (or lowest): mechanical, deterministic, low-risk edits.
   - `medium` (default balanced): everyday well-defined coding, research,
     routine fixes.
   - `high`: multi-file features, ambiguous root-cause debugging, concurrency
     or protocol work, code reviews, performance profiling.
   - `xhigh` / `max` (only when supported and justified): high-stakes
     architecture, security/data-integrity audits, stubborn failures after
     earlier attempts failed, critical release verification.

Note: `opencode` launch accepts `--model` (and default variant only); omit
`--effort` for non-default variants. `traex` does not support post-launch inline
model switching, so choose its `--model` and `--effort` accurately at launch.

## 3. Report your choice

When acknowledging dispatch, state the chosen engine, model, effort and concise
reason (e.g. quota headroom, task complexity or independent cross-engine review).
