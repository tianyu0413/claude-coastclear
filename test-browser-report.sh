#!/bin/bash
# 浏览器完整报告页静态/编译自测：不联网、不启动 App、不修改用户数据。
set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/cc-report.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT
export CC_DATA_DIR="$TMP_DIR/data"
FAIL=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "  ✓ $1"
  else
    echo "  ✗ $1: 实际=$2 期望=$3"
    FAIL=1
  fi
}

# 去掉真实 App 的顶层 run loop，和一个只输出 BrowserBridge.page 的 @main 测试入口一起编译。
sed '/^let app = NSApplication.shared$/,$d' "$ROOT/menubar/StatusApp.swift" >"$TMP_DIR/StatusApp.swift"
cat >"$TMP_DIR/Dump.swift" <<'SWIFT'
import Foundation
@main
struct Dump {
    static func main() {
        let stamp = Int(Date().timeIntervalSince1970)
        let four = "|0.1|stable|1.2.3.4|0|0.1|1|0.2|1|0.3|1|0.4|1"
        let details = String(repeating: "|0.01|0.02|0.03|200", count: 4)
        let rows = ["\(stamp-4)" + four, "\(stamp-3)" + four + details,
                    "\(stamp-2)" + four + details + "|1.5|1|0.05|0.1|0.2|200",
                    "\(stamp-1)" + four + details + "|0.5|1|0.05|0.1|0.2|200|grok",
                    "\(stamp)" + four + details + "|12|0|0|0|0|000|grok"]
        let history = AppDelegate.parseNetworkHistory(rows.joined(separator: "\n"))
        precondition(history.count == 5 && history.prefix(3).allSatisfy { $0.ai == nil })
        precondition(history[3].ai?.httpCode == 200 && history[3].ai?.ttfbSeconds == 0.2)
        let v6 = four.replacingOccurrences(of: "1.2.3.4|0|", with: "2001:db8::1|1|")
        let swapped = four.replacingOccurrences(of: "1.2.3.4|0|", with: "5.6.7.8|1|")
        let mixed = ["\(stamp-2)" + four, "\(stamp-1)" + v6,
                     "\(stamp)" + swapped + details + "|0.5|1|0.05|0.1|0.2|200|grok|1.2.3.4"]
        precondition(AppDelegate.parseNetworkHistory(mixed.joined(separator:"\n")).map(\.ipChanged) == [false, false, true])
        let stats = RouteStatistics(.ai, history: history)
        precondition(stats.samples.count == 2 && stats.rate == 50 && stats.failures == 1 && stats.average == 0.5)
        precondition(RouteStatistics(.gfw, history: history).successes.count == 5)
        precondition(aiExitLabel(["ai":"可达","ai_ip":"192.0.2.3","ai_country":"US"]) == "192.0.2.3（US）")
        precondition(aiExitLabel(["ai":"不可达","ai_ip":"192.0.2.3","ai_country":"US"]) == "未获取")
        precondition(aiExitLabel([:]) == "未获取")
        precondition(NetworkRoute.allCases.map(\.title) == ["国内", "国外", "Cloudflare", "Google", "AI 专线"])
        var state = ["probe_epoch": "1000", "region_state": "ok", "gfw": "1.2.3.4", "timezone_ip": "1.2.3.4", "gfwtz": "America/Chicago"]
        precondition(currentRegionTitle(state, now: 1010) == "Chicago")
        state["region_state"] = "unknown"
        precondition(currentRegionTitle(state, now: 1010) == "地区待确认")
        state["region_state"] = "verifying"; state["gfw"] = "5.6.7.8"
        precondition(currentRegionTitle(state, now: 1010) == "地区复核中")
        state["region_state"] = "ok"
        precondition(currentRegionTitle(state, now: 1010) == "地区待确认")
        state["timezone_ip"] = "5.6.7.8"; state["gfwtz"] = "Asia/Taipei"
        state["network"] = "verifying"
        precondition(currentRegionTitle(state, now: 1010) == "Taipei")
        precondition(currentRegionTitle(state, now: 1400) == "地区待确认")
        state["gfwtz"] = "invalid"
        precondition(currentRegionTitle(state, now: 1010) == "地区待确认")
        precondition(currentRegionTitle([:], now: 1010) == "地区待确认")
        let cities = ExitCityCache()
        let routes = ["cn":"192.0.2.1", "cn_city":"上海", "intl":"192.0.2.2", "gfw":"2001:db8::1", "gfw_city":"Tokyo"]
        cities.update(network: routes, check: ["ip":"192.0.2.2", "city":"San José"])
        precondition(cities.label(routes["cn"]) == "192.0.2.1（上海）")
        precondition(cities.label(routes["intl"]) == "192.0.2.2（San José）")
        precondition(cities.label(routes["gfw"]) == "2001:db8::1（Tokyo）")
        cities.update(network: ["intl":"2001:db8::1", "gfw":"2001:db8::2"], check: ["ip":"192.0.2.3", "city":"?"])
        precondition(cities.label("2001:db8::1") == "2001:db8::1（Tokyo）")
        precondition(cities.label("2001:db8::2") == "2001:db8::2")
        precondition(cities.label("192.0.2.3") == "192.0.2.3" && cities.label("?") == "?")
        let net = ["network":"ok","consistent":"1","probe_complete":"1","region_state":"ok","probe_epoch":"1000",
                   "cn":"1.2.3.4","intl":"1.2.3.4","gfw":"1.2.3.4","timezone_ip":"1.2.3.4","gfwtz":"Asia/Taipei","timezone_synced":"1"]
        var schedule = ExitCheckSchedule()
        let now = Date(timeIntervalSince1970: 1001)
        schedule.finish(net, now: now)
        var changed = net
        changed["intl"] = "5.6.7.8"
        precondition(!schedule.shouldStart(net, busy: false, now: now))
        precondition(!schedule.shouldStart(changed, busy: true, now: now))
        precondition(schedule.shouldStart(changed, busy: false, now: now))
        schedule.finish(nil, now: now)
        precondition(!schedule.shouldStart(changed, busy: false, now: now))
        precondition(schedule.shouldStart(changed, busy: false, now: now.addingTimeInterval(60)))
        schedule.finish(changed, now: now)
        precondition(!schedule.shouldStart(changed, busy: false, now: now))
        // 冷却从自动体检开始计，检查失败、重新启动和评分复测都不能提前触发。
        schedule.beginAutomatic(at: now)
        schedule.finish(nil, now: now)
        let before = now.addingTimeInterval(1199)
        let due = now.addingTimeInterval(1200)
        var latest = changed
        latest["gfw"] = "9.8.7.6"
        latest["probe_epoch"] = "2200"
        precondition(schedule.remaining(at: before) == 1 && schedule.remaining(at: due) == 0)
        precondition(!schedule.shouldStart(latest, busy: false, now: before))
        let relaunched = ExitCheckSchedule(lastAutomaticStart: schedule.lastAutomaticStart)
        precondition(!relaunched.shouldStart(latest, busy: false, now: before))
        precondition(!schedule.shouldStart(net, busy: false, now: due)) // 快照过期
        precondition(!schedule.shouldStart(latest, busy: true, now: due))
        var incomplete = latest
        incomplete["network"] = "verifying"
        precondition(!schedule.shouldStart(incomplete, busy: false, now: due))
        precondition(schedule.shouldStart(latest, busy: false, now: due))
        // 手动体检可在冷却中更新基线，不消耗下一次自动机会。
        schedule.finish(latest, now: before)
        precondition(!schedule.shouldStart(latest, busy: false, now: due))
        precondition(!schedule.shouldStart(latest, busy: false, now: due))
        var different = latest
        different["intl"] = "4.3.2.1"
        precondition(schedule.shouldStart(different, busy: false, now: due))
        schedule.beginAutomatic(at: due)
        precondition(!schedule.shouldStart(different, busy: false, now: due))
        var score = net
        score["iptz"]="Asia/Taipei"; score["risklevel"]="安全"; score["safeuse"]="1"; score["score"]="100"
        precondition(SafetyTier.evaluate(net, score, [:], now: 1001) == .safe)
        precondition(SafetyTier.evaluate(net, score, ["state":"verifying"], now: 1001) == .pending)
        precondition(SafetyTier.evaluate(net, score, [:], now: 1400) == .pending)
        var dual = net
        dual["gfw4"]="1.2.3.4"; dual["gfw6"]="2001:db8::1"
        var checked = score
        checked["gfw4"]=dual["gfw4"]; checked["gfw6"]=dual["gfw6"]
        dual["gfw"]=dual["gfw6"]; dual["timezone_ip"]=dual["gfw6"]
        precondition(SafetyTier.evaluate(dual, checked, [:], now: 1001) == .safe)
        var dualSchedule = ExitCheckSchedule()
        dualSchedule.finish(checked, now: now)
        precondition(!dualSchedule.shouldStart(dual, busy: false, now: now))
        precondition(SafetyTier.evaluate(dual, score, [:], now: 1001) == .pending)
        dual["network"]="verifying"
        precondition(SafetyTier.evaluate(dual, checked, [:], now: 1001) == .pending)
        dual["network"]="ok"; dual["gfw"]="2001:db8::2"; dual["timezone_ip"]=dual["gfw"]
        dual["gfw6"]=dual["gfw"]
        precondition(dualSchedule.shouldStart(dual, busy: false, now: now))
        precondition(SafetyTier.evaluate(dual, checked, [:], now: 1001) == .pending)
        score["intl"]="5.6.7.8"
        precondition(SafetyTier.evaluate(net, score, [:], now: 1001) == .pending)
        score["intl"]="1.2.3.4"; score["safeuse"]="0"; score["risklevel"]="高风险"
        for value in ["90","94","97"] {
            score["score"]=value
            precondition(SafetyTier.evaluate(net, score, [:], now: 1001) == .unsafe)
        }
        var retry = ScoreReviewRetry()
        let record = ["state": "verifying", "time": "fixture", "failure_count": "1", "candidate_score": "96", "detail": "anthropic.com 超时"]
        retry.observe(record, now: 1000)
        precondition(retry.label(now: 1001) == "待复核")
        // 复核 60 秒后到期。重复刷新不推迟计时，出口检查仍在 20 分钟冷却中。
        var cooling = ExitCheckSchedule(lastAutomaticStart: now)
        cooling.finish(net, now: now)
        retry.observe(record, now: 1040)
        precondition(retry.retryAt == 1060)
        precondition(!retry.shouldRetry(now: 1059, busy: false))
        precondition(!retry.shouldRetry(now: 1060, busy: true))
        precondition(retry.shouldRetry(now: 1060, busy: false))
        let reviewTime = Date(timeIntervalSince1970: 1060)
        precondition(!cooling.shouldStart(changed, busy: false, now: reviewTime))
        retry.begin(now: 1060)
        precondition(retry.retryAt == nil && retry.label(now: 1061) == "复核中")
        retry.observe(record, now: 1070)
        precondition(!retry.shouldRetry(now: 1070, busy: false))
        precondition(retry.label(now: 1361) == "复核未完成")
        retry.finish()
        precondition(retry.label(now: 1071) == "复核未完成")
        precondition(!retry.shouldRetry(now: 2000, busy: false))
        precondition(cooling.remaining(at: reviewTime) == 1141)
        precondition(cooling.shouldStart(latest, busy: false, now: due))
        // 启动失败或没有发布结果时不无限重试，重启后保留尝试标记。
        var restored = ScoreReviewRetry(attemptedKey: retry.attemptedKey)
        restored.observe(record, now: 2000)
        precondition(!restored.shouldRetry(now: 2060, busy: false))
        precondition(restored.label(now: 2060) == "复核未完成")
        retry.observe(["state": "ok"], now: 2070)
        precondition(retry.label(now: 2070) == nil && retry.retryAt == nil)
        var another = record
        another["time"] = "new-fixture"
        retry.observe(another, now: 2100)
        precondition(retry.retryAt == 2160)
        retry.observe(["state": "unstable"], now: 2150)
        precondition(retry.label(now: 2160) == nil && !retry.shouldRetry(now: 2160, busy: false))
        // 任务阻塞或重启后，即使已等待五分钟也不能将尚未执行的复核判为失败。
        var old = ScoreReviewRetry()
        old.observe(["state": "verifying", "time": "2000-01-01 00:00:00"], now: 2000000000)
        precondition(old.label(now: 2000000000) == "待复核")
        precondition(old.shouldRetry(now: 2000000000, busy: false))
        // 菜单 IPv6 行：地址、归属、来源，以及无 IPv6 / 未完成 / 旧版状态
        precondition(ipv6Summary(["ipv6status": "ok", "ipv6": "2408:8207::5", "ipv6country": "CN", "ipv6origin": "local"])
                     == "2408:8207::5 · CN · 本机地址，未经代理")
        precondition(ipv6Summary(["ipv6status": "ok", "ipv6": "2001:db8::9", "ipv6country": "?", "ipv6origin": "upstream"])
                     == "2001:db8::9 · 归属未知 · 非本机地址，来自代理节点或上游")
        precondition(ipv6Summary(["ipv6status": "none", "ipv6": "无"]) == "无 IPv6 出口（无泄漏面）")
        precondition(ipv6Summary(["ipv6status": "failed", "ipv6": "探测未完成"]) == "探测未完成，暂无法确认")
        precondition(ipv6Summary(["ipv6": "无"]) == "未区分来源，请重新体检")
        print(BrowserBridge.page(token: "selftesttoken"))
    }
}
SWIFT
swiftc "$TMP_DIR/StatusApp.swift" "$TMP_DIR/Dump.swift" -o "$TMP_DIR/dump" -framework Cocoa -framework WebKit
"$TMP_DIR/dump" >"$TMP_DIR/report.html"

