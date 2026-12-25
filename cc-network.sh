#!/bin/bash
# cc-network.sh
# 三路出口一致性与线路质量检测。默认只检测并记录 cc 自身数据。
# 时区、DNS、PAC、系统区域及其他应用配置不会随检测改变。
#
# 用法：
#   bash cc-network.sh                       # 仅检测
#   bash cc-network.sh --check               # 仅检测（App 后台使用）
#   bash cc-network.sh --once                # 仅检测，兼容旧调用
#   bash cc-network.sh --dry-run             # 显示时区建议，不修改
#   bash cc-network.sh --apply-timezone      # 明确确认后，修改本次时区
#   bash cc-network.sh --apply-timezone --yes # 明确同意本次修改，跳过文字确认

set -uo pipefail

# 数据目录：默认放用户的 Application Support，可用环境变量 CC_DATA_DIR 覆盖。
# 这样 App 自包含、可打包分发，不依赖任何硬编码用户路径。
DATA_DIR="${CC_DATA_DIR:-$HOME/Library/Application Support/cc}"
mkdir -p "$DATA_DIR" 2>/dev/null || true
LOG="$DATA_DIR/cc-network.log"
# 日志轮转：超过 5MB 就只留最后 2000 行。它会被“出口稳定性”逐行扫，不能让它无限长。
if [[ -f "$LOG" ]] && [[ $(stat -f %z "$LOG" 2>/dev/null || echo 0) -gt 5242880 ]]; then
  tail -2000 "$LOG" >"$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
fi
STATE="$DATA_DIR/last_state"          # 最近一次确认的“出口IP|是否一致”，兼容旧版
STATUS="$DATA_DIR/status"             # 给菜单栏 App 读取的快照（key=value）
PROBE_STATE="$DATA_DIR/probe_state"   # 网络波动计数和待确认候选
HISTORY="$DATA_DIR/network_history"    # 最近 24 小时分路成功状态与耗时
LOCK_DIR="$DATA_DIR/scan.lock"        # mkdir 原子锁，避免多个检测任务并发写状态
PROBE_DIR=""                         # EXIT 清理时函数局部变量可能已失效，保留本轮私有目录
CONFIRM_REQUIRED=2
LOCK_TTL=300
HISTORY_WINDOW=86400
UNSUPPORTED_COUNTRIES="CN HK MO RU IR KP CU SY BY VE"

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cc-consent.sh"
source "$(dirname "${BASH_SOURCE[0]}")/cc-ip.sh"
MODE="check"; REPAIR_CONFIRMED=0; WAIT_FOR_LOCK=0
for arg in "$@"; do
  case "$arg" in
    --check|--once|--force) MODE="check" ;;
    --dry-run) MODE="dryrun" ;;
    --wait-lock) WAIT_FOR_LOCK=1 ;;
    --apply-timezone) MODE="apply" ;;
    --yes) REPAIR_CONFIRMED=1 ;;
    *) echo "未知参数：$arg" >&2; exit 2 ;;
  esac
done

log() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  echo "$msg"
  echo "$msg" >>"$LOG" 2>/dev/null || true
}

# 弹 macOS 桌面通知。root 守护进程需注入到登录用户的图形会话。
notify() {
  local title="$1" msg="$2"
  if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    local u uid
    u=$(stat -f%Su /dev/console 2>/dev/null)
    uid=$(id -u "$u" 2>/dev/null)
    [[ -n "$uid" ]] && launchctl asuser "$uid" sudo -u "$u" \
      osascript -e "display notification \"$msg\" with title \"$title\"" >/dev/null 2>&1
  else
    osascript -e "display notification \"$msg\" with title \"$title\"" >/dev/null 2>&1
  fi
}

