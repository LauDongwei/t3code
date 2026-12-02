#!/usr/bin/env bash
set -euo pipefail

BIND_HOST="0.0.0.0"
PORT="3773"
BASE_DIR="${T3CODE_HOME:-$HOME/.t3}"
REPO_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base-dir)
      BASE_DIR="${2:?missing value for --base-dir}"
      shift 2
      ;;
    --host)
      BIND_HOST="${2:?missing value for --host}"
      shift 2
      ;;
    --port)
      PORT="${2:?missing value for --port}"
      shift 2
      ;;
    --repo-dir)
      REPO_DIR="${2:?missing value for --repo-dir}"
      shift 2
      ;;
    -h|--help)
      cat <<'EOF'
Usage: run-fork-server.sh [--base-dir <dir>] [--host <addr>] [--port <port>] [--repo-dir <dir>]
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

normalize_base_dir() {
  local raw="$1"
  raw="${raw%/}"
  if [[ "$raw" == */userdata ]]; then
    echo "Warning: normalized --base-dir '$raw' by stripping trailing '/userdata' to prevent nested userdata/userdata." >&2
    raw="${raw%/userdata}"
  fi
  printf '%s' "$raw"
}

find_newest_nvm_bin() {
  local nvm_dir="${NVM_DIR:-$HOME/.nvm}"
  if [[ -d "$nvm_dir/versions/node" ]]; then
    ls -1d "$nvm_dir/versions/node"/*/bin 2>/dev/null | sort -V | tail -n 1 || true
  fi
}

prepend_path_if_dir() {
  local dir="$1"
  if [[ -n "$dir" && -d "$dir" && ":$PATH:" != *":$dir:"* ]]; then
    PATH="$dir:$PATH"
  fi
}

get_port_owner_pid() {
  local target_port="$1"
  if command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$target_port" -sTCP:LISTEN -t 2>/dev/null | head -n 1 || true
  elif command -v ss >/dev/null 2>&1; then
    ss -H -ltnp "sport = :$target_port" 2>/dev/null | sed -nE 's/.*pid=([0-9]+).*/\1/p' | head -n 1 || true
  else
    echo ""
  fi
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "$REPO_DIR" ]]; then
  REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
else
  REPO_DIR="$(cd "$REPO_DIR" && pwd)"
fi

BASE_DIR="$(normalize_base_dir "$BASE_DIR")"
SERVER_ENTRY="$REPO_DIR/apps/server/dist/bin.mjs"

if [[ ! -f "$SERVER_ENTRY" ]]; then
  echo "Error: built Fork server entrypoint not found at '$SERVER_ENTRY'. Run 'vp run build' first." >&2
  exit 1
fi

for extra_dir in "/opt/homebrew/bin" "/usr/local/bin" "$HOME/.local/bin" "$HOME/.volta/bin" "$HOME/.fnm/current/bin"; do
  prepend_path_if_dir "$extra_dir"
done
if ! command -v node >/dev/null 2>&1; then
  prepend_path_if_dir "$(find_newest_nvm_bin)"
fi
export PATH

NODE_BIN="$(command -v node || true)"
if [[ -z "$NODE_BIN" ]]; then
  echo "Error: 'node' executable not found in PATH." >&2
  exit 1
fi

LOG_DIR="$BASE_DIR/userdata/logs"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/fork-server.log"
PREV_LOG_FILE="$LOG_DIR/fork-server.log.prev"

if [[ -f "$LOG_FILE" ]]; then
  LOG_SIZE="$(stat -f%z "$LOG_FILE" 2>/dev/null || stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)"
  if [[ "$LOG_SIZE" -gt 10485760 ]]; then
    mv -f "$LOG_FILE" "$PREV_LOG_FILE"
  fi
fi

OWNER_PID="$(get_port_owner_pid "$PORT")"
if [[ -n "$OWNER_PID" ]]; then
  OWNER_ARGS="$(ps -p "$OWNER_PID" -o args= 2>/dev/null || true)"
  if [[ "$OWNER_ARGS" == *"$SERVER_ENTRY"* ]]; then
    echo "Fork server is already listening on port $PORT (PID $OWNER_PID)."
    exit 0
  fi
  echo "Error: port $PORT is already occupied by another process (PID=$OWNER_PID, cmd=$OWNER_ARGS)." >&2
  echo "Refusing to start or touch '$BASE_DIR/userdata/statev2.sqlite'. Stop the conflicting official/desktop service first." >&2
  exit 1
fi

export T3CODE_HOME="$BASE_DIR"
echo "=== Fork server starting at $(date -u +%Y-%m-%dT%H:%M:%SZ) (BaseDir=$BASE_DIR, Host=$BIND_HOST, Port=$PORT) ==="
exec "$NODE_BIN" "$SERVER_ENTRY" serve --host "$BIND_HOST" --port "$PORT" --base-dir "$BASE_DIR"