# 抽出内联脚本，放进未调用函数里让系统 JavaScriptCore 只做语法解析。
sed -n '/<script>/,/<\/script>/p' "$TMP_DIR/report.html" \
  | sed '1s/.*<script>//; $s#</script>.*##' >"$TMP_DIR/report.js"
{
  echo 'function validateReportScript(){'
  cat "$TMP_DIR/report.js"
  echo '}'
} >"$TMP_DIR/report-wrapped.js"
/usr/bin/osascript -l JavaScript "$TMP_DIR/report-wrapped.js" >/dev/null

# 对实际报告页的三路判断执行行为测试，不只检查字符串或语法。
sed -n '/function routeEvidence(n){/,/function renderReport(report){/p' "$TMP_DIR/report.js" | sed '$d' >"$TMP_DIR/routes.js"
cat >>"$TMP_DIR/routes.js" <<'JS'
function expectRoute(input, state, complete) {
  const actual=routeEvidence(input);
  if(actual.state!==state || actual.complete!==complete) throw new Error(JSON.stringify({input,actual,state,complete}));
}
expectRoute({network:"unstable",consistent:"1",cn:"1.2.3.4",intl:"1.2.3.4",gfw:"1.2.3.4"},"unknown",false);
expectRoute({network:"unstable",probe_complete:"0",cn:"1.2.3.4",intl:"5.6.7.8",gfw:"?"},"0",false);
expectRoute({network:"unstable",probe_complete:"0",cn:"1.2.3.4",intl:"1.2.3.4",gfw:"?"},"unknown",false);
expectRoute({network:"ok",probe_complete:"1",cn:"1.2.3.4",intl:"1.2.3.4",gfw:"1.2.3.4"},"1",true);
expectRoute({network:"ok",cn:"1.2.3.4",intl:"1.2.3.4",gfw:"2001:db8::1"},"1",true);
expectRoute({network:"ok",cn:"2001:db8::2",intl:"1.2.3.4",gfw:"2001:db8::1"},"0",true);
expectRoute({},"unknown",false);
expectRoute({network:"ok",probe_epoch:"1",probe_complete:"1",cn:"1.2.3.4",intl:"1.2.3.4",gfw:"1.2.3.4"},"unknown",false);
JS
/usr/bin/osascript -l JavaScript "$TMP_DIR/routes.js" >/dev/null

