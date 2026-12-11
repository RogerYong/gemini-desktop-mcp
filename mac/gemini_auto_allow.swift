import Cocoa
import ApplicationServices
import CoreGraphics

enum AppPolicy: String {
    case always
    case once
    case off
}

func isScreenLocked() -> Bool {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
        return false
    }
    return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
}

func runLoopSleep(_ seconds: TimeInterval) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

func getStringAttr(_ element: AXUIElement, _ attr: String) -> String? {
    var value: AnyObject?
    let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
    if err == .success, let str = value as? String {
        return str
    }
    return nil
}

func getBoolAttr(_ element: AXUIElement, _ attr: String) -> Bool? {
    var value: AnyObject?
    let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
    if err == .success, let b = value as? Bool {
        return b
    }
    return nil
}

func isElementEnabled(_ element: AXUIElement) -> Bool {
    return getBoolAttr(element, kAXEnabledAttribute) ?? true
}

func getChildren(_ element: AXUIElement) -> [AXUIElement] {
    var value: AnyObject?
    let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
    if err == .success, let arr = value as? [AXUIElement] {
        return arr
    }
    return []
}

func matchLabel(_ element: AXUIElement, targets: [String], prefixes: [String] = []) -> String? {
    let candidates = [
        getStringAttr(element, kAXTitleAttribute) ?? "",
        getStringAttr(element, kAXDescriptionAttribute) ?? "",
        getStringAttr(element, kAXValueAttribute) ?? ""
    ]
    for c in candidates {
        let trimmed = c.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }
        if targets.contains(trimmed) {
            return trimmed
        }
        for p in prefixes {
            if trimmed.hasPrefix(p) {
                return trimmed
            }
        }
    }
    return nil
}

struct SidebarChat {
    let id: String
    let label: String
    let isNeedsAttention: Bool
    let element: AXUIElement
}

struct WindowScanResult {
    var pauseReason: String?
    var hasTryAgainBtn = false
    var hasGoBackBtn = false
    var allowButton: (element: AXUIElement, label: String)?
    var hasDraft = false
    var pendingChats: [SidebarChat] = []
    var visitedChatNodes = 0
}

func normalizeChatTitle(_ text: String) -> String {
    var s = text
    for suffix in [", Needs attention", ", 需要注意", ", In progress", ", 进行中", ", Pinned", ", 已置顶"] {
        s = s.replacingOccurrences(of: suffix, with: "")
    }
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
}

func isApprovalButton(_ element: AXUIElement, appPolicy: AppPolicy) -> String? {
    guard let role = getStringAttr(element, kAXRoleAttribute), role == kAXButtonRole else {
        return nil
    }
    guard isElementEnabled(element) else {
        return nil
    }

    // 1. 单次工具调用审批按钮：Allow / 允许
    if let ident = getStringAttr(element, kAXIdentifierAttribute), ident == "tab_stop_Allow" {
        return "Allow(id)"
    }
    if let label = matchLabel(
        element,
        targets: ["Allow", "允许"],
        prefixes: ["Allow,", "允许,"]
    ) {
        return label
    }

    // 2. Computer use 第三方 App 授权卡片：Always allow / Allow once
    switch appPolicy {
    case .always:
        if let label = matchLabel(
            element,
            targets: ["Always allow", "始终允许", "总是允许"],
            prefixes: ["Always allow,", "始终允许,", "总是允许,"]
        ) {
            return label
        }
    case .once:
        if let label = matchLabel(
            element,
            targets: ["Allow once", "允许一次"],
            prefixes: ["Allow once,", "允许一次,"]
        ) {
            return label
        }
    case .off:
        break
    }

    return nil
}

