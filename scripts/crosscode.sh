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
  --dry-run                Show what would happen without executing

Examples:
  $0 fix-auth src/auth.py src/middleware.py
  $0 perf-review utils.py --context helpers.py --profile performance
  $0 style-fix app.js --formatter "prettier --write"
EOF
  exit 1
}

[[ $# -lt 2 ]] && usage

SLUG="$1"
RUN_DIR="$CROSSCODE_DIR/runs/$SLUG"
PASS_ARGS=("$@")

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
  PHASE="static-analysis"
fi

# Phase 1.5: Static Analysis
if [[ "$PHASE" == "static-analysis" ]]; then
  echo ""
  echo "━━━ Phase 1.5: Static Analysis ━━━"
  "$SCRIPT_DIR/run-static-analysis.sh" "$RUN_DIR"
  PHASE=$(jq -r '.current_phase' "$RUN_DIR/state/manifest.json")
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

# Phase: Gemini adjudication (only fires on open disputes after reconciliation)
if [[ "$PHASE" == "gemma" ]]; then
  echo ""
  echo "━━━ Phase 5: Gemini Adjudication ━━━"
  "$SCRIPT_DIR/run-gemini-adjudication.sh" "$RUN_DIR"
  PHASE=$(jq -r '.current_phase' "$RUN_DIR/state/manifest.json")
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
