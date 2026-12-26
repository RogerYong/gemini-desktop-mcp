import Cocoa
import ApplicationServices
import CoreGraphics
import IOKit.pwr_mgt

// Codex Desktop (macOS) auto-resume watcher.
// Waits until quota resets (either read from the "用量"/"Usage" popover or passed via --at HH:MM),
// verifies the composer already has draft text and Codex is idle (no "停止"/"Stop" button),
// and clicks the Send button without touching the existing prompt.

let logFilePath = "/tmp/codex_auto_resume.log"
let sendNames = Set(["发送", "发送消息", "发送提示", "send", "send message", "send prompt", "submit"])
let stopNames = Set(["停止", "停止生成", "stop", "stop generating"])
let usageNames = Set(["用量", "usage"])
let dictateNames = Set(["听写", "语音", "dictate", "voice"])

let auditDf: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func log(_ message: String) {
    let line = "[\(auditDf.string(from: Date()))] \(message)"
    print(line)
    fflush(stdout)
    if let data = (line + "\n").data(using: .utf8) {
        if FileManager.default.fileExists(atPath: logFilePath),
           let fh = FileHandle(forWritingAtPath: logFilePath) {
            fh.seekToEndOfFile()
            fh.write(data)
            fh.closeFile()
        } else {
            FileManager.default.createFile(atPath: logFilePath, contents: data, attributes: [.posixPermissions: 0o600])
        }
    }
}

func formatDuration(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds.rounded()))
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 { return String(format: "%dh%02dm%02ds", h, m, s) }
    if m > 0 { return String(format: "%dm%02ds", m, s) }
    return "\(s)s"
}

func runLoopSleep(_ seconds: TimeInterval) {
    if seconds <= 0 { return }
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

final class SleepBlocker {
    private var assertionID: IOPMAssertionID = 0
    private var active = false
    func enable(reason: String) {
        if active { return }
        let res = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &assertionID
        )
        if res == kIOReturnSuccess { active = true }
    }
    func disable() {
        if !active { return }
        IOPMAssertionRelease(assertionID)
        active = false
    }
}

func axString(_ el: AXUIElement, _ attr: String) -> String? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let v = val else { return nil }
    return v as? String
}

func axBool(_ el: AXUIElement, _ attr: String) -> Bool {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let v = val else { return false }
    if let b = v as? Bool { return b }
    if let n = v as? NSNumber { return n.boolValue }
    return false
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &val) == .success,
          let arr = val as? [AXUIElement] else { return [] }
    return arr
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    var posVal: CFTypeRef?
    var sizeVal: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posVal) == .success,
          AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeVal) == .success,
          let p = posVal, let s = sizeVal else { return nil }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(p as! AXValue, .cgPoint, &pt),
          AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
    return CGRect(origin: pt, size: sz)
}

func labelOf(_ el: AXUIElement) -> String {
    for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXLabelValueAttribute] {
        if let s = axString(el, attr as String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
    }
    return ""
}

func findCodexApp() -> NSRunningApplication? {
    for app in NSWorkspace.shared.runningApplications {
        let bid = (app.bundleIdentifier ?? "").lowercased()
        let name = (app.localizedName ?? "").lowercased()
        if bid.contains("openai.codex") || bid.contains("com.openai.chat") || name == "codex" || name == "chatgpt" {
            return app
        }
    }
    return nil
}

struct ScanState {
    var inputEl: AXUIElement?
    var draftText = ""
    var sendBtn: AXUIElement?
    var sendName = ""
    var stopBtn: AXUIElement?
    var usageBtn: AXUIElement?
    var dictateBtn: AXUIElement?
    var resetAt: Date?
    var remainPct: Int?
    var saw5h = false
    var toolbarButtons: [(AXUIElement, CGRect, String)] = []
}

func parseResetDate(from text: String) -> Date? {
    let patterns = [
        "重置时间[：:]\\s*(\\d{1,2}):(\\d{2})",
        "(?:resets?|reset)\\s+(?:at\\s+)?(\\d{1,2}):(\\d{2})"
    ]
    for p in patterns {
        if let rx = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]),
           let m = rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r1 = Range(m.range(at: 1), in: text),
           let r2 = Range(m.range(at: 2), in: text),
           let hh = Int(text[r1]), let mm = Int(text[r2]) {
            let cal = Calendar.current
            let now = Date()
            var comps = cal.dateComponents([.year, .month, .day], from: now)
            comps.hour = hh; comps.minute = mm; comps.second = 0
            if var dt = cal.date(from: comps) {
                if dt < now.addingTimeInterval(-120) {
                    dt = cal.date(byAdding: .day, value: 1, to: dt) ?? dt
                }
                return dt
            }
        }
    }
    return nil
}

