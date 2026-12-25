#!/bin/bash
# cc-check.sh 评分逻辑自测: 不联网，直接喂信号给 compute_score 断言分数与建议。
set -uo pipefail
TEST_DATA_DIR=$(mktemp -d "${TMPDIR:-/tmp}/cc-score.XXXXXX")
export CC_DATA_DIR="$TEST_DATA_DIR"
export CC_CHECK_SELFTEST=1
# 手动指引用例只验证输出，禁止调用真实系统弹窗。
export CC_GUI=1
source "$(dirname "$0")/cc-check.sh"
trap 'rm -rf "$TMP" "$TEST_DATA_DIR"' EXIT

FAIL=0
check() { # check <描述> <实际> <期望>
  if [[ "$2" == "$3" ]]; then echo "  ✓ $1"; else echo "  ✗ $1: 实际=$2 期望=$3"; FAIL=1; fi
}

# 评分测试必须完全离线；WebRTC 泄漏归属查询固定返回 US。
ip_country_code() { printf '%s\n' US; }

# 一个"完美环境"的基线，各用例只覆盖自己关心的字段
base_signals() {
  unset IP_API_COUNTRY
  COUNTRY=US; COUNTRY2=US; COUNTRY3=US; COUNTRY4=US; COUNTRY_NAME=美国; CITY=LA; ISP=Comcast; ASN=AS7922; LATITUDE=34.0522; LONGITUDE=-118.2437
  INTEL_SOURCES="ip-api:US,ipinfo:US,ipwho:US,ip.sb:US"; INTEL_COUNT=4
  HOSTING=0; PROXY=0
  API_CODE=401; WEB_CODE=200; API_REGION_BLOCK=0
  CF_COLO=LAX; CF_LOC=US; CF_IP=1.2.3.4; CF_WARP=off; PROBE_IP=1.2.3.4; CN_IP=1.2.3.4; INTL_IP=1.2.3.4
  CONSISTENT=1; SYS_TZ=America/Los_Angeles; GFW_TZ=America/Los_Angeles
  TZ_SELF_CONSISTENT=1; TZ_OFFSET=-0700; TZ_ABBR=PDT
  SYS_LOCALE=en_US; SYS_LANG=en; LOCALE_CC=US
  PROXY_MODE="TUN 全局"; PAC_ON=0
  DNS_VERDICT="正常(Cloudflare)"; DNS_RESULT=104.18.1.1; DNS_SCOPE="本地/代理接管"; DNS_SERVERS="1.1.1.1 8.8.8.8 "
  CLAUDE_BASE=""; CLAUDE_VER=test
  IP_CHANGES=0; VM_HOST=物理机
  BR_OK=1; BR_TZ=America/Los_Angeles; BR_LANGS=en-US,en; BR_LOCALE=en-US
  BR_RTC=1.2.3.4; BR_RTC_STATUS=ok; BR_RTC_SUPPORTED=1; BR_RTC_CANDIDATES=2; BR_RTC_PUBLIC_COUNT=1
  BR_RTC_MS=350; BR_RTC_ERROR=""; BR_WEBGL="Apple M1"; BR_FONTS="PingFang SC"; BR_LOCALE=en-US
  SITE_CODE=200; IPV6=""; IPV6_CC=""; IPV6_STATUS=""; IPV6_ORIGIN=""; SYS_LANGS=en-US
  OS_VER="macOS 26.6"; BR_SOURCE=browser; BR_UA=Chrome; BR_UA_JS=Chrome
  BR_CH_UA=Chromium; BR_CH_PLAT=macOS; BR_ACCEPT=en-US; BR_UAD_PLAT=macOS; BR_UAD_BRANDS=Chromium
  BR_SF_SITE=same-origin; BR_SF_MODE=cors; BR_SF_DEST=empty
}

echo "① 完美环境 => 100 分且无问题"
base_signals; compute_score
check "满分" "$SCORE" 100
check "无问题" "$ISSUES" ""
check "26 项信号" "${#SIGNALS[@]}" 26
check "满分环境风险档位" "$RISK_LEVEL/$SAFE_USE" "安全/1"

echo "② 权重表合计必须正好 100(防止加信号时算错总分)"
total=0; for r in "${SIGNALS[@]}"; do IFS='~' read -r _ _ w _ _ <<<"$r"; total=$((total+w)); done
check "权重合计" "$total" 100

base_signals; CF_IP=2001:db8::1; IPV6="$CF_IP"; IPV6_CC=US; IPV6_STATUS=ok; compute_score
check "Cloudflare 与 IPv6 匹配不误报多层代理" "$SCORE/$ISSUES" "100/"
CF_IP=2001:db8::2; compute_score
check "同协议地址不同仍提示" "$(printf '%s' "$ISSUES" | grep -c '同协议出口地址不同')" 1
base_signals; CF_IP=2001:db8::1; compute_score
check "没有同族参考时不声称存在额外代理" "$ISSUES" ""