is_ip() { canonical_ip "$1" >/dev/null; }
in_list() { case " $2 " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# 状态快照必须先完整写到同目录临时文件，再原子替换；菜单栏不会读到半截内容。
write_status() {
  local consistent="$1" cn="$2" intl="$3" gfw="$4" google="$5" gfwtz="$6"
  local network="$7" failures="$8" confirmations="$9" detail="${10}" last_success="${11}"
  local tmp="${STATUS}.tmp.$$" current_tz timezone_synced="?"
  current_tz=$(current_timezone)
  if [[ "$gfwtz" == */* ]]; then
    [[ "$current_tz" == "$gfwtz" ]] && timezone_synced=1 || timezone_synced=0
  fi
  {
    echo "probe_epoch=$(date +%s)"
    echo "scan_id=${CC_SCAN_ID:-}"
    echo "timezone_allowed=${TIMEZONE_ALLOWED:-0}"
    echo "time=$(date '+%Y-%m-%d %H:%M:%S')"
    echo "consistent=$consistent"
    echo "ipv4_state=$(family_state 4)"
    echo "ipv6_state=$(family_state 6)"
    echo "cn_error=${CN_ERROR:-}"
    echo "intl_error=${INTL_ERROR:-}"
    echo "gfw_error=${GFW_ERROR:-}"
    echo "probe_complete=$([[ -n "$cn" && "$cn" != "?" && -n "$intl" && "$intl" != "?" && -n "$gfw" && "$gfw" != "?" ]] && echo 1 || echo 0)"
    echo "last_confirmed_ip=${STABLE_IP:-?}"
    echo "gfw4=${STABLE_ADDR[4]}"
    echo "gfw6=${STABLE_ADDR[6]}"
    echo "cn=$cn"
    echo "intl=$intl"
    echo "gfw=$gfw"
    printf 'cn_city=%s\ngfw_city=%s\n' "${CN_CITY:-}" "${GFW_CITY:-}"
    echo "google=$google"
    echo "google_error=${GOOGLE_ERROR:-}"
    echo "ai=$ai"
    echo "ai_ip=$AI_IP"
    echo "ai_country=$AI_COUNTRY"
    echo "ai_error=$AI_ERROR"
    echo "gfwtz=$gfwtz"
    echo "region_state=${REGION_STATE:-unknown}"
    echo "region_last_success=${REGION_LAST_SUCCESS:-}"
    echo "tz=$current_tz"
    echo "timezone_ip=${TIMEZONE_IP:-}"
    echo "timezone_synced=$timezone_synced"
    echo "network=$network"
    echo "failure_count=$failures"
    echo "confirm_count=$confirmations"
    echo "confirm_required=$CONFIRM_REQUIRED"
    echo "network_detail=$detail"
    echo "timezone_confirm_count=${PENDING_TZ_COUNT:-0}"
    echo "timezone_confirm_required=$CONFIRM_REQUIRED"
    echo "timezone_detail=${TIMEZONE_DETAIL:-}"
    echo "last_success=$last_success"
  } >"$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  mv -f "$tmp" "$STATUS" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
}

write_probe_state() {
  local tmp="${PROBE_STATE}.tmp.$$" family
  {
    echo "stable_ip=$STABLE_IP"
    echo "stable_consistent=$STABLE_CONSISTENT"
    echo "failure_count=$FAILURE_COUNT"
    for family in 4 6; do
      echo "stable_ip${family}=${STABLE_ADDR[family]}"
      echo "stable_consistent${family}=${STABLE_MATCH[family]}"
      echo "pending_key${family}=${PENDING_KEY[family]}"
      echo "pending_count${family}=${PENDING_COUNT[family]}"
    done
    echo "network=$NETWORK_STATE"
    echo "last_success=$LAST_SUCCESS"
    echo "stable_timezone=$STABLE_TIMEZONE"
    echo "region_last_success=${REGION_LAST_SUCCESS:-}"
    echo "timezone_ip=$TIMEZONE_IP"
    echo "pending_timezone=$PENDING_TIMEZONE"
    echo "pending_timezone_count=$PENDING_TZ_COUNT"
  } >"$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  mv -f "$tmp" "$PROBE_STATE" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
}

write_confirmed_state() {
  local value="$1" tmp="${STATE}.tmp.$$"
  printf '%s\n' "$value" >"$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  mv -f "$tmp" "$STATE" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
}

# 前 29 列保留旧版布局。第 30–35 列为第五路耗时与状态，第 36 列标明探针，区分旧 Gemini 样本。
# 写入时顺便裁掉 24 小时以前的数据，并限制最多 5000 行，手动频繁检测也不会无限增长。
record_history() {
  local result="$1" ip="$2" changed="$3" previous="${4:-}"
  local now cutoff tmp
  now=$(date +%s); cutoff=$(( now - HISTORY_WINDOW )); tmp="${HISTORY}.tmp.$$"
  {
    if [[ -f "$HISTORY" ]]; then
      awk -F'|' -v cutoff="$cutoff" '$1 ~ /^[0-9]+$/ && $1 >= cutoff' "$HISTORY" 2>/dev/null | tail -n 4999
    fi
    local IFS='|'
    local -a fields=(
      "$now" "$PROBE_SECONDS" "$result" "${ip:-?}" "$changed"
      "$CN_SECONDS" "$CN_OK" "$INTL_SECONDS" "$INTL_OK"
      "$GFW_SECONDS" "$GFW_OK" "$GOOGLE_SECONDS" "$GOOGLE_OK"
      "$CN_CONNECT_SECONDS" "$CN_TLS_SECONDS" "$CN_TTFB_SECONDS" "$CN_HTTP_CODE"
      "$INTL_CONNECT_SECONDS" "$INTL_TLS_SECONDS" "$INTL_TTFB_SECONDS" "$INTL_HTTP_CODE"
      "$GFW_CONNECT_SECONDS" "$GFW_TLS_SECONDS" "$GFW_TTFB_SECONDS" "$GFW_HTTP_CODE"
      "$GOOGLE_CONNECT_SECONDS" "$GOOGLE_TLS_SECONDS" "$GOOGLE_TTFB_SECONDS" "$GOOGLE_HTTP_CODE"
      "$AI_SECONDS" "$AI_OK" "$AI_CONNECT_SECONDS" "$AI_TLS_SECONDS" "$AI_TTFB_SECONDS" "$AI_HTTP_CODE" "grok"
    )
    # 换 IP 时附上同协议旧地址，避免上一轮恰好是另一协议时丢失真实变化。
    if [[ "$changed" == 1 ]]; then fields+=("$previous"); fi
    printf '%s\n' "${fields[*]}"
  } >"$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  mv -f "$tmp" "$HISTORY" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
}

# 读取上次菜单快照。网络波动期间沿用这些已确认值，只更新波动状态。
read_snapshot() {
  SNAP_CONSISTENT=""; SNAP_CN=""; SNAP_INTL=""; SNAP_GFW=""; SNAP_GOOGLE=""
  SNAP_GFWTZ=""; SNAP_LAST_SUCCESS=""
  [[ -f "$STATUS" ]] || return 0
  local k v
  while IFS='=' read -r k v; do
    case "$k" in
      consistent) SNAP_CONSISTENT="$v" ;; cn) SNAP_CN="$v" ;; intl) SNAP_INTL="$v" ;;
      gfw) SNAP_GFW="$v" ;; google) SNAP_GOOGLE="$v" ;; gfwtz) SNAP_GFWTZ="$v" ;;
      last_success) SNAP_LAST_SUCCESS="$v" ;;
    esac
  done <"$STATUS"
}

load_probe_state() {
  STABLE_IP=""; STABLE_CONSISTENT=""; FAILURE_COUNT=0
  STABLE_ADDR=([4]="" [6]=""); STABLE_MATCH=([4]="" [6]="")
  PENDING_KEY=([4]="" [6]=""); PENDING_COUNT=([4]=0 [6]=0)
  local family old_pending="" old_count=0
  REGION_STATE=unknown; REGION_LAST_SUCCESS=""; TIMEZONE_ALLOWED=0
  NETWORK_STATE="ok"; LAST_SUCCESS=""; STABLE_TIMEZONE=""; TIMEZONE_IP=""
  PENDING_TIMEZONE=""; PENDING_TZ_COUNT=0; TIMEZONE_DETAIL=""
  local k v
  if [[ -f "$PROBE_STATE" ]]; then
    while IFS='=' read -r k v; do
      case "$k" in
        stable_ip) STABLE_IP="$v" ;; stable_consistent) STABLE_CONSISTENT="$v" ;;
        failure_count) FAILURE_COUNT="$v" ;; network) NETWORK_STATE="$v" ;;
        stable_ip[46]) STABLE_ADDR[${k: -1}]="$v" ;;
        stable_consistent[46]) STABLE_MATCH[${k: -1}]="$v" ;;
        pending_key[46]) PENDING_KEY[${k: -1}]="$v" ;;
        pending_count[46]) PENDING_COUNT[${k: -1}]="$v" ;;
        pending_key) old_pending="$v" ;; pending_count) old_count="$v" ;;
        last_success) LAST_SUCCESS="$v" ;; region_last_success) REGION_LAST_SUCCESS="$v" ;;
        stable_timezone) STABLE_TIMEZONE="$v" ;; timezone_ip) TIMEZONE_IP="$v" ;;
        pending_timezone) PENDING_TIMEZONE="$v" ;;
        pending_timezone_count) PENDING_TZ_COUNT="$v" ;;
      esac
    done <"$PROBE_STATE"
  fi
  [[ "$FAILURE_COUNT" =~ ^[0-9]+$ ]] || FAILURE_COUNT=0
  [[ "$PENDING_TZ_COUNT" =~ ^[0-9]+$ ]] || PENDING_TZ_COUNT=0

  # 从旧版本升级时没有 probe_state；用既有 last_state/status 建立有效基线，避免首次失败清空 IP。
  if [[ -z "$STABLE_IP" && -f "$STATE" ]]; then
    local old
    old=$(cat "$STATE" 2>/dev/null)
    local old_ip="${old%%|*}" old_ok="${old##*|}"
    if is_ip "$old_ip"; then
      STABLE_IP="$old_ip"
      STABLE_CONSISTENT="$old_ok"
    fi
  fi
  [[ -n "$LAST_SUCCESS" ]] || LAST_SUCCESS="$SNAP_LAST_SUCCESS"
  [[ -n "$STABLE_CONSISTENT" ]] || STABLE_CONSISTENT="$SNAP_CONSISTENT"
  # 老版本只有最近一个协议的基线和候选，不能拿它推断另一协议的出口。
  if [[ -n "$STABLE_IP" ]]; then
    family=4; [[ "$STABLE_IP" == *:* ]] && family=6
    STABLE_ADDR[family]="$STABLE_IP"
    STABLE_MATCH[family]="$STABLE_CONSISTENT"
  fi
  if [[ -n "$old_pending" && "$old_count" == 1 ]]; then
    family=4; [[ "${old_pending%%|*}" == *:* ]] && family=6
    PENDING_KEY[family]="$old_pending"; PENDING_COUNT[family]=1
  fi
  for family in 4 6; do
    [[ "${PENDING_COUNT[family]}" == 1 ]] || PENDING_COUNT[family]=0
  done
  [[ -n "$STABLE_TIMEZONE" ]] || STABLE_TIMEZONE="$SNAP_GFWTZ"
  # v4.4 以前没有独立的时区权威出口；可从已确认 Cloudflare 出口平滑迁移。
  if [[ -z "$TIMEZONE_IP" ]]; then
    if is_ip "$SNAP_GFW"; then TIMEZONE_IP="$SNAP_GFW"
    elif is_ip "$STABLE_IP"; then TIMEZONE_IP="$STABLE_IP"
    fi
  fi
}

# 仅比较同一地址族。单个样本无法交叉验证，缺失时仍保留已知冲突。
family_state() {
  local family="$1" ip first="" count=0
  for ip in "${cn:-}" "${intl:-}" "${gfw:-}"; do
    [[ -n "$ip" && "$ip" != "?" ]] || continue
    if [[ "$ip" == *:* ]]; then [[ "$family" == 6 ]] || continue
    else [[ "$family" == 4 ]] || continue; fi
    if [[ -n "$first" && "$ip" != "$first" ]]; then echo conflict; return; fi
    first="$ip"; count=$((count+1))
  done
  case "$count" in 0) echo none ;; 1) echo single ;; *) echo match ;; esac
}

probe_consistency() {
  if [[ "$(family_state 4)" == conflict || "$(family_state 6)" == conflict ]]; then echo 0
  elif [[ -n "$cn" && -n "$intl" && -n "$gfw" ]]; then echo 1
  else echo unknown; fi
}

write_preserved_status() {
  local network="$1" failures="$2" confirmations="$3" detail="$4"
  write_status "$(probe_consistency)" "${cn:-?}" "${intl:-?}" "${gfw:-?}" "${goog:-?}" \
    "${STABLE_TIMEZONE:-?}" "$network" "$failures" "$confirmations" "$detail" "$LAST_SUCCESS"
}

acquire_lock() {
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    return 0
  fi

  local now mtime age
  now=$(date +%s)
  mtime=$(stat -f %m "$LOCK_DIR" 2>/dev/null || echo "$now")
  age=$(( now - mtime ))
  # 正常检测最长小于三分钟；只清理崩溃遗留的空目录，不抢正在运行的任务。
  if [[ $age -gt $LOCK_TTL ]] && rmdir "$LOCK_DIR" 2>/dev/null && mkdir "$LOCK_DIR" 2>/dev/null; then
    log "清理超过 ${LOCK_TTL} 秒的检测锁"
    return 0
  fi
  if [[ "$WAIT_FOR_LOCK" == "1" ]]; then
    log "手动体检等待已有出口检测结束，然后执行本次新检测"
    local waited=0
    while [[ $waited -lt $LOCK_TTL ]]; do
      sleep 1
      if mkdir "$LOCK_DIR" 2>/dev/null; then return 0; fi
      waited=$((waited + 1))
    done
    log "等待出口检测锁超时，本次未取得新结果"
    return 1
  fi
  log "已有出口检测正在运行，本次跳过"
  return 1
}

release_lock() { rmdir "$LOCK_DIR" 2>/dev/null || true; }

CURL='curl -LfsS --connect-timeout 10 --max-time 12 -A Mozilla/5.0'

is_decimal() { [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]; }
normal_decimal() { is_decimal "$1" && printf '%s' "$1" || printf '0'; }
sum_decimal() { awk -v a="$(normal_decimal "$1")" -v b="$(normal_decimal "$2")" 'BEGIN { printf "%.6f", a + b }'; }

# 从一组 HTTPS 候选 URL 里取到第一个合法 IP，并返回该次 HTTPS/TCP 指标：
# IP|TCP connect|TLS|TTFB|累计 total|HTTP code[|错误|城市]。失败也返回累计耗时。
get_first_ip() {
  local url ip body_file metrics connect tls ttfb total code city=""
  local accumulated="0" last_code="000" rc errors="" reason body
  for url in "$@"; do
    [[ -n "$PROBE_DIR" && -f "$PROBE_DIR/stop" ]] && return 1
    body_file=$(mktemp "${PROBE_DIR:-$DATA_DIR}/.https-probe.XXXXXX") || return 1
    rc=0
    metrics=$($CURL -o "$body_file" \
      -w '%{time_connect}|%{time_appconnect}|%{time_starttransfer}|%{time_total}|%{http_code}' \
      "$url" 2>/dev/null) || rc=$?
    IFS='|' read -r connect tls ttfb total code <<<"$metrics"
    connect=$(normal_decimal "$connect"); tls=$(normal_decimal "$tls")
    ttfb=$(normal_decimal "$ttfb"); total=$(normal_decimal "$total")
    [[ "$code" =~ ^[0-9]{3}$ ]] || code="000"
    accumulated=$(sum_decimal "$accumulated" "$total")
    last_code="$code"
    body=$(head -c 8192 "$body_file" | tr -d '\r')
    rm -f "$body_file" 2>/dev/null || true
    case "$url" in
      */cdn-cgi/trace) ip=$(printf '%s\n' "$body" | sed -n 's/^ip=//p') ;;
      https://api.myip.com*) ip=$(printf '%s' "$body" | /usr/bin/plutil -extract ip raw -o - - 2>/dev/null) ;;
      https://myip.ipip.net*) ip=$(printf '%s' "$body" | sed -nE 's/^当前 IP：[[:space:]]*([^[:space:]]+).*/\1/p') ;;
      *) ip=$(printf '%s' "$body" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g') ;;
    esac
    if [[ $rc -eq 0 && "$code" =~ ^2[0-9][0-9]$ ]] && ip=$(canonical_ip "$ip"); then
      if [[ "$url" == https://myip.ipip.net* ]]; then
        # IPIP 的地名部分为「国家 省份 城市」，双空格后是运营商。
        city=$(awk -F '来自于：' 'NR == 1 && NF == 2 {
          sub(/^ +/, "", $2); sub(/  .*/, "", $2)
          if (split($2, part, " ") == 3 && part[3] !~ /[|[:cntrl:]]/) print part[3]
        }' <<<"$body")
      fi
      printf '%s|%s|%s|%s|%s|%s%s\n' "$ip" "$connect" "$tls" "$ttfb" "$accumulated" "$code" "${city:+||$city}"
      return 0
    fi
    case "$rc" in
      28) reason="请求超时" ;;
      6) reason="域名解析失败" ;;
      7) reason="连接失败" ;;
      0) if [[ "$code" == 2?? ]]; then reason="地址解析失败"; else reason="HTTP $code"; fi ;;
      22) reason="HTTP $code" ;;
      *) reason="网络请求失败（curl ${rc}）" ;;
    esac
    local host="${url#https://}"
    errors="${errors:+${errors}、}${host%%/*} ${reason}"
  done
  printf '?|0|0|0|%s|%s|%s\n' "$accumulated" "$last_code" "$errors"
  return 1
}

