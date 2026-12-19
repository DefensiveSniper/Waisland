#!/usr/bin/env bash
# WAI 移动端（iPhone + Apple Watch）免费 7 天签名一键 / 自动无线续签脚本。
# 用法:
#   ./renew-signing.sh                      # 立即重签并无线安装到 iPhone 与 Apple Watch
#   ./renew-signing.sh --auto               # 定时模式：仅在任一设备剩余有效期 <= 2 天时重签安装
#   ./renew-signing.sh --force              # 强制清理全部缓存描述文件并重签安装
#   ./renew-signing.sh --status             # 查看描述文件、设备上次安装到期时间与定时任务状态
#   ./renew-signing.sh --install-schedule   # 安装 launchd 后台定时检查（每 6 小时检查一次）
#   ./renew-signing.sh --uninstall-schedule # 卸载 launchd 定时任务
# 附加选项:
#   --iphone-only | --watch-only | --build-only
#   --config Release|Debug                  # 默认 Release
# 环境变量覆盖:
#   WAI_IPHONE_DEVICE / WAI_WATCH_DEVICE    # 多设备时指定名称、UDID 或 CoreDevice ID
#   WAI_RENEW_BEFORE_DAYS                   # 自动续签提前天数，默认 2
#   WAI_NO_NOTIFY=1                         # 关闭 macOS 系统通知

set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PATH="${SCRIPT_DIR}/$(basename "${BASH_SOURCE[0]}")"
PROJECT_FILE="${SCRIPT_DIR}/WaiMobile.xcodeproj"
PROJECT_YML="${SCRIPT_DIR}/project.yml"
DERIVED_DATA="${SCRIPT_DIR}/build/renew"
PROFILE_DIR="${HOME}/Library/Developer/Xcode/UserData/Provisioning Profiles"

LOG_DIR="${HOME}/Library/Logs/WaiMobile"
LOG_FILE="${LOG_DIR}/renew.log"
BUILD_LOG="${LOG_DIR}/last-build.log"
STATE_FILE="${LOG_DIR}/renew-state.json"

LABEL="com.waisland.mobile.renew-signing"
PLIST_PATH="${HOME}/Library/LaunchAgents/${LABEL}.plist"
LOCK_DIR="/tmp/.wai-mobile-renew.lock"

RENEW_BEFORE_DAYS="${WAI_RENEW_BEFORE_DAYS:-2}"
CONFIG="Release"
MODE="manual"
FORCE_PROFILES=false
DO_IPHONE=true
DO_WATCH=true
BUILD_ONLY=false