# 报告页 IPv6 来源行的实际判断。
sed -n '/function ipv6Origin(c){/,/function routeEvidence(n){/p' "$TMP_DIR/report.js" | sed '$d' >"$TMP_DIR/ipv6.js"
cat >>"$TMP_DIR/ipv6.js" <<'JS'
function expectOrigin(input, expected) {
  const actual=ipv6Origin(input);
  if(actual!==expected) throw new Error(JSON.stringify({input,actual,expected}));
}
expectOrigin({ipv6status:"ok",ipv6origin:"local"},"本机地址，未经代理（直连）");
expectOrigin({ipv6status:"ok",ipv6origin:"upstream"},"非本机地址，来自代理节点或上游");
expectOrigin({ipv6status:"ok"},"来源未知");
expectOrigin({ipv6status:"none"},"无 IPv6 出口（无泄漏面）");
expectOrigin({ipv6status:"failed"},"探测未完成，暂无法确认");
expectOrigin({ipv6:"无"},"未区分来源，请重新体检");
JS
/usr/bin/osascript -l JavaScript "$TMP_DIR/ipv6.js" >/dev/null

# 用真实 NWListener/URLSession 跑一遍 page -> POST signals -> publish -> GET report -> close。
cat >"$TMP_DIR/BridgeTest.swift" <<'SWIFT'
import Foundation

