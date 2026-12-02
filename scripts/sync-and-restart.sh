#!/usr/bin/env bash
set -euo pipefail

REMOTE="upstream"
BRANCH="main"
SKIP_GIT_SYNC=0
SKIP_BUILD=0
INSTALL_SERVICE=0
BASE_DIR="${T3CODE_HOME:-$HOME/.t3}"
BIND_HOST="0.0.0.0"
PORT="3773"
LABEL="com.t3tools.t3code.fork"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --remote)
      REMOTE="${2:?missing value for --remote}"
      shift 2
      ;;
    --branch)
      BRANCH="${2:?missing value for --branch}"
      shift 2
      ;;
    --skip-git-sync)
      SKIP_GIT_SYNC=1
      shift
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    --install-service)
      INSTALL_SERVICE=1
      shift
      ;;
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
    --label)
      LABEL="${2:?missing value for --label}"
      shift 2
      ;;
    -h|--help)
      cat <<'EOF'
Usage: sync-and-restart.sh [options]
  --remote <name>       Git remote to sync from (default: upstream)
  --branch <name>       Remote branch to merge (default: main)
  --skip-git-sync       Skip git fetch/merge
  --skip-build          Skip dependency install & vp run build
  --install-service     Install/update launchd (macOS) or systemd user unit (Linux)
  --base-dir <dir>      T3 base data directory (default: ~/.t3)
  --host <addr>         Bind host (default: 0.0.0.0)
  --port <port>         Listen port (default: 3773)
  --label <id>          launchd service label (default: com.t3tools.t3code.fork)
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
    echo "Warning: normalized --base-dir '$raw' by stripping trailing '/userdata'." >&2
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

xml_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BASE_DIR="$(normalize_base_dir "$BASE_DIR")"
RUNNER_SCRIPT="$REPO_DIR/scripts/run-fork-server.sh"
SERVER_ENTRY="$REPO_DIR/apps/server/dist/bin.mjs"
LOG_DIR="$BASE_DIR/userdata/logs"
LOG_FILE="$LOG_DIR/fork-server.log"

prepend_path_if_dir "$REPO_DIR/node_modules/.bin"
for extra_dir in "/opt/homebrew/bin" "/usr/local/bin" "$HOME/.local/bin" "$HOME/.volta/bin" "$HOME/.fnm/current/bin"; do
  prepend_path_if_dir "$extra_dir"
done
prepend_path_if_dir "$(find_newest_nvm_bin)"
export PATH

if [[ "$SKIP_GIT_SYNC" -eq 0 ]]; then
  if [[ -n "$(git -C "$REPO_DIR" status --porcelain)" ]]; then
    echo "Error: working tree in '$REPO_DIR' is not clean. Commit or stash changes before syncing." >&2
    exit 1
  fi
  echo "Fetching $REMOTE/$BRANCH..."
  git -C "$REPO_DIR" fetch "$REMOTE"
  echo "Merging $REMOTE/$BRANCH..."
  if ! git -C "$REPO_DIR" merge "$REMOTE/$BRANCH"; then
    echo "Error: merge conflict while merging '$REMOTE/$BRANCH'. Resolve conflicts, run tests/build, then re-run with --skip-git-sync." >&2
    exit 1
  fi
fi

if [[ "$SKIP_BUILD" -eq 0 ]]; then
  echo "Installing workspace dependencies..."
  if command -v pnpm >/dev/null 2>&1; then
    (cd "$REPO_DIR" && pnpm install --frozen-lockfile)
  else
    (cd "$REPO_DIR" && vp i)
  fi
  echo "Building apps..."
  (cd "$REPO_DIR" && vp run build)
fi

if [[ ! -f "$SERVER_ENTRY" ]]; then
  echo "Error: built Fork server entrypoint missing at '$SERVER_ENTRY'. Re-run without --skip-build." >&2
  exit 1
fi

OS_NAME="$(uname -s)"
if [[ "$OS_NAME" == "Darwin" ]]; then
  UID_NUM="$(id -u)"
  OFFICIAL_LABEL="com.t3tools.t3code.service"
  OFFICIAL_PLIST="$HOME/Library/LaunchAgents/${OFFICIAL_LABEL}.plist"
  if launchctl print "gui/$UID_NUM/$OFFICIAL_LABEL" >/dev/null 2>&1; then
    echo "Error: official T3 Code service ($OFFICIAL_LABEL) is currently loaded/running." >&2
    echo "Stop and uninstall it first so it cannot conflict on port $PORT or statev2.sqlite:" >&2
    echo "  t3 service uninstall --base-dir \"$BASE_DIR\"" >&2
    echo "  launchctl bootout \"gui/$UID_NUM/$OFFICIAL_LABEL\" 2>/dev/null || true" >&2
    exit 1
  fi
  if [[ -f "$OFFICIAL_PLIST" ]]; then
    echo "Warning: official plist still exists at '$OFFICIAL_PLIST' (not currently loaded). Remove it with 't3 service uninstall --base-dir \"$BASE_DIR\"' to avoid accidental reactivation." >&2
  fi
fi

OWNER_PID="$(get_port_owner_pid "$PORT")"
if [[ -n "$OWNER_PID" ]]; then
  OWNER_ARGS="$(ps -p "$OWNER_PID" -o args= 2>/dev/null || true)"
  if [[ "$OWNER_ARGS" != *"$SERVER_ENTRY"* ]]; then
    echo "Error: port $PORT is occupied by a non-Fork process (PID=$OWNER_PID, cmd=$OWNER_ARGS)." >&2
    echo "Stop the conflicting official/desktop server first before starting the Fork service." >&2
    exit 1
  fi