usage() {
  sed -n '2,16p' "$SCRIPT_PATH" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --auto)               MODE="auto" ;;
    --force)              MODE="manual"; FORCE_PROFILES=true ;;
    --status)             MODE="status" ;;
    --install-schedule)   MODE="install-schedule" ;;
    --uninstall-schedule) MODE="uninstall-schedule" ;;
    --iphone-only)        DO_IPHONE=true; DO_WATCH=false ;;
    --watch-only)         DO_IPHONE=false; DO_WATCH=true ;;
    --build-only)         BUILD_ONLY=true ;;
    --config)
      shift
      [[ $# -gt 0 ]] || { echo "缺少 --config 参数值" >&2; exit 1; }
      CONFIG="$1"
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "未知参数: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

mkdir -p "$LOG_DIR"

trim_log() {
  local f="$1"
  if [[ -f "$f" ]] && [[ $(wc -c < "$f") -gt 1048576 ]]; then
    tail -n 500 "$f" > "${f}.tmp" && mv "${f}.tmp" "$f"
  fi
}

log() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  echo "$msg"
  echo "$msg" >> "$LOG_FILE"
}

notify() {
  [[ "${WAI_NO_NOTIFY:-0}" == "1" ]] && return 0
  local title="$1"
  local body="$2"
  /usr/bin/osascript - "$title" "$body" >/dev/null 2>&1 <<'APPLESCRIPT' || true
on run argv
  display notification (item 2 of argv) with title (item 1 of argv)
end run
APPLESCRIPT
}

# ─────────────────────────────────────────────────────
# 配置读取与 Python 工具函数
# ─────────────────────────────────────────────────────

load_signing_config() {
  /usr/bin/python3 - "$SCRIPT_DIR" <<'PY'
import os, re, shlex, sys

root = sys.argv[1]
vals = {}
for name in ("Signing.xcconfig", "LocalSigning.xcconfig"):
    path = os.path.join(root, name)
    if not os.path.isfile(path):
        continue
    with open(path, encoding="utf-8") as fh:
        for raw in fh:
            line = raw.split("//", 1)[0].strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            vals[k.strip()] = v.strip()

def resolve(key, seen=None):
    seen = seen or set()
    if key in seen:
        return ""
    seen.add(key)
    val = vals.get(key, "")
    return re.sub(r"\$\(([^)]+)\)", lambda m: resolve(m.group(1), set(seen)), val)

keys = (
    "WAI_DEVELOPMENT_TEAM",
    "WAI_APP_BUNDLE_ID",
    "WAI_ACTIVITY_WIDGET_BUNDLE_ID",
    "WAI_WATCH_APP_BUNDLE_ID",
    "WAI_WATCH_WIDGETS_BUNDLE_ID",
)
for k in keys:
    print(f"{k}={shlex.quote(resolve(k))}")
PY
}

# 枚举已配对的物理 iPhone 与 Apple Watch，按环境变量覆盖或最近连接排序。
discover_devices() {
  local tmp_json rc=0
  tmp_json="$(mktemp "${TMPDIR:-/tmp}/wai-devicectl.XXXXXX.json")"
  if ! xcrun devicectl list devices --json-output "$tmp_json" >/dev/null 2>&1; then
    rm -f "$tmp_json"
    echo "{}"
    return 0
  fi
  /usr/bin/python3 - "$tmp_json" "${WAI_IPHONE_DEVICE:-}" "${WAI_WATCH_DEVICE:-}" <<'PY' || rc=$?
import json, re, sys

with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)

iphone_pref = sys.argv[2]
watch_pref = sys.argv[3]

def norm(s):
    return re.sub(r"\s+", " ", (s or "").replace("\u00a0", " ")).strip().lower()

def pick(items, pref):
    if not items:
        return None
    if pref:
        p = norm(pref)
        for it in items:
            if p in (norm(it["id"]), norm(it["udid"]), norm(it["name"])):
                return it
        return None
    items.sort(key=lambda x: (x["connected"], x["lastSeen"]), reverse=True)
    return items[0]

iphones, watches = [], []
for dev in data.get("result", {}).get("devices", []):
    props = dev.get("properties", {})
    hw = props.get("hardware", dev.get("hardwareProperties", {}))
    conn = props.get("connection", dev.get("connectionProperties", {}))
    state = props.get("state", dev.get("deviceProperties", {}))
    sw = props.get("software", {})

    fidelity = hw.get("fidelity") or hw.get("reality")
    if fidelity != "physical":
        continue
    if conn.get("pairingState") != "paired":
        continue

    platform = hw.get("osPlatform") or hw.get("platform") or ""
    family = hw.get("productFamily") or hw.get("deviceType") or ""
    os_ver = sw.get("osVersionNumber", {})
    os_str = os_ver.get("stringValue", "") if isinstance(os_ver, dict) else str(os_ver)
    last_seen = conn.get("lastConnectionDate", 0)
    if not isinstance(last_seen, (int, float)):
        last_seen = 0

    entry = {
        "id": dev.get("identifier", ""),
        "udid": hw.get("udid", ""),
        "name": state.get("name", ""),
        "model": hw.get("marketingName", ""),
        "osVersion": os_str,
        "connected": 1 if conn.get("state") == "connected" else 0,
        "lastSeen": last_seen,
    }
    if platform == "iOS" and family == "iPhone":
        iphones.append(entry)
    elif platform == "watchOS" and family == "appleWatch":
        watches.append(entry)

print(json.dumps({"iphone": pick(iphones, iphone_pref), "watch": pick(watches, watch_pref)}))
PY
  rm -f "$tmp_json"
  return "$rc"
}

