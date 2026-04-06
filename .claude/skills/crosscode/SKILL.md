---
name: crosscode
description: Launch a CrossCode multi-agent review on target files. Use when the user wants to run CrossCode on code files or a repository.
argument-hint: <slug> <target-files...> [--context <files>] [--profile general|security|performance] [--formatter "cmd"] [--no-gemma]
---

# CrossCode — Multi-agent convergent code correction

Run a CrossCode review pipeline on the specified target files. CrossCode sends code to Claude and Codex for independent review, detects disputes via diff, reconciles them bilaterally, optionally adjudicates with Gemma, and escalates unresolved disputes to the user.

## Arguments

`$ARGUMENTS` should contain: `<slug> <target-files...> [options]`

- **slug**: A short name for this run (e.g., `fix-auth`, `review-utils`)
- **target-files**: One or more files to review
- **--context \<files\>**: Read-only dependency files (not reviewed)
- **--profile \<type\>**: Review profile: `general` | `security` | `performance` (default: general)
- **--formatter "cmd"**: Deterministic formatter to normalize style before diffing (e.g., `"black --line-length 88"`, `"prettier --write"`)
- **--no-gemma**: Skip Gemma adjudication (escalate unresolved disputes directly to user)

## Execution steps

1. **Launch CrossCode** by running:
   ```
   bash /Users/lucianocaratori/crosscode/scripts/crosscode.sh $ARGUMENTS
   ```
   This may take several minutes as it invokes multiple LLM agents. Run it and wait for completion.

2. **Check the results** by reading the generated report:
   - Report: `~/crosscode/runs/<slug>/output/report.md`
   - Final files: `~/crosscode/runs/<slug>/output/final/`
   - Patch: `~/crosscode/runs/<slug>/output/final.patch`

3. **Handle escalations**: If the report shows escalated disputes, read each escalated dispute file from `~/crosscode/runs/<slug>/state/disputes/` and present them to the user in a numbered table with:
   - Dispute ID
   - File and symbol
   - Line range
   - Claude's version and rationale (brief)
   - Codex's version and rationale (brief)
   - Ask the user to pick Claude or Codex for each

4. **Apply user decisions**: Once the user decides on escalated disputes, update the dispute files with the resolution, re-run assembly (`assemble-output.sh`), and regenerate the report (`render-report.sh`).

5. **Present the final patch** to the user and ask if they want to apply it to the source files.

## Tips

- For Python files, use `--formatter "black --line-length 88"` to eliminate style disputes.
- For JS/TS files, use `--formatter "prettier --write"`.
- Use `--no-gemma` if you don't have Ollama/Gemma installed or want faster runs.
- If a run already exists with the same slug, CrossCode will resume from where it left off.
