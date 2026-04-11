#!/usr/bin/env bash
set -euo pipefail

# CrossCode — Phase 3: Dispute detection
# Diffs corrected files between agents, extracts disputed hunks, creates dispute files.
# Usage: build-disputes.sh <run-dir>

[[ $# -lt 1 ]] && { echo "Usage: $0 <run-dir>"; exit 1; }

RUN_DIR="$1"
MANIFEST="$RUN_DIR/state/manifest.json"
[[ ! -f "$MANIFEST" ]] && { echo "Error: No manifest"; exit 1; }

SLUG=$(jq -r '.slug' "$MANIFEST")
FORMATTER=$(jq -r '.formatter // empty' "$MANIFEST")
ROUND_DIR="$RUN_DIR/rounds/01-independent"
DISPUTES_DIR="$RUN_DIR/state/disputes"
TARGETS_DIR="$RUN_DIR/input/targets"

echo "=== CrossCode Dispute Detection ==="
echo "Run: $SLUG"

python3 - "$RUN_DIR" "$FORMATTER" <<'PYEOF'
import difflib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

run_dir = sys.argv[1]
formatter = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else None

round_dir = os.path.join(run_dir, "rounds", "01-independent")
disputes_dir = os.path.join(run_dir, "state", "disputes")
targets_dir = os.path.join(run_dir, "input", "targets")
manifest_path = os.path.join(run_dir, "state", "manifest.json")
events_path = os.path.join(run_dir, "state", "events.jsonl")

with open(manifest_path) as f:
    manifest = json.load(f)

converged_count = 0
dispute_ids = []
dispute_num = 0

# Validate formatter availability upfront
if formatter:
    fmt_cmd = shlex.split(formatter)[0]
    if shutil.which(fmt_cmd) is None:
        print(f"  WARNING: formatter command '{fmt_cmd}' not found in PATH — skipping formatting")
        formatter = None

for target in manifest["targets"]:
    name = target["file"]
    orig_path = os.path.join(targets_dir, name)
    claude_path = os.path.join(round_dir, "claude", "files", name)
    codex_path = os.path.join(round_dir, "codex", "files", name)

    if not os.path.isfile(claude_path) or not os.path.isfile(codex_path):
        print(f"  WARNING: Missing corrected file for {name}, skipping")
        continue

    # Apply formatter if configured (normalizes style before diffing)
    if formatter:
        fmt_args = shlex.split(formatter)
        for src, label in [(claude_path, "claude"), (codex_path, "codex")]:
            tmp = tempfile.mktemp(suffix=os.path.splitext(name)[1])
            shutil.copy2(src, tmp)
            try:
                subprocess.run(fmt_args + [tmp], capture_output=True, timeout=30)
                # Replace the original corrected file with the formatted version
                shutil.copy2(tmp, src)
            except Exception:
                print(f"    WARNING: formatter failed on {label}/{name}, using unformatted")
            finally:
                try: os.unlink(tmp)
                except OSError: pass

    # Diff the two corrected files (now formatted if formatter was configured)
    result = subprocess.run(["diff", "-u", claude_path, codex_path], capture_output=True, text=True)

    if result.returncode == 0:
        print(f"  {name}: CONVERGED (no differences)")
        converged_count += 1
        for t in manifest["targets"]:
            if t["file"] == name:
                t["status"] = "converged"
                t["round"] = 1
        continue

    print(f"  {name}: differences detected, extracting disputed hunks...")

    # Read files
    with open(orig_path) as f:
        original_lines = f.readlines()
    with open(claude_path) as f:
        claude_lines = f.readlines()
    with open(codex_path) as f:
        codex_lines = f.readlines()

    # Load annotations
    def load_annotations(agent):
        ann_path = os.path.join(round_dir, agent, "annotations", name + ".json")
        try:
            with open(ann_path) as f:
                return json.load(f)
        except:
            return {"changes": []}

    claude_ann = load_annotations("claude")
    codex_ann = load_annotations("codex")

    # Parse hunk headers from unified diff
    hunks = []
    for line in result.stdout.splitlines():
        m = re.match(r'^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@', line)
        if m:
            sa = int(m.group(1)); ca = int(m.group(2) or 1)
            sb = int(m.group(3)); cb = int(m.group(4) or 1)
            hunks.append({
                "claude_start": sa, "claude_end": sa + ca - 1,
                "codex_start": sb, "codex_end": sb + cb - 1
            })

    if not hunks:
        print(f"    No parseable hunks for {name}")
        continue

    # Find enclosing symbol
    def find_symbol(lines, line_num):
        patterns = [
            r'^\s*def\s+(\w+)', r'^\s*class\s+(\w+)',
            r'^\s*function\s+(\w+)', r'^\s*async\s+def\s+(\w+)',
            r'^\s*const\s+(\w+)\s*=', r'^\s*export\s+(?:default\s+)?(?:function|class)\s+(\w+)',
        ]
        for i in range(min(line_num - 1, len(lines) - 1), -1, -1):
            for pat in patterns:
                m = re.match(pat, lines[i])
                if m:
                    return m.group(1)
        return "<module>"

    def find_related_changes(ann, start, end):
        ids = []
        for c in ann.get("changes", []):
            span = c.get("original_span", {})
            cs = span.get("start_line", 0)
            ce = span.get("end_line", 0)
            if cs <= end and ce >= start:
                ids.append(c["change_id"])
        return ids

    def get_rationale(ann, cids):
        for c in ann.get("changes", []):
            if c["change_id"] in cids:
                return c.get("rationale", "")
        return ""

    for hunk in hunks:
        dispute_num += 1
        did = f"dsp_{dispute_num:03d}"

        symbol = find_symbol(original_lines, hunk["claude_start"])
        orig_start = hunk["claude_start"]
        orig_end = hunk["claude_end"]

        claude_text = "".join(claude_lines[max(0, hunk["claude_start"]-1):hunk["claude_end"]])
        codex_text = "".join(codex_lines[max(0, hunk["codex_start"]-1):hunk["codex_end"]])

        claude_cids = find_related_changes(claude_ann, orig_start, orig_end)
        codex_cids = find_related_changes(codex_ann, orig_start, orig_end)
        related_change_ids = claude_cids + codex_cids

        dispute = {
            "dispute_id": did,
            "file": name,
            "symbol": symbol,
            "original_span": {"start_line": orig_start, "end_line": orig_end},
            "status": "open",
            "opened_in_round": 1,
            "resolved_in_round": None,
            "related_change_ids": related_change_ids,
            "candidates": {
                "claude": {
                    "text": claude_text,
                    "rationale": get_rationale(claude_ann, claude_cids),
                    "change_ids": claude_cids,
                },
                "codex": {
                    "text": codex_text,
                    "rationale": get_rationale(codex_ann, codex_cids),
                    "change_ids": codex_cids,
                },
            },
            "gemma_verdict": None,
            "reconciliation": None,
        }

        dispute_path = os.path.join(disputes_dir, f"{did}.json")
        with open(dispute_path, "w") as f:
            json.dump(dispute, f, indent=2)

        dispute_ids.append(did)
        print(f"    Created {did}: {name}:{symbol} (lines {orig_start}-{orig_end})")

    # Mark file as disputed
    for t in manifest["targets"]:
        if t["file"] == name and t["status"] != "converged":
            t["status"] = "disputed"

# Update manifest
manifest["disputes"] = dispute_ids
manifest["current_phase"] = "reconcile" if dispute_ids else "assemble"

with open(manifest_path, "w") as f:
    json.dump(manifest, f, indent=2)

# Write event
from datetime import datetime, timezone
ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
event = {"ts": ts, "event": "disputes_detected", "count": len(dispute_ids), "ids": dispute_ids}
with open(events_path, "a") as f:
    f.write(json.dumps(event) + "\n")

print(f"\nDispute detection complete.")
print(f"  Converged: {converged_count} files")
print(f"  Disputes: {len(dispute_ids)}")
PYEOF