# 读取已构建应用包内嵌的 4 份描述文件，按 iPhone 与 Watch 汇总最早过期时间。
inspect_built_bundle() {
  local ios_app="$1"
  /usr/bin/python3 - "$ios_app" \
    "$WAI_APP_BUNDLE_ID" "$WAI_ACTIVITY_WIDGET_BUNDLE_ID" \
    "$WAI_WATCH_APP_BUNDLE_ID" "$WAI_WATCH_WIDGETS_BUNDLE_ID" <<'PY'
import datetime, json, os, plistlib, subprocess, sys

ios_app, b_app, b_act, b_watch, b_ww = sys.argv[1:6]
items = {
    "app": (os.path.join(ios_app, "embedded.mobileprovision"), b_app),
    "activityWidget": (os.path.join(ios_app, "PlugIns/WaiActivityWidget.appex/embedded.mobileprovision"), b_act),
    "watch": (os.path.join(ios_app, "Watch/WaiWatch.app/embedded.mobileprovision"), b_watch),
    "watchWidgets": (os.path.join(ios_app, "Watch/WaiWatch.app/PlugIns/WaiWatchWidgets.appex/embedded.mobileprovision"), b_ww),
}

def to_epoch(dt):
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return int(dt.timestamp())

res = {"valid": True, "profiles": {}}
for key, (path, expected_bid) in items.items():
    if not os.path.isfile(path):
        res["valid"] = False
        continue
    try:
        raw = subprocess.check_output(["/usr/bin/security", "cms", "-D", "-i", path], stderr=subprocess.DEVNULL)
        doc = plistlib.loads(raw)
        app_id = doc.get("Entitlements", {}).get("application-identifier", "")
        if not app_id.endswith("." + expected_bid):
            res["valid"] = False
        res["profiles"][key] = {
            "appId": app_id,
            "createdAt": to_epoch(doc["CreationDate"]),
            "expiresAt": to_epoch(doc["ExpirationDate"]),
        }
    except Exception:
        res["valid"] = False

if res["valid"]:
    res["iphoneExpiresAt"] = min(res["profiles"]["app"]["expiresAt"], res["profiles"]["activityWidget"]["expiresAt"])
    res["watchExpiresAt"] = min(res["profiles"]["watch"]["expiresAt"], res["profiles"]["watchWidgets"]["expiresAt"])
    res["minCreatedAt"] = min(p["createdAt"] for p in res["profiles"].values())
    res["minExpiresAt"] = min(p["expiresAt"] for p in res["profiles"].values())
print(json.dumps(res))
PY
}

# 更新状态文件中单个设备的最新成功安装记录。
record_install_state() {
  local target="$1" dev_id="$2" dev_name="$3" bundle_id="$4" expires_at="$5"
  /usr/bin/python3 - "$STATE_FILE" "$target" "$dev_id" "$dev_name" "$bundle_id" "$expires_at" <<'PY'
import json, os, sys, time

path, target, dev_id, dev_name, bundle_id, expires_at = sys.argv[1:7]
data = {}
if os.path.isfile(path):
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception:
        data = {}

data[target] = {
    "deviceId": dev_id,
    "deviceName": dev_name,
    "bundleId": bundle_id,
    "installedAt": int(time.time()),
    "profileExpiresAt": int(expires_at),
}
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as fh:
    json.dump(data, fh, ensure_ascii=False, indent=2)
os.replace(tmp, path)
PY
}

# 告警节流：同一类失败通知每 12 小时最多弹一次，避免 launchd 周期刷屏。
should_send_alert() {
  local alert_key="$1"
  /usr/bin/python3 - "$STATE_FILE" "$alert_key" <<'PY'
import json, os, sys, time

path, key = sys.argv[1:3]
now = int(time.time())
data = {}
if os.path.isfile(path):
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception:
        data = {}

alerts = data.setdefault("lastAlertAt", {})
if now - int(alerts.get(key, 0)) < 43200:
    sys.exit(1)

alerts[key] = now
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as fh:
    json.dump(data, fh, ensure_ascii=False, indent=2)
os.replace(tmp, path)
sys.exit(0)
PY
}

