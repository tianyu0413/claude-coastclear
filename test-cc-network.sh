#!/bin/bash
# cc-network.sh 网络波动状态机自测：不联网，不修改系统时区，不弹真实通知。
set -uo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/cc-network.XXXXXX")
trap 'rm -rf "$TEST_DIR"' EXIT
export CC_DATA_DIR="$TEST_DIR"
export CC_NETWORK_SELFTEST=1
source "$ROOT/cc-network.sh"

FAIL=0
# 验证真实探针选择逻辑，随后仍由模拟函数完成全部状态机测试。
PROBE_DEFINITION=$(declare -f ip_china)
PROBE_TARGETS=$(eval "$PROBE_DEFINITION"; get_first_ip() { printf '%s\n' "$@"; }; ip_china)
NOTIFY_LOG="$TEST_DIR/notifications"
APPLY_LOG="$TEST_DIR/applied-timezones"
MOCK_CN=""; MOCK_INTL=""; MOCK_GFW=""; MOCK_GOOGLE=1; MOCK_TZ="America/Los_Angeles"; MOCK_COUNTRY=US
MOCK_CURRENT_TZ="America/Los_Angeles"

check() { # check <描述> <实际> <期望>
  if [[ "$2" == "$3" ]]; then
    echo "  ✓ $1"
  else
    echo "  ✗ $1: 实际=$2 期望=$3"
    FAIL=1
  fi
}

value() { awk -F= -v key="$2" '$1 == key {print substr($0, index($0, "=") + 1); exit}' "$1" 2>/dev/null; }
notification_count() { [[ -f "$NOTIFY_LOG" ]] && wc -l <"$NOTIFY_LOG" | tr -d ' ' || echo 0; }

# 保留国内探针和时区查询的实际解析路径，记录所有请求，禁止额外查城市。
(
  export CC_DATA_DIR="$TEST_DIR/cities"
  source "$ROOT/cc-network.sh"
  curl() {
    local output="" url=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -o) output="$2"; shift ;;
        https://*) url="$1" ;;
      esac
      shift
    done
    echo "$url" >>"$DATA_DIR/requests"
    case "$url" in
      https://myip.ipip.net)
        printf '当前 IP：192.0.2.1  来自于：%s  教育网\n' "$PLACE" >"$output"
        printf '0|0|0|1|200' ;;
      https://ipinfo.io/*/json) printf '%s' "$GEO" ;;
      *) return 1 ;;
    esac
  }
  ip_intl() { echo 192.0.2.2; }
  ip_gfw() { echo "$EXIT_IP"; }
  google_reachable() { echo '0|0|0|1|204'; }
  grok_trace() { echo '0|0|0|1|200||192.0.2.3|US'; }
  ip_country() { echo US; }
  current_timezone() { echo America/Los_Angeles; }
  notify() { :; }
  PLACE="中国 上海 上海"; EXIT_IP="2001:db8::1"
  GEO='{"timezone":"America/Los_Angeles","city":"San Jose"}'
  main >/dev/null || true
  check "国内城市保留原文" "$(value "$STATUS" cn_city)" 上海
  check "第三路复用同一响应" "$(value "$STATUS" gfw_city)/$(value "$STATUS" gfwtz)" "San Jose/America/Los_Angeles"
  check "两次请求取得两路城市" "$(wc -l <"$DATA_DIR/requests" | tr -d ' ')" 2
  PLACE="中国 上海"; EXIT_IP="2001:db8::2"
  GEO='{"timezone":"America/Los_Angeles","city":"Oakland"}'
  main >/dev/null || true
  check "省份和运营商不当城市，出口复核时展示本轮城市" "$(value "$STATUS" cn_city)/$(value "$STATUS" gfw_city)" /Oakland
  check "同一时区换 IP 即刻确认地区" "$(value "$STATUS" network)/$(value "$STATUS" region_state)/$(value "$STATUS" timezone_ip)" verifying/ok/2001:db8::2
  GEO='{"timezone":"America/Los_Angeles","city":"Test\nnetwork=bad"}'
  main >/dev/null || true
  check "异常城市不污染快照或影响时区" "$(value "$STATUS" gfw_city)/$(value "$STATUS" region_state)" /ok
  curl() {
    case "${!#}" in
      https://ipinfo.io/*) echo '{"timezone":"Invalid/Zone"}' ;;
      https://ipapi.co/*) echo '<html>error</html>' ;;
      https://ipwho.is/*) echo '{"timezone":{"id":"Asia/Tokyo"}}' ;;
    esac
  }
  check "跳过错误时区和 HTML，使用备用时区接口" "$(ip_timezone "$EXIT_IP")" Asia/Tokyo
  exit "$FAIL"
) || FAIL=1

