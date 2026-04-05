#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

# CrossCode — Top-level orchestrator
# Runs all phases in sequence with resumability.
# Usage: crosscode.sh <slug> <target-files...> [options]

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CROSSCODE_DIR="${CROSSCODE_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

usage() {
  cat <<EOF
CrossCode — Multi-agent convergent code correction

Usage: $0 <slug> <target-files...> [options]

Options:
  --context <files...>     Read-only dependency files (not reviewed)
  --profile <type>         Review profile: general|security|performance (default: general)
  --formatter "cmd"        Deterministic formatter command (e.g., "black --line-length 88")
  --no-gemma               Skip Gemma adjudication (escalate unresolved disputes directly)
  --dry-run                Show what would happen without executing

Examples:
  $0 fix-auth src/auth.py src/middleware.py
  $0 perf-review utils.py --context helpers.py --profile performance
  $0 style-fix app.js --formatter "prettier --write" --no-gemma
EOF
  exit 1
}

[[ $# -lt 2 ]] && usage

SLUG="$1"
RUN_DIR="$CROSSCODE_DIR/runs/$SLUG"
NO_GEMMA=false

# Scan for --no-gemma before passing args through
PASS_ARGS=()
for arg in "$@"; do
  if [[ "$arg" == "--no-gemma" ]]; then
    NO_GEMMA=true
  else
    PASS_ARGS+=("$arg")
  fi
done

# Check if this is a resume
if [[ -d "$RUN_DIR" && -f "$RUN_DIR/state/manifest.json" ]]; then
  PHASE=$(jq -r '.current_phase' "$RUN_DIR/state/manifest.json")
  echo "=== CrossCode: Resuming run '$SLUG' from phase '$PHASE' ==="
else
  echo "=== CrossCode: Starting new run '$SLUG' ==="
  PHASE="new"
fi

# Pass all args to start-run if new
if [[ "$PHASE" == "new" ]]; then
  "$SCRIPT_DIR/start-run.sh" "${PASS_ARGS[@]}"
  PHASE="independent"
fi

# Phase: Independent review
if [[ "$PHASE" == "independent" ]]; then
  echo ""
  echo "━━━ Phase 2: Independent Review ━━━"
  "$SCRIPT_DIR/run-independent-round.sh" "$RUN_DIR"
  PHASE=$(jq -r '.current_phase' "$RUN_DIR/state/manifest.json")
fi

# Phase: Dispute detection (always runs after independent)
if [[ "$PHASE" == "reviewing" || "$PHASE" == "independent" ]]; then
  echo ""
  echo "━━━ Phase 3: Dispute Detection ━━━"
  "$SCRIPT_DIR/build-disputes.sh" "$RUN_DIR"
  PHASE=$(jq -r '.current_phase' "$RUN_DIR/state/manifest.json")
fi

# Phase: Reconciliation
if [[ "$PHASE" == "reconcile" ]]; then
  echo ""
  echo "━━━ Phase 4: Reconciliation ━━━"
  "$SCRIPT_DIR/run-reconciliation-round.sh" "$RUN_DIR"
  PHASE=$(jq -r '.current_phase' "$RUN_DIR/state/manifest.json")
fi

# Phase: Gemma adjudication (skip if --no-gemma)
if [[ "$PHASE" == "gemma" ]]; then
  if [[ "$NO_GEMMA" == true ]]; then
    echo ""
    echo "━━━ Phase 5: Gemma Adjudication (SKIPPED — --no-gemma) ━━━"
    # Escalate all open disputes and move to assemble
    python3 - "$RUN_DIR" <<'PYEOF'
import json, os
from datetime import datetime, timezone

run_dir = os.sys.argv[1] if len(os.sys.argv) > 1 else ""
manifest_path = os.path.join(run_dir, "state", "manifest.json")
disputes_dir = os.path.join(run_dir, "state", "disputes")
events_path = os.path.join(run_dir, "state", "events.jsonl")

ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

for dfile in sorted(os.listdir(disputes_dir)):
    if not dfile.endswith(".json"):
        continue
    dpath = os.path.join(disputes_dir, dfile)
    with open(dpath) as f:
        dispute = json.load(f)
    if dispute["status"] == "open":
        dispute["status"] = "escalated"
        with open(dpath, "w") as f:
            json.dump(dispute, f, indent=2)
        event = {"ts": ts, "event": "dispute_escalated", "dispute_id": dispute["dispute_id"], "reason": "gemma_skipped"}
        with open(events_path, "a") as f:
            f.write(json.dumps(event) + "\n")
        print(f"  Escalated {dispute['dispute_id']}")

with open(manifest_path) as f:
    manifest = json.load(f)
manifest["current_phase"] = "assemble"
with open(manifest_path, "w") as f:
    json.dump(manifest, f, indent=2)
PYEOF
    PHASE="assemble"
  else
    echo ""
    echo "━━━ Phase 5: Gemma Adjudication ━━━"
    "$SCRIPT_DIR/run-gemma-round.sh" "$RUN_DIR"
    PHASE=$(jq -r '.current_phase' "$RUN_DIR/state/manifest.json")
  fi
fi

# Phase: Assembly
if [[ "$PHASE" == "assemble" ]]; then
  echo ""
  echo "━━━ Phase 6: Output Assembly ━━━"
  "$SCRIPT_DIR/assemble-output.sh" "$RUN_DIR"
  PHASE=$(jq -r '.current_phase' "$RUN_DIR/state/manifest.json")
fi

# Phase: Report
if [[ "$PHASE" == "done" ]]; then
  echo ""
  echo "━━━ Phase 7: Report Generation ━━━"
  "$SCRIPT_DIR/render-report.sh" "$RUN_DIR"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "CrossCode run '$SLUG' complete."
echo "  Output:  $RUN_DIR/output/final/"
echo "  Patch:   $RUN_DIR/output/final.patch"
echo "  Report:  $RUN_DIR/output/report.md"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