# 判断自动模式下哪些设备剩余有效期低于阈值。
check_auto_renewal_needed() {
  /usr/bin/python3 - "$STATE_FILE" "$DO_IPHONE" "$DO_WATCH" "$RENEW_BEFORE_DAYS" <<'PY'
import json, os, sys, time

state_path, do_iphone, do_watch, days_str = sys.argv[1:5]
threshold = int(float(days_str) * 86400)
now = int(time.time())

state = {}
if os.path.isfile(state_path):
    try:
        with open(state_path, encoding="utf-8") as fh:
            state = json.load(fh)
    except Exception:
        pass

min_rem = 999999999

def check(key, enabled):
    global min_rem
    if enabled != "true":
        return False
    exp = (state.get(key) or {}).get("profileExpiresAt")
    if not exp:
        min_rem = 0
        return True
    rem = int(exp) - now
    if rem < min_rem:
        min_rem = rem
    return rem <= threshold

need_i = check("iphone", do_iphone)
need_w = check("watch", do_watch)
print(f"NEED_IPHONE={'true' if need_i else 'false'}")
print(f"NEED_WATCH={'true' if need_w else 'false'}")
print(f"MIN_DEVICE_REM={min_rem}")
PY
}

# 判断已有构建产物是否在 24 小时内签发且剩余有效期充足。
can_reuse_bundle() {
  /usr/bin/python3 - "$1" "$RENEW_BEFORE_DAYS" <<'PY'
import json, sys, time

info = json.loads(sys.argv[1])
threshold = int(float(sys.argv[2]) * 86400)
now = int(time.time())
if not info.get("valid"):
    print("false")
    sys.exit(0)

age = now - int(info["minCreatedAt"])
rem = int(info["minExpiresAt"]) - now
print("true" if (age < 86400 and rem > threshold + 86400) else "false")
PY
}

# 提取构建产物校验结果与 iPhone/Watch 描述文件到期时间戳。
extract_bundle_expiry() {
  /usr/bin/python3 - "$1" <<'PY'
import json, sys
info = json.loads(sys.argv[1])
if not info.get("valid"):
    print("BUNDLE_VALID=false")
    sys.exit(0)
print("BUNDLE_VALID=true")
print(f"IPHONE_EXP={int(info['iphoneExpiresAt'])}")
print(f"WATCH_EXP={int(info['watchExpiresAt'])}")
PY
}

# 从设备发现 JSON 提取 iPhone 与 Watch 的 ID 和名称为 shell 变量。
extract_device_vars() {
  /usr/bin/python3 - "$1" <<'PY'
import json, shlex, sys
devs = json.loads(sys.argv[1])
for key, prefix in (("iphone", "IPHONE"), ("watch", "WATCH")):
    d = devs.get(key) or {}
    print(f"{prefix}_ID={shlex.quote(d.get('id', ''))}")
    print(f"{prefix}_NAME={shlex.quote(d.get('name', ''))}")
PY
}

format_epoch() {
  /usr/bin/python3 - "$1" <<'PY'
import datetime, sys, time

ts = int(sys.argv[1])
dt = datetime.datetime.fromtimestamp(ts).astimezone()
rem = ts - int(time.time())
if rem <= 0:
    rem_str = "已过期"
else:
    days, rest = divmod(rem, 86400)
    hours = rest // 3600
    rem_str = f"剩余 {days} 天 {hours} 小时"
print(f"{dt.strftime('%Y-%m-%d %H:%M')} ({rem_str})")
PY
}

# ─────────────────────────────────────────────────────
# 定时任务管理
# ─────────────────────────────────────────────────────