# 第一条请求必须等到另四条也已启动才能完成，不依赖机器快慢判断是否并行。
(
  export CC_DATA_DIR="$TEST_DIR/parallel"
  source "$ROOT/cc-network.sh"
  current_timezone() { echo Asia/Tokyo; }
  ip_timezone() { echo Asia/Tokyo; }
  ip_country() { echo JP; }
  notify() { :; }
  curl() {
    local url="" output="" name="" body="192.0.2.15" n
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -o) output="$2"; shift ;;
        https://*) url="$1" ;;
      esac
      shift
    done
    case "$url" in
      https://myip.ipip.net) name=cn; body='当前 IP：192.0.2.15  来自于：中国 上海 上海  教育网' ;;
      https://api.ipify.org) name=intl ;;
      https://www.cloudflare.com/cdn-cgi/trace) name=gfw; body='ip=192.0.2.15' ;;
      https://www.google.com/generate_204) name=google ;;
      https://grok.com/cdn-cgi/trace) name=ai; body=$'h=grok.com\nip=192.0.2.55\nloc=US' ;;
      https://icanhazip.com)
        [[ -f "$DATA_DIR/primary-failed" ]] || exit 1
        name=backup ;;
      *) echo "$url" >>"$DATA_DIR/unexpected"; return 1 ;;
    esac
    : >"$DATA_DIR/$name"
    if [[ "$name" == cn || "$name" == intl ]]; then
      for ((n=0; n<100; n++)); do
        [[ -f "$DATA_DIR/cn" && -f "$DATA_DIR/intl" && -f "$DATA_DIR/gfw" &&
           -f "$DATA_DIR/google" && -f "$DATA_DIR/ai" ]] && break
        sleep 0.02
      done
      [[ $n -lt 100 && ! -f "$STATUS" && ! -f "$HISTORY" ]] || return 28
      if [[ "$name" == intl ]]; then
        printf '0.01|0|0|0.30|000'
        : >"$DATA_DIR/primary-failed"
        return 35
      fi
    fi
    if [[ "$name" == google ]]; then printf '0.01|0|0|0.5|000'; return 28; fi
    printf '%s\n' "$body" >"$output"
    printf '0.01|0.02|0.03|0.15|200'
  }
  probe_clock() { if [[ -f "$DATA_DIR/backup" ]]; then echo 123.50; else echo 123; fi; }
  main >/dev/null || true
  check "五路同时启动，单路超时不影响其他线路" "$(awk -F'|' '{print $7 $9 $11 $13 $31}' "$HISTORY")" 11101
  check "主接口失败后才调用备用，单路累计，整轮按实际时间" "$(awk -F'|' '{print $8,$2}' "$HISTORY")" "0.450000 0.500000"
  check "各路错误和出口独立汇总" "$(value "$STATUS" google_error)/$(value "$STATUS" ai_ip)/$(value "$STATUS" intl)" "请求超时/192.0.2.55/192.0.2.15"
  check "只提交一轮，不触发多余接口或遗留临时文件" "$(find "$DATA_DIR" -name '.routes.*' -o -name unexpected -o -name scan.lock)" ""
  exit "$FAIL"
) || FAIL=1

# 取消正在进行的检测时，临时目录和锁在子进程退出后清理，不覆盖已有结果。
(
  export CC_DATA_DIR="$TEST_DIR/cancel"
  source "$ROOT/cc-network.sh"
  echo previous >"$STATUS"
  curl() {
    local n
    echo request >>"$DATA_DIR/requests"
    for ((n=0; n<100; n++)); do
      [[ -f "$PROBE_DIR/stop" ]] && break
      sleep 0.02
    done
    return 28
  }
  main >/dev/null &
  scan=$!
  for ((n=0; n<100; n++)); do
    [[ -f "$DATA_DIR/requests" && $(grep -c request "$DATA_DIR/requests") == 5 ]] && break
    sleep 0.02
  done
  kill -TERM "$scan" || exit 1
  rc=0; wait "$scan" || rc=$?
  check "取消后不再回退，不覆盖已发布快照" "$rc/$(grep -c request "$DATA_DIR/requests")/$(cat "$STATUS")" "143/5/previous"
  check "取消后无半轮历史、探针目录或锁" "$(find "$DATA_DIR" -name '.routes.*' -o -name network_history -o -name scan.lock)" ""
  exit "$FAIL"
) || FAIL=1