echo "③ 国内直连(CN/API403/三路不一致/国内DNS/中文区域) => 高风险"
base_signals
COUNTRY=CN; COUNTRY2=CN; API_CODE=403; WEB_CODE=403; CONSISTENT=0
SYS_TZ=Asia/Shanghai; GFW_TZ=America/New_York; SYS_LOCALE=zh_CN; SYS_LANG=zh; LOCALE_CC=CN
DNS_SCOPE="国内公共DNS(114.114.114.114)"; HOSTING=1; PROXY_MODE=直连
compute_score
check "不服务地区给出具体说明" "$(echo "$VERDICT" | grep -c "中国大陆：Anthropic 未在此开放服务")" 1
check "评级高风险" "$GRADE" 高风险
check "点名不支持地区" "$(echo "$ISSUES" | grep -c '不在 Anthropic 服务范围')" 1
check "点名 DNS 泄漏国内" "$(echo "$ISSUES" | grep -c 'DNS 查询泄漏到国内')" 1

echo "④ 典型代理用户(美国机房/时区没跟上/中文区域/DNS走国内) => 良好且时区可修"
base_signals
HOSTING=1; SYS_TZ=Asia/Shanghai; GFW_TZ=America/New_York
SYS_LOCALE=zh_CN; SYS_LANG=zh; LOCALE_CC=CN
DNS_SCOPE="国内公共DNS(223.5.5.5)"; IPV6="2408:8207::1"; IPV6_CC=CN
compute_score
check "标记时区可修" "$FIXABLE_TZ" America/New_York
check "分数 70-84" "$([[ $SCORE -ge 70 && $SCORE -lt 85 ]] && echo yes)" yes
check "评级为有风险(不能叫良好)" "$GRADE" 有风险

echo "⑤ 修好时区后应加满 5 分"
before=$SCORE; SYS_TZ=America/New_York; compute_score
check "分数 +5" "$SCORE" "$((before + 5))"
check "时区不再可修" "$FIXABLE_TZ" ""

echo "⑥ PAC 分流 + 同协议出口不同 + 情报冲突 => 各自扣分并给建议"
base_signals
PAC_ON=1; PROXY_MODE="系统 HTTP 代理 + PAC 分流"; CF_IP=9.9.9.9; COUNTRY2=JP
compute_score
check "点名 PAC" "$(echo "$ISSUES" | grep -c 'PAC 自动分流')" 1
check "提示同协议出口不同" "$(echo "$ISSUES" | grep -c '同协议出口地址不同')" 1
check "点名情报冲突" "$(echo "$ISSUES" | grep -c 'IP 情报库对同一出口.*国家码判定不一致')" 1

echo "⑦ DNS 被污染 => 扣满 6 分"
base_signals; compute_score; full=$SCORE
DNS_VERDICT="被污染(指向私有地址)"; DNS_RESULT=127.0.0.1; compute_score
check "扣 6 分" "$SCORE" "$((full - 6))"

echo "⑧ 已配中转时 API 直连不通只扣一半"
base_signals; API_CODE=000; CLAUDE_BASE="https://relay.example.com"; compute_score
check "提示中转可忽略" "$(echo "$FIXES" | grep -c '只用中转可忽略')" 1
base_signals; API_CODE=000; compute_score
check "无中转则明确报连不上" "$(echo "$ISSUES" | grep -c '连不上(超时/DNS 污染)')" 1

echo "⑨ 情报接口全挂(国家未知) => 不至于判死"
base_signals; COUNTRY=""; COUNTRY2=""; COUNTRY3=""; COUNTRY4=""; INTEL_SOURCES=""; INTEL_COUNT=0; CF_LOC=""; CF_IP=""; HOSTING=-1; compute_score
check "仍有分" "$([[ $SCORE -gt 40 ]] && echo yes)" yes

echo "⑩ WebRTC 暴露了另一个出口 => 扣满 6 分并给建议"
base_signals; compute_score; full2=$SCORE
BR_RTC=8.8.8.8; compute_score
check "扣 6 分" "$SCORE" "$((full2 - 6))"
check "点名 UDP 绕过代理" "$(echo "$ISSUES" | grep -c 'UDP 绕过了代理')" 1

echo "⑪ 浏览器信号没采集到 => 给部分分而不是判零"
base_signals; BR_OK=0; compute_score
check "浏览器组拿到 11/17" "$(t=0; for r in "${SIGNALS[@]}"; do IFS='~' read -r g _ _ p _ <<<"$r"; [[ $g == 浏览器 ]] && t=$((t+p)); done; echo $t)" 11
check "不产生误报问题" "$(echo "$ISSUES" | grep -c 浏览器)" 0

echo "⑫ TUN 全局下 DNS 走隧道，不该按泄漏扣满分"
base_signals; DNS_SCOPE="国内公共DNS(223.5.5.5)"; PROXY_MODE="TUN 全局"; compute_score
tun_dns=$(for r in "${SIGNALS[@]}"; do IFS='~' read -r g l _ p _ <<<"$r"; [[ $l == "DNS 出口" ]] && echo $p; done)
check "TUN 下拿 2/4" "$tun_dns" 2
base_signals; DNS_SCOPE="国内公共DNS(223.5.5.5)"; PROXY_MODE="直连"; compute_score
plain_dns=$(for r in "${SIGNALS[@]}"; do IFS='~' read -r g l _ p _ <<<"$r"; [[ $l == "DNS 出口" ]] && echo $p; done)
check "非 TUN 下扣光" "$plain_dns" 0