install_schedule() {
  mkdir -p "${HOME}/Library/LaunchAgents"
  cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${SCRIPT_PATH}</string>
    <string>--auto</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>StartInterval</key>
  <integer>21600</integer>
  <key>ProcessType</key>
  <string>Background</string>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/launchd.log</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/launchd.log</string>
</dict>
</plist>
EOF
  launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"
  echo "已安装并启用 launchd 定时检查（每 6 小时及登录时触发 --auto）:"
  echo "  Plist: ${PLIST_PATH}"
  echo "  日志:  ${LOG_FILE}"
}

uninstall_schedule() {
  if launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null; then
    echo "已停止运行中的 launchd 任务"
  fi
  if [[ -f "$PLIST_PATH" ]]; then
    rm -f "$PLIST_PATH"
    echo "已删除 ${PLIST_PATH}"
  else
    echo "未安装定时任务"
  fi
}

show_status() {
  eval "$(load_signing_config)"
  echo "=== 签名配置 ==="
  echo "Team:          ${WAI_DEVELOPMENT_TEAM:-<未配置>}"
  echo "iPhone App:    ${WAI_APP_BUNDLE_ID}"
  echo "Activity Ext:  ${WAI_ACTIVITY_WIDGET_BUNDLE_ID}"
  echo "Watch App:     ${WAI_WATCH_APP_BUNDLE_ID}"
  echo "Watch Widgets: ${WAI_WATCH_WIDGETS_BUNDLE_ID}"

  echo ""
  echo "=== 本地缓存描述文件 ==="
  /usr/bin/python3 - "$PROFILE_DIR" \
    "$WAI_APP_BUNDLE_ID" "$WAI_ACTIVITY_WIDGET_BUNDLE_ID" \
    "$WAI_WATCH_APP_BUNDLE_ID" "$WAI_WATCH_WIDGETS_BUNDLE_ID" <<'PY'
import datetime, glob, os, plistlib, subprocess, sys, time

pdir = sys.argv[1]
bids = sys.argv[2:6]
found = {}
for path in glob.glob(os.path.join(pdir, "*.mobileprovision")):
    try:
        raw = subprocess.check_output(["/usr/bin/security", "cms", "-D", "-i", path], stderr=subprocess.DEVNULL)
        doc = plistlib.loads(raw)
        app_id = doc.get("Entitlements", {}).get("application-identifier", "")
        exp = doc["ExpirationDate"]
        if exp.tzinfo is None:
            exp = exp.replace(tzinfo=datetime.timezone.utc)
        ts = int(exp.timestamp())
        for b in bids:
            if app_id.endswith("." + b):
                if b not in found or ts > found[b]:
                    found[b] = ts
    except Exception:
        pass

now = int(time.time())
for b in bids:
    ts = found.get(b)
    if ts is None:
        print(f"  {b}: 未缓存")
    else:
        dt = datetime.datetime.fromtimestamp(ts).astimezone().strftime("%Y-%m-%d %H:%M")
        rem = ts - now
        status = "已过期" if rem <= 0 else f"剩余 {rem // 86400} 天 {(rem % 86400) // 3600} 小时"
        print(f"  {b}: 到期 {dt} ({status})")
PY

  echo ""
  echo "=== 设备与上次安装记录 ==="
  local devices_json
  devices_json="$(discover_devices)"
  /usr/bin/python3 - "$devices_json" "$STATE_FILE" <<'PY'
import datetime, json, os, sys, time

devs = json.loads(sys.argv[1])
state = {}
if os.path.isfile(sys.argv[2]):
    try:
        with open(sys.argv[2], encoding="utf-8") as fh:
            state = json.load(fh)
    except Exception:
        pass

now = int(time.time())
for key, label in (("iphone", "iPhone"), ("watch", "Apple Watch")):
    d = devs.get(key)
    st = state.get(key)
    dev_desc = f"{d['name']} ({d['model']}, {d['osVersion']}, UDID {d['udid']})" if d else "未发现已配对真机"
    print(f"  {label}: {dev_desc}")
    if st and st.get("profileExpiresAt"):
        ts = int(st["profileExpiresAt"])
        dt = datetime.datetime.fromtimestamp(ts).astimezone().strftime("%Y-%m-%d %H:%M")
        rem = ts - now
        rem_str = "已过期" if rem <= 0 else f"剩余 {rem // 86400} 天 {(rem % 86400) // 3600} 小时"
        print(f"    上次成功安装到期: {dt} ({rem_str})")
    else:
        print("    上次成功安装到期: 无记录")
PY

  echo ""
  echo "=== 定时任务 (launchd) ==="
  echo "  Plist: $([[ -f "$PLIST_PATH" ]] && echo "$PLIST_PATH" || echo "未安装")"
  if launchctl print "gui/$(id -u)/${LABEL}" >/dev/null 2>&1; then
    echo "  状态:  已加载"
    launchctl print "gui/$(id -u)/${LABEL}" 2>/dev/null \
      | grep -E $'^\t(state|last exit code|runs) =' | sed 's/^/  /' || true
  else
    echo "  状态:  未加载"
  fi

  if [[ -f "$LOG_FILE" ]]; then
    echo ""
    echo "=== 最近日志（末 20 行） ==="
    tail -n 20 "$LOG_FILE"
  fi
}