ip_china() { [[ -n "$MOCK_CN" ]] && printf '%s|0.010|0.050|0.090|0.120|200\n' "$MOCK_CN"; }
ip_intl() { [[ -n "$MOCK_INTL" ]] && printf '%s|0.020|0.060|0.100|0.140|200\n' "$MOCK_INTL"; }
ip_gfw() { [[ -n "$MOCK_GFW" ]] && printf '%s|0.030|0.070|0.110|0.160|200\n' "$MOCK_GFW"; }
google_reachable() {
  if [[ "$MOCK_GOOGLE" == "1" ]]; then
    printf '%s\n' '0.040|0.080|0.120|0.180|204'; return 0
  fi
  printf '%s\n' '0.000|0.000|0.000|0.900|000'; return 1
}
# 用真实的 Grok trace 解析逻辑验证内容、响应状态和超时。
MOCK_TRACE=$'h=grok.com\r\nip=192.0.2.33\r\ncolo=NRT\r\nloc=US\r\n'
MOCK_AI_CODE=200
MOCK_AI_RC=0
curl() {
  local output="" url=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -o) output="$2"; shift ;;
      -L*|--location|--retry) return 2 ;;
      https://*) url="$1" ;;
    esac
    shift
  done
  echo "$url" >>"$TEST_DIR/web-requests"
  [[ "$url" == "https://grok.com/cdn-cgi/trace" && -n "$output" ]] || return 2
  printf '%s' "$MOCK_TRACE" >"$output"
  printf '0.045|0.085|0.125|0.190|%s' "$MOCK_AI_CODE"
  return "$MOCK_AI_RC"
}

ip_timezone() { [[ -n "$MOCK_TZ" ]] && printf '%s\n' "$MOCK_TZ"; }
ip_country() { [[ -n "$MOCK_COUNTRY" ]] && printf '%s\n' "$MOCK_COUNTRY"; }
current_timezone() { printf '%s\n' "$MOCK_CURRENT_TZ"; }
apply_timezone() {
  [[ "$1" == "$MOCK_CURRENT_TZ" ]] && return 0
  printf '%s\n' "$1" >>"$APPLY_LOG"
  MOCK_CURRENT_TZ="$1"
  return 0
}

notify() { printf '%s|%s\n' "$1" "$2" >>"$NOTIFY_LOG"; }

run_sample() {
  local rc=0
  main >/dev/null 2>&1 || rc=$?
  trap 'rm -rf "$TEST_DIR"' EXIT
  return "$rc"
}

set_sample() {
  MOCK_CN="$1"; MOCK_INTL="$2"; MOCK_GFW="$3"
}

check "国内侧只使用固定探针，不混用备用路径" "$PROBE_TARGETS" "https://myip.ipip.net"

OLD_IP="1.2.3.4"
NEW_IP="5.6.7.8"

printf '%s\n' '① 首次有效结果立即建立基线'
printf '%s\n' 'none|0' >"$STATE"   # 模拟旧版本恰好停在获取失败状态
OLD_EPOCH=$(( $(date +%s) - 90000 ))
printf '%s\n' "$OLD_EPOCH|9|failure|?|0|9|0|9|0|9|0|9|0" >"$HISTORY"
set_sample "$OLD_IP" "$OLD_IP" "$OLD_IP"
run_sample || true
check "网络稳定" "$(value "$STATUS" network)" "ok"
check "记录出口 IP" "$(value "$STATUS" gfw)" "$OLD_IP"
check "建立通知基线" "$(cat "$STATE")" "$OLD_IP|1"
check "没有首次变化通知" "$(notification_count)" "0"
check "写入 HTTPS/TCP 历史字段及探针标记" "$(awk -F'|' 'NR==1 {print NF,$36}' "$HISTORY")" "36 grok"
check "记录国内 TCP/TLS/TTFB/HTTP" "$(awk -F'|' 'NR==1 {print $14"|"$15"|"$16"|"$17}' "$HISTORY")" "0.010|0.050|0.090|200"
check "记录 Google HTTPS 指标" "$(awk -F'|' 'NR==1 {print $26"|"$27"|"$28"|"$29}' "$HISTORY")" "0.040|0.080|0.120|204"
check "记录 AI 专线总耗时、成功标记和详情" "$(awk -F'|' 'NR==1 {print $30"|"$31"|"$32"|"$33"|"$34"|"$35}' "$HISTORY")" "0.190|1|0.045|0.085|0.125|200"
check "AI 专线只请求一次 trace" "$(cat "$TEST_DIR/web-requests")" "https://grok.com/cdn-cgi/trace"
check "AI 专线从同一响应获取 IP 和 loc" "$(value "$STATUS" ai)/$(value "$STATUS" ai_ip)/$(value "$STATUS" ai_country)" "可达/192.0.2.33/US"
check "AI 出口不同不影响三路一致性" "$(value "$STATUS" consistent)" 1
check "记录五路并行实际耗时" "$(awk -F'|' 'NR==1 {print ($2 > 0)}' "$HISTORY")" 1
check "裁掉 24 小时以前记录" "$(grep -c "^${OLD_EPOCH}|" "$HISTORY" || true)" "0"