echo "⑬ IPv6 出口与 IPv4 不同地区 => 扣满 3 分并点名"
base_signals; compute_score; f6=$SCORE
IPV6="2408:8207::1"; IPV6_CC=CN; IPV6_STATUS=ok; IPV6_ORIGIN=local; compute_score
check "扣 3 分" "$SCORE" "$((f6 - 3))"
check "点名 IPv6 暴露" "$(echo "$ISSUES" | grep -c '代理没接管 IPv6')" 1
check "确认不一致属关键项失败" "$GRADE/$SAFE_USE" "有风险/0"
base_signals; IPV6="2408:8207::1"; IPV6_CC=CN; IPV6_STATUS=ok; IPV6_ORIGIN=upstream; compute_score
check "上游 IPv6 不一致同样扣满" "$SCORE" "$((f6 - 3))"
check "上游地址不冒充本机直连" "$(echo "$ISSUES" | grep -c '代理没接管 IPv6' || true)/$(echo "$ISSUES" | grep -c '来自代理节点或上游')" "0/1"
base_signals; IPV6="2606:4700::1"; IPV6_CC=US; compute_score
check "同地区不扣分" "$SCORE" "$f6"
base_signals; IPV6_STATUS=failed; compute_score
check "探测未完成只给部分分" "$SCORE" "$((f6 - 1))"
check "探测未完成不算关键项失败" "$GRADE/$SAFE_USE" "优秀/1"
check "探测未完成不显示无泄漏面" "$(for r in "${SIGNALS[@]}"; do [[ $r == *"IPv6 出口"* ]] && echo "${r##*~}"; done)" "探测未完成"
base_signals; IPV6="2001:db8::1"; IPV6_CC=""; IPV6_STATUS=ok; compute_score
check "归属未知不算关键项失败" "$GRADE" 优秀

echo "⑭ 三路不一致要硬降级，不能因为分数高就叫「良好」"
base_signals; CONSISTENT=0; compute_score
check "评级为风险" "$GRADE" 风险
check "点名分流" "$(echo "$VERDICT" | grep -c "出口 IP 分流")" 1
check "三路不一致硬降级不受分数影响" "$([[ $SCORE -ge 70 ]] && echo yes)" yes
check "三路不一致显示高风险" "$RISK_LEVEL/$SAFE_USE" "高风险/0"

echo "⑮ 85-89 分不算可用(绿档门槛是 90)"
base_signals; compute_score
# 造一个 87 分左右的环境: 时区不匹配扣 5 分 + 语言变体扣 1 分
SYS_TZ=Asia/Shanghai; GFW_TZ=America/New_York; SYS_LOCALE=zh_CN; SYS_LANG=zh; LOCALE_CC=CN; HOSTING=1
compute_score
check "85-89 分不叫优秀" "$([[ $SCORE -ge 85 && $SCORE -lt 90 && $GRADE != 优秀 ]] && echo yes || echo "$SCORE/$GRADE")" yes
check "关键时区冲突即使 85-89 分仍是高风险" "$RISK_LEVEL/$SAFE_USE" "高风险/0"
SCORE=87; GRADE="有风险"; COUNTRY=US; classify_risk ""
check "无关键项失败的 85-89 分显示低风险" "$RISK_LEVEL/$SAFE_USE" "低风险/0"

echo "⑯ WebRTC 明确完成且无公网候选 => 满分"
base_signals; BR_RTC=""; BR_RTC_STATUS=none; BR_RTC_PUBLIC_COUNT=0; compute_score
check "无公网候选不扣分" "$SCORE" 100
check "显示明确完成" "$(for r in "${SIGNALS[@]}"; do IFS='~' read -r _ l _ _ v <<<"$r"; [[ $l == 'WebRTC 出口' ]] && echo "$v"; done)" "检测完成，无公网候选"

echo "⑰ WebRTC 超时 => 中性扣 2 分但不按确认泄漏一票否决"
base_signals; BR_RTC=""; BR_RTC_STATUS=timeout; BR_RTC_PUBLIC_COUNT=0; compute_score
check "超时按中性分" "$SCORE" 98
check "超时不是确认泄漏" "$(echo "$VERDICT" | grep -c '关键项未达标.*WebRTC' || true)" 0

echo "⑱ 四家 IP 情报国家码一致 => 3 分全拿"
base_signals; compute_score
intel_points=$(for r in "${SIGNALS[@]}"; do IFS='~' read -r _ l _ p v <<<"$r"; [[ $l == '多源情报一致' ]] && echo "$p|$v"; done)
check "情报一致得满分" "$intel_points" "3|4/4 · US"

echo "⑲ 国家码大小写规范化，不产生假冲突"
base_signals; COUNTRY2=us; COUNTRY3=Us; COUNTRY4=uS; compute_score
intel_points=$(for r in "${SIGNALS[@]}"; do IFS='~' read -r _ l _ p v <<<"$r"; [[ $l == '多源情报一致' ]] && echo "$p|$v"; done)
check "大小写统一后仍一致" "$intel_points" "3|4/4 · US"

echo "⑳ HTTP UA 与 JavaScript UA 冲突 => Client Hints 扣满"
base_signals; BR_UA_JS=Safari; compute_score
ch_points=$(for r in "${SIGNALS[@]}"; do IFS='~' read -r _ l _ p _ <<<"$r"; [[ $l == 'Client Hints' ]] && echo "$p"; done)
check "UA 冲突得 0 分" "$ch_points" 0
check "UA 冲突给出问题" "$(echo "$ISSUES" | grep -c 'User-Agent 与 JavaScript' || true)" 1

echo "㉑ HTTP 与 JavaScript 首选语言冲突 => 语言首标扣满"
base_signals; BR_ACCEPT=zh-CN; BR_LANGS=en-US,en; compute_score
lang_points=$(for r in "${SIGNALS[@]}"; do IFS='~' read -r _ l _ p _ <<<"$r"; [[ $l == 'HTTP 语言首标' ]] && echo "$p"; done)
check "语言头冲突得 0 分" "$lang_points" 0
check "语言头冲突给出问题" "$(echo "$ISSUES" | grep -c 'Accept-Language 与 navigator.languages' || true)" 1

echo "㉑-A 台湾繁体中文画像完整匹配 => 100 分且不建议英文"
base_signals
COUNTRY=TW; COUNTRY2=TW; COUNTRY3=TW; COUNTRY4=TW; COUNTRY_NAME=台湾; CITY=Taipei
CF_LOC=TW; SYS_TZ=Asia/Taipei; GFW_TZ=Asia/Taipei; SYS_LOCALE=zh_TW; SYS_LANG=zh; SYS_LANGS=zh-TW,en-US; LOCALE_CC=TW
BR_TZ=Asia/Taipei; BR_LANGS=zh-TW,en-US; BR_LOCALE=zh-TW; BR_ACCEPT=zh-TW,zh
compute_score
check "台湾匹配满分" "$SCORE" 100
check "台湾不再要求英文" "$(printf '%s|%s' "$ISSUES" "$FIXES" | grep -ci 'en-US\|English' || true)" 0

echo "㉑-B 台湾出口使用英语 => 兼容且不扣风险分"
BR_LANGS=en-US,en; BR_LOCALE=en-US; BR_ACCEPT=en-US,en; compute_score
check "台湾英语兼容" "$SCORE" 100

echo "㉑-C 台湾出口使用简体中文 => 推荐 zh-TW 而不是英文"
BR_LANGS=zh-CN,zh; BR_LOCALE=zh-CN; BR_ACCEPT=zh-CN,zh; compute_score
check "台湾简体浏览器被识别" "$(echo "$ISSUES" | grep -c '简体.*TW\|zh-CN.*TW' || true)" 1
check "台湾冲突建议 zh-TW" "$(echo "$FIXES" | grep -c 'zh-TW' || true)" 1
check "台湾冲突不建议英文" "$(echo "$FIXES" | grep -ci 'en-US\|English' || true)" 0

echo "㉑-D 同为中文但地区变体不同 => HTTP 与 JavaScript 仍算冲突"
BR_LANGS=zh-TW,zh; BR_LOCALE=zh-TW; BR_ACCEPT=zh-CN,zh; compute_score
lang_points=$(for r in "${SIGNALS[@]}"; do IFS='~' read -r _ l _ p _ <<<"$r"; [[ $l == 'HTTP 语言首标' ]] && echo "$p"; done)
check "中文变体请求头冲突得 0 分" "$lang_points" 0

echo "㉑-E 系统区域只在支持地区且多源国家一致时允许自动修复"
base_signals; SYS_LOCALE=zh_CN; SYS_LANG=zh; SYS_LANGS=zh-CN; LOCALE_CC=CN; compute_score
check "一致情报允许修系统区域" "$FIXABLE_LOCALE" US
check "系统区域进入一键修复" "$(fixable_list | grep -c '系统区域' || true)" 1
COUNTRY2=JP; compute_score
check "国家归属分歧禁止修系统区域" "$FIXABLE_LOCALE" ""

echo "㉑-F 不支持地区不自动跟随时区"
base_signals; COUNTRY=CN; COUNTRY2=CN; COUNTRY3=CN; COUNTRY4=CN
SYS_TZ=America/Los_Angeles; GFW_TZ=Asia/Shanghai; compute_score
check "不支持地区没有时区自动修复" "$FIXABLE_TZ" ""

echo "㉑-G 普通公共 DNS 修复不得冒充加密 DNS"
base_signals; DNS_SCOPE="国内公共DNS(223.5.5.5)"; compute_score
check "DNS 修复名称准确" "$(fixable_list)" "DNS 设置"

echo "㉒ IP 情报响应解析 => 四家来源统一成 ISO 国家码"
cat >"$TMP/ipapi" <<'JSON'
{"status":"success","country":"United States","countryCode":"us","city":"Los Angeles","isp":"ISP A","org":"Org A","as":"AS1","hosting":false,"proxy":false}
JSON
cat >"$TMP/ipinfo" <<'JSON'
{"country":"US","org":"Org B","city":"San José"}
JSON
cat >"$TMP/ipwho" <<'JSON'
{"success":true,"country_code":"Us","latitude":34.0522,"longitude":-118.2437,"connection":{"org":"Org C"}}
JSON
cat >"$TMP/ipsb" <<'JSON'
{"country_code":"uS","organization":"Org D"}
JSON
: >"$TMP/cftrace"; echo 401 >"$TMP/apicode"; echo 200 >"$TMP/webcode"; echo 200 >"$TMP/sitecode"; : >"$TMP/ipv6"; : >"$TMP/apibody"
parse_net
check "解析四家来源" "$INTEL_SOURCES" "ip-api:US,ipinfo:US,ipwho:US,ip.sb:US"
check "有效来源数" "$INTEL_COUNT" 4
check "主国家码规范化" "$COUNTRY" US
check "优先沿用主来源城市" "$CITY" "Los Angeles"
check "解析经纬度" "$LATITUDE,$LONGITUDE" "34.0522,-118.2437"

# 删除主来源后，回退的显示值不能再充当一票。
: >"$TMP/ipapi"; : >"$TMP/ipwho"; : >"$TMP/ipsb"
SYS_LOCALE=zh_TW; LOCALE_CC=TW
parse_net; compute_score
check "单源回退仅显示归属，不能确认区域" "$COUNTRY/$INTEL_COUNT/$COUNTRY_CONFIRMED/$FIXABLE_LOCALE" US/1/0/
check "回退城市保留接口原文" "$CITY" "San José"
check "单源只计一次" "$(printf '%s\n' "${SIGNALS[@]}" | grep -c '多源情报一致~3~1~仅 1/4')" 1
printf '%s\n' '{"country_code":"US"}' >"$TMP/ipsb"
parse_net; compute_score
check "两个真实来源一致才允许修复" "$INTEL_COUNT/$COUNTRY_CONFIRMED/$FIXABLE_LOCALE" 2/1/US
printf '%s\n' '{"country_code":"JP"}' >"$TMP/ipsb"
parse_net; compute_score
check "回退后来源冲突仍禁止修复" "$COUNTRY_CONFIRMED/$FIXABLE_LOCALE" 0/
base_signals

echo "㉓ 出口稳定性只统计已确认变化，不统计失败/恢复"
now=$(date +%s); old=$((now - 90000))
cat >"$NETWORK_HISTORY" <<EOF
${old}|4|stable|1.1.1.1|1|1|1|1|1|1|1|1|1
$((now - 120))|50|failure|1.1.1.1|0|10|0|10|0|10|0|10|0
$((now - 60))|5|verifying|1.1.1.1|0|1|1|1|1|1|1|1|1
$((now - 1))|4|stable|2.2.2.2|1|1|1|1|1|1|1|1|1
${now}|4|stable|2001:db8::1|1|1|1|1|1|1|1|1|1
EOF
parse_stability
check "24h 仅统计一次确认变化" "$IP_CHANGES" 1
awk -v now="$now" 'BEGIN{printf "%s|1|stable|3.3.3.3|1",now; for(i=6;i<=35;i++)printf "|1"; print "|grok|2.2.2.2"}' >>"$NETWORK_HISTORY"
parse_stability
check "中间有 IPv6 样本仍统计已确认的 IPv4 换 IP" "$IP_CHANGES" 2

echo "㉔ 总评分单次探测失败保留上次有效分数，连续两次才发布"
rm -f "$CSTATUS" "$CCANDIDATE" "$CPROBE_STATE"
base_signals; compute_score; build_gains; publish_cstatus
check "先写入健康基线" "$(status_value "$CSTATUS" score)" 100
base_signals; API_CODE=000; WEB_CODE=000; compute_score; build_gains
candidate_score=$SCORE
publish_cstatus || true
check "第一次失败仍显示旧分数" "$(status_value "$CSTATUS" score)" 100
check "第一次标记复核中" "$(status_value "$CPROBE_STATE" state)" verifying
check "候选分数单独保存" "$(status_value "$CCANDIDATE" score)" "$candidate_score"
publish_cstatus || true
check "第二次失败才发布低分" "$(status_value "$CSTATUS" score)" "$candidate_score"
check "第二次标记波动" "$(status_value "$CPROBE_STATE" state)" unstable
base_signals; compute_score; build_gains; publish_cstatus
check "恢复后立即发布健康分数" "$(status_value "$CSTATUS" score)" 100
check "恢复后清零状态" "$(status_value "$CPROBE_STATE" state)/$(status_value "$CPROBE_STATE" failure_count)" "ok/0"
check "候选文件已清理" "$([[ -e "$CCANDIDATE" ]] && echo yes || echo no)" no

echo "㉕ 已确认的关键风险即使伴随超时也必须立即发布"
base_signals; compute_score; build_gains; publish_cstatus
base_signals; COUNTRY=CN; COUNTRY2=CN; COUNTRY3=CN; COUNTRY4=CN; API_CODE=000; compute_score; build_gains
confirmed_score=$SCORE
publish_cstatus || true
check "不被旧高分掩盖" "$(status_value "$CSTATUS" score)" "$confirmed_score"
check "已确认风险不进入复核" "$(status_value "$CPROBE_STATE" state)" ok

echo "㉖ 完整报告状态包含 DNS、Cloudflare、IPv6 和三端连通证据"
base_signals; IPV6="2001:db8::1"; IPV6_CC=US; compute_score; build_gains; write_cstatus
check "写入 DNS 服务器" "$(status_value "$CSTATUS" dnsservers)" "1.1.1.1 8.8.8.8 "
check "写入 DNS 应答" "$(status_value "$CSTATUS" dnsanswer)" "104.18.1.1"
check "写入 Cloudflare 来源" "$(status_value "$CSTATUS" cfip)/$(status_value "$CSTATUS" cfloc)/$(status_value "$CSTATUS" cfwarp)" "1.2.3.4/US/off"
check "写入出口坐标" "$(status_value "$CSTATUS" latitude),$(status_value "$CSTATUS" longitude)" "34.0522,-118.2437"
check "写入 IPv6 证据" "$(status_value "$CSTATUS" ipv6)/$(status_value "$CSTATUS" ipv6country)" "2001:db8::1/US"
check "写入网站连通状态" "$(status_value "$CSTATUS" api)/$(status_value "$CSTATUS" web)/$(status_value "$CSTATUS" site)" "401/200/200"
check "写入风险档位和使用结论" "$(status_value "$CSTATUS" risklevel)/$(status_value "$CSTATUS" safeuse)" "安全/1"

echo "㉗ 无法自动完成的代理/DNS 项仍展示可点击修复指引"
base_signals; PROXY_MODE="直连"; DNS_SCOPE="境外/自定义(8.8.8.8)"; compute_score; AUTO_FIXED_ITEMS=""
guide=$(show_manual_guide 0 2>/dev/null)
check "保留代理形态手动指引" "$(echo "$guide" | grep -c '代理形态' || true)" 1
check "保留 DNS 出口手动指引" "$(echo "$guide" | grep -c 'DNS 出口' || true)" 1

echo "㉙ 评分读取本轮三路结果，不采信历史一致或过期快照"
: >"$STATUS"
refresh_base
check "没有检测数据不误报分流" "$CONSISTENT" unknown
printf '%s\n' 'consistent=1' 'network=unstable' 'cn=1.2.3.4' 'intl=1.2.3.4' 'gfw=1.2.3.4' >"$STATUS"
read_status
check "旧版失败快照不能认定一致" "$CONSISTENT" unknown
base_signals; CONSISTENT=unknown; compute_score
check "未完成不能获得三路满分" "$SCORE" 94
check "未知结果不误报分流" "$VERDICT" "三路出口检测未完成或已过期，无法确认当前一致性"
check "未完成不冒充已确认分流" "$(printf '%s' "$ISSUES" | grep -c '三路出口 IP 不一致' || true)" 0
publish_cstatus || true
check "未知状态及时发布，不保留旧一致" "$(status_value "$CSTATUS" consistent)" unknown
printf '%s\n' 'consistent=0' 'network=unstable' 'probe_complete=0' 'cn=1.2.3.4' 'intl=5.6.7.8' 'gfw=?' >"$STATUS"
read_status
check "部分失败仍保留已发现分流" "$CONSISTENT" 0
printf '%s\n' 'consistent=1' 'network=ok' 'probe_complete=1' 'cn=1.2.3.4' 'intl=1.2.3.4' 'gfw=1.2.3.4' >"$STATUS"
read_status
check "本轮三路成功允许一致" "$CONSISTENT" 1
printf '%s\n' 'gfw4=1.2.3.4' 'gfw6=2001:db8::1' >>"$STATUS"
read_status
write_cstatus "$CSTATUS"
check "评分保留体检时的双栈基线" "$(status_value "$CSTATUS" gfw4)/$(status_value "$CSTATUS" gfw6)" "1.2.3.4/2001:db8::1"
touch -t 202001010000 "$STATUS"
read_status
check "过期快照不能认定一致" "$CONSISTENT/$NETWORK_STATE" "unknown/stale"
base_signals

echo "㉚ 手动体检强制刷新近期失败快照，等待新结果再读取"
SAVED_TZ_SCRIPT="$TZ_SCRIPT"; TZ_SCRIPT="$TEST_DATA_DIR/network-stub.sh"
cat >"$TZ_SCRIPT" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >"$CC_DATA_DIR/refresh-args"
sleep 0.1
printf '%s\n' 'consistent=0' 'network=ok' 'probe_complete=1' 'region_state=ok' 'cn=1.2.3.4' 'intl=5.6.7.8' 'gfw=5.6.7.8' 'gfwtz=Asia/Taipei' >"$CC_DATA_DIR/status"
exit 1
STUB
printf '%s\n' 'consistent=unknown' 'network=unstable' 'region_state=unknown' 'gfwtz=America/Chicago' >"$STATUS"
FORCE_REFRESH=0; refresh_base
check "后台不重复执行近期快照" "$([[ ! -e "$TEST_DATA_DIR/refresh-args" ]] && echo yes)" yes
check "历史时区不进入当前体检" "$GFW_TZ" ""
FORCE_REFRESH=1; refresh_base
check "手动明确要求新检测并等待锁" "$(cat "$TEST_DATA_DIR/refresh-args")" "--check --wait-lock"
check "评分读取刷新完成后的新出口" "$GFW_IP/$CONSISTENT/$GFW_TZ" "5.6.7.8/0/Asia/Taipei"
FORCE_REFRESH=0; TZ_SCRIPT="$SAVED_TZ_SCRIPT"; base_signals

echo "修复计划只允许写入用户确认过的配置"
(
  DO_FIX=1; FIX_LOCALE=1; REPAIR_CONFIRMED=1
  REPAIR_SERVICE=Wi-Fi; NETWORK_STATE=ok; NETWORK_COMPLETE=1
  SCAN_ID=fixture; SNAPSHOT_ID=fixture; GFW_IP=1.2.3.4
  printf 'scan_id=fixture\n' >"$STATUS"
  FIXABLE_TZ=""; FIXABLE_LOCALE=""; FIXABLE_LOCALE_TARGET=""
  PAC_ON=1; DNS_SCOPE=本地; DNS_VERDICT=正常
  active_service() { echo "$SERVICE"; }; SERVICE=Wi-Fi
  cc_admin() { echo "$*" >>"$TEST_DATA_DIR/writes"; }
  function /usr/sbin/networksetup {
    if [[ -f "$TEST_DATA_DIR/writes" ]]; then echo 'Enabled: No'; else echo 'Enabled: Yes'; fi
  }
  defaults() { echo "$*" >>"$TEST_DATA_DIR/writes"; }
  show_manual_guide() { :; }
  APPROVED_PLAN=$(repair_plan "$REPAIR_SERVICE") || exit 1
  reject_change() {
    local rc=0
    apply_fixes >/dev/null || rc=$?
    [[ "$rc" == 75 && ! -e "$TEST_DATA_DIR/writes" ]] || exit 1
  }
  SERVICE=Ethernet; reject_change; SERVICE=Wi-Fi
  GFW_IP=5.6.7.8; reject_change; GFW_IP=1.2.3.4
  FIXABLE_LOCALE=JP; FIXABLE_LOCALE_TARGET=en_JP; reject_change
  FIXABLE_LOCALE=""; FIXABLE_LOCALE_TARGET=""
  TIMEZONE_ALLOWED=1; FIXABLE_TZ=Asia/Taipei; reject_change
  FIXABLE_TZ=""; SNAPSHOT_ID=old; reject_change; SNAPSHOT_ID=fixture
  apply_fixes >/dev/null || exit 1
  [[ "$(cat "$TEST_DATA_DIR/writes")" == "/usr/sbin/networksetup -setautoproxystate Wi-Fi off" ]] || exit 1
) && echo "  ✓ 项目、服务、出口或快照变化时拒绝写入，原计划只执行一次" || FAIL=1

echo "㉘ DNS 修复接受 fake-IP，只写入 1.1.1.1（模拟命令，不改系统）"
dig() { printf '%s\n' "$TEST_DNS_IP"; }
nslookup() { :; }
for TEST_DNS_IP in 198.18.0.59 198.19.255.254 104.18.1.1; do
  check "接受 $TEST_DNS_IP" "$(dns_trusted 1.1.1.1)" "$TEST_DNS_IP"
done
for TEST_DNS_IP in 198.17.0.1 198.20.0.1 198.51.100.1 192.168.1.1 ''; do
  if dns_trusted 1.1.1.1 >/dev/null; then
    check "拒绝 ${TEST_DNS_IP:-空响应}" accepted rejected
  fi
done
function /usr/sbin/networksetup {
  case "$1" in
    -getdnsservers) cat "$TEST_DATA_DIR/current-dns" ;;
    -setdnsservers)
      printf '%s\n' "$@" >"$TEST_DATA_DIR/direct-dns-command"
      [[ "$TEST_DIRECT_STATUS" == 0 ]] || return "$TEST_DIRECT_STATUS"
      if [[ "$TEST_DIRECT_WRITES" == 1 ]]; then
        printf '%s\n' "$3" >"$TEST_DATA_DIR/current-dns"
      fi
      ;;
  esac
}
cc_admin() {
  printf '%s\n' "$@" >"$TEST_DATA_DIR/dns-command"
  [[ "$TEST_ADMIN_STATUS" == 0 ]] || return "$TEST_ADMIN_STATUS"
  if [[ "$TEST_ADMIN_WRITES" == 1 ]]; then
    printf '%s\n' "$4" >"$TEST_DATA_DIR/current-dns"
  fi
}
dscacheutil() { :; }
TEST_DNS_IP=198.18.0.59
TEST_DIRECT_STATUS=0; TEST_DIRECT_WRITES=1; TEST_ADMIN_STATUS=0; TEST_ADMIN_WRITES=1
printf '%s\n' 114.114.114.114 >"$TEST_DATA_DIR/current-dns"
output=$(fix_dns_servers 'Wi-Fi')
check "直接写入 1.1.1.1" "$(cat "$TEST_DATA_DIR/direct-dns-command")" "$(printf '%s\n' -setdnsservers Wi-Fi 1.1.1.1)"
check "直接写入生效时无需管理员授权" "$(test ! -e "$TEST_DATA_DIR/dns-command" && echo yes)" yes
check "保留原 DNS 备份" "$(cat "$DATA_DIR/dns_backup")" "114.114.114.114 "
check "说明代理接管而非上游可信" "$(echo "$output" | grep -c '未验证其实际上游')" 1