case "$MODE" in
  install-schedule)   install_schedule; exit 0 ;;
  uninstall-schedule) uninstall_schedule; exit 0 ;;
  status)             show_status; exit 0 ;;
esac

# ─────────────────────────────────────────────────────
# 并发锁（超过 30 分钟视为陈旧锁自动清理）
# ─────────────────────────────────────────────────────

if [[ -d "$LOCK_DIR" ]] && [[ -n "$(find "$LOCK_DIR" -maxdepth 0 -mmin +30 2>/dev/null)" ]]; then
  rmdir "$LOCK_DIR" 2>/dev/null || true
fi
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  log "已有另一个续签进程在运行，跳过本次"
  exit 0
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT

trim_log "$LOG_FILE"
trim_log "${LOG_DIR}/launchd.log"

eval "$(load_signing_config)"

if [[ -z "${WAI_DEVELOPMENT_TEAM:-}" || "${WAI_DEVELOPMENT_TEAM}" == "YOUR_TEAM_ID" ]]; then
  log "错误：未配置 WAI_DEVELOPMENT_TEAM，请先在 app-ios/LocalSigning.xcconfig 填写个人 Team ID 与 Bundle ID"
  exit 1
fi

# ─────────────────────────────────────────────────────
# 自动模式门控：判断哪些设备需要续签
# ─────────────────────────────────────────────────────

NEED_IPHONE=false
NEED_WATCH=false
MIN_DEVICE_REM=999999999

if [[ "$MODE" == "auto" ]]; then
  eval "$(check_auto_renewal_needed)"
  if [[ "$NEED_IPHONE" == "false" && "$NEED_WATCH" == "false" ]]; then
    if [[ -t 1 ]]; then
      log "所有目标设备剩余有效期均大于 ${RENEW_BEFORE_DAYS} 天，跳过本次续签"
    fi
    exit 0
  fi
  log "自动续签触发（需要更新: iPhone=${NEED_IPHONE}, Watch=${NEED_WATCH}）"
else
  NEED_IPHONE="$DO_IPHONE"
  NEED_WATCH="$DO_WATCH"
  log "开始手动续签（配置: ${CONFIG}, iPhone=${NEED_IPHONE}, Watch=${NEED_WATCH}）"
fi

# 自动模式复用 24 小时内新鲜产物，避免一台设备离线时反复重编。
IOS_APP="${DERIVED_DATA}/Build/Products/${CONFIG}-iphoneos/WaiMobile.app"
WATCH_APP="${IOS_APP}/Watch/WaiWatch.app"
NEED_BUILD=true

if [[ "$MODE" == "auto" && "$FORCE_PROFILES" == "false" && -d "$IOS_APP" && -d "$WATCH_APP" ]]; then
  BUNDLE_JSON="$(inspect_built_bundle "$IOS_APP")"
  CAN_REUSE="$(can_reuse_bundle "$BUNDLE_JSON")"
  if [[ "$CAN_REUSE" == "true" ]]; then
    NEED_BUILD=false
    log "复用 24 小时内新鲜构建产物（无需重复编译）"
  fi