printf '%s\n' '② 单次接口失败标记复核，稳定基线保留在历史中'
set_sample "$OLD_IP" "" ""
run_sample || true
check "状态为复核中" "$(value "$STATUS" network)" "verifying"
check "失败计数为 1" "$(value "$STATUS" failure_count)" "1"
check "菜单快照缺失路显示未知" "$(value "$STATUS" gfw)" "?"
check "last_state 不写 none" "$(cat "$STATE")" "$OLD_IP|1"
check "不发送 IP 变化通知" "$(notification_count)" "0"

printf '%s\n' '③ 连续两次失败才确认网络波动'
run_sample || true
check "状态为波动中" "$(value "$STATUS" network)" "unstable"
check "失败计数为 2" "$(value "$STATUS" failure_count)" "2"
check "波动时缺失路显示未知" "$(value "$STATUS" gfw)" "?"
check "仍不发送 IP 变化通知" "$(notification_count)" "0"

printf '%s\n' '④ 恢复后连续两次有效结果才解除波动'
set_sample "$OLD_IP" "$OLD_IP" "$OLD_IP"
run_sample || true
check "第一次恢复仍在复核" "$(value "$STATUS" network)" "verifying"
check "恢复确认 1/2" "$(value "$STATUS" confirm_count)" "1"
check "复核时沿用原 IP" "$(value "$STATUS" gfw)" "$OLD_IP"
run_sample || true
check "第二次恢复为稳定" "$(value "$STATUS" network)" "ok"
check "确认计数清零" "$(value "$STATUS" confirm_count)" "0"
check "恢复过程没有虚假通知" "$(notification_count)" "0"

printf '%s\n' '⑤ Google 单路失败能独立记录，不误判三路 IP 波动'
MOCK_GOOGLE=0
run_sample || true
check "Google 不可达但三路状态仍稳定" "$(value "$STATUS" network)" "ok"
check "Google 成功字段为 0" "$(awk -F'|' 'END {print $13}' "$HISTORY")" "0"
check "其余三路均成功" "$(awk -F'|' 'END {print $7 $9 $11}' "$HISTORY")" "111"
MOCK_GOOGLE=1

printf '%s\n' '⑥ 新 IP 连续出现两次后才正式提交并通知'
set_sample "$NEW_IP" "$NEW_IP" "$NEW_IP"
run_sample || true
check "第一次新 IP 仍在复核" "$(value "$STATUS" network)" "verifying"
check "IP 复核期间确认本轮地区" "$(value "$STATUS" region_state)/$(value "$STATUS" timezone_ip)" "ok/$NEW_IP"
check "快照展示本轮新 IP" "$(value "$STATUS" gfw)" "$NEW_IP"
check "基线仍是旧 IP" "$(cat "$STATE")" "$OLD_IP|1"
check "第一次不通知" "$(notification_count)" "0"
run_sample || true
check "第二次新 IP 提交" "$(value "$STATUS" gfw)" "$NEW_IP"
check "网络恢复稳定" "$(value "$STATUS" network)" "ok"
check "基线更新为新 IP" "$(cat "$STATE")" "$NEW_IP|1"
check "只发送一次变化通知" "$(notification_count)" "1"
check "通知不包含 none" "$(grep -c 'none' "$NOTIFY_LOG" 2>/dev/null || true)" "0"

printf '%s\n' '⑦ 三路完整但一致性变化也需要连续确认'
set_sample "9.9.9.9" "$NEW_IP" "$NEW_IP"
run_sample || true
check "第一次不一致仍在复核" "$(value "$STATUS" network)" "verifying"
check "立即展示本轮不一致" "$(value "$STATUS" consistent)" "0"
run_sample || true
check "第二次才提交不一致" "$(value "$STATUS" consistent)" "0"
check "不一致提交后网络探测本身稳定" "$(value "$STATUS" network)" "ok"
check "没有额外 IP 变化通知" "$(grep -c '^出口 IP 变化|' "$NOTIFY_LOG" 2>/dev/null || true)" "1"

printf '%s\n' '⑧ 已有检测锁时跳过，不覆盖状态'
BEFORE=$(cat "$STATUS")
HISTORY_BEFORE=$(wc -l <"$HISTORY" | tr -d ' ')
mkdir "$LOCK_DIR"
set_sample "$OLD_IP" "$OLD_IP" "$OLD_IP"
run_sample || true
rmdir "$LOCK_DIR"
check "锁冲突不改快照" "$(cat "$STATUS")" "$BEFORE"
check "日志记录跳过" "$(grep -c '已有出口检测正在运行，本次跳过' "$LOG" || true)" "1"
check "锁冲突不写历史" "$(wc -l <"$HISTORY" | tr -d ' ')" "$HISTORY_BEFORE"

