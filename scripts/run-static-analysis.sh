#!/usr/bin/env bash
set -euo pipefail

# CrossCode — Phase 1.5: Static Analysis
# Runs available linters/type-checkers on target files before LLM review.
# Findings are stored as JSON and injected into agent prompts.
# Usage: run-static-analysis.sh <run-dir>

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

[[ $# -lt 1 ]] && { echo "Usage: $0 <run-dir>"; exit 1; }

RUN_DIR="$1"
MANIFEST="$RUN_DIR/state/manifest.json"
[[ ! -f "$MANIFEST" ]] && { echo "Error: No manifest"; exit 1; }

SLUG=$(jq -r '.slug' "$MANIFEST")
PHASE=$(jq -r '.current_phase' "$MANIFEST")

if [[ "$PHASE" != "static-analysis" ]]; then
  echo "Skipping static analysis: current phase is '$PHASE'"
  exit 0
fi

TARGETS_DIR="$RUN_DIR/input/targets"
OUTPUT_PATH="$RUN_DIR/state/static-analysis.json"

echo "=== CrossCode Static Analysis ==="
echo "Run: $SLUG"

python3 - "$RUN_DIR" "$TARGETS_DIR" "$OUTPUT_PATH" <<'PYEOF'
import json
import os
import shutil
import subprocess
import sys
from datetime import datetime, timezone

run_dir = sys.argv[1]
targets_dir = sys.argv[2]
output_path = sys.argv[3]
manifest_path = os.path.join(run_dir, "state", "manifest.json")
events_path = os.path.join(run_dir, "state", "events.jsonl")

# Detect available tools
tools = {}
if shutil.which("ruff"):
    result = subprocess.run(["ruff", "--version"], capture_output=True, text=True)
    tools["ruff"] = result.stdout.strip()
    print(f"  Found ruff ({tools['ruff']})")
else:
    print("  ruff: not found")

if shutil.which("mypy"):
    result = subprocess.run(["mypy", "--version"], capture_output=True, text=True)
    tools["mypy"] = result.stdout.strip()
    print(f"  Found mypy ({tools['mypy']})")
else:
    print("  mypy: not found")

if shutil.which("shellcheck"):
    result = subprocess.run(["shellcheck", "--version"], capture_output=True, text=True)
    version = [l for l in result.stdout.splitlines() if "version:" in l]
    tools["shellcheck"] = version[0].strip() if version else "unknown"
    print(f"  Found shellcheck ({tools['shellcheck']})")
else:
    print("  shellcheck: not found")

if not tools:
    print("\n  WARNING: No static analysis tools found — skipping phase")
    print("  Install ruff (pip install ruff) for Python, shellcheck for bash")

print()

# Language detection by extension
LANG_MAP = {
    ".py": "python",
    ".sh": "bash",
    ".bash": "bash",
    ".js": "javascript",
    ".ts": "typescript",
    ".jsx": "javascript",
    ".tsx": "typescript",
}

# Tool-to-language mapping
TOOL_LANGS = {
    "ruff": ["python"],
    "mypy": ["python"],
    "shellcheck": ["bash"],
}

def classify_ruff_severity(code):
    """Map ruff rule codes to severity levels."""
    if not code:
        return "minor"
    prefix = code[0] if code else ""
    # E9xx, F: errors and likely bugs
    if code.startswith("E9") or prefix == "F":
        return "major"
    # S: security (bandit rules)
    if prefix == "S":
        return "major"
    # B: bugbear (likely bugs)
    if prefix == "B":
        return "major"
    # E, W: style
    if prefix in ("E", "W"):
        return "minor"
    # D: docstrings
    if prefix == "D":
        return "cosmetic"
    return "minor"

findings = {}
total_findings = 0

for fname in sorted(os.listdir(targets_dir)):
    fpath = os.path.join(targets_dir, fname)
    if not os.path.isfile(fpath):
        continue

    ext = os.path.splitext(fname)[1].lower()
    lang = LANG_MAP.get(ext)
    if not lang:
        print(f"  {fname}: unknown language ({ext}), skipping")
        continue

    file_findings = []

    # --- ruff (Python) ---
    if lang == "python" and "ruff" in tools:
        try:
            result = subprocess.run(
                ["ruff", "check", "--output-format", "json", "--no-fix", fpath],
                capture_output=True, text=True, timeout=30,
            )
            if result.stdout.strip():
                ruff_results = json.loads(result.stdout)
                for item in ruff_results:
                    file_findings.append({
                        "tool": "ruff",
                        "rule": item.get("code"),
                        "message": item.get("message", ""),
                        "severity": classify_ruff_severity(item.get("code", "")),
                        "line": item.get("location", {}).get("row"),
                        "column": item.get("location", {}).get("column"),
                        "end_line": item.get("end_location", {}).get("row"),
                        "fixable": item.get("fix") is not None,
                    })
        except (subprocess.TimeoutExpired, json.JSONDecodeError, Exception) as exc:
            print(f"  {fname}: ruff error — {exc}")

    # --- mypy (Python) ---
    if lang == "python" and "mypy" in tools:
        try:
            result = subprocess.run(
                ["mypy", "--no-error-summary", "--no-color-output",
                 "--ignore-missing-imports", "--follow-imports=skip", fpath],
                capture_output=True, text=True, timeout=60,
            )
            for line in result.stdout.splitlines():
                # Format: file.py:line: severity: message  [error-code]
                parts = line.split(":", 3)
                if len(parts) >= 4:
                    try:
                        lineno = int(parts[1])
                    except ValueError:
                        continue
                    severity_msg = parts[2].strip()
                    message = parts[3].strip()
                    # Extract error code if present
                    rule = ""
                    if "[" in message and message.endswith("]"):
                        bracket = message.rfind("[")
                        rule = message[bracket + 1:-1]
                        message = message[:bracket].strip()
                    file_findings.append({
                        "tool": "mypy",
                        "rule": rule,
                        "message": message,
                        "severity": "major" if "error" in severity_msg else "minor",
                        "line": lineno,
                        "column": None,
                        "end_line": None,
                        "fixable": False,
                    })
        except (subprocess.TimeoutExpired, Exception) as exc:
            print(f"  {fname}: mypy error — {exc}")

    # --- shellcheck (bash) ---
    if lang == "bash" and "shellcheck" in tools:
        try:
            result = subprocess.run(
                ["shellcheck", "--format=json", fpath],
                capture_output=True, text=True, timeout=30,
            )
            if result.stdout.strip():
                sc_results = json.loads(result.stdout)
                for item in sc_results:
                    sev_map = {"error": "major", "warning": "minor", "info": "cosmetic", "style": "cosmetic"}
                    file_findings.append({
                        "tool": "shellcheck",
                        "rule": f"SC{item.get('code', '')}",
                        "message": item.get("message", ""),
                        "severity": sev_map.get(item.get("level", ""), "minor"),
                        "line": item.get("line"),
                        "column": item.get("column"),
                        "end_line": item.get("endLine"),
                        "fixable": item.get("fix") is not None,
                    })
        except (subprocess.TimeoutExpired, json.JSONDecodeError, Exception) as exc:
            print(f"  {fname}: shellcheck error — {exc}")

    findings[fname] = file_findings
    count = len(file_findings)
    total_findings += count
    tools_used = sorted(set(f["tool"] for f in file_findings)) if file_findings else []
    if count > 0:
        print(f"  {fname}: {count} finding(s) ({', '.join(tools_used)})")
    else:
        applicable = [t for t, langs in TOOL_LANGS.items() if lang in langs and t in tools]
        print(f"  {fname}: clean ({', '.join(applicable)})")

# Write findings
with open(output_path, "w") as f:
    json.dump({
        "tools": tools,
        "findings": findings,
        "total": total_findings,
    }, f, indent=2)

# Update manifest
with open(manifest_path) as f:
    manifest = json.load(f)

manifest["current_phase"] = "independent"
manifest["static_analysis"] = {
    "tools": tools,
    "total_findings": total_findings,
    "ran_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}

with open(manifest_path, "w") as f:
    json.dump(manifest, f, indent=2)

# Log event
ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
event = {
    "ts": ts,
    "event": "static_analysis_completed",
    "tools": list(tools.keys()),
    "total_findings": total_findings,
    "per_file": {fname: len(fl) for fname, fl in findings.items()},
}
with open(events_path, "a") as f:
    f.write(json.dumps(event) + "\n")

print(f"\nStatic analysis complete: {total_findings} finding(s) across {len(findings)} file(s)")
PYEOF