final class BridgeIntegration {
    private var bridge: BrowserBridge?
    private var baseURL: URL?
    private var finished = false
    private var callbacks = [Bool]()
    private let early = CommandLine.arguments.contains("--early")
    private let output: String

    init(output: String) { self.output = output }

    func start() {
        bridge = BrowserBridge(outPath: output, collected: { [weak self] ok in
            guard let self else { return }
            self.callbacks.append(ok)
            if self.early { return }
            guard ok else { self.fail("collection callback failed"); return }
            self.bridge?.publishReport([
                "ready": true, "version": "selftest",
                "network": ["gfw": "1.2.3.4"],
                "claude": ["score": "100"],
                "browser": ["tz": "America/Los_Angeles"],
                "probe": [:], "quality": ["samples": 1],
            ])
        }, cleanedUp: { [weak self] in
            guard let self else { return }
            guard self.callbacks == [!self.early] else { self.fail("unexpected callbacks"); return }
            if self.early { self.succeed(); return }
            guard FileManager.default.fileExists(atPath: self.output),
                  let text = try? String(contentsOfFile: self.output, encoding: .utf8),
                  text.contains("tz=America/Los_Angeles") else {
                self.fail("browser signal file missing"); return
            }
            self.succeed()
        }, ready: { [weak self] url in
            self?.baseURL = url
            self?.getPage(url)
        })
        bridge?.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.fail("integration timeout") }
    }

    private func endpoint(_ path: String) -> URL {
        var components = URLComponents(url: baseURL!, resolvingAgainstBaseURL: false)!
        components.path = path
        return components.url!
    }

    private func getPage(_ url: URL) {
        URLSession.shared.dataTask(with: url) { [weak self] data, response, error in
            guard let self, error == nil, let data, let html = String(data: data, encoding: .utf8),
                  html.contains("Claude 完整环境体检"), (response as? HTTPURLResponse)?.statusCode == 200 else {
                self?.fail("GET page failed"); return
            }
            if self.early {
                var close = URLRequest(url: self.endpoint("/close"))
                close.httpMethod = "POST"
                close.httpBody = Data()
                URLSession.shared.dataTask(with: close).resume()
                return
            }
            var request = URLRequest(url: self.endpoint("/r"))
            request.httpMethod = "POST"
            request.httpBody = Data("tz=America/Los_Angeles\nlanguages=en-US,en\nrtc_status=none".utf8)
            URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
                guard let self, error == nil, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    self?.fail("POST signals failed"); return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.getReport() }
            }.resume()
        }.resume()
    }

    private func getReport() {
        URLSession.shared.dataTask(with: endpoint("/report")) { [weak self] data, response, error in
            guard let self, error == nil, let data,
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["version"] as? String == "selftest" else {
                self?.fail("GET report failed"); return
            }
            var request = URLRequest(url: self.endpoint("/close"))
            request.httpMethod = "POST"
            request.httpBody = Data()
            URLSession.shared.dataTask(with: request).resume()
        }.resume()
    }

    private func succeed() {
        guard !finished else { return }; finished = true
        print("bridge integration passed")
        exit(0)
    }

    private func fail(_ message: String) {
        guard !finished else { return }; finished = true
        fputs("bridge integration failed: \(message)\n", stderr)
        exit(2)
    }
}