printf '%s\n' '⑨ 分路历史和状态写入均不残留临时文件'
check "共记录 10 次真实检测" "$(wc -l <"$HISTORY" | tr -d ' ')" "10"
check "记录两次接口失败" "$(awk -F'|' '$3 == "failure" {n++} END {print n+0}' "$HISTORY")" "2"
check "只标记一次已确认换 IP" "$(awk -F'|' '$5 == 1 {n++} END {print n+0}' "$HISTORY")" "1"
TMP_COUNT=$(find "$TEST_DIR" -maxdepth 1 -name '*.tmp.*' | wc -l | tr -d ' ')
check "没有临时文件残留" "$TMP_COUNT" "0"

printf '%s\n' '⑩ 同一 IP 的时区变化连续两次才接受'
STABLE_TIMEZONE="America/Los_Angeles"
SNAP_GFWTZ="America/Los_Angeles"
PENDING_TIMEZONE=""; PENDING_TZ_COUNT=0; TIMEZONE_DETAIL=""
confirm_timezone_candidate "America/New_York" || true
check "第一次时区跳变保留历史基线" "$STABLE_TIMEZONE" "America/Los_Angeles"
check "记录时区候选 1/2" "$PENDING_TZ_COUNT" "1"
check "给出时区复核提示" "$(echo "$TIMEZONE_DETAIL" | grep -c '复核中')" "1"
confirm_timezone_candidate "America/New_York" || true
check "更新稳定时区" "$STABLE_TIMEZONE" "America/New_York"
check "时区候选计数清零" "$PENDING_TZ_COUNT" "0"


printf '%s\n' '⑪ 辅助探针失败时，只更新建议时区，不修改系统时区'
TZ_ONLY_IP="9.8.7.6"
set_sample "" "" "$TZ_ONLY_IP"
MOCK_TZ="America/New_York"
MOCK_CURRENT_TZ="America/Los_Angeles"
run_sample || true
check "第一次时区变化保留历史地址" "$(value "$STATUS" timezone_ip)" "$NEW_IP"
check "记录时区确认 1/2" "$(value "$PROBE_STATE" pending_timezone_count)" "1"
check "第一次不修改系统时区" "$MOCK_CURRENT_TZ" "America/Los_Angeles"
run_sample || true
check "第二次独立确认权威出口" "$(value "$STATUS" timezone_ip)" "$TZ_ONLY_IP"
check "辅助探针波动时仍更新出口时区" "$(value "$STATUS" gfwtz)" "America/New_York"
check "系统时区保持原值" "$MOCK_CURRENT_TZ" "America/Los_Angeles"
check "快照正确展示时区不一致" "$(value "$STATUS" timezone_synced)" "0"

printf '%s\n' '⑫ 系统时区被外部改动后，下一轮检测仍保留用户设置'
MOCK_CURRENT_TZ="Asia/Shanghai"
run_sample || true
check "相同权威出口不自动纠偏" "$MOCK_CURRENT_TZ" "Asia/Shanghai"
check "快照仍展示时区不一致" "$(value "$STATUS" timezone_synced)" "0"
check "默认模式没有时区修改调用" "$([[ ! -s "$APPLY_LOG" ]] && echo yes)" "yes"

printf '%s\n' '⑬ 明确不支持地区只展示出口时区，不自动修改系统时区'
MOCK_COUNTRY=CN; MOCK_TZ=Asia/Shanghai; MOCK_CURRENT_TZ=America/New_York
run_sample || true
run_sample || true
check "不支持地区保留系统时区" "$MOCK_CURRENT_TZ" "America/New_York"
check "状态解释不自动修改" "$(value "$STATUS" timezone_detail | grep -c '不自动修改' || true)" "1"

printf '%s\n' '⑭ 明确确认的修复只在本次执行，不影响后续检测'
MODE=apply; REPAIR_CONFIRMED=1
MOCK_COUNTRY=US; MOCK_TZ=America/New_York; MOCK_CURRENT_TZ=Asia/Shanghai
run_sample || true
run_sample || true
check "确认后允许修改时区（模拟）" "$MOCK_CURRENT_TZ" "America/New_York"
MODE=check; REPAIR_CONFIRMED=0
MOCK_CURRENT_TZ=Asia/Taipei
run_sample || true
check "后续检测不延续修复许可" "$MOCK_CURRENT_TZ" "Asia/Taipei"

printf '%s\n' '⑮ 部分失败时，保留本轮证据，不沿用历史一致'
set_sample "$OLD_IP" "" ""
run_sample || true
check "只有一路成功，结论未知" "$(value "$STATUS" consistent)" unknown
check "失败路不展示历史 IP" "$(value "$STATUS" intl)/$(value "$STATUS" gfw)" "?/?"
check "部分失败标记" "$(value "$STATUS" probe_complete)" 0
set_sample "$OLD_IP" "$NEW_IP" ""
run_sample || true
check "两路不同立即展示分流" "$(value "$STATUS" consistent)" 0
check "展示本轮两路 IP" "$(value "$STATUS" cn)/$(value "$STATUS" intl)" "$OLD_IP/$NEW_IP"
set_sample "$OLD_IP" "$OLD_IP" ""
run_sample || true
check "两路相同但缺一路不能认定一致" "$(value "$STATUS" consistent)" unknown
set_sample "" "" ""
run_sample || true
check "全部失败不能认定一致" "$(value "$STATUS" consistent)" unknown
set_sample "$NEW_IP" "$NEW_IP" "$NEW_IP"
run_sample || true
run_sample || true
check "三路成功相同才认定一致" "$(value "$STATUS" consistent)/$(value "$STATUS" probe_complete)" "1/1"