fi

# ─────────────────────────────────────────────────────
# 清理陈旧描述文件并执行 xcodebuild 重签
# ─────────────────────────────────────────────────────

if [[ "$NEED_BUILD" == "true" ]]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -q "0 valid identities found"; then
    log "错误：钥匙串中未检测到有效的 Apple Development 签名证书"
    exit 1
  fi

  # 自动/手动仅清理超过 1 天或已过期的缓存描述文件，避免删掉分钟级新签发文件引发构建竞态
  MAX_PROFILE_AGE_SEC=86400
  [[ "$FORCE_PROFILES" == "true" ]] && MAX_PROFILE_AGE_SEC=0

  /usr/bin/python3 - "$PROFILE_DIR" "$MAX_PROFILE_AGE_SEC" \
    "$WAI_APP_BUNDLE_ID" "$WAI_ACTIVITY_WIDGET_BUNDLE_ID" \
    "$WAI_WATCH_APP_BUNDLE_ID" "$WAI_WATCH_WIDGETS_BUNDLE_ID" <<'PY'
import datetime, glob, os, plistlib, subprocess, sys, time

pdir = sys.argv[1]
max_age = int(sys.argv[2])
bids = sys.argv[3:7]
now = int(time.time())

for path in glob.glob(os.path.join(pdir, "*.mobileprovision")):
    try:
        raw = subprocess.check_output(["/usr/bin/security", "cms", "-D", "-i", path], stderr=subprocess.DEVNULL)
        doc = plistlib.loads(raw)
        app_id = doc.get("Entitlements", {}).get("application-identifier", "")
        if not any(app_id.endswith("." + b) for b in bids):
            continue
        created = doc["CreationDate"]
        expires = doc["ExpirationDate"]
        if created.tzinfo is None:
            created = created.replace(tzinfo=datetime.timezone.utc)
        if expires.tzinfo is None:
            expires = expires.replace(tzinfo=datetime.timezone.utc)
        age = now - int(created.timestamp())
        rem = int(expires.timestamp()) - now
        if max_age == 0 or age >= max_age or rem <= 86400:
            os.remove(path)
            print(f"已清理旧描述文件: {os.path.basename(path)} ({app_id})")
    except Exception:
        pass
PY

  if [[ ! -d "$PROJECT_FILE" || "$PROJECT_YML" -nt "${PROJECT_FILE}/project.pbxproj" ]]; then
    if ! command -v xcodegen >/dev/null 2>&1; then
      log "错误：缺少 WaiMobile.xcodeproj 且未安装 xcodegen"
      exit 1
    fi
    log "生成 WaiMobile.xcodeproj..."
    (cd "$SCRIPT_DIR" && xcodegen generate) >> "$LOG_FILE" 2>&1
  fi

  log "开始编译并刷新描述文件（xcodebuild ${CONFIG}）..."
  set +e
  xcodebuild \
    -project "$PROJECT_FILE" \
    -scheme WaiMobile \
    -configuration "$CONFIG" \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$DERIVED_DATA" \
    -allowProvisioningUpdates \
    -allowProvisioningDeviceRegistration \
    build > "$BUILD_LOG" 2>&1
  BUILD_RC=$?
  set -e

  if [[ "$BUILD_RC" -ne 0 || ! -d "$IOS_APP" || ! -d "$WATCH_APP" ]]; then
    log "构建失败（退出码 ${BUILD_RC}），详情见 ${BUILD_LOG}"
    tail -n 25 "$BUILD_LOG" | sed 's/^/  /'
    if grep -Eqi "No Accounts|not signed in|reauthenticate|requires you to sign in" "$BUILD_LOG"; then
      log "检测到 Xcode Apple ID 会话失效，请在 Xcode -> Settings -> Accounts 重新登录"
      if [[ "$MODE" == "auto" ]] && should_send_alert "auth"; then
        notify "WAI 移动端续签失败" "Xcode Apple ID 会话已失效，请打开 Xcode Settings -> Accounts 重新登录。"
      fi
    elif [[ "$MODE" == "auto" && "$MIN_DEVICE_REM" -le 86400 ]] && should_send_alert "build"; then
      notify "WAI 移动端续签构建失败" "签名即将到期且自动编译失败，请查看 ${BUILD_LOG}"
    fi
    exit 1
  fi
  log "编译与签名成功"