fi

mkdir -p "$LOG_DIR"

if [[ "$OS_NAME" == "Darwin" ]]; then
  UID_NUM="$(id -u)"
  PLIST_DIR="$HOME/Library/LaunchAgents"
  PLIST_PATH="$PLIST_DIR/${LABEL}.plist"
  if [[ "$INSTALL_SERVICE" -eq 1 ]]; then
    mkdir -p "$PLIST_DIR"
    cat >"$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(xml_escape "$LABEL")</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$(xml_escape "$RUNNER_SCRIPT")</string>
    <string>--base-dir</string>
    <string>$(xml_escape "$BASE_DIR")</string>
    <string>--host</string>
    <string>$(xml_escape "$BIND_HOST")</string>
    <string>--port</string>
    <string>$(xml_escape "$PORT")</string>
    <string>--repo-dir</string>
    <string>$(xml_escape "$REPO_DIR")</string>
  </array>
  <key>WorkingDirectory</key>
  <string>$(xml_escape "$REPO_DIR")</string>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>10</integer>
  <key>StandardOutPath</key>
  <string>$(xml_escape "$LOG_FILE")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$LOG_FILE")</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key>
    <string>$(xml_escape "$HOME")</string>
    <key>T3CODE_HOME</key>
    <string>$(xml_escape "$BASE_DIR")</string>
    <key>PATH</key>
    <string>$(xml_escape "$PATH")</string>
  </dict>
</dict>
</plist>
EOF
    echo "Installed launchd plist at '$PLIST_PATH'."
    launchctl bootout "gui/$UID_NUM/$LABEL" >/dev/null 2>&1 || true
    launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"
  elif [[ ! -f "$PLIST_PATH" ]]; then
    echo "Error: launchd plist not found at '$PLIST_PATH'. Re-run with --install-service." >&2
    exit 1
  elif ! launchctl print "gui/$UID_NUM/$LABEL" >/dev/null 2>&1; then
    launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"
  fi

  echo "Restarting launchd service '$LABEL'..."
  launchctl kickstart -k "gui/$UID_NUM/$LABEL"
elif [[ "$OS_NAME" == "Linux" ]]; then
  UNIT_DIR="$HOME/.config/systemd/user"
  UNIT_PATH="$UNIT_DIR/t3code-fork.service"
  if [[ "$INSTALL_SERVICE" -eq 1 ]]; then
    mkdir -p "$UNIT_DIR"
    cat >"$UNIT_PATH" <<EOF
[Unit]
Description=T3 Code Fork Server
After=network-online.target

[Service]
Type=simple
WorkingDirectory=$REPO_DIR
Environment=T3CODE_HOME=$BASE_DIR
Environment=PATH=$PATH
ExecStart=/usr/bin/env bash "$RUNNER_SCRIPT" --base-dir "$BASE_DIR" --host "$BIND_HOST" --port "$PORT" --repo-dir "$REPO_DIR"
Restart=always
RestartSec=5
StandardOutput=append:$LOG_FILE
StandardError=append:$LOG_FILE

[Install]
WantedBy=default.target
EOF
    systemctl --user daemon-reload
    systemctl --user enable --now t3code-fork.service
  elif [[ -f "$UNIT_PATH" ]]; then
    systemctl --user restart t3code-fork.service
  else
    echo "Error: systemd user unit not found at '$UNIT_PATH'. Re-run with --install-service." >&2
    exit 1
  fi
else
  echo "Unsupported POSIX OS '$OS_NAME' for sync-and-restart.sh." >&2
  exit 1
fi

READY_PID=""
for _ in $(seq 1 40); do
  CANDIDATE_PID="$(get_port_owner_pid "$PORT")"
  if [[ -n "$CANDIDATE_PID" ]]; then
    CANDIDATE_ARGS="$(ps -p "$CANDIDATE_PID" -o args= 2>/dev/null || true)"
    if [[ "$CANDIDATE_ARGS" == *"$SERVER_ENTRY"* ]]; then
      READY_PID="$CANDIDATE_PID"
      break
    fi
    echo "Error: port $PORT became occupied by unexpected process (PID=$CANDIDATE_PID, cmd=$CANDIDATE_ARGS)." >&2
    exit 1
  fi
  sleep 0.5
done

if [[ -z "$READY_PID" ]]; then
  echo "Error: timed out waiting 20s for Fork server to listen on port $PORT. Check '$LOG_FILE'." >&2
  exit 1
fi

echo ""
echo "=== Fork Server Restart Complete ==="
echo "Service       : $LABEL ($OS_NAME)"
echo "BaseDir       : $BASE_DIR"
echo "ListeningPort : ${BIND_HOST}:${PORT} (PID $READY_PID)"
echo "LogPath       : $LOG_FILE"
if [[ -f "$LOG_FILE" ]]; then
  echo "--- Recent Log Lines (sanitized) ---"
  tail -n 12 "$LOG_FILE" | sed -E 's/.*(Token:|#token=|pairingUrl=|SECRET|AUTH_TOKEN).*/[REDACTED SENSITIVE LINE]/'
fi