printf '%s\n' '⑯ 本轮地区确认状态与历史时区分离'
MODE=check; REPAIR_CONFIRMED=0
MOCK_CURRENT_TZ=Asia/Taipei; MOCK_COUNTRY=US; MOCK_TZ=America/Chicago
set_sample "$OLD_IP" "$OLD_IP" "$OLD_IP"
run_sample || true; run_sample || true
check "先建立 Chicago 地区基线" "$(value "$STATUS" region_state)/$(value "$STATUS" gfwtz)" "ok/America/Chicago"
MOCK_TZ=Asia/Taipei; set_sample "$NEW_IP" "$NEW_IP" "$NEW_IP"
run_sample || true
check "换出口第一轮隐藏历史城市" "$(value "$STATUS" region_state)" verifying
check "历史时区保留为参考" "$(value "$STATUS" gfwtz)" America/Chicago
run_sample || true
check "第二轮确认 Taipei" "$(value "$STATUS" region_state)/$(value "$STATUS" gfwtz)" "ok/Asia/Taipei"
MOCK_TZ=""
run_sample || true
check "本轮时区情报失败不能显示旧城市" "$(value "$STATUS" region_state)" unknown
set_sample "$NEW_IP" "$NEW_IP" ""
run_sample || true
check "第三路失败，地区待确认" "$(value "$STATUS" region_state)" unknown
check "地区失败保留确认时间供历史参考" "$([[ -n "$(value "$STATUS" region_last_success)" ]] && echo yes)" yes
check "上述检测不改系统时区" "$MOCK_CURRENT_TZ" Asia/Taipei

printf '%s\n' '⑯-A 不同出口连续返回同一新时区，地区独立确认，出口不提前提交'
MOCK_TZ=Asia/Tokyo
set_sample "$OLD_IP" "$OLD_IP" "$OLD_IP"
run_sample || true
check "新时区只出现一次时仍复核" "$(value "$STATUS" region_state)/$(value "$STATUS" timezone_confirm_count)" verifying/1
MOCK_TZ=""
run_sample || true
check "时区查询失败打断连续计数" "$(value "$STATUS" region_state)/$(value "$STATUS" timezone_confirm_count)" unknown/0
BASELINE=$(cat "$STATE"); NOTICES=$(notification_count)
MOCK_TZ=Asia/Tokyo
set_sample "$NEW_IP" "$NEW_IP" "2001:db8::5"
run_sample || true
check "恢复后重新计算时区确认次数" "$(value "$STATUS" region_state)/$(value "$STATUS" timezone_confirm_count)" verifying/1
set_sample "$NEW_IP" "$NEW_IP" "$NEW_IP"
run_sample || true
check "跨协议轮换 IP 仍可连续确认东京" "$(value "$STATUS" region_state)/$(value "$STATUS" gfwtz)/$(value "$STATUS" timezone_ip)" "ok/Asia/Tokyo/$NEW_IP"
check "地区确认时 IP 独立复核" "$(value "$STATUS" network)/$(value "$STATUS" confirm_count)" verifying/1
set_sample "$NEW_IP" "$NEW_IP" "2001:db8::6"
run_sample || true
check "继续换 IP 仍显示东京" "$(value "$STATUS" region_state)/$(value "$STATUS" gfwtz)/$(value "$STATUS" timezone_ip)" "ok/Asia/Tokyo/2001:db8::6"
check "轮换期间不更新 IP 基线或通知" "$(cat "$STATE")/$(notification_count)" "$BASELINE/$NOTICES"

