#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

# CrossCode — Phase 1: Initialize a run
# Usage: start-run.sh <slug> <target-files...> [--context <context-files...>] [--profile general|security|performance] [--formatter "cmd"]

CROSSCODE_DIR="${CROSSCODE_DIR:-$(cd "$(dirname "$0")/.." && pwd)}"
CROSSCODE_ROUND_CAP="${CROSSCODE_ROUND_CAP:-3}"
CROSSCODE_MAX_WORKERS="${CROSSCODE_MAX_WORKERS:-2}"
CLAUDE_CMD="${CLAUDE_CMD:-claude -p}"
CODEX_CMD="${CODEX_CMD:-codex exec --skip-git-repo-check}"
GEMMA_CMD="${GEMMA_CMD:-ollama run gemma3:27b}"

usage() {
  echo "Usage: $0 <slug> <target-files...> [--context <files...>] [--profile general|security|performance] [--formatter \"cmd\"]"
  exit 1
}

[[ $# -lt 2 ]] && usage

SLUG="$1"; shift

TARGETS=()
CONTEXT_FILES=()
PROFILE="general"
FORMATTER=""
MODE="targets"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --context)   MODE="context"; shift ;;
    --profile)   PROFILE="$2"; shift 2 ;;
    --formatter) FORMATTER="$2"; shift 2 ;;
    --dry-run)   shift ;;
    -*)          echo "Unknown option: $1"; usage ;;
    *)
      if [[ "$MODE" == "context" ]]; then
        CONTEXT_FILES+=("$1")
      else
        TARGETS+=("$1")
      fi
      shift
      ;;
  esac
done

[[ ${#TARGETS[@]} -eq 0 ]] && { echo "Error: No target files specified"; usage; }

RUN_DIR="$CROSSCODE_DIR/runs/$SLUG"

if [[ -d "$RUN_DIR" ]]; then
  echo "Error: Run '$SLUG' already exists at $RUN_DIR"
  exit 1
fi

# Create directory structure
mkdir -p "$RUN_DIR"/{input/{targets,context},rounds/{01-independent/{claude/{files,annotations},codex/{files,annotations}},02-reconcile/{claude,codex},03-gemma/{requests,responses}},state/disputes,output/final}

# Copy target files
TARGET_NAMES=()
for f in "${TARGETS[@]}"; do
  if [[ ! -f "$f" ]]; then
    echo "Error: Target file not found: $f"
    rm -rf "$RUN_DIR"
    exit 1
  fi
  BASENAME=$(basename "$f")
  cp "$f" "$RUN_DIR/input/targets/$BASENAME"
  TARGET_NAMES+=("$BASENAME")
done

# Copy context files
CONTEXT_NAMES=()
for f in ${CONTEXT_FILES[@]+"${CONTEXT_FILES[@]}"}; do
  if [[ ! -f "$f" ]]; then
    echo "Error: Context file not found: $f"
    rm -rf "$RUN_DIR"
    exit 1
  fi
  BASENAME=$(basename "$f")
  cp "$f" "$RUN_DIR/input/context/$BASENAME"
  CONTEXT_NAMES+=("$BASENAME")
done

# Compute SHA256 and source commit
SOURCE_COMMIT=$(git -C "$(dirname "$(realpath "${TARGETS[0]}")")" rev-parse HEAD 2>/dev/null || echo "none")

# Build manifest JSON via Python for safety
python3 - "$RUN_DIR" "$SLUG" "$SOURCE_COMMIT" "$PROFILE" "$FORMATTER" "$CLAUDE_CMD" "$CODEX_CMD" "$GEMMA_CMD" "$CROSSCODE_MAX_WORKERS" "$CROSSCODE_ROUND_CAP" <<'PYEOF'
import hashlib
import json
import os
import sys

run_dir = sys.argv[1]
slug = sys.argv[2]
source_commit = sys.argv[3]
profile = sys.argv[4]
formatter = sys.argv[5] if sys.argv[5] else None
claude_cmd = sys.argv[6]
codex_cmd = sys.argv[7]
gemma_cmd = sys.argv[8]
max_workers = int(sys.argv[9])
round_cap = int(sys.argv[10])

from datetime import datetime, timezone
created = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

targets_dir = os.path.join(run_dir, "input", "targets")
context_dir = os.path.join(run_dir, "input", "context")

targets = []
for fname in sorted(os.listdir(targets_dir)):
    fpath = os.path.join(targets_dir, fname)
    if not os.path.isfile(fpath):
        continue
    sha = hashlib.sha256(open(fpath, "rb").read()).hexdigest()
    targets.append({
        "file": fname,
        "sha256": sha,
        "status": "pending",
        "round": 0
    })

context_files = []
if os.path.isdir(context_dir):
    context_files = sorted(f for f in os.listdir(context_dir) if os.path.isfile(os.path.join(context_dir, f)))

manifest = {
    "slug": slug,
    "created": created,
    "source_commit": source_commit,
    "review_profile": profile,
    "formatter": formatter,
    "linter": None,
    "agents": {
        "claude": {"cmd": claude_cmd, "role": "primary"},
        "codex": {"cmd": codex_cmd, "role": "primary"},
        "gemma": {"cmd": gemma_cmd, "role": "adjudicator"}
    },
    "max_workers": max_workers,
    "targets": targets,
    "context_files": context_files,
    "disputes": [],
    "current_phase": "independent",
    "round_cap": round_cap
}

with open(os.path.join(run_dir, "state", "manifest.json"), "w") as f:
    json.dump(manifest, f, indent=2)

# Write initial event
target_names = [t["file"] for t in targets]
event = {"ts": created, "event": "run_started", "slug": slug, "targets": target_names}
with open(os.path.join(run_dir, "state", "events.jsonl"), "w") as f:
    f.write(json.dumps(event) + "\n")

print(f"CrossCode run initialized: {run_dir}")
print(f"  Targets: {', '.join(target_names)}")
if context_files:
    print(f"  Context: {', '.join(context_files)}")
print(f"  Profile: {profile}")
print(f"  Phase: independent")
PYEOF
