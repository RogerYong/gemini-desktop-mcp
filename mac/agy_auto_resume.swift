import Cocoa
import ApplicationServices
import CoreGraphics
import IOKit.pwr_mgt

// MARK: - Config & Types

enum SendMode: String {
    case auto
    case ax
    case paste
}

let logFilePath = "/tmp/agy_auto_resume.log"

let auditDf: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func auditLog(_ message: String) {
    let line = "[\(auditDf.string(from: Date()))] \(message)"
    print(line)
    fflush(stdout)
    if let data = (line + "\n").data(using: .utf8) {
        if FileManager.default.fileExists(atPath: logFilePath) {
            if let fh = FileHandle(forWritingAtPath: logFilePath) {
                fh.seekToEndOfFile()
                fh.write(data)
                fh.closeFile()
            }
        } else {
            FileManager.default.createFile(
                atPath: logFilePath,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            )
        }
    }
}

func isScreenLocked() -> Bool {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
        return false
    }
    return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
}

func runLoopSleep(_ seconds: TimeInterval) {
    if seconds <= 0 { return }
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

func formatDuration(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds.rounded()))
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 {
        return String(format: "%dh%02dm%02ds", h, m, s)
    } else if m > 0 {
        return String(format: "%dm%02ds", m, s)
    }
    return "\(s)s"
}

// MARK: - Sleep Prevention (IOPMAssertion)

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
        if res == kIOReturnSuccess {
            active = true
            auditLog("已开启防休眠保护（等待配额刷新期间阻止系统空闲休眠）")
        }
    }

    func disable() {
        if !active { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
        active = false
        auditLog("已释放防休眠保护")
    }

    deinit {
        disable()
    }
}

// MARK: - AX Helpers

func getAttr(_ element: AXUIElement, _ attr: String) -> AnyObject? {
    var value: AnyObject?
    let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
    return err == .success ? value : nil
}

func getStringAttr(_ element: AXUIElement, _ attr: String) -> String? {
    return getAttr(element, attr) as? String
}

func getBoolAttr(_ element: AXUIElement, _ attr: String) -> Bool? {
    if let b = getAttr(element, attr) as? Bool { return b }
    if let n = getAttr(element, attr) as? NSNumber { return n.boolValue }
    return nil
}

func isElementEnabled(_ element: AXUIElement) -> Bool {
    return getBoolAttr(element, kAXEnabledAttribute) ?? true
}

func getChildren(_ element: AXUIElement) -> [AXUIElement] {
    if let arr = getAttr(element, kAXChildrenAttribute) as? [AXUIElement] {
        return arr
    }
    return []
}

func getElementFrame(_ element: AXUIElement) -> CGRect? {
    guard let posVal = getAttr(element, kAXPositionAttribute),
          let sizeVal = getAttr(element, kAXSizeAttribute) else {
        return nil
    }
    var point = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
          AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
        return nil
    }
    if size.width <= 0 || size.height <= 0 { return nil }
    return CGRect(origin: point, size: size)
}

func allTextCandidates(_ element: AXUIElement) -> [String] {
    let attrs = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute]
    var out: [String] = []
    for attr in attrs {
        if let s = getStringAttr(element, attr) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !out.contains(trimmed) {
                out.append(trimmed)
            }
        }
    }
    return out
}

func matchLabel(_ element: AXUIElement, targets: [String], prefixes: [String] = []) -> String? {
    let lowerTargets = Set(targets.map { $0.lowercased() })
    let lowerPrefixes = prefixes.map { $0.lowercased() }
    for c in allTextCandidates(element) {
        let lower = c.lowercased()
        if lowerTargets.contains(lower) {
            return c
        }
        for p in lowerPrefixes {
            if lower.hasPrefix(p) {
                return c
            }
        }
    }
    return nil
}

// MARK: - Reset Time Parsing

struct ParsedQuotaTime {
    let date: Date
    let isAbsolute: Bool
    let matchedText: String
}

func regexMatches(_ pattern: String, in text: String) -> [[String]] {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
        return []
    }
    let ns = text as NSString
    let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
    return matches.map { m in
        (0..<m.numberOfRanges).map { idx in
            let r = m.range(at: idx)
            return r.location != NSNotFound ? ns.substring(with: r) : ""
        }
    }
}

func parseAbsoluteDateTime(from text: String) -> ParsedQuotaTime? {
    // 匹配如 2026/12/26 00:10:16 或 2026-12-26 00:10:16 或 2026/12/26 00:10
    let pattern = #"(\d{4})[/-](\d{1,2})[/-](\d{1,2})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?"#
    for groups in regexMatches(pattern, in: text) {
        guard groups.count >= 7,
              let year = Int(groups[1]),
              let month = Int(groups[2]),
              let day = Int(groups[3]),
              let hour = Int(groups[4]),
              let minute = Int(groups[5]) else {
            continue
        }
        let second = Int(groups[6]) ?? 0
        var comps = DateComponents()
        comps.calendar = Calendar.current
        comps.timeZone = TimeZone.current
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        if let date = comps.date {
            return ParsedQuotaTime(date: date, isAbsolute: true, matchedText: groups[0])
        }
    }
    return nil
}

