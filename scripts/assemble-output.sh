#!/usr/bin/env bash
set -euo pipefail

# CrossCode — Phase 6: Assemble output
# Builds final corrected files from agreed changes and generates patch.
# Usage: assemble-output.sh <run-dir>

[[ $# -lt 1 ]] && { echo "Usage: $0 <run-dir>"; exit 1; }

RUN_DIR="$1"
MANIFEST="$RUN_DIR/state/manifest.json"
[[ ! -f "$MANIFEST" ]] && { echo "Error: No manifest"; exit 1; }

SLUG=$(jq -r '.slug' "$MANIFEST")
PHASE=$(jq -r '.current_phase' "$MANIFEST")

if [[ "$PHASE" != "assemble" && "$PHASE" != "done" ]]; then
  echo "Skipping assembly: current phase is '$PHASE'"
  exit 0
fi

echo "=== CrossCode Output Assembly ==="
echo "Run: $SLUG"

python3 - "$RUN_DIR" <<'PYEOF'
import json
import os
import subprocess
import sys
from collections import defaultdict
from datetime import datetime, timezone
from difflib import SequenceMatcher

run_dir = sys.argv[1]
manifest_path = os.path.join(run_dir, "state", "manifest.json")
events_path = os.path.join(run_dir, "state", "events.jsonl")
targets_dir = os.path.join(run_dir, "input", "targets")
disputes_dir = os.path.join(run_dir, "state", "disputes")
output_dir = os.path.join(run_dir, "output", "final")
round1_dir = os.path.join(run_dir, "rounds", "01-independent")

with open(manifest_path) as f:
    manifest = json.load(f)

converged_count = 0
escalated_count = 0

for target in manifest["targets"]:
    fname = target["file"]
    orig_path = os.path.join(targets_dir, fname)
    out_path = os.path.join(output_dir, fname)
    claude_path = os.path.join(round1_dir, "claude", "files", fname)
    codex_path = os.path.join(round1_dir, "codex", "files", fname)

    status = target["status"]

    if status == "converged":
        # Both agents agreed — use either (claude's)
        if os.path.isfile(claude_path):
            with open(claude_path) as f:
                content = f.read()
            with open(out_path, "w") as f:
                f.write(content)
            print(f"  {fname}: converged — used Claude's version")
        else:
            # Shouldn't happen, but fallback to original
            import shutil
            shutil.copy2(orig_path, out_path)
            print(f"  {fname}: converged — fallback to original")
        converged_count += 1
        continue

    # File has disputes — check which were resolved vs escalated
    file_disputes = []
    for dfile in sorted(os.listdir(disputes_dir)):
        if not dfile.endswith(".json"):
            continue
        dpath = os.path.join(disputes_dir, dfile)
        with open(dpath) as f:
            dispute = json.load(f)
        if dispute["file"] == fname:
            file_disputes.append(dispute)

    all_resolved = all(d["status"] == "resolved" for d in file_disputes)
    has_escalated = any(d["status"] in ("escalated", "open") for d in file_disputes)

    if all_resolved and file_disputes:
        # All disputes resolved — build final from Claude's base + apply resolved changes
        # Strategy: start with the version from the winning side of each dispute
        # For simplicity, if most disputes were won by Claude, use Claude's file; else Codex's
        claude_wins = sum(1 for d in file_disputes
                         if d.get("reconciliation", {}).get("resolution", "") in (
                             "codex_accepted_claude", "both_accepted_peer", "user_chose_claude"
                         ))
        codex_wins = sum(1 for d in file_disputes
                         if d.get("reconciliation", {}).get("resolution", "") in (
                             "claude_accepted_codex", "user_chose_codex"
                         ))

        if claude_wins >= codex_wins:
            base = claude_path
            winner = "Claude"
        else:
            base = codex_path
            winner = "Codex"

        # For disputes where the other agent won, we'd need to patch.
        # For v1, use the winner's full file — this is correct when all disputes go one way.
        # For mixed results, use the reconciliation final_text to reconstruct.

        with open(base) as f:
            final_content = f.read()
        final_lines = final_content.splitlines(keepends=True)

        # Apply final_text from disputes where the other side won
        # Sort disputes by start_line descending so we can patch from bottom up
        mixed_disputes = [d for d in file_disputes
                          if d.get("reconciliation", {}).get("final_text")]

        if mixed_disputes:
            # Use the reconciliation final_text for each dispute span
            # This is a best-effort approach for v1
            for d in sorted(mixed_disputes, key=lambda x: x["original_span"]["start_line"], reverse=True):
                recon = d.get("reconciliation", {})
                final_text = recon.get("final_text", "")
                if not final_text:
                    continue
                # We already have the winner's file, which should include their version
                # Only patch if the other side won this specific dispute
                res = recon.get("resolution", "")
                if (winner == "Claude" and "codex" in res and "claude" not in res) or \
                   (winner == "Codex" and "claude" in res and "codex" not in res):
                    # Would need line-level patching here — skip for v1
                    pass

        with open(out_path, "w") as f:
            f.write(final_content)

        converged_count += 1
        print(f"  {fname}: resolved — used {winner}'s version")
        target["status"] = "converged"

    elif has_escalated:
        # Has escalated disputes — include Claude's version with escalation markers
        with open(claude_path) as f:
            claude_content = f.read()
        with open(codex_path) as f:
            codex_content = f.read()

        # For escalated files, output Claude's version with a header comment
        ext = os.path.splitext(fname)[1]
        comment_start = "#" if ext in [".py", ".rb", ".sh", ".yaml", ".yml"] else "//"

        escalated_notes = []
        for d in file_disputes:
            if d["status"] == "escalated":
                s = d["original_span"]
                escalated_notes.append(
                    f"{comment_start} ESCALATED: {d['dispute_id']} in {d['symbol']} "
                    f"(lines {s['start_line']}-{s['end_line']}) — requires human review"
                )

        header = "\n".join(escalated_notes) + "\n"
        with open(out_path, "w") as f:
            f.write(header + claude_content)

        escalated_count += 1
        target["status"] = "escalated"
        print(f"  {fname}: ESCALATED ({len([d for d in file_disputes if d['status'] == 'escalated'])} disputes) — Claude's version with markers")

    else:
        # Mixed: some resolved, some still open — shouldn't happen after full pipeline
        import shutil
        shutil.copy2(claude_path, out_path)
        print(f"  {fname}: mixed state — used Claude's version as default")
        converged_count += 1
        target["status"] = "converged"

# Generate patch
print("\nGenerating patch...")
patch_path = os.path.join(run_dir, "output", "final.patch")
patch_content = ""
for target in manifest["targets"]:
    fname = target["file"]
    orig = os.path.join(targets_dir, fname)
    final = os.path.join(output_dir, fname)
    if os.path.isfile(orig) and os.path.isfile(final):
        result = subprocess.run(
            ["diff", "-u", orig, final, f"--label=a/{fname}", f"--label=b/{fname}"],
            capture_output=True, text=True
        )
        if result.stdout:
            patch_content += result.stdout + "\n"

with open(patch_path, "w") as f:
    f.write(patch_content)

if patch_content:
    print(f"  Wrote {patch_path}")
else:
    print("  No changes to patch (files identical to originals)")

# Update manifest
manifest["current_phase"] = "done"
with open(manifest_path, "w") as f:
    json.dump(manifest, f, indent=2)

# Write event
ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
event = {"ts": ts, "event": "run_completed", "converged": converged_count, "escalated": escalated_count}
with open(events_path, "a") as f:
    f.write(json.dumps(event) + "\n")

print(f"\nAssembly complete.")
print(f"  Converged: {converged_count}")
print(f"  Escalated: {escalated_count}")
PYEOF