# 五路质量探测都使用 HTTPS over TCP，不再用 ICMP/ping，也不再用明文 HTTP。
# 固定国内侧探针，避免备用域名走不同路径，悄悄改变本轮含义。
ip_china() {
  get_first_ip "https://myip.ipip.net"
}

ip_intl() {
  get_first_ip \
    "https://api.ipify.org" \
    "https://icanhazip.com" \
    "https://ipinfo.io/ip" \
    "https://ifconfig.me/ip"
}

# 第三路优先查询 Cloudflare，保留备用来源和原有地区确认逻辑。
ip_gfw() {
  get_first_ip \
    "https://www.cloudflare.com/cdn-cgi/trace" \
    "https://api.ip.sb/ip" \
    "https://api.myip.com"
}

# Google HTTPS 204 同时返回 TCP/TLS/TTFB/total/HTTP code；返回值表示线路是否可用。
google_reachable() {
  local metrics connect tls ttfb total code rc=0
  metrics=$($CURL -o /dev/null \
    -w '%{time_connect}|%{time_appconnect}|%{time_starttransfer}|%{time_total}|%{http_code}' \
    "https://www.google.com/generate_204" 2>/dev/null) || rc=$?
  IFS='|' read -r connect tls ttfb total code <<<"$metrics"
  printf '%s|%s|%s|%s|%s\n' \
    "$(normal_decimal "$connect")" "$(normal_decimal "$tls")" \
    "$(normal_decimal "$ttfb")" "$(normal_decimal "$total")" "${code:-000}"
  [[ $rc -eq 0 ]] || return "$rc"
  [[ "$code" == "204" || "$code" == "200" ]]
}