@main
struct BridgeTest {
    static func main() {
        let test = BridgeIntegration(output: CommandLine.arguments[1])
        test.start()
        dispatchMain()
    }
}
SWIFT
swiftc "$TMP_DIR/StatusApp.swift" "$TMP_DIR/BridgeTest.swift" -o "$TMP_DIR/bridge-test" -framework Cocoa -framework WebKit
"$TMP_DIR/bridge-test" "$TMP_DIR/browser_signals" >"$TMP_DIR/bridge-output"
"$TMP_DIR/bridge-test" "$TMP_DIR/early_signals" --early >"$TMP_DIR/early-output"
check "提前关闭报告只回调一次采集失败" "$(grep -c 'bridge integration passed' "$TMP_DIR/early-output" || true)" 1

printf '%s\n' '① Swift、JavaScript 与 localhost Bridge 可运行'
check "报告页 Swift 编译" "$([[ -x "$TMP_DIR/dump" ]] && echo yes)" yes
check "报告页 HTML 已生成" "$([[ -s "$TMP_DIR/report.html" ]] && echo yes)" yes
check "JavaScriptCore 语法验证" yes yes
check "localhost Bridge 往返" "$(grep -c 'bridge integration passed' "$TMP_DIR/bridge-output" || true)" 1
check "报告页展示 IPv6 来源行" "$(grep -c 'addRow(rows,"IPv6 来源",ipv6Origin(c))' "$TMP_DIR/report.html" || true)" 1
check "菜单展示 IPv6 地址与来源行" "$(grep -c 'disabled("IPv6: \\(ipv6Summary(c))")' "$ROOT/menubar/StatusApp.swift" || true)" 1

