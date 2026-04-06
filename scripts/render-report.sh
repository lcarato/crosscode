#!/usr/bin/env bash
set -euo pipefail

# CrossCode — Phase 7: Render report
# Generates a human-readable Markdown report from the run state.
# Usage: render-report.sh <run-dir>

[[ $# -lt 1 ]] && { echo "Usage: $0 <run-dir>"; exit 1; }

RUN_DIR="$1"
MANIFEST="$RUN_DIR/state/manifest.json"
[[ ! -f "$MANIFEST" ]] && { echo "Error: No manifest"; exit 1; }

echo "=== CrossCode Report Generation ==="

python3 - "$RUN_DIR" <<'PYEOF'
import json
import os
import shlex
import sys

run_dir = sys.argv[1]
manifest_path = os.path.join(run_dir, "state", "manifest.json")
disputes_dir = os.path.join(run_dir, "state", "disputes")
round1_dir = os.path.join(run_dir, "rounds", "01-independent")
report_path = os.path.join(run_dir, "output", "report.md")

with open(manifest_path) as f:
    manifest = json.load(f)

slug = manifest["slug"]
profile = manifest["review_profile"]
created = manifest["created"]
targets = manifest["targets"]

# Collect all annotations
all_changes = {"claude": {}, "codex": {}}
for agent in ["claude", "codex"]:
    for target in targets:
        fname = target["file"]
        ann_path = os.path.join(round1_dir, agent, "annotations", fname + ".json")
        try:
            with open(ann_path) as f:
                ann = json.load(f)
            all_changes[agent][fname] = ann.get("changes", [])
        except:
            all_changes[agent][fname] = []

# Collect disputes
disputes = []
if os.path.isdir(disputes_dir):
    for dfile in sorted(os.listdir(disputes_dir)):
        if not dfile.endswith(".json"):
            continue
        with open(os.path.join(disputes_dir, dfile)) as f:
            disputes.append(json.load(f))

total_claude = sum(len(changes) for changes in all_changes["claude"].values())
total_codex = sum(len(changes) for changes in all_changes["codex"].values())
total_disputes = len(disputes)
resolved_in_recon = sum(1 for d in disputes if d.get("resolved_in_round") == 2)
resolved_after_gemma = sum(1 for d in disputes if d.get("resolved_in_round") == 3)
escalated = sum(1 for d in disputes if d.get("status") == "escalated")
open_disputes = sum(1 for d in disputes if d.get("status") == "open")
converged_files = sum(1 for t in targets if t.get("status") == "converged")
escalated_files = sum(1 for t in targets if t.get("status") == "escalated")

target_names = [t["file"] for t in targets]

lines = []
lines.append(f"# CrossCode Report: {slug}")
lines.append("")
lines.append(
    f"**Date:** {md_cell(created[:10] if created != 'unknown' else created)} | "
    f"**Profile:** {md_cell(profile)} | "
    f"**Targets:** {md_cell(', '.join(target_names))}"
)
lines.append(f"**Result:** {converged_files} file(s) converged, {escalated_files} escalated")
lines.append("")

lines.append("## Summary")
lines.append(f"- {total_claude} changes proposed by Claude, {total_codex} by Codex")
lines.append(f"- {total_disputes} disputes detected")
if total_disputes > 0:
    lines.append(f"- {resolved_in_recon} resolved in reconciliation, {resolved_after_gemma} resolved after Gemma adjudication")
    lines.append(f"- {escalated} escalated to user")
    if open_disputes:
        lines.append(f"- {open_disputes} dispute(s) still open in run state")
else:
    lines.append("- All changes agreed immediately")
lines.append("")

# Per-file sections
for target in targets:
    fname = target["file"]
    lines.append(f"## {fname}")
    lines.append("")

    # Agreed changes
    claude_changes = all_changes["claude"].get(fname, [])
    codex_changes = all_changes["codex"].get(fname, [])

    if claude_changes or codex_changes:
        lines.append("### Changes proposed")
        lines.append("")
        lines.append("| # | Agent | Kind | Severity | Lines | Description |")
        lines.append("|---|-------|------|----------|-------|-------------|")

        num = 1
        for c in claude_changes:
            span = c.get("original_span", {})
            sl = span.get("start_line", "?")
            el = span.get("end_line", "?")
            lines.append(f"| {num} | Claude | {c.get('kind', '?')} | {c.get('severity', '?')} | {sl}-{el} | {c.get('rationale', '')[:80]} |")
            num += 1

        for c in codex_changes:
            span = c.get("original_span", {})
            sl = span.get("start_line", "?")
            el = span.get("end_line", "?")
            lines.append(f"| {num} | Codex | {c.get('kind', '?')} | {c.get('severity', '?')} | {sl}-{el} | {c.get('rationale', '')[:80]} |")
            num += 1
        lines.append("")

    # Disputed and resolved
    file_disputes = [d for d in disputes if d["file"] == fname]
    resolved_disputes = [d for d in file_disputes if d["status"] == "resolved"]
    escalated_disputes = [d for d in file_disputes if d["status"] == "escalated"]

    if resolved_disputes:
        lines.append("### Disputed and resolved")
        lines.append("")
        for d in resolved_disputes:
            did = d["dispute_id"]
            symbol = d["symbol"]
            span = d["original_span"]
            lines.append(f"#### {did}: {symbol} (lines {span['start_line']}-{span['end_line']})")
            lines.append(f"- **Claude:** {d['candidates']['claude'].get('rationale', 'N/A')}")
            lines.append(f"- **Codex:** {d['candidates']['codex'].get('rationale', 'N/A')}")
            if d.get("gemma_verdict"):
                gv = d["gemma_verdict"]
                lines.append(f"- **Gemma:** {gv.get('preference', '?')} — {gv.get('reason', '?')}")
            recon = d.get("reconciliation", {})
            if recon:
                lines.append(f"- **Resolution:** {recon.get('resolution', '?')} (round {d.get('resolved_in_round', '?')})")
            lines.append("")

    if escalated_disputes:
        lines.append("### Escalated (requires human review)")
        lines.append("")
        for d in escalated_disputes:
            did = d["dispute_id"]
            symbol = d["symbol"]
            span = d["original_span"]
            lines.append(f"#### {did}: {symbol} (lines {span['start_line']}-{span['end_line']})")
            lines.append(f"- **Claude:** {d['candidates']['claude'].get('rationale', 'N/A')}")
            lines.append(f"- **Codex:** {d['candidates']['codex'].get('rationale', 'N/A')}")
            if d.get("gemma_verdict"):
                gv = d["gemma_verdict"]
                lines.append(f"- **Gemma:** {gv.get('preference', '?')} — {gv.get('reason', '?')}")
            lines.append(f"- **Status:** Escalated — both agents maintained their position")
            lines.append("")

# How to apply section
lines.append("## How to apply")
lines.append("")
lines.append("```bash")
lines.append(f"git apply {os.path.join(run_dir, 'output', 'final.patch')}")
lines.append("```")
lines.append("")

# Write report
report = "\n".join(lines)
with open(report_path, "w") as f:
    f.write(report)

print(f"Report written to {report_path}")
print(f"  {len(lines)} lines")
PYEOF