printf '%s\n' '⑯-B 双栈候选可交替推进，恢复同协议旧值只取消本协议的候选'
(
  # 用独立目录模拟升级，沿用旧版已确认 IPv4 和一次 IPv6 观测。
  DATA_DIR="$TEST_DIR/dual"; mkdir "$DATA_DIR"
  STATE="$DATA_DIR/last_state"; STATUS="$DATA_DIR/status"; PROBE_STATE="$DATA_DIR/probe_state"
  HISTORY="$DATA_DIR/network_history"; NOTIFY_LOG="$DATA_DIR/notifications"
  trap - EXIT
  V6=2001:db8::10; NEXT6=2001:db8::20
  printf '%s\n' "stable_ip=$OLD_IP" stable_consistent=1 network=verifying \
    "pending_key=$V6|1|$OLD_IP|$OLD_IP|$V6" pending_count=1 >"$PROBE_STATE"
  dual_sample() {
    set_sample "$OLD_IP" "$OLD_IP" "$1"
    main >/dev/null || true
  }
  dual_sample "$OLD_IP"
  check "旧 IPv4 立即可用，不打断旧版 IPv6 候选" "$(value "$STATUS" network)/$(value "$PROBE_STATE" pending_count6)" ok/1
  dual_sample "$V6"
  check "升级后两种协议均确认" "$(value "$STATUS" network)/$(value "$STATUS" gfw4)/$(value "$STATUS" gfw6)" "ok/$OLD_IP/$V6"
  dual_sample "$OLD_IP"; dual_sample "$V6"
  check "稳定双栈交替均无需复核" "$(awk -F'|' '$3=="stable"{n++}END{print n+0}' "$HISTORY")/$(notification_count)" 4/0
  dual_sample "$NEW_IP"; dual_sample "$NEXT6"
  check "两个新 IP 均停留在 1/2" "$(value "$PROBE_STATE" pending_count4)/$(value "$PROBE_STATE" pending_count6)/$(notification_count)" 1/1/0
  dual_sample "$OLD_IP"
  check "回到旧 IPv4 只取消 IPv4 候选" "$(value "$PROBE_STATE" pending_count4)/$(value "$PROBE_STATE" pending_count6)/$(value "$STATUS" network)" 0/1/ok
  dual_sample "$NEXT6"
  check "隔着 IPv4 仍能确认 IPv6，通知只对比同协议地址" "$(cat "$NOTIFY_LOG")" "出口 IP 变化|$V6 → $NEXT6"
  check "历史标记同协议旧地址" "$(awk -F'|' 'END{print $5,$37}' "$HISTORY")" "1 $V6"
  dual_sample "$NEW_IP"; dual_sample "$NEXT6"
  check "IPv6 正常刷新，IPv4 仍需第二次" "$(value "$STATUS" network)/$(value "$STATUS" gfw4)/$(value "$PROBE_STATE" pending_count4)" "ok/$OLD_IP/1"
  dual_sample "$NEW_IP"; dual_sample "$NEXT6"; dual_sample "$NEW_IP"
  check "IPv4 真实变化只通知一次" "$(grep -c "^出口 IP 变化|$OLD_IP → $NEW_IP$" "$NOTIFY_LOG")" 1
  check "两次真实换 IP 和一次冲突，不反复告警" "$(awk -F'|' '$5==1{n++}END{print n+0}' "$HISTORY")/$(notification_count)" 2/3
  dual_sample "$V6"; dual_sample ""; dual_sample "$V6"
  check "检测失败打断新地址确认" "$(value "$STATUS" network)/$(value "$STATUS" gfw6)/$(value "$PROBE_STATE" pending_count6)" "verifying/$NEXT6/1"
  exit "$FAIL"
) || FAIL=1

printf '%s\n' '⑰ 手动等待检测锁，后台仍跳过'
(
  WAIT_FOR_LOCK=1
  mkdir "$LOCK_DIR"
  sleep() { rmdir "$LOCK_DIR"; }
  acquire_lock || exit 1
  [[ -d "$LOCK_DIR" ]] || exit 1
  release_lock
) || FAIL=1