func parseRelativeDuration(from text: String, now: Date = Date()) -> ParsedQuotaTime? {
    // 匹配如 "Resets in 3h20m57s" / "Resets in 45m 12s" / "Resets in 1d2h"
    let enPattern = #"(?i)resets?\s+in\s+(?:(\d+)\s*d\s*)?(?:(\d+)\s*h\s*)?(?:(\d+)\s*m\s*)?(?:(\d+)\s*s)?"#
    for groups in regexMatches(enPattern, in: text) {
        guard groups.count >= 5 else { continue }
        let d = Int(groups[1]) ?? 0
        let h = Int(groups[2]) ?? 0
        let m = Int(groups[3]) ?? 0
        let s = Int(groups[4]) ?? 0
        let total = d * 86400 + h * 3600 + m * 60 + s
        if total > 0 {
            return ParsedQuotaTime(date: now.addingTimeInterval(TimeInterval(total)), isAbsolute: false, matchedText: groups[0])
        }
    }
    // 匹配中文相对时间，如 "3小时20分57秒后刷新"
    let zhPattern = #"(?:(\d+)\s*天\s*)?(?:(\d+)\s*小时\s*)?(?:(\d+)\s*分钟?\s*)?(?:(\d+)\s*秒\s*)?后?刷新"#
    for groups in regexMatches(zhPattern, in: text) {
        guard groups.count >= 5 else { continue }
        let d = Int(groups[1]) ?? 0
        let h = Int(groups[2]) ?? 0
        let m = Int(groups[3]) ?? 0
        let s = Int(groups[4]) ?? 0
        let total = d * 86400 + h * 3600 + m * 60 + s
        if total > 0 {
            return ParsedQuotaTime(date: now.addingTimeInterval(TimeInterval(total)), isAbsolute: false, matchedText: groups[0])
        }
    }
    return nil
}

func parseManualTimeArg(_ raw: String, now: Date = Date()) -> Date? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if let abs = parseAbsoluteDateTime(from: trimmed) {
        return abs.date
    }
    // 支持纯时分秒 "00:10:16" 或 "00:10"（自动推算为今天或明天的下一次出现）
    let hmsPattern = #"^(\d{1,2}):(\d{2})(?::(\d{2}))?$"#
    if let groups = regexMatches(hmsPattern, in: trimmed).first, groups.count >= 4,
       let hour = Int(groups[1]), let minute = Int(groups[2]) {
        let second = Int(groups[3]) ?? 0
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: now)
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        if var target = Calendar.current.date(from: comps) {
            if target <= now {
                target = Calendar.current.date(byAdding: .day, value: 1, to: target) ?? target
            }
            return target
        }
    }
    return nil
}

func parseManualDurationArg(_ raw: String) -> TimeInterval? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let sec = Double(trimmed), sec > 0 {
        return sec
    }
    let pattern = #"^(?:(\d+)d)?(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?$"#
    if let groups = regexMatches(pattern, in: trimmed).first, groups.count >= 5 {
        let d = Int(groups[1]) ?? 0
        let h = Int(groups[2]) ?? 0
        let m = Int(groups[3]) ?? 0
        let s = Int(groups[4]) ?? 0
        let total = d * 86400 + h * 3600 + m * 60 + s
        if total > 0 { return TimeInterval(total) }
    }
    return nil
}

// MARK: - Antigravity Window Scanner

struct AgyWindowScan {
    var quotaBannerDetected = false
    var quotaErrorDetected = false
    var quotaTexts: [String] = []
    var parsedAbsoluteTime: ParsedQuotaTime?
    var parsedRelativeTime: ParsedQuotaTime?
    var refreshButton: AXUIElement?
    var composeBox: AXUIElement?
    var composeBoxExactMatch = false
    var composeHasDraft = false
    var sendButton: AXUIElement?
    var hasStopButton = false
    var visitedNodes = 0

    var isQuotaLimited: Bool {
        return quotaBannerDetected || quotaErrorDetected
    }

    var bestResetTime: ParsedQuotaTime? {
        return parsedAbsoluteTime ?? parsedRelativeTime
    }

    var signature: String {
        if let abs = parsedAbsoluteTime {
            return "abs:\(abs.matchedText)"
        }
        if let first = quotaTexts.first {
            return "txt:\(first.prefix(80))"
        }
        return "quota"
    }

    var allSignatures: Set<String> {
        var set: Set<String> = []
        if let abs = parsedAbsoluteTime {
            set.insert("abs:\(abs.matchedText)")
        }
        for t in quotaTexts {
            set.insert("txt:\(t.prefix(80))")
        }
        if set.isEmpty {
            set.insert("quota")
        }
        return set
    }
}