// 单次遍历收集窗口状态（逆序优先命中最新消息，找到 Allow 或达到节点上限后立即早停，大幅降低对 Gemini 主线程的卡顿）
func scanWindow(
    _ element: AXUIElement,
    appPolicy: AppPolicy,
    depth: Int = 0,
    inSidebar: Bool = false,
    scanSidebar: Bool = true,
    result: inout WindowScanResult
) {
    if depth > 80 { return }
    if !inSidebar {
        if result.allowButton != nil || result.visitedChatNodes >= 260 {
            return
        }
        result.visitedChatNodes += 1
    }

    let role = getStringAttr(element, kAXRoleAttribute) ?? ""

    // 跳过不可能包含审批按钮/输入框/会话列表的子树
    if role == kAXMenuBarRole || role == "AXToolbar" || role == kAXScrollBarRole || role == kAXImageRole || role == "AXLink" {
        return
    }

    if role == kAXOutlineRole {
        if scanSidebar {
            for child in getChildren(element) {
                scanWindow(child, appPolicy: appPolicy, depth: depth + 1, inSidebar: true, scanSidebar: scanSidebar, result: &result)
            }
        }
        return
    }

    if inSidebar {
        if role == kAXButtonRole,
           let ident = getStringAttr(element, kAXIdentifierAttribute),
           ident.hasPrefix("sidebar.conversation.") {
            let title = getStringAttr(element, kAXTitleAttribute) ?? ""
            let desc = getStringAttr(element, kAXDescriptionAttribute) ?? ""
            let text = !title.isEmpty ? title : desc
            let needsAttention = text.contains("Needs attention") || text.contains("需要注意")
            let inProgress = text.contains("In progress") || text.contains("进行中")
            if needsAttention || inProgress {
                let shortName = normalizeChatTitle(text)
                result.pendingChats.append(SidebarChat(id: ident, label: shortName, isNeedsAttention: needsAttention, element: element))
            }
            return
        }
        if depth < 25 {
            for child in getChildren(element) {
                scanWindow(child, appPolicy: appPolicy, depth: depth + 1, inSidebar: true, scanSidebar: scanSidebar, result: &result)
            }
        }
        return
    }

    if role == kAXButtonRole {
        if result.allowButton == nil, let label = isApprovalButton(element, appPolicy: appPolicy) {
            result.allowButton = (element, label)
            return
        }
        if result.pauseReason == nil && depth <= 45 {
            if matchLabel(element, targets: ["Try again", "重试"]) != nil {
                result.hasTryAgainBtn = true
            } else if matchLabel(element, targets: ["Go back", "返回"]) != nil {
                result.hasGoBackBtn = true
            }
            if result.hasTryAgainBtn && result.hasGoBackBtn {
                result.pauseReason = "会话异常结束 (Something went wrong)"
            }
        }
        return
    }

    if role == kAXStaticTextRole {
        if result.pauseReason == nil && depth <= 45 {
            let raw = (getStringAttr(element, kAXValueAttribute) ?? getStringAttr(element, kAXTitleAttribute) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty && raw.count <= 180 {
                if raw == "Limit reached" ||
                   raw.hasPrefix("You've reached your") ||
                   raw.hasPrefix("You reached your") ||
                   raw.hasPrefix("The session ended unexpectedly.") ||
                   raw.hasPrefix("已达到使用上限") ||
                   raw.hasPrefix("额度已用完") {
                    result.pauseReason = raw
                }
            }
        }
        return
    }

    if role == kAXTextAreaRole {
        if !result.hasDraft && depth <= 25 {
            let help = getStringAttr(element, kAXHelpAttribute) ?? ""
            let placeholder = getStringAttr(element, kAXPlaceholderValueAttribute) ?? ""
            let isComposeBox =
                help.contains("Enter your prompt") ||
                help.contains("输入") ||
                placeholder.contains("What’s next") ||
                placeholder.contains("Ask Gemini") ||
                placeholder.contains("问问")

            if isComposeBox {
                let val = (getStringAttr(element, kAXValueAttribute) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty && val != placeholder {
                    result.hasDraft = true
                }
            }
        }
        return
    }

    // 逆序遍历聊天区子节点，优先命中最新一轮的 Allow/允许 按钮，避免在长对话旧消息上耗时
    for child in getChildren(element).reversed() {
        if result.allowButton != nil || result.visitedChatNodes >= 260 {
            break
        }
        scanWindow(child, appPolicy: appPolicy, depth: depth + 1, inSidebar: false, scanSidebar: scanSidebar, result: &result)
    }
}

func isUserInteractingWithGemini(idleThreshold: TimeInterval) -> Bool {
    guard NSWorkspace.shared.frontmostApplication?.localizedName == "Gemini" else {
        return false
    }
    let keyIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    if keyIdle < idleThreshold {
        return true
    }
    return false
}

func getGeminiWindows() -> [AXUIElement] {
    let apps = NSWorkspace.shared.runningApplications.filter {
        $0.localizedName == "Gemini"
    }
    var allWindows: [AXUIElement] = []
    for app in apps {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var windowsVal: AnyObject?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsVal) == .success,
           let windows = windowsVal as? [AXUIElement] {
            allWindows.append(contentsOf: windows)
        }
    }
    return allWindows
}

// 解析命令行参数与环境变量
var interval: Double = 1.0
var idleThreshold: TimeInterval = {
    if let env = ProcessInfo.processInfo.environment["GEMINI_IDLE_SECONDS"],
       let val = Double(env), val >= 0 {
        return val
    }
    return 5.0
}()
var appPolicy: AppPolicy = {
    if let env = ProcessInfo.processInfo.environment["GEMINI_APP_POLICY"]?.lowercased(),
       let parsed = AppPolicy(rawValue: env) {
        return parsed
    }
    return .always
}()

let args = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < args.count {
    let arg = args[i]
    if (arg == "--app-policy" || arg == "-p"), i + 1 < args.count {
        if let parsed = AppPolicy(rawValue: args[i + 1].lowercased()) {
            appPolicy = parsed
        }
        i += 2
        continue
    } else if arg.hasPrefix("--app-policy=") {
        let val = String(arg.dropFirst("--app-policy=".count)).lowercased()
        if let parsed = AppPolicy(rawValue: val) {
            appPolicy = parsed
        }
    } else if arg == "--idle-seconds", i + 1 < args.count {
        if let val = Double(args[i + 1]), val >= 0 {
            idleThreshold = val
        }
        i += 2
        continue
    } else if arg.hasPrefix("--idle-seconds=") {
        let valStr = String(arg.dropFirst("--idle-seconds=".count))
        if let val = Double(valStr), val >= 0 {
            idleThreshold = val
        }
    } else if let val = Double(arg), val > 0 {
        interval = val
    }
    i += 1
}

let nonApprovalCooldown: TimeInterval = 15.0
let inProgressCooldown: TimeInterval = 20.0
let brokenChatCooldown: TimeInterval = 60.0
var cooldownUntil: [String: Date] = [:]
var lastLoggedPauseReason: String?
var wasLocked = false

let trusted = AXIsProcessTrusted()
let initialWindows = getGeminiWindows()

print("[gemini_auto_allow] AXIsProcessTrusted=\(trusted), Gemini窗口数=\(initialWindows.count), 多会话自动切换=已开启(防打断=\(idleThreshold)s, 锁屏解锁自动恢复), App授权策略=\(appPolicy.rawValue), 轮询间隔=\(interval)s")
if !trusted {
    fputs("[gemini_auto_allow] 警告: 当前终端尚未获得辅助功能权限，请按 ⌘Q 完全重启终端后再运行。\n", stderr)
}
fflush(stdout)

let df = DateFormatter()
df.dateFormat = "HH:mm:ss"
var wasGeminiFrontmost = (NSWorkspace.shared.frontmostApplication?.localizedName == "Gemini")

func waitUntilNextPoll(interval: TimeInterval) {
    let deadline = Date().addingTimeInterval(interval)
    while Date() < deadline {
        let isFrontmost = (NSWorkspace.shared.frontmostApplication?.localizedName == "Gemini")
        if isFrontmost && !wasGeminiFrontmost {
            // 从其他应用/全屏空间切回 Gemini 时立即触发一次检查，减少等待延迟
            wasGeminiFrontmost = true
            return
        }
        wasGeminiFrontmost = isFrontmost
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 { break }
        runLoopSleep(min(remaining, 0.15))
    }
}

while true {
    if isScreenLocked() {
        if !wasLocked {
            print("[\(df.string(from: Date()))] 检测到锁屏，暂停轮询（解锁后自动恢复）")
            fflush(stdout)
            wasLocked = true
        }
        runLoopSleep(max(interval, 1.5))
        continue
    }

    if wasLocked {
        wasLocked = false
        cooldownUntil.removeAll()
        lastLoggedPauseReason = nil
        print("[\(df.string(from: Date()))] 检测到屏幕已解锁，已重置状态并恢复监听")
        fflush(stdout)
        runLoopSleep(0.8)
    }

    let windows = getGeminiWindows()
    var scans: [(win: AXUIElement, result: WindowScanResult)] = []
    var clickedAny = false
    var activePauseReason: String?

    // 1. 单次遍历所有已打开窗口（若当前视图已报额度上限或会话异常，则暂停点击 Allow）
    for win in windows {
        var scan = WindowScanResult()
        scanWindow(win, appPolicy: appPolicy, result: &scan)
        scans.append((win, scan))

        if let pauseReason = scan.pauseReason {
            activePauseReason = pauseReason
            continue
        }
        if let btn = scan.allowButton {
            let res = AXUIElementPerformAction(btn.element, kAXPressAction as CFString)
            if res == .success {
                lastLoggedPauseReason = nil
                print("[\(df.string(from: Date()))] 已自动点击: \(btn.label)")
                fflush(stdout)
                clickedAny = true
                runLoopSleep(0.8)
                break
            }
        }
    }

    if let reason = activePauseReason, !clickedAny {
        if lastLoggedPauseReason != reason {
            print("[\(df.string(from: Date()))] 检测到「\(reason)」，已暂停自动点击 Allow（恢复或切走后自动继续）")
            fflush(stdout)
            lastLoggedPauseReason = reason
        }
    } else if activePauseReason == nil {
        lastLoggedPauseReason = nil
    }

    // 2. 若当前视图无待审批按钮（且未处于限额/异常暂停），在用户未打字且无草稿时巡检后台会话
    if !clickedAny && activePauseReason == nil && !isUserInteractingWithGemini(idleThreshold: idleThreshold) {
        let now = Date()
        for (win, scan) in scans {
            if scan.hasDraft {
                continue
            }

            let winTitle = getStringAttr(win, kAXTitleAttribute) ?? ""
            var pendingChats = scan.pendingChats
            // 优先巡检明确标记 Needs attention 的会话，其次巡检 In progress（部分等待审批卡片在 AX 中仍显示为 In progress）
            pendingChats.sort { $0.isNeedsAttention && !$1.isNeedsAttention }

            for chat in pendingChats {
                if !chat.label.isEmpty && (winTitle == "Gemini — \(chat.label)" || winTitle == chat.label) {
                    continue
                }
                if let until = cooldownUntil[chat.id], now < until {
                    continue
                }
                let pressRes = AXUIElementPerformAction(chat.element, kAXPressAction as CFString)
                if pressRes == .success {
                    runLoopSleep(0.45)
                    var switchedScan = WindowScanResult()
                    scanWindow(win, appPolicy: appPolicy, scanSidebar: false, result: &switchedScan)
                    if switchedScan.allowButton == nil && switchedScan.pauseReason == nil {
                        // 长对话切屏后审批卡片渲染较慢，补等一次再判定
                        runLoopSleep(0.45)
                        switchedScan = WindowScanResult()
                        scanWindow(win, appPolicy: appPolicy, scanSidebar: false, result: &switchedScan)
                    }
                    if let pauseReason = switchedScan.pauseReason {
                        let preview = String(chat.label.prefix(24))
                        print("[\(df.string(from: Date()))] 会话「\(preview)」处于「\(pauseReason)」，跳过并冷却 60s")
                        fflush(stdout)
                        cooldownUntil[chat.id] = Date().addingTimeInterval(brokenChatCooldown)
                        continue
                    }
                    if let btn = switchedScan.allowButton,
                       AXUIElementPerformAction(btn.element, kAXPressAction as CFString) == .success {
                        let preview = String(chat.label.prefix(24))
                        print("[\(df.string(from: Date()))] 已切换至「\(preview)」并自动点击: \(btn.label)")
                        fflush(stdout)
                        clickedAny = true
                        runLoopSleep(0.8)
                        break
                    } else {
                        // 非审批类（如等待文字回复或仍在生成中），冷却避免反复切屏
                        let cd = chat.isNeedsAttention ? nonApprovalCooldown : inProgressCooldown
                        cooldownUntil[chat.id] = Date().addingTimeInterval(cd)
                    }
                }
            }
            if clickedAny { break }
        }
    }

    waitUntilNextPoll(interval: interval)
}