printf '%s\n' 114.114.114.114 >"$TEST_DATA_DIR/current-dns"
TEST_DIRECT_WRITES=0
fix_dns_servers 'Wi-Fi' >/dev/null
check "直接写入未生效时请求授权" "$(cat "$TEST_DATA_DIR/dns-command")" "$(printf '%s\n' /usr/sbin/networksetup -setdnsservers Wi-Fi 1.1.1.1)"
check "授权后读回 1.1.1.1" "$(cat "$TEST_DATA_DIR/current-dns")" 1.1.1.1

printf '%s\n' 114.114.114.114 >"$TEST_DATA_DIR/current-dns"
TEST_DIRECT_STATUS=1; TEST_ADMIN_WRITES=0
if fix_dns_servers 'Wi-Fi' >/dev/null; then
  check "授权后写入未生效不能报告成功" success failure
fi
TEST_ADMIN_STATUS=1
if fix_dns_servers 'Wi-Fi' >/dev/null; then
  check "授权失败不能报告成功" success failure
fi

echo "㉛ IPv6 出口探测真实执行，并区分本机直连、上游、无 IPv6 和未完成（模拟 curl，不联网）"
check "采集用的 ip_v6 已定义" "$(type -t ip_v6)" function
SAVED_CURL="$CURL"; CURL=fake_curl6
fake_curl6() {
  local url="${*: -1}"
  printf '%s\n' "$*" >>"$TEST_DATA_DIR/curl6-args"
  [[ "$url" == *api6.ipify.org* && -n "$TEST_V6_FIRST" ]] && { printf '%s\n' "$TEST_V6_FIRST"; return 0; }
  [[ "$url" == *ipv6.icanhazip.com* && -n "$TEST_V6_SECOND" ]] && { printf '%s\n' "$TEST_V6_SECOND"; return 0; }
  return 7
}
local_ipv6_addrs() { printf '%s\n' $TEST_LOCAL_V6; }
TEST_LOCAL_V6="2408:8207:1::5"; TEST_V6_FIRST="2408:8207:1::5"; TEST_V6_SECOND=""
check "回显本机地址判为直连" "$(ip_v6)" "ok|2408:8207:1::5|local"
check "强制走 IPv6" "$(grep -c -- '-6' "$TEST_DATA_DIR/curl6-args")" 1
TEST_LOCAL_V6=""; TEST_V6_FIRST="2001:DB8:ABCD::82"
check "非本机地址判为上游并统一小写" "$(ip_v6)" "ok|2001:db8:abcd::82|upstream"
TEST_V6_FIRST="<html>192.168.1.1</html>"; TEST_V6_SECOND="2001:db8::9"
check "首个站点异常时用第二个纯 IPv6 站点" "$(ip_v6)" "ok|2001:db8::9|upstream"
TEST_V6_FIRST=""; TEST_V6_SECOND=""
check "无本机 IPv6 且探测不到判为无 IPv6" "$(ip_v6)" "none||"
TEST_LOCAL_V6="2408:8207:1::5"
check "本机有 IPv6 但探测失败判为未完成" "$(ip_v6)" "failed||"
CURL="$SAVED_CURL"