# 同一次请求采集 HTTPS 耗时及 Grok 看到的出口。loc 是出口国家，colo 是边缘机房。
grok_trace() {
  local body metrics rc=0 trace ip country
  body=$(mktemp "${PROBE_DIR:-$DATA_DIR}/.ai.XXXXXX") || return 1
  # OpenAI 备选 https://chatgpt.com/cdn-cgi/trace（切换时同步校验 h=chatgpt.com）
  metrics=$(curl -q -fsS --connect-timeout 10 --max-time 12 --max-filesize 4096 -o "$body" \
    -w '%{time_connect}|%{time_appconnect}|%{time_starttransfer}|%{time_total}|%{http_code}' \
    "https://grok.com/cdn-cgi/trace" 2>/dev/null) || rc=$?
  if [[ $rc -eq 0 ]]; then
    if [[ "${metrics##*|}" != 200 ]]; then
      rc=1
    else
      trace=$(LC_ALL=C awk '
        { sub(/\r$/, "") }
        /^h=/   { hosts++; host=substr($0,3) }
        /^ip=/  { ips++; ip=substr($0,4) }
        /^loc=/ { countries++; loc=substr($0,5) }
        END {
          if (hosts==1 && host=="grok.com" && ips==1 && ip~/^[0-9a-fA-F:.]+$/ &&
              countries==1 && loc~/^[A-Z][A-Z]$/) print ip "|" loc
        }' "$body")
      IFS='|' read -r ip country <<<"$trace"
      if [[ -n "$trace" ]] && ip=$(canonical_ip "$ip"); then
        metrics="$metrics||$ip|$country"
      else
        metrics="$metrics|Grok trace 响应无效"
        rc=1
      fi
    fi
  fi
  rm -f "$body"
  printf '%s\n' "$metrics"
  return "$rc"
}

# Google 和 AI 专线独立记录连通性，不参与三路出口判定。
parse_web_route() {
  local prefix="$1" rc="$2" payload="$3" connect tls ttfb total code error ip country
  [[ -n "$payload" || "$rc" != 0 ]] || rc=1
  IFS='|' read -r connect tls ttfb total code error ip country <<<"$payload"
  if [[ "$prefix" == AI ]]; then
    AI_IP="${ip:-?}"
    AI_COUNTRY="${country:-?}"
  fi
  [[ "$code" =~ ^[0-9]{3}$ ]] || code=000
  case "$rc" in
    0) error="" ;;
    28) error="请求超时" ;;
    6) error="域名解析失败" ;;
    63) error="响应超过大小限制" ;;
    *) if [[ "$code" == 000 ]]; then error="网络连接失败"; else error="${error:-HTTP $code}"; fi ;;
  esac
  printf -v "${prefix}_CONNECT_SECONDS" '%s' "$(normal_decimal "$connect")"
  printf -v "${prefix}_TLS_SECONDS" '%s' "$(normal_decimal "$tls")"
  printf -v "${prefix}_TTFB_SECONDS" '%s' "$(normal_decimal "$ttfb")"
  printf -v "${prefix}_SECONDS" '%s' "$(normal_decimal "$total")"
  printf -v "${prefix}_HTTP_CODE" '%s' "$code"
  printf -v "${prefix}_ERROR" '%s' "$error"
  printf -v "${prefix}_OK" '%s' "$((rc == 0))"
}

