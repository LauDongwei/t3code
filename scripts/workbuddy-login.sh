#!/usr/bin/env bash
set -euo pipefail

INSTANCE=""
BASE_DIR="${T3CODE_HOME:-$HOME/.t3}"
CHECK_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --instance)
      INSTANCE="${2:?missing value for --instance}"
      shift 2
      ;;
    --base-dir)
      BASE_DIR="${2:?missing value for --base-dir}"
      shift 2
      ;;
    --check-only)
      CHECK_ONLY=1
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage: workbuddy-login.sh [--instance <id|all>] [--base-dir <dir>] [--check-only]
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

BASE_DIR="$(normalize_base_dir "$BASE_DIR")"
export WB_LOGIN_BASE_DIR="$BASE_DIR"
export WB_LOGIN_INSTANCE="$INSTANCE"
export WB_LOGIN_CHECK_ONLY="$CHECK_ONLY"

"$NODE_BIN" --input-type=module - <<'EOF'
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import readline from "node:readline";
import { spawnSync } from "node:child_process";

const baseDir = process.env.WB_LOGIN_BASE_DIR || path.join(os.homedir(), ".t3");
const targetInstance = (process.env.WB_LOGIN_INSTANCE || "").trim();
const checkOnly = process.env.WB_LOGIN_CHECK_ONLY === "1";
const settingsPath = path.join(baseDir, "userdata", "settings.json");

if (!fs.existsSync(settingsPath)) {
  console.error(`Error: settings.json not found at '${settingsPath}'.`);
  process.exit(1);
}

const settings = JSON.parse(fs.readFileSync(settingsPath, "utf8"));
const providerInstances = settings.providerInstances || {};

const expandHome = (value) => {
  if (!value || typeof value !== "string") return "";
  if (value === "~") return os.homedir();
  if (value.startsWith("~/") || value.startsWith("~\\")) {
    return path.join(os.homedir(), value.slice(2));
  }
  return value;
};

const allInstances = [];
for (const [id, raw] of Object.entries(providerInstances)) {
  if (!raw || raw.driver !== "workbuddy" || raw.enabled === false) continue;
  const envMap = {};
  if (Array.isArray(raw.environment)) {
    for (const item of raw.environment) {
      if (item && typeof item.name === "string" && !item.sensitive) {
        envMap[item.name] = String(item.value ?? "");
      }
    }
  }
  const cfg = raw.config || {};
  const homePath = expandHome(cfg.homePath || "");
  const configDir = expandHome(envMap.CODEBUDDY_CONFIG_DIR || envMap.WORKBUDDY_CONFIG_DIR || homePath || "");
  allInstances.push({
    id,
    displayName: raw.displayName || id,
    binaryPath: expandHome(cfg.binaryPath || "codebuddy"),
    cliEntryPath: expandHome(cfg.cliEntryPath || ""),
    homePath,
    configDir,
    proxy: envMap.HTTPS_PROXY || envMap.HTTP_PROXY || "",
    envMap,
  });
}

if (allInstances.length === 0) {
  console.error(`Error: no enabled WorkBuddy instances found in '${settingsPath}'.`);
  process.exit(1);
}

const testProxyReachable = (proxyUrl) =>
  new Promise((resolve) => {
    if (!proxyUrl) {
      resolve({ proxy: "(direct)", ok: true, reason: "" });
      return;
    }
    let parsed;
    try {
      parsed = new URL(proxyUrl);
    } catch (err) {
      resolve({ proxy: proxyUrl, ok: false, reason: String(err) });
      return;
    }
    const port = Number(parsed.port || (parsed.protocol === "https:" ? 443 : 80));
    const socket = net.createConnection({ host: parsed.hostname, port });
    let settled = false;
    const done = (ok, reason = "") => {
      if (settled) return;
      settled = true;
      socket.destroy();
      resolve({ proxy: proxyUrl, ok, reason });
    };
    socket.setTimeout(2000);
    socket.on("connect", () => done(true));
    socket.on("timeout", () => done(false, `TCP connect to ${parsed.hostname}:${port} timed out`));
    socket.on("error", (err) => done(false, err.message));
  });

const buildIsolatedEnv = (inst) => {
  const childEnv = { ...process.env };
  delete childEnv.WORKBUDDY_USER_DATA_DIR;
  delete childEnv.WORKBUDDY_APP_PATH;
  delete childEnv.WORKBUDDY_APP_NAME;
  delete childEnv.WB_LOGIN_BASE_DIR;
  delete childEnv.WB_LOGIN_INSTANCE;
  delete childEnv.WB_LOGIN_CHECK_ONLY;
  for (const [k, v] of Object.entries(inst.envMap)) {
    childEnv[k] = v;
  }
  return childEnv;
};

const pathsExist = (inst) => {
  if (inst.cliEntryPath) {
    return (
      fs.existsSync(inst.binaryPath) &&
      fs.existsSync(inst.cliEntryPath) &&
      (!inst.homePath || fs.existsSync(inst.homePath))
    );
  }
  const binaryOk =
    inst.binaryPath.includes("/") || inst.binaryPath.includes("\\")
      ? fs.existsSync(inst.binaryPath)
      : true;
  return binaryOk && (!inst.homePath || fs.existsSync(inst.homePath));
};