ipv6_country_code() { printf '%s\n' CN; }
for f in ipapi ipinfo ipwho ipsb cftrace apicode webcode sitecode apibody; do : >"$TMP/$f"; done
printf '%s\n' 'ok|2408:8207:1::5|local' >"$TMP/ipv6"; parse_net
check "解析 IPv6 结果并查询归属" "$IPV6_STATUS/$IPV6/$IPV6_ORIGIN/$IPV6_CC" "ok/2408:8207:1::5/local/CN"
printf '%s\n' 'ok|not-an-ip|local' >"$TMP/ipv6"; parse_net
check "非法地址按未完成处理" "$IPV6_STATUS/$IPV6/$IPV6_CC" "failed//"
printf '%s\n' 'none||' >"$TMP/ipv6"; parse_net
check "无 IPv6 不查询归属" "$IPV6_STATUS/$IPV6/$IPV6_CC" "none//"
: >"$TMP/ipv6"; parse_net
check "空结果不能当作没有 IPv6" "$IPV6_STATUS" failed
base_signals; IPV6_STATUS=failed; compute_score; build_gains; write_cstatus
check "状态文件区分探测未完成" "$(status_value "$CSTATUS" ipv6)/$(status_value "$CSTATUS" ipv6status)" "探测未完成/failed"
base_signals

echo ""
[[ $FAIL -eq 0 ]] && echo "全部通过" || { echo "有用例失败"; exit 1; }