printf '%s\n' '② 完整报告关键分组齐全'
for title in '信号一致性矩阵' '出口与 IP' '时区、区域与语言' 'WebRTC 与泄漏面' 'DNS' \
             'Claude 连通性' '浏览器、设备与运行容器' '线路质量' \
             '26 项加权评分明细' '支付与账号地区（人工核对）'; do
  check "包含 $title" "$([[ $(grep -c "$title" "$TMP_DIR/report.html" || true) -ge 1 ]] && echo yes)" yes
done

printf '%s\n' '③ 生命周期、安全和可访问状态'
check "页面轮询完整报告" "$(grep -c '/report?t=' "$TMP_DIR/report.html" || true)" 1
check "完成后回收 localhost listener" "$(grep -c '/close?t=' "$TMP_DIR/report.html" || true)" 2
check "动态值使用 textContent" "$([[ $(grep -c 'textContent' "$TMP_DIR/report.html" || true) -ge 2 ]] && echo yes)" yes
check "包含 CSP" "$(grep -c 'Content-Security-Policy' "$ROOT/menubar/StatusApp.swift" || true)" 1
check "完成后启动 5 秒倒计时" "$(grep -c 'let remaining=5' "$TMP_DIR/report.html" || true)" 1
check "倒计时结束调用 window.close" "$(grep -c 'escapeClose();window.close()' "$TMP_DIR/report.html" || true)" 1
check "提供保持打开按钮" "$(grep -c '保持打开' "$TMP_DIR/report.html" || true)" 1
check "不再保留旧的 10 秒倒计时" "$(grep -c '10 秒后自动关闭\|本页将在 10 秒' "$TMP_DIR/report.html" || true)" 0
check "时区匹配行使用原生选中态颜色" "$([[ $(grep -c 'plain("系统时区:' "$ROOT/menubar/StatusApp.swift" || true) -ge 2 ]] && echo yes)" yes
check "时区匹配行不再硬编码绿色" "$(grep -c 'colored("系统时区:.*systemGreen' "$ROOT/menubar/StatusApp.swift" || true)" 0
check "报告列出 Cloudflare、Google 204 和 AI 专线" "$(grep -Fc '["gfw","Cloudflare"],["google","Google 204"],["ai","AI 专线"]].forEach' "$TMP_DIR/report.html" || true)" 1
check "线路质量标题不再带 HTTPS/TCP 前缀" "$(grep -c 'HTTPS/TCP 线路质量' "$ROOT/menubar/StatusApp.swift" || true)" 0
check "波动图支持鼠标移动取样" "$(grep -c 'override func mouseMoved' "$ROOT/menubar/StatusApp.swift" || true)" 1
check "波动图提示悬停查看延迟" "$(grep -c '鼠标移到曲线上查看每次延迟' "$ROOT/menubar/StatusApp.swift" || true)" 1
check "主菜单不再重复展示风险摘要" "$(grep -c 'Claude 使用风险:' "$ROOT/menubar/StatusApp.swift" || true)" 0
check "主菜单不再重复展示使用结论" "$(grep -c '使用结论:' "$ROOT/menubar/StatusApp.swift" || true)" 0
check "主菜单不再重复展示出口建议" "$(grep -c '出口建议:' "$ROOT/menubar/StatusApp.swift" || true)" 0
check "Claude 环境项继续使用风险档位" "$([[ $(grep -c 'let riskLevel = c\["risklevel"\]' "$ROOT/menubar/StatusApp.swift" || true) -ge 1 ]] && echo yes)" yes
check "完整报告高风险使用红色状态样式" "$([[ $(grep -c 'riskClass.*bad' "$ROOT/menubar/StatusApp.swift" || true) -ge 1 ]] && echo yes)" yes
check "完整报告风险卡片带状态类" "$([[ $(grep -c 'metric "+(x\[2\]' "$ROOT/menubar/StatusApp.swift" || true) -ge 1 ]] && echo yes)" yes
check "手动项仍可点击查看修复方案" "$(grep -c '一键修复 / 查看方案' "$ROOT/menubar/StatusApp.swift" || true)" 1
check "一键修复执行前展示确认" "$([[ $(grep -c '确认一键修复' "$ROOT/menubar/StatusApp.swift" || true) -ge 1 ]] && echo yes)" yes
check "系统区域纳入自动修复项" "$([[ $(grep -c 'fixList.contains("系统区域")' "$ROOT/menubar/StatusApp.swift" || true) -ge 1 ]] && echo yes)" yes
check "浏览器语言提供设置入口" "$([[ $(grep -c 'openBrowserLanguageSettings' "$ROOT/menubar/StatusApp.swift" || true) -ge 2 ]] && echo yes)" yes
check "菜单栏标题右侧包含展开箭头" "$([[ $(grep -c '\+ "  ›"' "$ROOT/menubar/StatusApp.swift" || true) -ge 1 ]] && echo yes)" yes

# 用户点击重新体检必须请求出口刷新；定时任务保持原有只读检测。
python3 - "$ROOT/menubar/StatusApp.swift" <<'PYTEST'
import pathlib,sys
s=pathlib.Path(sys.argv[1]).read_text()
manual=s[s.index('    @objc func runClaudeCheck()'):s.index('    private func runScore(')]
assert '["--quiet", "--refresh-network"]' in manual and 'exitSchedule' not in manual
assert s.count('bridge = BrowserBridge(')==1 and 'bridge = BrowserBridge(' in manual
assert 'self.runInternalProbe(args, id: id)' in manual
print('  ✓ 只有手动体检打开浏览器，强制刷新出口，取消时仍可转入内置采集')
auto=s[s.index('    private func scheduleAutomaticCheck('):s.index('    @objc func runClaudeCheck()')]
assert 'scheduleAutomaticCheck(s)' in s and 'exitSchedule.shouldStart(' in auto
assert 'lastAutomaticCheckStart' in s and 'UserDefaults.standard.set(now, forKey: Self.automaticStartKey)' in auto
assert 'runInternalProbe(["--quiet"]' in auto and 'probe = BrowserProbe(' in auto
assert 'runScript(["--quiet"], claudeScriptPath)' in auto
assert 'self.scoreReview.finish()' in auto and 'scoreReviewAttemptedKey' in auto
assert all(x not in auto for x in ['BrowserBridge(', 'NSWorkspace', 'notify(', '--fix', 'runClaudeCheck('])
assert 'guard !automaticCheckRunning' in s and '.nonactivatingPanel' in s
review = auto[auto.index('guard scoreReview.shouldRetry'):auto.index('    private func runInternalProbe')]
assert 'exitSchedule' not in review and 'automaticStartKey' not in review
assert 'reviewTimer?.invalidate()' in s and 'withTimeInterval: due - now, repeats: false' in s
print('  ✓ 自动体检冷却 20 分钟，临时故障独立计时 1 分钟并只静默复核一次')
PYTEST

printf '\n'
if [[ $FAIL -eq 0 ]]; then
  echo "全部通过"
else
  echo "存在失败"
fi
exit $FAIL
