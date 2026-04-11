#!/usr/bin/env bash
set -euo pipefail

# CrossCode — Phase 4: Reconciliation round
# Sends disputed hunks to both agents for bilateral disposition exchange.
# Usage: run-reconciliation-round.sh <run-dir> [--gemma-informed]

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

CLAUDE_CMD="${CLAUDE_CMD:-claude -p}"
CODEX_CMD="${CODEX_CMD:-codex exec --skip-git-repo-check}"

[[ $# -lt 1 ]] && { echo "Usage: $0 <run-dir> [--gemma-informed]"; exit 1; }

RUN_DIR="$1"
GEMMA_INFORMED=false
[[ "${2:-}" == "--gemma-informed" ]] && GEMMA_INFORMED=true

MANIFEST="$RUN_DIR/state/manifest.json"
[[ ! -f "$MANIFEST" ]] && { echo "Error: No manifest"; exit 1; }

SLUG=$(jq -r '.slug' "$MANIFEST")
PHASE=$(jq -r '.current_phase' "$MANIFEST")
DISPUTES_DIR="$RUN_DIR/state/disputes"
TARGETS_DIR="$RUN_DIR/input/targets"

if [[ "$GEMMA_INFORMED" == false && "$PHASE" != "reconcile" ]]; then
  echo "Skipping reconciliation: current phase is '$PHASE'"
  exit 0
fi

ROUND_NUM=2
[[ "$GEMMA_INFORMED" == true ]] && ROUND_NUM=3

RECON_DIR="$RUN_DIR/rounds/02-reconcile"
[[ "$GEMMA_INFORMED" == true ]] && RECON_DIR="$RUN_DIR/rounds/03-gemma-reconcile"
mkdir -p "$RECON_DIR"/{claude,codex}

echo "=== CrossCode Reconciliation Round $ROUND_NUM ==="
echo "Run: $SLUG"
[[ "$GEMMA_INFORMED" == true ]] && echo "Mode: Gemma-informed final pass"

python3 - "$RUN_DIR" "$DISPUTES_DIR" "$TARGETS_DIR" "$RECON_DIR" "$ROUND_NUM" "$GEMMA_INFORMED" "$CLAUDE_CMD" "$CODEX_CMD" <<'PYEOF'
import concurrent.futures
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
from datetime import datetime, timezone

run_dir = sys.argv[1]
disputes_dir = sys.argv[2]
targets_dir = sys.argv[3]
recon_dir = sys.argv[4]
round_num = int(sys.argv[5])
gemma_informed = sys.argv[6] == "true"
claude_cmd = sys.argv[7]
codex_cmd = sys.argv[8]

manifest_path = os.path.join(run_dir, "state", "manifest.json")
events_path = os.path.join(run_dir, "state", "events.jsonl")

with open(manifest_path) as f:
    manifest = json.load(f)

resolved = 0
still_open = 0

dispute_files = sorted(f for f in os.listdir(disputes_dir) if f.endswith(".json"))

for dfile in dispute_files:
    dpath = os.path.join(disputes_dir, dfile)
    with open(dpath) as f:
        dispute = json.load(f)

    if dispute["status"] != "open":
        continue

    did = dispute["dispute_id"]
    fname = dispute["file"]
    symbol = dispute["symbol"]
    start = dispute["original_span"]["start_line"]
    end = dispute["original_span"]["end_line"]

    claude_text = dispute["candidates"]["claude"]["text"]
    claude_rationale = dispute["candidates"]["claude"]["rationale"]
    codex_text = dispute["candidates"]["codex"]["text"]
    codex_rationale = dispute["candidates"]["codex"]["rationale"]

    # Read original code
    orig_path = os.path.join(targets_dir, fname)
    try:
        with open(orig_path) as f:
            lines = f.readlines()
        original_code = "".join(lines[max(0, start-1):end])
    except:
        original_code = "<unavailable>"

    # Gemma opinion section
    gemma_section = ""
    if gemma_informed and dispute.get("gemma_verdict"):
        gv = dispute["gemma_verdict"]
        gemma_section = f"\nADJUDICATOR OPINION: {gv.get('preference', 'none')} — {gv.get('reason', 'none')}"

    print(f"  Processing {did}: {fname}:{symbol} (lines {start}-{end})")

    def build_prompt(agent):
        if agent == "claude":
            my_text, my_rat = claude_text, claude_rationale
            peer_text, peer_rat = codex_text, codex_rationale
        else:
            my_text, my_rat = codex_text, codex_rationale
            peer_text, peer_rat = claude_text, claude_rationale

        return f"""Dispute {did} in {fname}, function {symbol} (lines {start}-{end}):

ORIGINAL CODE:
{original_code}

YOUR VERSION:
{my_text}
YOUR RATIONALE: {my_rat}

PEER VERSION:
{peer_text}
PEER RATIONALE: {peer_rat}
{gemma_section}

Respond with EXACTLY one of these three options on the FIRST line, followed by an explanation:
- ACCEPT_PEER — you adopt the other agent's version
- KEEP_MINE — you maintain your version (explain why the peer's is wrong)
- PROPOSE_THIRD — you propose a new version that addresses both concerns

If PROPOSE_THIRD, include the proposed code in a fenced code block after your explanation.

Your response must start with one of: ACCEPT_PEER, KEEP_MINE, or PROPOSE_THIRD"""

    # Invoke both agents in parallel
    claude_prompt = build_prompt("claude")
    codex_prompt = build_prompt("codex")

    claude_resp_file = os.path.join(recon_dir, "claude", f"{did}.txt")
    codex_resp_file = os.path.join(recon_dir, "codex", f"{did}.txt")

    # Write prompts to temp files for piping
    claude_tmp = tempfile.mktemp()
    codex_tmp = tempfile.mktemp()
    with open(claude_tmp, "w") as f:
        f.write(claude_prompt)
    with open(codex_tmp, "w") as f:
        f.write(codex_prompt)

    # Run agents
    env = os.environ.copy()
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + env.get("PATH", "")
    claude_proc = subprocess.Popen(
        f"cat '{claude_tmp}' | {claude_cmd} --dangerously-skip-permissions -",
        shell=True, stdout=open(claude_resp_file, "w"), stderr=subprocess.DEVNULL, env=env
    )
    codex_proc = subprocess.Popen(
        f"cat '{codex_tmp}' | {codex_cmd} -",
        shell=True, stdout=open(codex_resp_file, "w"), stderr=subprocess.DEVNULL, env=env
    )

    claude_proc.wait()
    codex_proc.wait()

    os.unlink(claude_tmp)
    os.unlink(codex_tmp)

    # Parse dispositions
    def parse_disposition(resp_file):
        try:
            with open(resp_file) as f:
                content = f.read()
        except:
            return "keep_mine", ""

        first_lines = content[:500].upper()
        if "ACCEPT_PEER" in first_lines:
            return "accept_peer", content
        elif "PROPOSE_THIRD" in first_lines:
            return "propose_third", content
        else:
            return "keep_mine", content

    def extract_third(content):
        m = re.search(r'```[\w]*\n(.*?)\n```', content, re.DOTALL)
        return m.group(1) if m else ""

    claude_disp, claude_content = parse_disposition(claude_resp_file)
    codex_disp, codex_content = parse_disposition(codex_resp_file)

    print(f"    Claude: {claude_disp} | Codex: {codex_disp}")

    # Determine resolution
    resolution = None
    final_text = ""

    if claude_disp == "accept_peer" and codex_disp == "accept_peer":
        resolution = "both_accepted_peer"
        final_text = claude_text
    elif claude_disp == "accept_peer":
        resolution = "claude_accepted_codex"
        final_text = codex_text
    elif codex_disp == "accept_peer":
        resolution = "codex_accepted_claude"
        final_text = claude_text
    elif claude_disp == "propose_third" and codex_disp == "propose_third":
        ct = extract_third(claude_content)
        xt = extract_third(codex_content)
        if ct and xt and ct.strip() == xt.strip():
            resolution = "both_proposed_same_third"
            final_text = ct
    elif claude_disp == "propose_third" and codex_disp == "accept_peer":
        resolution = "codex_accepted_claude_third"
        final_text = extract_third(claude_content) or claude_text
    elif codex_disp == "propose_third" and claude_disp == "accept_peer":
        resolution = "claude_accepted_codex_third"
        final_text = extract_third(codex_content) or codex_text

    ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    if resolution:
        print(f"    RESOLVED: {resolution}")
        resolved += 1
        dispute["status"] = "resolved"
        dispute["resolved_in_round"] = round_num
        dispute["reconciliation"] = {
            "claude_disposition": claude_disp,
            "codex_disposition": codex_disp,
            "final_text": final_text,
            "resolution": resolution
        }
        event = {"ts": ts, "event": "dispute_resolved", "dispute_id": did, "resolution": resolution, "round": round_num}
    else:
        print(f"    STILL DISPUTED (both keep_mine)")
        still_open += 1
        if gemma_informed:
            dispute["status"] = "escalated"
            event = {"ts": ts, "event": "dispute_escalated", "dispute_id": did, "reason": "both_keep_mine_after_gemma"}
        else:
            dispute["reconciliation"] = {
                "claude_disposition": claude_disp,
                "codex_disposition": codex_disp,
                "final_text": "",
                "resolution": "unresolved"
            }
            event = {"ts": ts, "event": "dispute_unresolved", "dispute_id": did, "round": round_num}

    with open(dpath, "w") as f:
        json.dump(dispute, f, indent=2)

    with open(events_path, "a") as f:
        f.write(json.dumps(event) + "\n")

# Update manifest phase
open_count = sum(1 for dfile in dispute_files
                 if json.load(open(os.path.join(disputes_dir, dfile))).get("status") == "open")

if open_count > 0 and not gemma_informed:
    manifest["current_phase"] = "gemma"
else:
    manifest["current_phase"] = "assemble"

with open(manifest_path, "w") as f:
    json.dump(manifest, f, indent=2)

print(f"\nReconciliation round {round_num} complete.")
print(f"  Resolved: {resolved}")
print(f"  Still open: {still_open}")
PYEOF
