#!/usr/bin/env bash
set -euo pipefail

# CrossCode — Phase 2: Independent review round
# Invokes Claude and Codex in parallel on all target files.
# Usage: run-independent-round.sh <run-dir>

# Ensure tools are in PATH
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

CLAUDE_CMD="${CLAUDE_CMD:-claude -p}"
CODEX_CMD="${CODEX_CMD:-codex exec --skip-git-repo-check}"

[[ $# -lt 1 ]] && { echo "Usage: $0 <run-dir>"; exit 1; }

RUN_DIR="$1"
MANIFEST="$RUN_DIR/state/manifest.json"

[[ ! -f "$MANIFEST" ]] && { echo "Error: No manifest at $MANIFEST"; exit 1; }

SLUG=$(jq -r '.slug' "$MANIFEST")
PHASE=$(jq -r '.current_phase' "$MANIFEST")

if [[ "$PHASE" != "independent" ]]; then
  echo "Skipping independent round: current phase is '$PHASE'"
  exit 0
fi

ROUND_DIR="$RUN_DIR/rounds/01-independent"
TARGETS_DIR="$RUN_DIR/input/targets"
CONTEXT_DIR="$RUN_DIR/input/context"
PROFILE=$(jq -r '.review_profile' "$MANIFEST")

# Build file contents for the prompt
TARGET_CONTENTS=""
for f in "$TARGETS_DIR"/*; do
  [[ -f "$f" ]] || continue
  NAME=$(basename "$f")
  TARGET_CONTENTS+="
--- FILE: $NAME ---
$(cat "$f")
--- END FILE: $NAME ---
"
done

CONTEXT_CONTENTS=""
if [[ -d "$CONTEXT_DIR" ]] && compgen -G "$CONTEXT_DIR/*" > /dev/null 2>&1; then
  for f in "$CONTEXT_DIR"/*; do
    [[ -f "$f" ]] || continue
    NAME=$(basename "$f")
    CONTEXT_CONTENTS+="
--- CONTEXT FILE: $NAME (READ-ONLY, do not modify) ---
$(cat "$f")
--- END CONTEXT FILE: $NAME ---
"
  done
fi

# Load static analysis findings if available
STATIC_ANALYSIS_SECTION=""
SA_PATH="$RUN_DIR/state/static-analysis.json"
if [[ -f "$SA_PATH" ]]; then
  STATIC_ANALYSIS_SECTION=$(python3 - "$SA_PATH" <<'PYEOF'
import json
import sys

with open(sys.argv[1]) as f:
    data = json.load(f)

findings = data.get("findings", {})
if not any(findings.values()):
    sys.exit(0)

lines = ["STATIC ANALYSIS FINDINGS (verified by automated tools — address these issues):"]
lines.append("")

for fname, file_findings in sorted(findings.items()):
    if not file_findings:
        continue
    tools_used = sorted(set(f["tool"] for f in file_findings))
    lines.append(f"--- FINDINGS FOR {fname} ({', '.join(tools_used)}) ---")
    for f in sorted(file_findings, key=lambda x: x.get("line") or 0):
        line = f.get("line", "?")
        rule = f.get("rule", "")
        msg = f.get("message", "")
        sev = f.get("severity", "")
        lines.append(f"  Line {line}: [{sev}] {rule} — {msg}")
    lines.append("")

print("\n".join(lines))
PYEOF
  )
fi

# Get target filenames
TARGET_NAMES=()
for f in "$TARGETS_DIR"/*; do
  [[ -f "$f" ]] || continue
  TARGET_NAMES+=("$(basename "$f")")
done

# Write round_started event
TS=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
python3 -c "
import json
event = {'ts': '$TS', 'event': 'round_started', 'round': 1, 'phase': 'independent', 'agents': ['claude', 'codex']}
print(json.dumps(event))
" >> "$RUN_DIR/state/events.jsonl"

echo "=== CrossCode Independent Round ==="
echo "Run: $SLUG | Targets: ${TARGET_NAMES[*]}"
echo ""

# Build prompt
build_prompt() {
  local AGENT="$1"
  local PREFIX
  [[ "$AGENT" == "claude" ]] && PREFIX="c" || PREFIX="x"

  cat <<PROMPT
You are reviewing code files for correctness, bugs, security, performance, and maintainability.
Review profile: $PROFILE
${STATIC_ANALYSIS_SECTION:+
$STATIC_ANALYSIS_SECTION
}
FILES UNDER REVIEW (produce corrected versions of these):
$TARGET_CONTENTS
${CONTEXT_CONTENTS:+
READ-ONLY CONTEXT (do not modify):
$CONTEXT_CONTENTS
}
For each target file, you MUST produce TWO outputs:

1. Write the COMPLETE corrected version of each file. Output it inside a fenced block labeled with the filename:

\`\`\`file:<filename>
<entire corrected file contents>
\`\`\`

2. Write a JSON annotations block for each file:

\`\`\`annotations:<filename>
{
  "source_file": "<filename>",
  "agent": "$AGENT",
  "round": 1,
  "language": "<detected language>",
  "review_scope": "full",
  "unreviewed_regions": [],
  "changes": [
    {
      "change_id": "${PREFIX}001",
      "kind": "correctness|bug|security|performance|maintainability|style",
      "severity": "critical|major|minor|cosmetic",
      "original_span": { "start_line": 0, "end_line": 0 },
      "anchor_context": { "before": "<line before change>", "after": "<line after change>" },
      "replacement_text": "<the new code>",
      "rationale": "<why this change>",
      "confidence": "high|medium|low",
      "dependencies": []
    }
  ]
}
\`\`\`

Rules:
- Mark any section you did not review in unreviewed_regions. Never mark unreviewed code as correct.
- Include anchor_context (before/after strings) for every change so it survives line number shifts.
- Include a dependencies array linking changes that must be applied together.
- Confidence reflects your certainty about the change, not the severity of the issue.
- If the file has NO issues, still output the file block unchanged and an annotations block with an empty changes array.
- Use change_id prefix "${PREFIX}" (e.g., ${PREFIX}001, ${PREFIX}002).
- Output ONLY the fenced blocks. No other text.
PROMPT
}

parse_agent_output() {
  local AGENT="$1"
  local OUTPUT_FILE="$2"
  local AGENT_DIR="$ROUND_DIR/$AGENT"

  python3 <<PYEOF
import os
import re

with open("$OUTPUT_FILE", "r") as f:
    content = f.read()

agent_dir = "$AGENT_DIR"

file_pattern = r'\x60\x60\x60file:(\S+)\s*\n(.*?)\n\x60\x60\x60'
found_files = 0
for match in re.finditer(file_pattern, content, re.DOTALL):
    fname = match.group(1)
    fcontent = match.group(2)
    outpath = os.path.join(agent_dir, "files", fname)
    os.makedirs(os.path.dirname(outpath), exist_ok=True)
    with open(outpath, "w") as out:
        out.write(fcontent)
        if not fcontent.endswith("\n"):
            out.write("\n")
    found_files += 1
    print(f"  Wrote file: {fname}")

# Extract annotation blocks
ann_pattern = r'\x60\x60\x60annotations:(\S+)\s*\n(.*?)\n\x60\x60\x60'
found_ann = 0
for match in re.finditer(ann_pattern, content, re.DOTALL):
    fname = match.group(1)
    acontent = match.group(2)
    outpath = os.path.join(agent_dir, "annotations", fname + ".json")
    os.makedirs(os.path.dirname(outpath), exist_ok=True)
    with open(outpath, "w") as out:
        out.write(acontent)
        if not acontent.endswith("\n"):
            out.write("\n")
    found_ann += 1
    print(f"  Wrote annotations: {fname}.json")

if found_files == 0:
    print("  WARNING: No file blocks found in output. Attempting fallback parse...")
    code_pattern = r'\x60\x60\x60(?:python|javascript|typescript|go|rust|java|c|cpp)?\s*\n(.*?)\n\x60\x60\x60'
    json_pattern = r'\x60\x60\x60json\s*\n(.*?)\n\x60\x60\x60'
    blocks = re.findall(code_pattern, content, re.DOTALL)
    json_blocks = re.findall(json_pattern, content, re.DOTALL)
    print(f"  Found {len(blocks)} code blocks and {len(json_blocks)} JSON blocks")
PYEOF
}

run_agent() {
  local COMMAND="$1"
  local PROMPT_FILE="$2"
  local OUTPUT_FILE="$3"

  python3 - "$COMMAND" "$PROMPT_FILE" "$OUTPUT_FILE" <<'PYEOF'
import shlex
import subprocess
import sys

command = sys.argv[1]
prompt_file = sys.argv[2]
output_file = sys.argv[3]

with open(prompt_file) as f:
    prompt = f.read()

cmd = shlex.split(command)
with open(output_file, "w") as out:
    result = subprocess.run(
        cmd,
        input=prompt,
        stdout=out,
        stderr=subprocess.DEVNULL,
        text=True,
    )

sys.exit(result.returncode)
PYEOF
}

CLAUDE_PROMPT=$(build_prompt "claude")
CLAUDE_RAW="$ROUND_DIR/claude/raw_output.txt"
CLAUDE_PROMPT_FILE=$(mktemp)
printf '%s' "$CLAUDE_PROMPT" > "$CLAUDE_PROMPT_FILE"

CODEX_PROMPT=$(build_prompt "codex")
CODEX_RAW="$ROUND_DIR/codex/raw_output.txt"
CODEX_PROMPT_FILE=$(mktemp)
printf '%s' "$CODEX_PROMPT" > "$CODEX_PROMPT_FILE"

cleanup() {
  rm -f "$CLAUDE_PROMPT_FILE" "$CODEX_PROMPT_FILE"
}
trap cleanup EXIT

echo "[Claude] Starting review..."
run_agent "$CLAUDE_CMD --dangerously-skip-permissions -" "$CLAUDE_PROMPT_FILE" "$CLAUDE_RAW" &
CLAUDE_PID=$!

echo "[Codex] Starting review..."
run_agent "$CODEX_CMD -" "$CODEX_PROMPT_FILE" "$CODEX_RAW" &
CODEX_PID=$!

echo ""
echo "Waiting for agents..."
wait $CLAUDE_PID && echo "[Claude] Complete." || echo "[Claude] Exited with code $?"
wait $CODEX_PID && echo "[Codex] Complete." || echo "[Codex] Exited with code $?"

echo ""
echo "Parsing Claude output..."
parse_agent_output "claude" "$CLAUDE_RAW"

echo "Parsing Codex output..."
parse_agent_output "codex" "$CODEX_RAW"

# Verify files were produced; copy originals as fallback
for NAME in "${TARGET_NAMES[@]}"; do
  for AGENT in claude codex; do
    if [[ ! -f "$ROUND_DIR/$AGENT/files/$NAME" ]]; then
      echo "WARNING: $AGENT did not produce corrected file for $NAME — using original"
      cp "$TARGETS_DIR/$NAME" "$ROUND_DIR/$AGENT/files/$NAME"
    fi
    if [[ ! -f "$ROUND_DIR/$AGENT/annotations/$NAME.json" ]]; then
      echo "WARNING: $AGENT did not produce annotations for $NAME — creating empty"
      python3 -c "
import json
ann = {'source_file': '$NAME', 'agent': '$AGENT', 'round': 1, 'changes': []}
print(json.dumps(ann, indent=2))
" > "$ROUND_DIR/$AGENT/annotations/$NAME.json"
    fi
  done
done

# Write completion events
TS=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
TARGETS_JSON=$(printf '%s\n' "${TARGET_NAMES[@]}" | jq -R . | jq -s .)
python3 -c "
import json
for agent in ['claude', 'codex']:
    event = {'ts': '$TS', 'event': 'agent_completed', 'agent': agent, 'round': 1, 'files_reviewed': $TARGETS_JSON}
    print(json.dumps(event))
" >> "$RUN_DIR/state/events.jsonl"

# Update manifest
jq '.targets |= map(.status = "reviewing" | .round = 1)' "$MANIFEST" > "$MANIFEST.tmp" && mv "$MANIFEST.tmp" "$MANIFEST"

echo ""
echo "Independent round complete. Proceed to dispute detection."