func isQuotaBannerText(_ lower: String) -> Bool {
    return lower.contains("已达到基础模型配额上限") ||
        lower.contains("基础配额将于") ||
        lower.contains("模型配额上限") ||
        lower.contains("model quota limit") ||
        lower.contains("baseline quota") ||
        lower.contains("quota will refresh") ||
        lower.contains("quota refreshes") ||
        lower.contains("启用超额用量") ||
        lower.contains("enable overages") ||
        lower.contains("ai credits overage")
}

func isQuotaErrorText(_ lower: String) -> Bool {
    return lower.contains("individual quota reached") ||
        lower.contains("usage limit reached") ||
        lower.contains("quota reached") ||
        (lower.contains("配额") && (lower.contains("上限") || lower.contains("用完") || lower.contains("刷新")))
}

func composerMatchKind(_ element: AXUIElement, role: String) -> (matched: Bool, exact: Bool) {
    guard role == kAXTextAreaRole || role == kAXTextFieldRole else {
        return (false, false)
    }
    let placeholder = (getStringAttr(element, kAXPlaceholderValueAttribute) ?? "").lowercased()
    let help = (getStringAttr(element, kAXHelpAttribute) ?? "").lowercased()
    let desc = (getStringAttr(element, kAXDescriptionAttribute) ?? "").lowercased()
    let combined = "\(placeholder) \(help) \(desc)"

    if combined.contains("随时提问") ||
        combined.contains("可提及") ||
        combined.contains("可执行操作") ||
        combined.contains("ask anything") ||
        combined.contains("mention") ||
        combined.contains("enter your prompt") ||
        combined.contains("send a message") ||
        combined.contains("输入") ||
        combined.contains("prompt") {
        return (true, true)
    }

    // 兜底：可编辑的 AXTextArea（排除搜索框）
    if role == kAXTextAreaRole {
        let subrole = (getStringAttr(element, kAXSubroleAttribute) ?? "").lowercased()
        if subrole != "axsearchfield" {
            return (true, false)
        }
    }
    return (false, false)
}