func parseRemainPct(from text: String) -> Int? {
    let patterns = ["剩余\\s*(\\d{1,3})\\s*%", "(\\d{1,3})\\s*%\\s*(?:left|remaining)"]
    for p in patterns {
        if let rx = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]),
           let m = rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r1 = Range(m.range(at: 1), in: text) {
            return Int(text[r1])
        }
    }
    return nil
}

func scanWindow(_ root: AXUIElement, dump: Bool = false) -> ScanState {
    var st = ScanState()
    var bestEditY: CGFloat = -1
    var visited = 0

    func walk(_ el: AXUIElement, _ depth: Int) {
        if depth > 60 || visited > 2500 { return }
        visited += 1
        let role = axString(el, kAXRoleAttribute as String) ?? ""
        let label = labelOf(el)
        let val = axString(el, kAXValueAttribute as String) ?? ""
        let lower = label.lowercased()
        let frame = axFrame(el)

        if dump && (!label.isEmpty || role == kAXTextAreaRole as String || role == kAXTextFieldRole as String) {
            if role == kAXButtonRole as String || role == kAXTextAreaRole as String || role == kAXTextFieldRole as String
                || label.contains("限额") || label.contains("重置") || label.contains("剩余")
                || lower.contains("limit") || lower.contains("reset") {
                let fStr = frame.map { "(\(Int($0.origin.x)),\(Int($0.origin.y)),\(Int($0.size.width))x\(Int($0.size.height)))" } ?? "()"
                print("[\(role)] \(fStr) label='\(label)'")
            }
        }

        if role == kAXTextAreaRole as String || role == kAXTextFieldRole as String {
            let w = frame?.size.width ?? 0
            let y = frame?.origin.y ?? 0
            if (lower.contains("codex") || label.contains("工作") || w >= 200), y > bestEditY {
                bestEditY = y
                st.inputEl = el
                st.draftText = val.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else if role == kAXButtonRole as String {
            if stopNames.contains(lower) {
                st.stopBtn = el
            } else if sendNames.contains(lower) {
                st.sendBtn = el
                st.sendName = label
            } else if usageNames.contains(lower) {
                st.usageBtn = el
            } else if dictateNames.contains(lower) {
                st.dictateBtn = el
            }
            if let f = frame, axBool(el, kAXEnabledAttribute as String) {
                st.toolbarButtons.append((el, f, label))
            }
        }

        for txt in [label, val] where !txt.isEmpty {
            if txt.contains("5 小时") || txt.lowercased().contains("5 hour") { st.saw5h = true }
            if st.resetAt == nil, let dt = parseResetDate(from: txt) { st.resetAt = dt }
            if st.saw5h && st.remainPct == nil, let pct = parseRemainPct(from: txt) { st.remainPct = pct }
        }

        for child in axChildren(el) { walk(child, depth + 1) }
    }

    walk(root, 0)

    if st.sendBtn == nil && st.stopBtn == nil, let db = st.dictateBtn, let df = axFrame(db) {
        var bestX = df.maxX - 1
        for (btn, bf, name) in st.toolbarButtons {
            if abs(bf.origin.y - df.origin.y) <= 10 && bf.origin.x >= bestX && bf.size.width <= 80 {
                bestX = bf.origin.x
                st.sendBtn = btn
                st.sendName = name.isEmpty ? "(toolbar-rightmost)" : name
            }
        }
    }
    return st
}

func parseAtTime(_ raw: String) -> Date? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let f = DateFormatter()
    for fmt in ["yyyy-MM-dd HH:mm", "yyyy-MM-dd HH:mm:ss"] {
        f.dateFormat = fmt
        if let dt = f.date(from: s) { return dt }
    }
    let parts = s.split(separator: ":")
    if parts.count >= 2, let hh = Int(parts[0]), let mm = Int(parts[1]) {
        let cal = Calendar.current
        let now = Date()
        var comps = cal.dateComponents([.year, .month, .day], from: now)
        comps.hour = hh; comps.minute = mm; comps.second = parts.count >= 3 ? (Int(parts[2]) ?? 0) : 0
        if var dt = cal.date(from: comps) {
            if dt <= now.addingTimeInterval(-5) { dt = cal.date(byAdding: .day, value: 1, to: dt) ?? dt }
            return dt
        }
    }
    return nil
}

func findSidebarChat(_ root: AXUIElement, keyword: String) -> (AXUIElement, String)? {
    let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if kw.isEmpty { return nil }
    var visited = 0
    var fallbackMatch: (AXUIElement, String)?

    func walk(_ el: AXUIElement, _ depth: Int, _ parent: AXUIElement?) {
        if depth > 45 || visited > 3000 { return }
        visited += 1
        let role = axString(el, kAXRoleAttribute as String) ?? ""
        let label = labelOf(el)
        let val = axString(el, kAXValueAttribute as String) ?? ""
        let text = !label.isEmpty ? label : val
        let lower = text.lowercased()
        let frame = axFrame(el)

        // Sidebar chats usually live on the left side of the window (x < 420)
        let inSidebar = (frame?.origin.x ?? 0) < 420
        if inSidebar && !lower.isEmpty && lower.contains(kw) {
            if role == kAXButtonRole as String || role == kAXRowRole as String || role == "AXLink" || role == kAXGroupRole as String {
                if fallbackMatch == nil { fallbackMatch = (el, text) }
            } else if role == kAXStaticTextRole as String, let p = parent {
                if fallbackMatch == nil { fallbackMatch = (p, text) }
            }
        }
        for child in axChildren(el) { walk(child, depth + 1, el) }
    }

    walk(root, 0, nil)
    return fallbackMatch
}

func triggerSend(_ app: NSRunningApplication, _ appEl: AXUIElement, chatName: String?, allowEmpty: Bool, fallbackPrompt: String?) -> Bool {
    let tag = chatName.map { "[\($0)] " } ?? ""
    for attempt in 1...60 {
        let st = scanWindow(appEl)
        if st.stopBtn != nil {
            log("\(tag)等待中 (\(attempt)/60): Codex 仍在生成中，10s 后重试...")
            runLoopSleep(10)
            continue
        }
        var currentDraft = st.draftText
        if currentDraft.isEmpty, let fp = fallbackPrompt, !fp.isEmpty, let inputEl = st.inputEl {
            let setRes = AXUIElementSetAttributeValue(inputEl, kAXValueAttribute as CFString, fp as CFTypeRef)
            if setRes == .success {
                log("\(tag)输入框为空，已填入回退提示词（长度 \(fp.count)）")
                runLoopSleep(0.4)
                currentDraft = fp
            } else {
                log("\(tag)警告: 写入回退提示词失败 (\(setRes.rawValue))")
            }
        }
        if !allowEmpty && st.inputEl != nil && currentDraft.isEmpty {
            log("\(tag)中止: 检测到输入框为空且未提供 --fallback-prompt，已跳过。")
            return false
        }
        let stAfter = (currentDraft != st.draftText) ? scanWindow(appEl) : st
        if let btn = stAfter.sendBtn, axBool(btn, kAXEnabledAttribute as String) {
            app.activate()
            runLoopSleep(0.25)
            let res = AXUIElementPerformAction(btn, kAXPressAction as CFString)
            if res == .success {
                log("\(tag)成功: 已点击发送按钮「\(stAfter.sendName)」（草稿长度 \(currentDraft.count)）。")
                return true
            }
            log("\(tag)警告: AXPress 失败 (\(res.rawValue))，5s 后重试...")
            runLoopSleep(5)
            continue
        }
        log("\(tag)等待中 (\(attempt)/60): 未找到可用的发送按钮，5s 后重试...")
        runLoopSleep(5)
    }
    log("\(tag)ERROR: 超过最大重试次数仍未成功触发发送。")
    return false
}

// MARK: - Main

var targetAt: Date?
var bufferSec: Double = 30
var dryRun = false
var dumpTree = false
var allowEmpty = false
var explicitWait = false
var chatKeywords: [String] = []
var fallbackPrompt: String?

let args = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < args.count {
    switch args[i] {
    case "--at" where i + 1 < args.count:
        i += 1
        guard let dt = parseAtTime(args[i]) else { log("ERROR: 无法解析 --at \(args[i])"); exit(2) }
        targetAt = dt
    case "--wait-minutes" where i + 1 < args.count:
        i += 1
        guard let m = Double(args[i]), m >= 0 else { log("ERROR: --wait-minutes 参数无效"); exit(2) }
        targetAt = Date().addingTimeInterval(m * 60)
        explicitWait = true
    case "--buffer-sec" where i + 1 < args.count:
        i += 1
        bufferSec = max(0, Double(args[i]) ?? 30)
    case "--chats" where i + 1 < args.count:
        i += 1
        chatKeywords = args[i].split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    case "--fallback-prompt" where i + 1 < args.count:
        i += 1
        fallbackPrompt = args[i]
    case "--dry-run": dryRun = true
    case "--dump-tree": dumpTree = true
    case "--allow-empty": allowEmpty = true
    case "-h", "--help":
        print("用法: codex_auto_resume.sh [--at HH:MM | --wait-minutes N] [--buffer-sec 30] [--chats \"kw1,kw2\"] [--fallback-prompt \"继续\"] [--dry-run] [--dump-tree] [--allow-empty]")
        exit(0)
    default: break
    }
    i += 1
}

if !AXIsProcessTrusted() {
    log("ERROR: 当前进程没有 macOS 辅助功能（Accessibility）权限，无法读取或操作 Codex 窗口。请在 系统设置 → 隐私与安全性 → 辅助功能 中授权终端或运行宿主。")
    exit(6)
}

guard let app = findCodexApp() else {
    log("ERROR: 未找到运行中的 Codex Desktop / ChatGPT 应用")
    exit(1)
}
let appEl = AXUIElementCreateApplication(app.processIdentifier)
log("已锁定应用: \(app.localizedName ?? "?") (PID=\(app.processIdentifier))")

if dumpTree {
    _ = scanWindow(appEl, dump: true)
    exit(0)
}

if dryRun {
    let st = scanWindow(appEl)
    let sendState = st.sendBtn.map { axBool($0, kAXEnabledAttribute as String) ? "ENABLED" : "DISABLED" } ?? "MISSING"
    let resetStr = st.resetAt.map { auditDf.string(from: $0) } ?? "none"
    log("DRY-RUN: Input=\(st.inputEl != nil ? "OK" : "MISSING") | DraftLen=\(st.draftText.count) | StopBtn=\(st.stopBtn != nil ? "VISIBLE" : "none") | SendBtn=\(sendState)('\(st.sendName)') | UsageBtn=\(st.usageBtn != nil ? "OK" : "MISSING") | ResetAt=\(resetStr)")
    for kw in chatKeywords {
        if let (_, matched) = findSidebarChat(appEl, keyword: kw) {
            log("DRY-RUN CHAT '\(kw)': MATCHED '\(matched)'")
        } else {
            log("DRY-RUN CHAT '\(kw)': NOT FOUND")
        }
    }
    exit(0)
}

let blocker = SleepBlocker()
blocker.enable(reason: "codex_auto_resume waiting for quota reset")
defer { blocker.disable() }

if targetAt == nil {
    let st1 = scanWindow(appEl)
    if let dt = st1.resetAt {
        targetAt = dt
        log("从当前界面读取到重置时间: \(auditDf.string(from: dt))")
    } else if let ub = st1.usageBtn {
        AXUIElementPerformAction(ub, kAXPressAction as CFString)
        runLoopSleep(0.7)
        let st2 = scanWindow(appEl)
        AXUIElementPerformAction(ub, kAXPressAction as CFString)
        if let dt = st2.resetAt {
            targetAt = dt
            log("从「用量」弹窗读取到重置时间: \(auditDf.string(from: dt))")
        }
    }
}

guard let baseTarget = targetAt else {
    log("ERROR: 未能自动读取重置时间，请传入 --at HH:MM")
    exit(3)
}

let fireAt = explicitWait ? baseTarget : baseTarget.addingTimeInterval(bufferSec)
log("计划触发时间: \(auditDf.string(from: fireAt))（期间不会修改输入框草稿）")

while Date() < fireAt {
    let rem = fireAt.timeIntervalSinceNow
    if rem > 300 {
        log("距离恢复发送还剩 \(formatDuration(rem))")
        runLoopSleep(300)
    } else if rem > 30 {
        log("距离恢复发送还剩 \(formatDuration(rem))")
        runLoopSleep(30)
    } else {
        runLoopSleep(max(1, rem))
    }
}

log("已到达恢复时间，正在检查状态并准备点击发送...")
if chatKeywords.isEmpty {
    exit(triggerSend(app, appEl, chatName: nil, allowEmpty: allowEmpty, fallbackPrompt: fallbackPrompt) ? 0 : 4)
} else {
    var allOk = true
    for kw in chatKeywords {
        guard let (el, matched) = findSidebarChat(appEl, keyword: kw) else {
            log("[\(kw)] 未在左侧边栏找到匹配会话，跳过。")
            allOk = false
            continue
        }
        app.activate()
        runLoopSleep(0.2)
        let pressRes = AXUIElementPerformAction(el, kAXPressAction as CFString)
        if pressRes != .success {
            log("[\(kw)] 切换到「\(matched)」失败 (AXPress \(pressRes.rawValue))，跳过。")
            allOk = false
            continue
        }
        log("[\(kw)] 已切换到会话「\(matched)」，等待加载...")
        runLoopSleep(1.2)
        let ok = triggerSend(app, appEl, chatName: kw, allowEmpty: allowEmpty, fallbackPrompt: fallbackPrompt)
        if !ok { allOk = false }
        runLoopSleep(1.0)
    }
    exit(allOk ? 0 : 5)
}