# 解析单路探测结果并写入统一指标变量；测试桩只返回 IP 时也保持兼容。
parse_ip_route() {
  local prefix="$1" rc="$2" payload="$3" ip connect tls ttfb total code error="" city=""
  if [[ "$payload" == *'|'* ]]; then
    IFS='|' read -r ip connect tls ttfb total code error city <<<"$payload"
  else
    ip="$payload"; connect=0; tls=0; ttfb=0; total=0; code=0
  fi
  if [[ $rc -ne 0 ]] || ! ip=$(canonical_ip "$ip"); then
    rc=1; ip=""; city=""; error="${error:-未取得有效地址}"
  fi
  printf -v "${prefix}_CITY" '%s' "$city"
  printf -v "${prefix}_ERROR" '%s' "$error"
  printf -v "${prefix}_IP" '%s' "$ip"
  printf -v "${prefix}_OK" '%s' "$((rc == 0))"
  printf -v "${prefix}_CONNECT_SECONDS" '%s' "$(normal_decimal "$connect")"
  printf -v "${prefix}_TLS_SECONDS" '%s' "$(normal_decimal "$tls")"
  printf -v "${prefix}_TTFB_SECONDS" '%s' "$(normal_decimal "$ttfb")"
  printf -v "${prefix}_SECONDS" '%s' "$(normal_decimal "$total")"
  [[ "$code" =~ ^[0-9]{3}$ ]] || code=0
  printf -v "${prefix}_HTTP_CODE" '%s' "$code"
}

# 用 IANA 时区库文件校验时区合法（无需 sudo）。
is_valid_timezone() {
  [[ "$1" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)+$ && -f "/usr/share/zoneinfo/$1" ]]
}

# 读当前系统时区：/etc/localtime 软链，无需 sudo。
current_timezone() {
  local tz
  tz=$(readlink /etc/localtime 2>/dev/null | sed 's#.*/zoneinfo/##')
  echo "${tz:-(unknown)}"
}

# 取某个 IP 对应的 IANA 时区。三路情报均使用 HTTPS。
ip_timezone() {
  local ip="$1" tz response city
  response=$($CURL "https://ipinfo.io/${ip}/json" 2>/dev/null)
  tz=$(/usr/bin/plutil -extract timezone raw -expect string -o - - <<<"$response" 2>/dev/null) || tz=""
  if is_valid_timezone "$tz"; then
    city=$(json_city <<<"$response") || city=""
    printf '%s|%s\n' "$tz" "$city"
    return 0
  fi
  tz=$($CURL "https://ipapi.co/${ip}/timezone" 2>/dev/null)
  is_valid_timezone "$tz" && { echo "$tz"; return 0; }
  tz=$($CURL "https://ipwho.is/${ip}?fields=timezone" 2>/dev/null \
        | /usr/bin/plutil -extract timezone.id raw -expect string -o - - 2>/dev/null) || tz=""
  is_valid_timezone "$tz" && { echo "$tz"; return 0; }
  return 1
}