func scanAgyWindow(
    _ element: AXUIElement,
    depth: Int = 0,
    maxNodes: Int = 3500,
    result: inout AgyWindowScan
) {
    if depth > 65 || result.visitedNodes >= maxNodes { return }
    result.visitedNodes += 1

    let role = getStringAttr(element, kAXRoleAttribute) ?? ""
    if role == kAXMenuBarRole || role == kAXScrollBarRole || role == kAXImageRole {
        return
    }

    if role == kAXStaticTextRole || role == "AXHeading" || role == kAXGroupRole {
        let texts = (role == kAXGroupRole)
            ? [getStringAttr(element, kAXDescriptionAttribute) ?? "", getStringAttr(element, kAXTitleAttribute) ?? ""]
            : allTextCandidates(element)

        for raw in texts {
            let trimmed = raw
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.count > 600 { continue }
            let lower = trimmed.lowercased()

            let bannerHit = isQuotaBannerText(lower)
            let errorHit = isQuotaErrorText(lower)
            if bannerHit || errorHit {
                if bannerHit { result.quotaBannerDetected = true }
                if errorHit { result.quotaErrorDetected = true }
                if !result.quotaTexts.contains(trimmed) && result.quotaTexts.count < 8 {
                    result.quotaTexts.append(trimmed)
                }
                if result.parsedAbsoluteTime == nil, let abs = parseAbsoluteDateTime(from: trimmed) {
                    result.parsedAbsoluteTime = abs
                }
                if result.parsedRelativeTime == nil, let rel = parseRelativeDuration(from: trimmed) {
                    result.parsedRelativeTime = rel
                }
            }
        }
    }

    if role == kAXButtonRole {
        if result.refreshButton == nil && isElementEnabled(element) {
            if matchLabel(element, targets: ["刷新", "Refresh"], prefixes: ["刷新", "Refresh"]) != nil {
                result.refreshButton = element
            }
        }
        if !result.hasStopButton {
            if matchLabel(element, targets: ["Stop", "停止", "Stop generating", "停止生成", "Cancel", "取消生成"]) != nil {
                let label = (allTextCandidates(element).first ?? "").lowercased()
                if label.contains("stop") || label.contains("停止") {
                    result.hasStopButton = true
                }
            }
        }
        if result.sendButton == nil && isElementEnabled(element) {
            if matchLabel(
                element,
                targets: ["Send", "发送", "Send message", "发送消息", "Submit", "提交"],
                prefixes: ["Send", "发送", "Submit"]
            ) != nil {
                result.sendButton = element
            }
        }
        return
    }

    let composerMatch = composerMatchKind(element, role: role)
    if composerMatch.matched {
        // 逆序遍历下先命中底部输入框；仅当当前为空，或之前是兜底命中而新元素精确命中 placeholder 时才更新
        if result.composeBox == nil || (!result.composeBoxExactMatch && composerMatch.exact) {
            let placeholder = (getStringAttr(element, kAXPlaceholderValueAttribute) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let val = (getStringAttr(element, kAXValueAttribute) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            result.composeBox = element
            result.composeBoxExactMatch = composerMatch.exact
            result.composeHasDraft = (!val.isEmpty && val != placeholder)
        }
        return
    }

    // 逆序遍历，优先访问页面底部（最新的错误消息、配额卡片与底部输入框）
    for child in getChildren(element).reversed() {
        if result.visitedNodes >= maxNodes { break }
        scanAgyWindow(child, depth: depth + 1, maxNodes: maxNodes, result: &result)
    }
}

func dumpAXTree(_ element: AXUIElement, depth: Int = 0, maxDepth: Int = 18, counter: inout Int, maxNodes: Int = 250) {
    if depth > maxDepth || counter >= maxNodes { return }
    let role = getStringAttr(element, kAXRoleAttribute) ?? "?"
    if role == kAXMenuBarRole || role == kAXScrollBarRole { return }

    let title = getStringAttr(element, kAXTitleAttribute) ?? ""
    let desc = getStringAttr(element, kAXDescriptionAttribute) ?? ""
    let val = getStringAttr(element, kAXValueAttribute) ?? ""
    let placeholder = getStringAttr(element, kAXPlaceholderValueAttribute) ?? ""
    let enabled = getBoolAttr(element, kAXEnabledAttribute)

    var parts: [String] = []
    if !title.isEmpty { parts.append("title=\"\(title.prefix(60))\"") }
    if !desc.isEmpty { parts.append("desc=\"\(desc.prefix(60))\"") }
    if !val.isEmpty { parts.append("val=\"\(val.replacingOccurrences(of: "\n", with: " ").prefix(80))\"") }
    if !placeholder.isEmpty { parts.append("ph=\"\(placeholder.prefix(50))\"") }
    if let e = enabled, !e { parts.append("disabled") }

    if !parts.isEmpty || role == kAXButtonRole || role == kAXTextAreaRole || role == kAXTextFieldRole || role == kAXWindowRole {
        let indent = String(repeating: "  ", count: depth)
        print("\(indent)[\(role)] \(parts.joined(separator: " "))")
        counter += 1
    }

    for child in getChildren(element) {
        if counter >= maxNodes { break }
        dumpAXTree(child, depth: depth + 1, maxDepth: maxDepth, counter: &counter, maxNodes: maxNodes)
    }
}

// MARK: - App Discovery & Input Synthesis

func findAntigravityApps(bundleIDOverride: String?, appNameOverride: String?) -> [NSRunningApplication] {
    let running = NSWorkspace.shared.runningApplications
    if let bid = bundleIDOverride, !bid.isEmpty {
        return running.filter { $0.bundleIdentifier?.lowercased() == bid.lowercased() }
    }
    if let name = appNameOverride, !name.isEmpty {
        let target = name.lowercased()
        let regular = running.filter {
            $0.activationPolicy == .regular &&
            (($0.localizedName?.lowercased().contains(target) ?? false) ||
             ($0.bundleIdentifier?.lowercased().contains(target) ?? false))
        }
        return regular.isEmpty ? running.filter {
            $0.localizedName?.lowercased().contains(target) ?? false
        } : regular
    }

    // 默认自动发现 Antigravity 桌面端主进程
    let regularMatches = running.filter { app in
        guard app.activationPolicy == .regular else { return false }
        let name = (app.localizedName ?? "").lowercased()
        let bid = (app.bundleIdentifier ?? "").lowercased()
        if bid.contains("findersync") || name.contains("helper") { return false }
        return name.contains("antigravity") || bid.contains("antigravity")
    }
    return regularMatches
}

func enableElectronAX(for app: NSRunningApplication) -> AXUIElement {
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    // Electron / Chromium 应用必须设置 AXManualAccessibility=true 才会向 AX 树暴露 DOM 节点
    AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    return axApp
}

func getAppWindows(apps: [NSRunningApplication]) -> [(app: NSRunningApplication, win: AXUIElement)] {
    var out: [(NSRunningApplication, AXUIElement)] = []
    for app in apps {
        let axApp = enableElectronAX(for: app)
        if let windows = getAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] {
            for win in windows {
                out.append((app, win))
            }
        }
    }
    return out
}

func isUserInteractingWithApp(apps: [NSRunningApplication], idleThreshold: TimeInterval) -> Bool {
    guard let front = NSWorkspace.shared.frontmostApplication else { return false }
    let targetPids = Set(apps.map { $0.processIdentifier })
    guard targetPids.contains(front.processIdentifier) else { return false }

    let keyIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    let leftIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
    let rightIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseDown)
    let scrollIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .scrollWheel)
    return min(keyIdle, min(leftIdle, min(rightIdle, scrollIdle))) < idleThreshold
}

func postMouseClick(at point: CGPoint) {
    let src = CGEventSource(stateID: .hidSystemState)
    if let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
       let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
        down.post(tap: .cghidEventTap)
        usleep(40_000)
        up.post(tap: .cghidEventTap)
    }
}

