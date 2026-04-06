#!/usr/bin/env bash
set -euo pipefail

# CrossCode — Phase 5: Gemma adjudication
# Invokes Gemma on open disputes, then triggers final primary reconciliation.
# Usage: run-gemma-round.sh <run-dir>

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

GEMMA_CMD="${GEMMA_CMD:-ollama run gemma3:27b}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

[[ $# -lt 1 ]] && { echo "Usage: $0 <run-dir>"; exit 1; }

RUN_DIR="$1"
MANIFEST="$RUN_DIR/state/manifest.json"
[[ ! -f "$MANIFEST" ]] && { echo "Error: No manifest"; exit 1; }

SLUG=$(jq -r '.slug' "$MANIFEST")
PHASE=$(jq -r '.current_phase' "$MANIFEST")

if [[ "$PHASE" != "gemma" ]]; then
  echo "Skipping Gemma round: current phase is '$PHASE'"
  exit 0
fi

DISPUTES_DIR="$RUN_DIR/state/disputes"
TARGETS_DIR="$RUN_DIR/input/targets"
GEMMA_REQ_DIR="$RUN_DIR/rounds/03-gemma/requests"
GEMMA_RESP_DIR="$RUN_DIR/rounds/03-gemma/responses"
PROFILE=$(jq -r '.review_profile' "$MANIFEST")

echo "=== CrossCode Gemma Adjudication ==="
echo "Run: $SLUG"

# Check if Gemma/Ollama is available
GEMMA_AVAILABLE=true
if ! command -v ollama &>/dev/null; then
  echo "WARNING: ollama not found — skipping Gemma adjudication, disputes will escalate"
  GEMMA_AVAILABLE=false
fi

if [[ "$GEMMA_AVAILABLE" == true ]]; then
  if ! ollama list &>/dev/null 2>&1; then
    echo "WARNING: ollama not responding — attempting to proceed anyway"
  fi
fi

python3 - "$RUN_DIR" "$DISPUTES_DIR" "$TARGETS_DIR" "$GEMMA_REQ_DIR" "$GEMMA_RESP_DIR" "$PROFILE" "$GEMMA_CMD" "$GEMMA_AVAILABLE" <<'PYEOF'
import json, os, sys, subprocess, re, shlex
from datetime import datetime, timezone

def extract_reason(keyword, response):
    m = re.search(rf'{keyword}[:\s\u2014\u2013-]*(.+)', response, re.IGNORECASE)
    return m.group(1).strip() if m else ""

run_dir = sys.argv[1]
disputes_dir = sys.argv[2]
targets_dir = sys.argv[3]
gemma_req_dir = sys.argv[4]
gemma_resp_dir = sys.argv[5]
profile = sys.argv[6]
gemma_cmd = sys.argv[7]
gemma_available = sys.argv[8] == "true"

events_path = os.path.join(run_dir, "state", "events.jsonl")

dispute_files = sorted(f for f in os.listdir(disputes_dir) if f.endswith(".json"))
invoked = 0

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

    # Read original code
    orig_path = os.path.join(targets_dir, fname)
    try:
        with open(orig_path) as f:
            lines = f.readlines()
        original_code = "".join(lines[max(0, start-1):end])
        # Get enclosing function context (wider range)
        func_start = max(0, start - 10)
        func_end = min(len(lines), end + 10)
        enclosing_context = "".join(lines[func_start:func_end])
        nearby = "".join(lines[max(0, start-5):min(len(lines), end+5)])
    except Exception:
        original_code = "<unavailable>"
        enclosing_context = "<unavailable>"
        nearby = "<unavailable>"

    claude_text = dispute["candidates"]["claude"]["text"]
    claude_rationale = dispute["candidates"]["claude"]["rationale"]
    codex_text = dispute["candidates"]["codex"]["text"]
    codex_rationale = dispute["candidates"]["codex"]["rationale"]

    # Build Gemma prompt
    prompt = f"""You are adjudicating a code disagreement between two reviewers.

ORIGINAL CODE (lines {start}-{end} of {fname}, in function {symbol}):
{original_code}

FULL FUNCTION FOR CONTEXT:
{enclosing_context}

REVIEWER A (Claude) proposes:
{claude_text}
Rationale: {claude_rationale}

REVIEWER B (Codex) proposes:
{codex_text}
Rationale: {codex_rationale}

Which version is better? Respond with exactly one of:
- PREFER_A — and a one-line reason
- PREFER_B — and a one-line reason
- INSUFFICIENT_CONTEXT — if you cannot judge from what's shown"""

    # Save request
    req_path = os.path.join(gemma_req_dir, f"{did}.txt")
    with open(req_path, "w") as f:
        f.write(prompt)

    print(f"  {did}: {fname}:{symbol} (lines {start}-{end})")

    if not gemma_available:
        response = "INSUFFICIENT_CONTEXT — Gemma unavailable — adjudication skipped"
        dispute["gemma_verdict"] = {
            "preference": "insufficient_context",
            "reason": "Gemma unavailable — adjudication skipped",
        }
        print("    Gemma unavailable — marking as insufficient_context")
    else:
        try:
            result = subprocess.run(
                shlex.split(gemma_cmd),
                input=prompt,
                capture_output=True,
                text=True,
                timeout=120,
            )
            response = result.stdout.strip() or result.stderr.strip()
            if result.returncode != 0 and not response:
                response = f"INSUFFICIENT_CONTEXT — command failed with exit code {result.returncode}"
        except subprocess.TimeoutExpired:
            response = "INSUFFICIENT_CONTEXT — timeout"
        except Exception as exc:
            response = f"INSUFFICIENT_CONTEXT — error: {exc}"

        upper = response.upper()
        if re.search(r'^\s*PREFER_A\b', upper, re.MULTILINE):
            preference = "prefer_claude"
            reason = extract_reason("PREFER_A", response)
        elif re.search(r'^\s*PREFER_B\b', upper, re.MULTILINE):
            preference = "prefer_codex"
            reason = extract_reason("PREFER_B", response)
        else:
            preference = "insufficient_context"
            reason = extract_reason("INSUFFICIENT_CONTEXT", response)

        dispute["gemma_verdict"] = {
            "preference": preference,
            "reason": reason,
        }
        print(f"    Gemma verdict: {preference} — {reason[:80]}")

    resp_path = os.path.join(gemma_resp_dir, f"{did}.txt")
    with open(resp_path, "w") as f:
        f.write(response + ("\n" if response and not response.endswith("\n") else ""))

    with open(dpath, "w") as f:
        json.dump(dispute, f, indent=2)

    ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    event = {
        "ts": ts,
        "event": "gemma_invoked",
        "dispute_id": did,
        "verdict": dispute["gemma_verdict"]["preference"],
    }
    with open(events_path, "a") as f:
        f.write(json.dumps(event) + "\n")

    invoked += 1

print(f"\nGemma adjudication complete. Invoked on {invoked} disputes.")
print("Proceeding to Gemma-informed reconciliation pass...")
PYEOF

# Run final reconciliation pass with Gemma opinions
"$SCRIPT_DIR/run-reconciliation-round.sh" "$RUN_DIR" --gemma-informed