# 只用于阻止后台跟随明确不支持的出口修改系统时区。接口不可达时保持原行为，
# 不因单个国家情报源失败而阻断已经确认的时区同步。
ip_country() {
  local ip="$1" cc
  cc=$($CURL "https://ipinfo.io/${ip}/country" 2>/dev/null | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')
  [[ "$cc" =~ ^[A-Z]{2}$ ]] && { echo "$cc"; return 0; }
  cc=$($CURL "https://ipwho.is/${ip}?fields=country_code" 2>/dev/null \
    | grep -Eo '"country_code"[[:space:]]*:[[:space:]]*"[A-Za-z]{2}"' \
    | grep -Eo '[A-Za-z]{2}"$' | tr -d '"' | tr '[:lower:]' '[:upper:]')
  [[ "$cc" =~ ^[A-Z]{2}$ ]] && { echo "$cc"; return 0; }
  return 1
}

apply_timezone() {
  local target current
  target="$1"
  current=$(current_timezone)

  if ! is_valid_timezone "$target"; then
    log "目标时区 '$target' 非法，跳过"; return 1
  fi
  if [[ "$target" == "$current" ]]; then
    log "系统时区已是 ${target}，无需修改"; return 0
  fi
  if [[ "$MODE" == "dryrun" ]]; then
    log "[dry-run] 将把系统时区: $current -> $target"; return 0
  fi
  if [[ "$MODE" != "apply" || "$REPAIR_CONFIRMED" != "1" ]]; then
    log "仅检测：建议时区 ${target}，保留当前系统时区 $current"; return 0
  fi
  if set_timezone "$target"; then
    log "已切换系统时区: $current -> $target"
  else
    log "时区修改未完成（授权被取消或命令失败），保留当前时区"; return 1
  fi
}

# 仅在明确确认的手动修复中请求管理员授权；后台检测绝不进入。
set_timezone() {
  local tz="$1"
  [[ "$MODE" == "apply" && "$REPAIR_CONFIRMED" == "1" ]] || return 1
  cc_admin /usr/sbin/systemsetup -settimezone "$tz"
}

# 地区只比较连续取得的 IANA 时区。IP 可轮换，出口基线和告警仍由 confirm_or_commit_probe 复核。
confirm_timezone_candidate() {
  local candidate="$1"
  if is_valid_timezone "$STABLE_TIMEZONE" && [[ "$candidate" != "$STABLE_TIMEZONE" ]]; then
    if [[ "$PENDING_TIMEZONE" == "$candidate" ]]; then
      PENDING_TZ_COUNT=$(( PENDING_TZ_COUNT + 1 ))
    else
      PENDING_TIMEZONE="$candidate"
      PENDING_TZ_COUNT=1
    fi
    if [[ $PENDING_TZ_COUNT -lt $CONFIRM_REQUIRED ]]; then
      TIMEZONE_DETAIL="时区变化复核中：${candidate}（${PENDING_TZ_COUNT}/${CONFIRM_REQUIRED}）"
      log "⏳ 出口时区变化待确认：${STABLE_TIMEZONE} -> ${candidate}（${PENDING_TZ_COUNT}/${CONFIRM_REQUIRED}）"
      return 1
    fi
  fi

  STABLE_TIMEZONE="$candidate"
  PENDING_TIMEZONE=""
  PENDING_TZ_COUNT=0
  return 0
}

# 每轮直接查询第三路本次地址。同一时区换 IP 时也必须拿到新地址的有效结果。
sync_timezone_from_gfw() {
  local candidate_ip="$1" target_timezone country location
  location=$(ip_timezone "$candidate_ip") || location=""
  IFS='|' read -r target_timezone GFW_CITY <<<"$location"
  if ! is_valid_timezone "$target_timezone"; then
    REGION_STATE=unknown
    PENDING_TIMEZONE=""; PENDING_TZ_COUNT=0
    TIMEZONE_DETAIL="本轮出口时区查询失败；已确认时区仅供历史参考"
    log "无法解析本轮出口 IP(${candidate_ip})的时区，不将历史地区显示为当前地区"
    return 1
  fi

  if ! confirm_timezone_candidate "$target_timezone"; then
    REGION_STATE=verifying
    return 1
  fi

  # IP 与 IANA 时区作为一对提交，避免新 IP 已写入但时区情报尚未就绪。
  TIMEZONE_IP="$candidate_ip"
  REGION_STATE=ok
  REGION_LAST_SUCCESS=$(date '+%Y-%m-%d %H:%M:%S')
  log "  时区权威出口 ${TIMEZONE_IP} 对应 IANA 时区: ${target_timezone}"

  country=$(ip_country "$candidate_ip") || country=""
  if [[ -n "$country" ]] && in_list "$country" "$UNSUPPORTED_COUNTRIES"; then
    TIMEZONE_DETAIL="出口国家 ${country} 不支持 Claude，仅展示对应时区 ${target_timezone}，不自动修改"
    log "  出口国家 ${country} 不支持 Claude，跳过系统时区自动修改"
    return 0
  fi

  TIMEZONE_ALLOWED=1
  if [[ "$MODE" == "dryrun" ]]; then
    apply_timezone "$target_timezone" || true
  else
    TIMEZONE_DETAIL="仅检测：出口时区 ${target_timezone}；系统时区保留不变，修复需手动确认"
  fi
  return 0
}

handle_incomplete_probe() {
  FAILURE_COUNT=$(( FAILURE_COUNT + 1 ))
  PENDING_KEY=([4]="" [6]=""); PENDING_COUNT=([4]=0 [6]=0)
  local missing=""
  [[ -z "$cn" ]] && missing="${missing}国内/"
  [[ -z "$intl" ]] && missing="${missing}国外/"
  [[ -z "$gfw" ]] && missing="${missing}Cloudflare/"
  missing="${missing%/}"

  if [[ $FAILURE_COUNT -ge $CONFIRM_REQUIRED ]]; then
    NETWORK_STATE="unstable"
  else
    NETWORK_STATE="verifying"
  fi
  local detail="${missing}获取失败；本轮结果不完整，历史结果仅供参考"
  write_probe_state
  write_preserved_status "$NETWORK_STATE" "$FAILURE_COUNT" 0 "$detail"
  record_history "failure" "${gfw:-${intl:-${STABLE_IP:-?}}}" 0
  log "探测失败原因：国内 ${CN_ERROR:-正常}，国外 ${INTL_ERROR:-正常}，第三路 ${GFW_ERROR:-正常}"
  log "⏳ 出口探测接口波动：${missing}获取失败（连续 ${FAILURE_COUNT} 次），保留出口 ${STABLE_IP:-未知}"
  return 1
}

confirm_or_commit_probe() {
  local tz_ip="$1" consistent="$2"
  # 只让第三路同协议的下一次完整观测推进或撤销本协议候选。
  local family=4
  [[ "$tz_ip" == *:* ]] && family=6
  local prev_ip="${STABLE_ADDR[family]}" prev_ok="${STABLE_MATCH[family]}"
  local candidate_key="${tz_ip}|${consistent}|${cn}|${intl}|${gfw}"
  local recovering="$FAILURE_COUNT" confirmed_change=0
  FAILURE_COUNT=0

  # 首次安装直接建立基线。新增协议也须确认两次，但不会算作换 IP。
  if [[ -n "$STABLE_IP" && ( $recovering -gt 0 || "$tz_ip" != "$prev_ip" || "$consistent" != "$prev_ok" ) ]]; then
    if [[ "${PENDING_KEY[family]}" == "$candidate_key" ]]; then
      PENDING_COUNT[family]=$(( PENDING_COUNT[family] + 1 ))
    else
      PENDING_KEY[family]="$candidate_key"
      PENDING_COUNT[family]=1
    fi
    if [[ ${PENDING_COUNT[family]} -lt $CONFIRM_REQUIRED ]]; then
      NETWORK_STATE="verifying"
      write_probe_state
      write_preserved_status "$NETWORK_STATE" 0 "${PENDING_COUNT[family]}" "IPv${family} 出口复核中；历史基线暂不更新"
      record_history "verifying" "$tz_ip" 0
      log "⏳ IPv${family} 出口结果待确认：${tz_ip}（${PENDING_COUNT[family]}/${CONFIRM_REQUIRED}），上次同协议出口 ${prev_ip:-未知}"
      return 1
    fi
  fi

  if [[ -n "$prev_ip" && "$prev_ip" != "$tz_ip" ]]; then confirmed_change=1; fi
  STABLE_ADDR[family]="$tz_ip"; STABLE_MATCH[family]="$consistent"
  PENDING_KEY[family]=""; PENDING_COUNT[family]=0
  STABLE_IP="$tz_ip"; STABLE_CONSISTENT="$consistent"; NETWORK_STATE="ok"
  LAST_SUCCESS=$(date '+%Y-%m-%d %H:%M:%S')

  local gfwtz="$STABLE_TIMEZONE"
  log "  Cloudflare 出口 ${tz_ip}；时区权威出口 ${TIMEZONE_IP:-待确认} 对应时区: ${gfwtz:-解析失败}"

  write_status "$consistent" "$cn" "$intl" "$gfw" "$goog" "${gfwtz:-?}" \
    "ok" 0 0 "三路探测完成" "$LAST_SUCCESS"
  write_probe_state
  if [[ "$consistent" == "1" ]]; then
    record_history "stable" "$tz_ip" "$confirmed_change" "$prev_ip"
  else
    record_history "inconsistent" "$tz_ip" "$confirmed_change" "$prev_ip"
  fi

  # 只有已确认的有效 IP/一致性变化才告警；获取失败永远不会写成 none。
  if [[ "$MODE" != "dryrun" ]]; then
    if [[ $confirmed_change == 1 ]]; then
      log "🔔 出口 IP 变化: ${prev_ip} -> ${tz_ip}"
      notify "出口 IP 变化" "${prev_ip} → ${tz_ip}"
    fi
    if [[ -n "$prev_ok" && "$prev_ok" != "$consistent" ]]; then
      if [[ "$consistent" == "1" ]]; then
        notify "出口已恢复正常" "同协议出口未发现冲突"
      else
        notify "⚠️ 出口 IP 异常" "同协议出口地址不一致"
      fi
    fi
    write_confirmed_state "${tz_ip}|${consistent}"
  fi

  if [[ "$MODE" == "check" ]]; then
    [[ "$consistent" == "1" ]]
    return
  fi

  [[ "$consistent" != "1" ]] && log "注意: 三路 IP 不一致（已确认）；系统时区仍独立跟随 Cloudflare 权威出口 ${TIMEZONE_IP:-待确认}"
  [[ "$gfwtz" == */* ]]
}

# 第 2 列记录五路探针从启动到全部完成的实际耗时，不含后续时区查询。
probe_clock() {
  /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'printf "%.6f", clock_gettime(CLOCK_MONOTONIC)'
}

# 子进程只输出自己的探测结果。所有线路启动以后再等待，单路内部仍由 get_first_ip 顺序回退。
probe_routes() {
  local start end probe i rc payload
  local -a probes=(ip_china ip_intl ip_gfw google_reachable grok_trace)
  local -a pids codes
  PROBE_DIR=$(mktemp -d "$DATA_DIR/.routes.XXXXXX") || { log "无法创建线路检测临时目录"; return 1; }
  start=$(probe_clock)
  for probe in "${probes[@]}"; do
    "$probe" >"$PROBE_DIR/$probe" &
    pids+=("$!")
  done
  for i in "${!pids[@]}"; do
    rc=0
    wait "${pids[i]}" || rc=$?
    codes[i]=$rc
  done
  end=$(probe_clock)
  PROBE_SECONDS=$(awk -v start="$start" -v end="$end" 'BEGIN { printf "%.6f", end-start }')

  # 只在父进程解析结果，保留各路独立的退出码，包括超时和部分失败。
  for i in "${!probes[@]}"; do
    probe="${probes[i]}"
    rc="${codes[i]}"
    payload=$(<"$PROBE_DIR/$probe") || rc=1
    case "$probe" in
      ip_china)         parse_ip_route CN "$rc" "$payload" ;;
      ip_intl)          parse_ip_route INTL "$rc" "$payload" ;;
      ip_gfw)           parse_ip_route GFW "$rc" "$payload" ;;
      google_reachable) parse_web_route GOOGLE "$rc" "$payload" ;;
      grok_trace)       parse_web_route AI "$rc" "$payload" ;;
    esac
  done
}

main_locked() {
  log "开始三路出口 IP 一致性检测（五路 HTTPS/TCP 并行）..."
  probe_routes || return 1
  local cn="$CN_IP" intl="$INTL_IP" gfw="$GFW_IP" goog="不可达" ai="不可达"
  [[ $GOOGLE_OK == 1 ]] && goog="可达"
  [[ $AI_OK == 1 ]] && ai="可达"

  log "  五路并行探测耗时 ${PROBE_SECONDS}s"
  log "  国内视角 : ${cn:-获取失败}（HTTPS total ${CN_SECONDS}s, TCP ${CN_CONNECT_SECONDS}s, TLS ${CN_TLS_SECONDS}s, TTFB ${CN_TTFB_SECONDS}s, HTTP ${CN_HTTP_CODE}）"
  log "  国外视角 : ${intl:-获取失败}（HTTPS total ${INTL_SECONDS}s, TCP ${INTL_CONNECT_SECONDS}s, TLS ${INTL_TLS_SECONDS}s, TTFB ${INTL_TTFB_SECONDS}s, HTTP ${INTL_HTTP_CODE}）"
  log "  Cloudflare: ${gfw:-获取失败}（HTTPS total ${GFW_SECONDS}s, TCP ${GFW_CONNECT_SECONDS}s, TLS ${GFW_TLS_SECONDS}s, TTFB ${GFW_TTFB_SECONDS}s, HTTP ${GFW_HTTP_CODE}）"
  log "  Google 204: ${goog}（HTTPS total ${GOOGLE_SECONDS}s, TCP ${GOOGLE_CONNECT_SECONDS}s, TLS ${GOOGLE_TLS_SECONDS}s, TTFB ${GOOGLE_TTFB_SECONDS}s, HTTP ${GOOGLE_HTTP_CODE}）"
  log "  AI 专线: ${ai} ${AI_IP}（${AI_COUNTRY}）（HTTPS total ${AI_SECONDS}s, TCP ${AI_CONNECT_SECONDS}s, TLS ${AI_TLS_SECONDS}s, TTFB ${AI_TTFB_SECONDS}s, HTTP ${AI_HTTP_CODE}）${AI_ERROR}"

  # 地区判定仅依赖第三路出口。
  if is_ip "$gfw"; then
    sync_timezone_from_gfw "$gfw" || true
  else
    REGION_STATE=unknown
    PENDING_TIMEZONE=""; PENDING_TZ_COUNT=0
    TIMEZONE_DETAIL="第三路出口查询失败；已确认地区仅供历史参考"
  fi

  if [[ -z "$cn" || -z "$intl" || -z "$gfw" ]]; then
    handle_incomplete_probe
    return
  fi

  local consistent
  consistent=$(probe_consistency)
  if [[ "$consistent" == 1 ]]; then
    log "同协议出口未发现冲突（IPv4 $(family_state 4)，IPv6 $(family_state 6)）"
  else
    log "⚠️  同协议出口地址不一致"
  fi

  confirm_or_commit_probe "$gfw" "$consistent"
}

finish_scan() {
  if [[ "$PROBE_DIR" == "$DATA_DIR"/.routes.* ]]; then
    rm -rf "$PROBE_DIR"
    PROBE_DIR=""
  fi
  release_lock
}

abort_scan() {
  trap '' INT TERM HUP
  # 已发出的请求有超时上限；等它们结束，但不再尝试备用接口或提交半轮快照。
  if [[ -n "$PROBE_DIR" ]]; then
    : >"$PROBE_DIR/stop"
    wait
  fi
  exit "$1"
}

main() {
  if ! acquire_lock; then
    [[ "$WAIT_FOR_LOCK" == "1" ]] && return 75
    return 0
  fi
  read_snapshot
  load_probe_state
  trap 'finish_scan' EXIT
  trap 'abort_scan 130' INT
  trap 'abort_scan 143' TERM
  trap 'abort_scan 129' HUP
  main_locked
  local rc=$?
  finish_scan
  trap - EXIT INT TERM HUP
  # 先取得具体目标，再确认。用户考虑期间不持有后台检测锁。
  if [[ "$MODE" == apply && "$TIMEZONE_ALLOWED" == 1 ]]; then
    local original target="$STABLE_TIMEZONE"
    original=$(current_timezone)
    [[ "$original" != "$target" ]] || return 0
    is_valid_timezone "$target" || return 1
    cc_confirm "确认修改系统时区 ${original} → ${target}（出口 ${TIMEZONE_IP}）？" || return 1
    read_snapshot
    [[ "$SNAP_GFW" == "$TIMEZONE_IP" && "$SNAP_GFWTZ" == "$target" && "$(current_timezone)" == "$original" ]] || return 75
    apply_timezone "$target"
    return $?
  fi
  return $rc
}

# 自测会 source 本文件并覆盖网络函数；正常执行则直接运行。
if [[ "${CC_NETWORK_SELFTEST:-0}" != "1" ]]; then
  main "$@"
fi