printf '%s\n' '⑱ 六秒慢响应允许成功，使用真实参数解析的离线桩'
(
  curl() {
    while [[ "$1" != -o ]]; do shift; done
    if [[ "${!#}" == https://primary.test/ip ]]; then
      printf '0.01|0|0|0.50|000'
      return 35
    fi
    echo "192.0.2.10" >"$2"
    printf '0.01|0.1|0.2|0.25|200'
  }
  result=$(get_first_ip https://primary.test/ip https://backup.test/ip) || exit 1
  check "TLS 失败后继续尝试备用接口并累计耗时" "$result" "192.0.2.10|0.01|0.1|0.2|0.750000|200"
  result=$(get_first_ip https://primary.test/ip) && exit 1
  check "保留实际 curl 错误码和失败耗时" "$result" "?|0|0|0|0.500000|000|primary.test 网络请求失败（curl 35）"
  exit "$FAIL"
) || FAIL=1
(
  curl() {
    local connect=0 maximum=0 output=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --connect-timeout) connect="$2"; shift ;;
        --max-time) maximum="$2"; shift ;;
        -o) output="$2"; shift ;;
      esac
      shift
    done
    [[ "$connect" == 10 && "$maximum" == 12 ]] || return 28
    sleep 6
    printf '%s\n' 5.6.7.8 >"$output"
    printf '%s\n' '0.010|6.000|6.010|6.020|200'
  }
  result=$(get_first_ip https://offline.test/ip) || exit 1
  [[ "$result" == '5.6.7.8|0.010|6.000|6.010|6.020000|200' ]] || exit 1
) && echo '  ✓ 六秒响应成功，参数为连接 10 秒 / 总计 12 秒' || FAIL=1

MOCK_TZ=Asia/Taipei
set_sample "$NEW_IP" "$NEW_IP" "2001:0DB8::1"
run_sample || true; run_sample || true
check "跨协议切换不计为换 IP" "$(awk -F'|' 'END {print $5}' "$HISTORY")" 0
check "双栈按协议分别判定" "$(value "$STATUS" ipv4_state)/$(value "$STATUS" ipv6_state)/$(value "$STATUS" consistent)" match/single/1
check "第三路 IPv6 可确认时区" "$(value "$STATUS" region_state)/$(value "$STATUS" timezone_ip)" ok/2001:db8::1
set_sample "2001:db8::2" "$NEW_IP" "2001:db8::1"
run_sample || true
check "IPv6 同协议冲突" "$(value "$STATUS" ipv6_state)/$(value "$STATUS" consistent)" conflict/0
set_sample "2001:db8::1" "" "$NEW_IP"
run_sample || true
check "双栈缺一路不可确认" "$(value "$STATUS" consistent)" unknown
(
  curl() {
    while [[ "$1" != -o ]]; do shift; done
    printf '%s\n' "$BODY" >"$2"
    printf '0|0|0|1|200'
    return "$RC"
  }
  RC=0; BODY=$'ip=2001:DB8::1\nloc=TW'
  result=$(get_first_ip https://www.cloudflare.com/cdn-cgi/trace)
  [[ "$result" == "2001:db8::1|"* ]] || exit 1
  BODY='ip=999.1.2.3'
  result=$(get_first_ip https://www.cloudflare.com/cdn-cgi/trace)
  [[ "$result" == *"地址解析失败" ]] || exit 1
  RC=28; result=$(get_first_ip https://offline.test/ip)
  [[ "$result" == *"请求超时" ]] || exit 1
) && echo "  ✓ 双栈解析、无效地址和超时分类" || FAIL=1

printf '%s\n' '⑲ AI 专线异常只影响自己的线路，不影响出口、地区和 Google'
set_sample "$NEW_IP" "$NEW_IP" "$NEW_IP"
MOCK_TRACE="<html>Sign in</html>"
run_sample || true; run_sample || true
check "200 登录页不能算成功" "$(value "$STATUS" ai_error)" "Grok trace 响应无效"
check "失败时清除上一轮 AI 出口和国家" "$(value "$STATUS" ai_ip)/$(value "$STATUS" ai_country)" "?/?"
check "失败只计入 AI 专线" "$(awk -F'|' 'END {print $7 $9 $11 $13 $31}' "$HISTORY")" "11110"
check "出口仍然完整" "$(value "$STATUS" network)/$(value "$STATUS" region_state)/$(value "$STATUS" probe_complete)" "ok/ok/1"
for MOCK_TRACE in $'h=grok.com\nip=999.0.0.1\nloc=US' $'h=grok.com\nip=192.0.2.1\ncolo=IAD' \
                  $'h=grok.com\nip=192.0.2.1\nloc=USA' $'h=grok.com\nip=192.0.2.1\nloc=US\nloc=JP'; do
  rc=0; payload=$(grok_trace) || rc=$?
  parse_web_route AI "$rc" "$payload"
  check "拒绝地址或国家无效的 trace" "$AI_OK/$AI_IP/$AI_COUNTRY" "0/?/?"
done
MOCK_TRACE=$'h=grok.com\nip=2001:0DB8::1\nloc=JP\n'; MOCK_AI_CODE=302
run_sample || true
check "不跟随 AI 专线跳转" "$(value "$STATUS" ai_error)" "HTTP 302"
MOCK_AI_CODE=000; MOCK_AI_RC=28
run_sample || true
check "AI 专线超时" "$(value "$STATUS" ai_error)" "请求超时"
check "超时不复用响应内容" "$(value "$STATUS" ai_ip)/$(value "$STATUS" ai_country)" "?/?"
MOCK_AI_CODE=200; MOCK_AI_RC=0
run_sample || true
check "AI 专线恢复并清除错误" "$(value "$STATUS" ai)/$(value "$STATUS" ai_error)" "可达/"
check "AI 专线支持 IPv6" "$(value "$STATUS" ai_ip)/$(value "$STATUS" ai_country)" "2001:db8::1/JP"
check "AI 专线响应文件已清理" "$(find "$TEST_DIR" -name '.ai.*' | wc -l | tr -d ' ')" "0"

if [[ $FAIL -eq 0 ]]; then
  echo
  echo "全部通过"
else
  echo
  echo "存在失败"
fi
exit $FAIL
