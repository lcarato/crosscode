#!/usr/bin/env bash
set -euo pipefail

# CrossCode — Phase 5: Gemini Mediation
# Invokes Gemini CLI on open disputes that survived reconciliation.
# Gemini can pick a side, keep original, or PROPOSE a third version.
# If Gemini proposes a third, Claude and Codex get one final pass to accept or reject it.
# Usage: run-gemini-adjudication.sh <run-dir>

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

GEMINI_CMD="${GEMINI_CMD:-gemini -p}"
CLAUDE_CMD="${CLAUDE_CMD:-claude -p}"
CODEX_CMD="${CODEX_CMD:-codex exec --skip-git-repo-check}"

[[ $# -lt 1 ]] && { echo "Usage: $0 <run-dir>"; exit 1; }

RUN_DIR="$1"
MANIFEST="$RUN_DIR/state/manifest.json"
[[ ! -f "$MANIFEST" ]] && { echo "Error: No manifest"; exit 1; }

SLUG=$(jq -r '.slug' "$MANIFEST")

echo "=== CrossCode Gemini Mediation ==="
echo "Run: $SLUG"

# Check if Gemini CLI is available
if ! command -v gemini &>/dev/null; then
  echo "  Gemini CLI not found — escalating all open disputes"
  GEMINI_AVAILABLE=false
else
  GEMINI_AVAILABLE=true
fi

python3 - "$RUN_DIR" "$GEMINI_CMD" "$CLAUDE_CMD" "$CODEX_CMD" "$GEMINI_AVAILABLE" <<'PYEOF'
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
from datetime import datetime, timezone

run_dir = sys.argv[1]
gemini_cmd = sys.argv[2]
claude_cmd = sys.argv[3]
codex_cmd = sys.argv[4]
gemini_available = sys.argv[5] == "true"

manifest_path = os.path.join(run_dir, "state", "manifest.json")
disputes_dir = os.path.join(run_dir, "state", "disputes")
targets_dir = os.path.join(run_dir, "input", "targets")
events_path = os.path.join(run_dir, "state", "events.jsonl")

mediation_dir = os.path.join(run_dir, "rounds", "04-gemini-mediation")
os.makedirs(os.path.join(mediation_dir, "gemini"), exist_ok=True)
os.makedirs(os.path.join(mediation_dir, "claude"), exist_ok=True)
os.makedirs(os.path.join(mediation_dir, "codex"), exist_ok=True)

with open(manifest_path) as f:
    manifest = json.load(f)

# Find open disputes
open_disputes = []
for dfile in sorted(os.listdir(disputes_dir)):
    if not dfile.endswith(".json"):
        continue
    dpath = os.path.join(disputes_dir, dfile)
    with open(dpath) as f:
        dispute = json.load(f)
    if dispute["status"] == "open":
        open_disputes.append((dpath, dispute))

if not open_disputes:
    print("  No open disputes — skipping mediation")
    manifest["current_phase"] = "assemble"
    with open(manifest_path, "w") as f:
        json.dump(manifest, f, indent=2)
    sys.exit(0)

print(f"  {len(open_disputes)} open dispute(s) to mediate")
print()


def invoke_agent(cmd_str, prompt, timeout=180):
    """Send prompt to an agent CLI, return response text."""
    try:
        cmd = shlex.split(cmd_str)
        result = subprocess.run(
            cmd, input=prompt, capture_output=True, text=True, timeout=timeout,
        )
        return result.stdout.strip() or result.stderr.strip() or ""
    except subprocess.TimeoutExpired:
        return "TIMEOUT"
    except Exception as exc:
        return f"ERROR: {exc}"


def extract_code_block(content):
    """Extract first fenced code block from response."""
    m = re.search(r'```[\w]*\n(.*?)\n```', content, re.DOTALL)
    return m.group(1) if m else ""


adjudicated = 0
mediated = 0
escalated = 0

for dpath, dispute in open_disputes:
    did = dispute["dispute_id"]
    fname = dispute["file"]
    symbol = dispute["symbol"]
    start = dispute["original_span"]["start_line"]
    end = dispute["original_span"]["end_line"]

    # Read original code
    orig_path = os.path.join(targets_dir, fname)
    try:
        with open(orig_path) as f:
            lines = f.readlines()
        original_code = "".join(lines[max(0, start - 1):end])
        ctx_start = max(0, start - 15)
        ctx_end = min(len(lines), end + 10)
        enclosing = "".join(lines[ctx_start:ctx_end])
    except Exception:
        original_code = "<unavailable>"
        enclosing = "<unavailable>"

    claude_text = dispute["candidates"]["claude"]["text"]
    claude_rationale = dispute["candidates"]["claude"].get("rationale", "")
    codex_text = dispute["candidates"]["codex"]["text"]
    codex_rationale = dispute["candidates"]["codex"].get("rationale", "")

    print(f"  {did}: {fname}:{symbol} (lines {start}-{end})")

    if not gemini_available:
        dispute["status"] = "escalated"
        dispute["gemini_verdict"] = {"preference": "unavailable", "reason": "Gemini CLI not found"}
        with open(dpath, "w") as f:
            json.dump(dispute, f, indent=2)
        print(f"    Gemini unavailable — escalated")
        escalated += 1
        continue

    # --- Step 1: Ask Gemini to mediate ---
    gemini_prompt = f"""You are mediating a code disagreement between two independent reviewers (Claude and Codex).
They reviewed the same codebase and produced different versions of this code region.
After bilateral reconciliation, they could not agree. Your role is to break the deadlock.

FILE: {fname}, FUNCTION: {symbol}, LINES: {start}-{end}

ORIGINAL CODE:
```
{original_code}
```

ENCLOSING CONTEXT:
```
{enclosing}
```

REVIEWER A (Claude) proposes:
```
{claude_text}
```
Rationale: {claude_rationale or "(none given)"}

REVIEWER B (Codex) proposes:
```
{codex_text}
```
Rationale: {codex_rationale or "(none given)"}

You have four options. Respond with EXACTLY one on the first line:

PREFER_A — <one-line reason> (adopt Claude's version)
PREFER_B — <one-line reason> (adopt Codex's version)
KEEP_ORIGINAL — <one-line reason> (neither change improves the code)
PROPOSE_THIRD — <one-line reason> (you have a better version that addresses both concerns)

If PROPOSE_THIRD, you MUST include your proposed code in a fenced code block immediately after your reason."""

    gemini_response = invoke_agent(gemini_cmd, gemini_prompt)

    # Save Gemini response
    with open(os.path.join(mediation_dir, "gemini", f"{did}.txt"), "w") as f:
        f.write(gemini_response)

    first_line = gemini_response.splitlines()[0] if gemini_response else ""
    upper = first_line.upper().strip()
    reason = first_line.split("—", 1)[1].strip() if "—" in first_line else first_line

    ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    if upper.startswith("PREFER_A"):
        dispute["status"] = "resolved"
        dispute["resolved_in_round"] = "gemini"
        dispute["reconciliation"]["resolution"] = "gemini_chose_claude"
        dispute["reconciliation"]["final_text"] = claude_text
        dispute["gemini_verdict"] = {"preference": "prefer_claude", "reason": reason}
        adjudicated += 1
        print(f"    Gemini: PREFER_A (Claude) — {reason[:80]}")

    elif upper.startswith("PREFER_B"):
        dispute["status"] = "resolved"
        dispute["resolved_in_round"] = "gemini"
        dispute["reconciliation"]["resolution"] = "gemini_chose_codex"
        dispute["reconciliation"]["final_text"] = codex_text
        dispute["gemini_verdict"] = {"preference": "prefer_codex", "reason": reason}
        adjudicated += 1
        print(f"    Gemini: PREFER_B (Codex) — {reason[:80]}")

    elif upper.startswith("KEEP_ORIGINAL"):
        dispute["status"] = "resolved"
        dispute["resolved_in_round"] = "gemini"
        dispute["reconciliation"]["resolution"] = "gemini_kept_original"
        dispute["reconciliation"]["final_text"] = original_code
        dispute["gemini_verdict"] = {"preference": "keep_original", "reason": reason}
        adjudicated += 1
        print(f"    Gemini: KEEP_ORIGINAL — {reason[:80]}")

    elif upper.startswith("PROPOSE_THIRD"):
        gemini_code = extract_code_block(gemini_response)
        if not gemini_code:
            dispute["status"] = "escalated"
            dispute["gemini_verdict"] = {"preference": "propose_third", "reason": "no code block found"}
            escalated += 1
            print(f"    Gemini: PROPOSE_THIRD but no code block — escalated")
        else:
            print(f"    Gemini: PROPOSE_THIRD — {reason[:80]}")
            print(f"    Running final reconciliation with Gemini's proposal...")

            # --- Step 2: Show Gemini's proposal to Claude and Codex ---
            dispute["gemini_verdict"] = {"preference": "propose_third", "reason": reason}
            dispute["candidates"]["gemini"] = {"text": gemini_code, "rationale": reason}

            def build_mediation_prompt(agent):
                if agent == "claude":
                    my_text, my_rat = claude_text, claude_rationale
                else:
                    my_text, my_rat = codex_text, codex_rationale

                return f"""Dispute {did} in {fname}, function {symbol} (lines {start}-{end}):

ORIGINAL CODE:
{original_code}

YOUR VERSION:
{my_text}
YOUR RATIONALE: {my_rat}

A third-party reviewer (Gemini) has proposed a compromise version:
```
{gemini_code}
```
Gemini's rationale: {reason}

Do you accept Gemini's proposed version? Respond with EXACTLY one on the first line:
- ACCEPT_MEDIATOR — you adopt Gemini's version
- KEEP_MINE — you maintain your version (explain why Gemini's is wrong)

Your response must start with one of: ACCEPT_MEDIATOR, KEEP_MINE"""

            claude_med_prompt = build_mediation_prompt("claude")
            codex_med_prompt = build_mediation_prompt("codex")

            # Run both in parallel
            claude_tmp = tempfile.mktemp()
            codex_tmp = tempfile.mktemp()
            claude_resp_file = os.path.join(mediation_dir, "claude", f"{did}.txt")
            codex_resp_file = os.path.join(mediation_dir, "codex", f"{did}.txt")

            with open(claude_tmp, "w") as f:
                f.write(claude_med_prompt)
            with open(codex_tmp, "w") as f:
                f.write(codex_med_prompt)

            env = os.environ.copy()
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + env.get("PATH", "")

            claude_proc = subprocess.Popen(
                f"cat '{claude_tmp}' | {claude_cmd} --dangerously-skip-permissions -",
                shell=True, stdout=open(claude_resp_file, "w"),
                stderr=subprocess.DEVNULL, env=env,
            )
            codex_proc = subprocess.Popen(
                f"cat '{codex_tmp}' | {codex_cmd} -",
                shell=True, stdout=open(codex_resp_file, "w"),
                stderr=subprocess.DEVNULL, env=env,
            )

            claude_proc.wait()
            codex_proc.wait()

            os.unlink(claude_tmp)
            os.unlink(codex_tmp)

            # Parse responses
            def parse_mediation(resp_file):
                try:
                    with open(resp_file) as f:
                        content = f.read()
                    return "accept_mediator" if "ACCEPT_MEDIATOR" in content[:300].upper() else "keep_mine"
                except Exception:
                    return "keep_mine"

            claude_med = parse_mediation(claude_resp_file)
            codex_med = parse_mediation(codex_resp_file)

            print(f"      Claude: {claude_med} | Codex: {codex_med}")

            if claude_med == "accept_mediator" or codex_med == "accept_mediator":
                # At least one accepted — use Gemini's version
                dispute["status"] = "resolved"
                dispute["resolved_in_round"] = "gemini-mediation"
                dispute["reconciliation"]["resolution"] = "gemini_mediation_accepted"
                dispute["reconciliation"]["final_text"] = gemini_code
                dispute["reconciliation"]["claude_mediation"] = claude_med
                dispute["reconciliation"]["codex_mediation"] = codex_med
                mediated += 1
                who = []
                if claude_med == "accept_mediator":
                    who.append("Claude")
                if codex_med == "accept_mediator":
                    who.append("Codex")
                print(f"      RESOLVED: Gemini's proposal accepted by {' and '.join(who)}")
            else:
                # Both rejected Gemini's proposal — escalate
                dispute["status"] = "escalated"
                dispute["reconciliation"]["claude_mediation"] = claude_med
                dispute["reconciliation"]["codex_mediation"] = codex_med
                escalated += 1
                print(f"      Both rejected Gemini's proposal — escalated")

    else:
        dispute["status"] = "escalated"
        dispute["gemini_verdict"] = {"preference": "unclear", "reason": first_line[:100]}
        escalated += 1
        print(f"    Gemini: unclear response — escalated")

    with open(dpath, "w") as f:
        json.dump(dispute, f, indent=2)

    event = {
        "ts": ts,
        "event": "gemini_mediated",
        "dispute_id": did,
        "verdict": dispute.get("gemini_verdict", {}).get("preference", "unknown"),
        "final_status": dispute["status"],
    }
    with open(events_path, "a") as f:
        f.write(json.dumps(event) + "\n")

# Update manifest
manifest["current_phase"] = "assemble"
with open(manifest_path, "w") as f:
    json.dump(manifest, f, indent=2)

print(f"\nGemini mediation complete.")
print(f"  Direct verdicts: {adjudicated}")
print(f"  Mediated (third proposal accepted): {mediated}")
print(f"  Escalated to user: {escalated}")
PYEOF