fi

BUNDLE_JSON="$(inspect_built_bundle "$IOS_APP")"
eval "$(extract_bundle_expiry "$BUNDLE_JSON")"

if [[ "$BUNDLE_VALID" != "true" ]]; then
  log "错误：产物缺少或损坏内嵌描述文件，请检查 ${BUILD_LOG}"
  exit 1
fi

log "新签名到期时间: iPhone=$(format_epoch "$IPHONE_EXP"), Watch=$(format_epoch "$WATCH_EXP")"

if [[ "$BUILD_ONLY" == "true" ]]; then
  log "已指定 --build-only，跳过无线安装"
  exit 0
fi

# ─────────────────────────────────────────────────────
# 无线覆盖安装到 iPhone 与 Apple Watch（Watch 需单独安装才会刷新）
# ─────────────────────────────────────────────────────

DEVICES_JSON="$(discover_devices)"
eval "$(extract_device_vars "$DEVICES_JSON")"

INSTALLED_LIST=()
FAILED_LIST=()

install_target() {
  local kind="$1" dev_id="$2" dev_name="$3" app_path="$4" bundle_id="$5" exp_ts="$6"
  if [[ -z "$dev_id" ]]; then
    log "跳过 ${kind}：未发现已配对真机"
    FAILED_LIST+=("${kind}(未发现)")
    return 1
  fi
  log "正在无线安装 ${kind} 到 ${dev_name}..."
  local out
  if out="$(xcrun devicectl device install app --device "$dev_id" "$app_path" 2>&1)"; then
    record_install_state "$kind" "$dev_id" "$dev_name" "$bundle_id" "$exp_ts"
    log "${kind} 安装成功（到期: $(format_epoch "$exp_ts")）"
    INSTALLED_LIST+=("$kind")
    return 0
  else
    log "${kind} 安装失败（设备可能未解锁或不在同一局域网）: $(echo "$out" | tail -n 3 | tr '\n' ' ')"
    FAILED_LIST+=("${kind}(离线/失败)")
    return 1
  fi
}

if [[ "$NEED_IPHONE" == "true" ]]; then
  install_target "iphone" "$IPHONE_ID" "$IPHONE_NAME" "$IOS_APP" "$WAI_APP_BUNDLE_ID" "$IPHONE_EXP" || true
fi

if [[ "$NEED_WATCH" == "true" ]]; then
  install_target "watch" "$WATCH_ID" "$WATCH_NAME" "$WATCH_APP" "$WAI_WATCH_APP_BUNDLE_ID" "$WATCH_EXP" || true
fi

if [[ "$MODE" == "auto" ]]; then
  if [[ ${#INSTALLED_LIST[@]} -gt 0 ]]; then
    local_exp="$(format_epoch "$WATCH_EXP")"
    [[ "$NEED_WATCH" == "false" ]] && local_exp="$(format_epoch "$IPHONE_EXP")"
    msg="已完成: ${INSTALLED_LIST[*]}，到期 ${local_exp}"
    if [[ ${#FAILED_LIST[@]} -gt 0 ]]; then
      msg="${msg}；待重试: ${FAILED_LIST[*]}"
    fi
    notify "WAI 移动端签名已续签" "$msg"
  elif [[ ${#FAILED_LIST[@]} -gt 0 && "$MIN_DEVICE_REM" -le 86400 ]] && should_send_alert "expiring"; then
    notify "WAI 移动端签名即将过期" "未能连上 ${FAILED_LIST[*]}，请保持设备解锁并与 Mac 处于同一 Wi-Fi。"
  fi
fi

if [[ ${#FAILED_LIST[@]} -gt 0 ]]; then
  log "存在未完成设备: ${FAILED_LIST[*]}"
  exit 1
fi

log "续签完成！"
