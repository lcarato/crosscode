# CrossCode

Multi-agent convergent code correction pipeline. Sends code to Claude and Codex for independent review, runs static analysis (ruff/mypy/shellcheck), detects disputes via diff, reconciles bilaterally, and escalates unresolved disputes to the user.

## Run learnings

### ndc-repo (2026-04-11) — 6 Python files, 1,838 lines

- **Codex returned all files verbatim** — zero changes. All 8 disputes were Claude proposing changes vs. Codex keeping the original. Likely reflects a clean codebase rather than a prompt issue — prior runs (`self-review`: 55 disputes, `review-crosscheck`: 46 disputes) show healthy bilateral engagement with both agents proposing and accepting changes.
- **Gemma timed out on all 3 adjudication attempts** (120s timeout in `run-gemma-round.sh:149`). Consider adding a health check or increasing the timeout.
- **Formatter (black) was not installed** — every file got `WARNING: formatter failed` with no explanation. Fixed: `build-disputes.sh` now checks `shutil.which()` upfront.

### review-crosscheck — 6 bash files, 46 disputes, all resolved

- Best run so far. Healthy mix of resolutions: `claude_accepted_codex`, `codex_accepted_claude`, `both_accepted_peer`, and user picks. Zero escalations.

### self-review — 8 bash files, 55 disputes, 41 resolved, 14 escalated

- Both agents actively engaged. High escalation rate (25%) — bash scripts with inline Python heredocs may be harder for agents to agree on.

## Known issues (fixed)

- `render-report.sh` referenced undefined `md_cell()` function — removed the calls (plain f-string interpolation is sufficient for Markdown).
- `assemble-output.sh` refused to re-run after user decisions on escalated disputes because the phase gate only accepted `"assemble"`, not `"done"`. Fixed: now accepts both.
- `assemble-output.sh` vote-counting for base file selection didn't handle `user_chose_claude` / `user_chose_codex` resolutions. Fixed: explicit resolution matching.

## Architecture notes

- Scripts live in `~/crosscode/scripts/`. Each phase is a separate bash script wrapping an inline Python heredoc.
- Run state lives in `~/crosscode/runs/<slug>/state/` — `manifest.json` tracks phase and file status, `disputes/` holds per-dispute JSON, `events.jsonl` is an append-only log.
- Agent outputs: `rounds/01-independent/{claude,codex}/files/` (corrected code) and `annotations/` (structured change metadata).
- Final output: `output/final/` (assembled files), `output/final.patch`, `output/report.md`.

## Pipeline phases

1. **Init** (`start-run.sh`) — copies targets, creates directory structure and manifest
2. **Static Analysis** (`run-static-analysis.sh`) — runs ruff/mypy/shellcheck, writes `state/static-analysis.json`
3. **Independent Review** (`run-independent-round.sh`) — Claude and Codex review in parallel, with static analysis findings injected into prompts
4. **Dispute Detection** (`build-disputes.sh`) — diffs agent outputs, creates dispute JSON files
5. **Reconciliation** (`run-reconciliation-round.sh`) — agents exchange positions and try to converge
6. **Gemini Mediation** (`run-gemini-adjudication.sh`) — only fires when open disputes remain after reconciliation. Gemini can pick a side, keep original, or **propose a third version**. If Gemini proposes a third, Claude and Codex get one final pass to accept or reject it. If either accepts, the dispute is resolved with Gemini's version. If both reject, it escalates to the user.
7. **Output Assembly** (`assemble-output.sh`) — builds final files from resolved disputes
8. **Report** (`render-report.sh`) — generates Markdown report

## Static analysis tools

- **ruff** (Python) — linting, style, security (bandit rules). JSON output via `--output-format json`.
- **mypy** (Python) — type checking. Requires installation (`pip install mypy`).
- **shellcheck** (bash) — shell script analysis. JSON output via `--format=json`.
- Tools are auto-detected; missing tools are skipped with a warning.