const pickInstances = async () => {
  if (checkOnly && !targetInstance) return allInstances;
  if (targetInstance === "all") return allInstances;
  if (targetInstance) {
    const matches = allInstances.filter(
      (i) => i.id.toLowerCase() === targetInstance.toLowerCase() || i.displayName.toLowerCase() === targetInstance.toLowerCase(),
    );
    if (matches.length === 0) {
      console.error(
        `Error: WorkBuddy instance '${targetInstance}' not found. Available: ${allInstances.map((i) => i.id).join(", ")}`,
      );
      process.exit(1);
    }
    return matches;
  }
  console.log("=== 可用的 WorkBuddy 隔离实例 ===");
  allInstances.forEach((item, idx) => {
    console.log(
      `  [${idx + 1}] ${item.id} (${item.displayName}) | Proxy: ${item.proxy || "(direct)"} | ConfigDir: ${item.configDir || "(default)"}`,
    );
  });
  console.log("  [all] 依次登录以上全部实例");
  const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
  const choice = await new Promise((resolve) => {
    rl.question("请输入编号、实例 ID 或 all: ", (ans) => {
      rl.close();
      resolve(ans.trim());
    });
  });
  if (choice === "all") return allInstances;
  if (/^\d+$/.test(choice)) {
    const idx = Number(choice) - 1;
    if (idx >= 0 && idx < allInstances.length) return [allInstances[idx]];
  }
  const matches = allInstances.filter(
    (i) => i.id.toLowerCase() === choice.toLowerCase() || i.displayName.toLowerCase() === choice.toLowerCase(),
  );
  if (matches.length === 0) {
    console.error(`无效的选择: '${choice}'`);
    process.exit(1);
  }
  return matches;
};

const selected = await pickInstances();

if (checkOnly) {
  let hasFailure = false;
  const rows = [];
  for (const inst of selected) {
    const okPaths = pathsExist(inst);
    const proxyCheck = await testProxyReachable(inst.proxy);
    let cliVersion = "";
    if (okPaths && proxyCheck.ok) {
      const args = inst.cliEntryPath ? [inst.cliEntryPath, "--version"] : ["--version"];
      const res = spawnSync(inst.binaryPath, args, {
        env: buildIsolatedEnv(inst),
        encoding: "utf8",
      });
      if (res.status === 0) {
        cliVersion = (res.stdout || res.stderr || "").trim().split(/\r?\n/)[0] || "ok";
      } else {
        cliVersion = `ERROR: ${(res.stderr || res.error?.message || `exit ${res.status}`).trim().split(/\r?\n/)[0]}`;
        hasFailure = true;
      }
    } else {
      cliVersion = !okPaths ? "MISSING_PATH" : `PROXY_DOWN: ${proxyCheck.reason}`;
      hasFailure = true;
    }
    rows.push({
      InstanceId: inst.id,
      DisplayName: inst.displayName,
      Proxy: proxyCheck.proxy,
      ProxyOK: proxyCheck.ok,
      CliVersion: cliVersion,
      ConfigDir: inst.configDir || "(default)",
    });
  }
  console.table(rows);
  process.exit(hasFailure ? 1 : 0);
}

for (const inst of selected) {
  if (!pathsExist(inst)) {
    console.error(`Error: missing path(s) for ${inst.id} (binaryPath='${inst.binaryPath}', cliEntryPath='${inst.cliEntryPath}', homePath='${inst.homePath}').`);
    process.exit(1);
  }
  const proxyCheck = await testProxyReachable(inst.proxy);
  if (!proxyCheck.ok) {
    console.error(`实例 ${inst.id} 的代理出口 ${proxyCheck.proxy} 不可达 (${proxyCheck.reason})。请先开启对应代理端口，避免走错出口。`);
    process.exit(1);
  }
  console.log("");
  console.log("==================================================");
  console.log(`实例: ${inst.displayName} (${inst.id})`);
  console.log(`隔离目录 (CODEBUDDY_CONFIG_DIR): ${inst.configDir || "(default)"}`);
  console.log(`专属代理出口: ${proxyCheck.proxy}`);
  console.log("操作说明: 进入官方 CLI 后执行 /login 完成登录，完成后输入 /exit 退出；本窗口已绑定对应隔离配置目录与代理出口。");
  console.log("==================================================");
  const args = inst.cliEntryPath ? [inst.cliEntryPath] : [];
  const res = spawnSync(inst.binaryPath, args, {
    env: buildIsolatedEnv(inst),
    stdio: "inherit",
  });
  if (res.error) {
    console.error(`启动 CLI 失败: ${res.error.message}`);
    process.exit(1);
  }
  if (typeof res.status === "number" && res.status !== 0) {
    process.exit(res.status);
  }
}
EOF
