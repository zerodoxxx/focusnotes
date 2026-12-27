#!/usr/bin/env bash
# Downloads the semantic-search models listed in ModelManifest.cs, verifying SHA-256 and size.
# Usage: fetch-semantic-models.sh [models-directory]   (default: windows/.semantic-models)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WINDOWS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
MANIFEST="$WINDOWS_DIR/src/CaptureApp.ModelInstall/ModelManifest.cs"
CONFIG="$WINDOWS_DIR/src/CaptureApp.Embed/GemmaModelConfig.cs"
if [[ $# -gt 1 ]]; then
  echo "Usage: $0 [models-directory]" >&2
  exit 2
fi
DEST="${1:-$WINDOWS_DIR/.semantic-models}"

artifacts="$(python3 - "$MANIFEST" "$CONFIG" <<'PY'
import re
import sys

source = open(sys.argv[1], encoding="utf-8").read()
config = open(sys.argv[2], encoding="utf-8").read()
repo = re.search(r'^\s*(?:private\s+)?const string Repo = "([^"]+)";', source, re.MULTILINE)
revision = re.search(r'^\s*(?:(?:public|private|internal)\s+)?const string Revision = "([^"]+)";', config, re.MULTILINE)
if not repo or not revision:
    sys.exit("Could not read model repo or revision")
rows = [line for line in source.splitlines() if re.match(r'\s*Artifact\s*\(', line)]
pattern = re.compile(r'\s*Artifact\("([^"]+)", "([0-9a-f]{64})", (\d+)\),?\s*(?://[^\r\n]*)?')
matches = [pattern.fullmatch(line) for line in rows]
if len(matches) != 10 or any(match is None for match in matches):
    sys.exit("Expected 10 valid model artifacts")
entries = [match.groups() for match in matches]
if len({path for path, _, _ in entries}) != len(entries) or any(int(size) <= 0 for _, _, size in entries):
    sys.exit("Model artifacts must have unique paths and positive sizes")
base = f"https://huggingface.co/{repo.group(1)}/resolve/{revision.group(1)}"
for path, sha, size in entries:
    print("\t".join((path, f"{base}/{path}", sha, size)))
PY
)"
mkdir -p "$DEST"
DEST="$(cd "$DEST" && pwd)"

ensure_file() {
  local target="$1" url="$2" expected_sha="$3" expected_bytes="$4" actual_sha actual_bytes tmp
  if [[ -f "$target" ]]; then
    actual_sha="$(shasum -a 256 "$target" | awk '{print $1}')"
    actual_bytes="$(wc -c < "$target" | tr -d ' ')"
    if [[ "$actual_sha" == "$expected_sha" && "$actual_bytes" == "$expected_bytes" ]]; then
      return
    fi
    rm -f "$target"
  fi
  mkdir -p "$(dirname "$target")"
  tmp="$target.partial"
  rm -f "$tmp"
  echo "Downloading ${target#$DEST/}"
  curl --fail --location --silent --show-error --retry 3 --output "$tmp" "$url"
  actual_sha="$(shasum -a 256 "$tmp" | awk '{print $1}')"
  actual_bytes="$(wc -c < "$tmp" | tr -d ' ')"
  if [[ "$actual_sha" != "$expected_sha" || "$actual_bytes" != "$expected_bytes" ]]; then
    rm -f "$tmp"
    echo "SHA-256 or size mismatch for ${target#$DEST/}: $actual_sha ($actual_bytes bytes)" >&2
    return 1
  fi
  mv "$tmp" "$target"
}

while IFS=$'\t' read -r path url sha bytes; do
  [[ -n "$path" ]] || continue
  ensure_file "$DEST/$path" "$url" "$sha" "$bytes"
done <<< "$artifacts"

echo "All semantic model files are present and verified in $DEST"