func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags = []) {
    let src = CGEventSource(stateID: .hidSystemState)
    if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
       let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) {
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        usleep(35_000)
        up.post(tap: .cghidEventTap)
    }
}

func trySendViaAX(win: AXUIElement, box: AXUIElement, sendButton: AXUIElement?, prompt: String) -> Bool {
    let setRes = AXUIElementSetAttributeValue(box, kAXValueAttribute as CFString, prompt as CFTypeRef)
    guard setRes == .success else { return false }
    runLoopSleep(0.25)

    // 校验写入是否真的生效（Electron 富文本输入框有时会返回 success 但不更新 DOM）
    let currentVal = (getStringAttr(box, kAXValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !currentVal.contains(prompt) {
        return false
    }

    // 重新查找已启用的发送按钮
    var rescan = AgyWindowScan()
    scanAgyWindow(win, result: &rescan)
    if let btn = rescan.sendButton ?? sendButton, isElementEnabled(btn) {
        if AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success {
            return true
        }
    }
    return false
}

func trySendViaPaste(app: NSRunningApplication, win: AXUIElement, box: AXUIElement, sendButton: AXUIElement?, prompt: String) -> Bool {
    let prevFrontmost = NSWorkspace.shared.frontmostApplication
    app.activate(options: [])
    runLoopSleep(0.35)

    // 聚焦输入框：优先 AXFocused，其次点击输入框中心
    _ = AXUIElementSetAttributeValue(box, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    if let frame = getElementFrame(box) {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        postMouseClick(at: center)
        runLoopSleep(0.2)
    } else {
        _ = AXUIElementPerformAction(box, kAXPressAction as CFString)
        runLoopSleep(0.2)
    }

    // 备份并写入剪贴板，Cmd+V 粘贴后还原
    let pb = NSPasteboard.general
    let savedString = pb.string(forType: .string)
    pb.clearContents()
    pb.setString(prompt, forType: .string)

    // Cmd + V (keyCode 9 = 'v')
    postKeyCombo(keyCode: 9, flags: .maskCommand)
    runLoopSleep(0.25)

    // 还原用户原剪贴板内容
    pb.clearContents()
    if let saved = savedString {
        pb.setString(saved, forType: .string)
    }

    // 优先点发送按钮，找不到则按 Return (keyCode 36)
    var rescan = AgyWindowScan()
    scanAgyWindow(win, result: &rescan)
    var sent = false
    if let btn = rescan.sendButton ?? sendButton, isElementEnabled(btn) {
        if AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success {
            sent = true
        }
    }
    if !sent {
        postKeyCombo(keyCode: 36, flags: [])
        sent = true
    }

    runLoopSleep(0.3)
    if let prev = prevFrontmost, prev.processIdentifier != app.processIdentifier {
        prev.activate(options: [])
    }
    return sent
}

func executeResume(
    app: NSRunningApplication,
    win: AXUIElement,
    scan: AgyWindowScan,
    prompt: String,
    sendMode: SendMode,
    dryRun: Bool
) -> Bool {
    if dryRun {
        auditLog("[DRY-RUN] 将点击「刷新」并发送「\(prompt)」")
        return true
    }

    // Step 1: 如果有「刷新」按钮，先点刷新让客户端拉取最新配额状态
    if let refreshBtn = scan.refreshButton {
        let res = AXUIElementPerformAction(refreshBtn, kAXPressAction as CFString)
        auditLog("已点击配额卡片「刷新」按钮 (AXPress=\(res == .success ? "ok" : "err:\(res.rawValue)"))")
        runLoopSleep(2.5)
    }

    // Step 2: 刷新后重扫，确认配额限制是否已解除并获取最新输入框引用
    var afterRefresh = AgyWindowScan()
    scanAgyWindow(win, result: &afterRefresh)

    if afterRefresh.quotaBannerDetected {
        // 如果配额横幅还在，看看是不是有新的未来刷新时间
        if let t = afterRefresh.bestResetTime, t.date.timeIntervalSinceNow > 5 {
            auditLog("刷新后仍处于配额上限，新的刷新时间为 \(auditDf.string(from: t.date))，继续等待")
            return false
        }
    }

    guard let box = afterRefresh.composeBox ?? scan.composeBox else {
        auditLog("警告：未找到输入框（可运行 --dump-tree 排查 AX 树结构）")
        return false
    }

    if afterRefresh.composeHasDraft {
        auditLog("检测到输入框已有草稿，跳过发送以免覆盖你的内容")
        return false
    }

    var sent = false
    switch sendMode {
    case .ax:
        sent = trySendViaAX(win: win, box: box, sendButton: afterRefresh.sendButton ?? scan.sendButton, prompt: prompt)
    case .paste:
        sent = trySendViaPaste(app: app, win: win, box: box, sendButton: afterRefresh.sendButton ?? scan.sendButton, prompt: prompt)
    case .auto:
        sent = trySendViaAX(win: win, box: box, sendButton: afterRefresh.sendButton ?? scan.sendButton, prompt: prompt)
        if !sent {
            auditLog("纯 AX 写入未生效（Electron 富文本输入框常见现象），自动回退到焦点粘贴模式")
            sent = trySendViaPaste(app: app, win: win, box: box, sendButton: afterRefresh.sendButton ?? scan.sendButton, prompt: prompt)
        }
    }

    if sent {
        auditLog("已自动发送续跑指令「\(prompt)」")
    } else {
        auditLog("发送续跑指令失败，将在下一轮重试")
    }
    return sent
}

// MARK: - CLI Argument Parsing

func printUsage() {
    print("""
    用法: ./agy_auto_resume.sh [选项]

    选项:
      --prompt <文本>          配额恢复后自动发送的指令（默认: "继续"）
      --buffer <秒>            配额刷新时间之后的额外缓冲秒数（默认: 15）
      --interval <秒>          常规轮询间隔秒数（默认: 10）
      --idle-seconds <秒>      前台防打断空闲阈值（默认: 5）
      --send-mode <模式>       发送方式: auto | ax | paste（默认: auto）
      --at <时间>              手动指定续跑时间，如 "2026/12/26 00:10:16" 或 "00:10:16"
      --in <时长>              手动指定倒计时，如 "3h20m" / "45m" / "120s"
      --once                   成功续跑一次后自动退出（默认常驻监听后续限额）
      --no-prevent-sleep       等待期间不阻止 macOS 自动休眠
      --bundle-id <ID>         手动指定目标应用 Bundle ID
      --app-name <名称>        手动指定目标应用名称（默认自动匹配 Antigravity）
      --dry-run                仅检测并打印日志，不实际点击或发送
      --dump-tree              打印当前 Antigravity 窗口 AX 树结构并退出（用于调试）
      -h, --help               显示帮助
    """)
}

var promptText = "继续"
var bufferSeconds: TimeInterval = 15.0
var pollInterval: TimeInterval = 10.0
var idleThreshold: TimeInterval = 5.0
var sendMode: SendMode = .auto
var manualTargetDate: Date?
var runOnce = false
var preventSleep = true
var bundleIDOverride: String?
var appNameOverride: String?
var dryRun = false
var dumpTreeOnly = false

let args = Array(CommandLine.arguments.dropFirst())
var idx = 0
while idx < args.count {
    let a = args[idx]
    switch a {
    case "-h", "--help":
        printUsage()
        exit(0)
    case "--prompt":
        if idx + 1 < args.count { promptText = args[idx + 1]; idx += 2; continue }
    case "--buffer":
        if idx + 1 < args.count, let v = Double(args[idx + 1]), v >= 0 { bufferSeconds = v; idx += 2; continue }
    case "--interval":
        if idx + 1 < args.count, let v = Double(args[idx + 1]), v >= 1 { pollInterval = v; idx += 2; continue }
    case "--idle-seconds":
        if idx + 1 < args.count, let v = Double(args[idx + 1]), v >= 0 { idleThreshold = v; idx += 2; continue }
    case "--send-mode":
        if idx + 1 < args.count, let m = SendMode(rawValue: args[idx + 1].lowercased()) { sendMode = m; idx += 2; continue }
    case "--at":
        if idx + 1 < args.count {
            if let d = parseManualTimeArg(args[idx + 1]) {
                manualTargetDate = d
            } else {
                fputs("[agy_auto_resume] 无法解析 --at 时间: \(args[idx + 1])\n", stderr)
                exit(1)
            }
            idx += 2
            continue
        }
    case "--in":
        if idx + 1 < args.count {
            if let dur = parseManualDurationArg(args[idx + 1]) {
                manualTargetDate = Date().addingTimeInterval(dur)
            } else {
                fputs("[agy_auto_resume] 无法解析 --in 时长: \(args[idx + 1])\n", stderr)
                exit(1)
            }
            idx += 2
            continue
        }
    case "--once":
        runOnce = true
    case "--no-prevent-sleep":
        preventSleep = false
    case "--bundle-id":
        if idx + 1 < args.count { bundleIDOverride = args[idx + 1]; idx += 2; continue }
    case "--app-name":
        if idx + 1 < args.count { appNameOverride = args[idx + 1]; idx += 2; continue }
    case "--dry-run":
        dryRun = true
    case "--dump-tree":
        dumpTreeOnly = true
    default:
        break
    }
    idx += 1
}

// MARK: - Startup & Diagnostic Mode

let trusted = AXIsProcessTrusted()
let initialApps = findAntigravityApps(bundleIDOverride: bundleIDOverride, appNameOverride: appNameOverride)
let initialWins = getAppWindows(apps: initialApps)

if dumpTreeOnly {
    print("[agy_auto_resume] AXIsProcessTrusted=\(trusted), 匹配进程数=\(initialApps.count), 窗口数=\(initialWins.count)")
    for app in initialApps {
        print("  App: name=\(app.localizedName ?? "?") bundleID=\(app.bundleIdentifier ?? "?") pid=\(app.processIdentifier)")
    }
    for (i, pair) in initialWins.enumerated() {
        let title = getStringAttr(pair.win, kAXTitleAttribute) ?? "(untitled)"
        print("\n=== Window #\(i) [\(title)] ===")
        var count = 0
        dumpAXTree(pair.win, counter: &count)
    }
    exit(0)
}

let appSummary = initialApps.map { "\($0.localizedName ?? "?")(\($0.bundleIdentifier ?? "?"))" }.joined(separator: ", ")
auditLog("启动 agy_auto_resume | AXTrusted=\(trusted) | 进程=\(appSummary.isEmpty ? "未找到(将持续等待)" : appSummary) | 窗口数=\(initialWins.count) | prompt=\"\(promptText)\" | buffer=\(Int(bufferSeconds))s | sendMode=\(sendMode.rawValue) | once=\(runOnce) | dryRun=\(dryRun)")

if !trusted {
    fputs("[agy_auto_resume] 警告：当前终端尚未获得辅助功能权限（系统设置 → 隐私与安全性 → 辅助功能），请授权并重启终端。\n", stderr)
}

let sleepBlocker = SleepBlocker()
signal(SIGINT) { _ in
    exit(0)
}

// MARK: - Main Watch Loop

struct ArmedTask {
    let signature: String
    var fireAt: Date
    var attempts: Int = 0
    var lastStatusLog: Date = .distantPast
    var associatedSignatures: Set<String> = []
}

var armed: ArmedTask?
if let manual = manualTargetDate {
    let fire = manual.addingTimeInterval(bufferSeconds)
    armed = ArmedTask(signature: "manual:\(auditDf.string(from: manual))", fireAt: fire)
    auditLog("已按手动参数设定续跑计划：将于 \(auditDf.string(from: fire)) 执行（剩余 \(formatDuration(fire.timeIntervalSinceNow))）")
    if preventSleep {
        sleepBlocker.enable(reason: "agy_auto_resume waiting for quota reset")
    }
}

var wasLocked = false
let maxRetriesPerEpisode = 5
let retryBackoffSeconds: TimeInterval = 30.0
var cooldownSignatures: [String: Date] = [:]

while true {
    if isScreenLocked() {
        if !wasLocked {
            auditLog("检测到屏幕已锁定，暂停操作（解锁后立即恢复检查）")
            wasLocked = true
        }
        runLoopSleep(min(pollInterval, 3.0))
        continue
    }

    if wasLocked {
        wasLocked = false
        auditLog("检测到屏幕已解锁，恢复监听")
        runLoopSleep(1.0)
    }

    let apps = findAntigravityApps(bundleIDOverride: bundleIDOverride, appNameOverride: appNameOverride)
    let winPairs = getAppWindows(apps: apps)

    // 扫描所有 Antigravity 窗口，优先处理检测到配额上限的窗口（或手动倒计时模式下的首个窗口）
    var targetPair: (app: NSRunningApplication, win: AXUIElement, scan: AgyWindowScan)?
    for pair in winPairs {
        var scan = AgyWindowScan()
        scanAgyWindow(pair.win, result: &scan)
        if scan.isQuotaLimited {
            targetPair = (pair.app, pair.win, scan)
            break
        }
        if targetPair == nil {
            targetPair = (pair.app, pair.win, scan)
        }
    }

    let now = Date()

    // 清理已过期的冷却签名
    cooldownSignatures = cooldownSignatures.filter { $0.value > now }

    // 自动从 UI 识别配额刷新时间并装弹（如果尚未手动设定，或发现了新的绝对刷新时间）
    if let tp = targetPair, tp.scan.isQuotaLimited {
        let sig = tp.scan.signature
        let allSigs = tp.scan.allSignatures
        let isAnyCooling = allSigs.contains { (cooldownSignatures[$0] ?? .distantPast) > now }
        let isSigCooling = (cooldownSignatures[sig] ?? .distantPast) > now

        if var current = armed, current.signature == sig {
            // 持续记录同一轮配额事件在屏幕上出现过的所有文案签名（含横幅与聊天历史里的 Resets in ...）
            current.associatedSignatures.formUnion(allSigs)
            armed = current
        } else if isSigCooling || (!tp.scan.quotaBannerDetected && isAnyCooling) {
            // 已处理过的同一配额事件（包括横幅消失后仍留在聊天记录里的旧 Resets in ...），跳过避免重复排程
        } else if let parsed = tp.scan.bestResetTime {
            let fireAt = parsed.date.addingTimeInterval(bufferSeconds)
            if armed == nil {
                armed = ArmedTask(signature: sig, fireAt: fireAt, associatedSignatures: allSigs)
                let src = parsed.isAbsolute ? "绝对时间 \(parsed.matchedText)" : "倒计时 \(parsed.matchedText)"
                auditLog("检测到配额上限（\(src)），已自动排程于 \(auditDf.string(from: fireAt))（含 +\(Int(bufferSeconds))s 缓冲，剩余 \(formatDuration(fireAt.timeIntervalSinceNow))）自动刷新并继续")
                if preventSleep {
                    sleepBlocker.enable(reason: "agy_auto_resume waiting for quota reset")
                }
            } else if parsed.isAbsolute, var current = armed, current.signature != sig, !current.signature.hasPrefix("manual:") {
                current.associatedSignatures.formUnion(allSigs)
                armed = ArmedTask(signature: sig, fireAt: fireAt, associatedSignatures: current.associatedSignatures)
                auditLog("检测到更新后的配额刷新时间（\(parsed.matchedText)），已重新排程于 \(auditDf.string(from: fireAt))")
            }
        } else if armed == nil {
            // 检测到配额上限文本但没解析出时间，每 60s 尝试点一次刷新检查是否恢复
            let fallbackFire = now.addingTimeInterval(60)
            armed = ArmedTask(signature: sig, fireAt: fallbackFire, associatedSignatures: allSigs)
            auditLog("检测到配额上限（未解析到具体刷新时间），将在 60s 后尝试刷新并检查")
            if preventSleep {
                sleepBlocker.enable(reason: "agy_auto_resume waiting for quota reset")
            }
        }
    } else if let current = armed, !current.signature.hasPrefix("manual:"), targetPair != nil {
        // 如果之前因 UI 限额排程，但用户已手动解锁/切号/横幅消失且正在生成，则解除排程并冷却相关签名
        if let tp = targetPair, tp.scan.hasStopButton {
            let expiry = Date().addingTimeInterval(6 * 3600)
            for s in current.associatedSignatures.union(tp.scan.allSignatures) {
                cooldownSignatures[s] = expiry
            }
            auditLog("检测到任务已恢复运行，自动取消当前等待排程")
            armed = nil
            sleepBlocker.disable()
        }
    }

    // 检查是否到达触发时间
    if var task = armed {
        let remaining = task.fireAt.timeIntervalSinceNow
        if remaining <= 0 {
            guard let tp = targetPair else {
                auditLog("已到续跑时间，但未找到运行中的 Antigravity 窗口，将在 \(Int(pollInterval))s 后重试")
                runLoopSleep(pollInterval)
                continue
            }

            if tp.scan.hasStopButton {
                auditLog("已到续跑时间，但检测到当前会话正在运行中，跳过本次发送")
                armed = nil
                sleepBlocker.disable()
                if runOnce { exit(0) }
                runLoopSleep(pollInterval)
                continue
            }

            if isUserInteractingWithApp(apps: apps, idleThreshold: idleThreshold) {
                auditLog("已到续跑时间，但检测到你正在操作 Antigravity，等待空闲 \(Int(idleThreshold))s 后执行")
                runLoopSleep(2.0)
                continue
            }

            task.attempts += 1
            let ok = executeResume(
                app: tp.app,
                win: tp.win,
                scan: tp.scan,
                prompt: promptText,
                sendMode: sendMode,
                dryRun: dryRun
            )

            if ok {
                // 冷却本轮涉及的所有签名（含绝对时间横幅与聊天历史里的旧 Resets in ...），避免旧消息误触发下一轮
                let expiry = Date().addingTimeInterval(6 * 3600)
                for s in task.associatedSignatures.union(tp.scan.allSignatures) {
                    cooldownSignatures[s] = expiry
                }
                armed = nil
                sleepBlocker.disable()
                if runOnce {
                    auditLog("已完成单次自动续跑（--once），程序退出")
                    exit(0)
                }
                // 发送后短暂观察 4 秒，确认没有立刻再次触发配额错误
                runLoopSleep(4.0)
            } else {
                if task.attempts >= maxRetriesPerEpisode {
                    auditLog("已连续重试 \(maxRetriesPerEpisode) 次仍未成功续跑，暂停本轮排程等待下一次状态变化")
                    let expiry = Date().addingTimeInterval(1800)
                    for s in task.associatedSignatures.union(tp.scan.allSignatures) {
                        cooldownSignatures[s] = expiry
                    }
                    armed = nil
                    sleepBlocker.disable()
                } else {
                    task.fireAt = Date().addingTimeInterval(retryBackoffSeconds)
                    armed = task
                    auditLog("将在 \(Int(retryBackoffSeconds))s 后进行第 \(task.attempts + 1)/\(maxRetriesPerEpisode) 次重试")
                }
            }
        } else {
            // 定期打印倒计时状态（避免刷屏）
            let logEvery: TimeInterval = remaining > 600 ? 300 : (remaining > 60 ? 60 : 15)
            if now.timeIntervalSince(task.lastStatusLog) >= logEvery {
                auditLog("等待配额刷新中，距离自动续跑还剩 \(formatDuration(remaining))（计划时间 \(auditDf.string(from: task.fireAt))）")
                task.lastStatusLog = now
                armed = task
            }
            // 临近触发时提高唤醒精度
            let sleepSec = min(pollInterval, max(1.0, remaining))
            runLoopSleep(sleepSec)
            continue
        }
    }

    runLoopSleep(pollInterval)
}
