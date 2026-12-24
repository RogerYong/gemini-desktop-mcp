import Cocoa
import ApplicationServices
import CoreGraphics

enum AppPolicy: String {
    case always
    case once
    case off
}

enum InProgressPolicy: String {
    case background
    case always
    case off
}

let geminiBundleID = "com.google.GeminiMacOS"
let logFilePath = "/tmp/gemini_auto_allow.log"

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
            FileManager.default.createFile(atPath: logFilePath, contents: data, attributes: [.posixPermissions: 0o600])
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
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

func getAttr(_ element: AXUIElement, _ attr: String) -> AnyObject? {
    var value: AnyObject?
    let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
    return err == .success ? value : nil
}

func getStringAttr(_ element: AXUIElement, _ attr: String) -> String? {
    return getAttr(element, attr) as? String
}

func getBoolAttr(_ element: AXUIElement, _ attr: String) -> Bool? {
    if let b = getAttr(element, attr) as? Bool {
        return b
    }
    if let n = getAttr(element, attr) as? NSNumber {
        return n.boolValue
    }
    return nil
}

func isElementEnabled(_ element: AXUIElement) -> Bool {
    return getBoolAttr(element, kAXEnabledAttribute) ?? true
}

func getParent(_ element: AXUIElement) -> AXUIElement? {
    guard let val = getAttr(element, kAXParentAttribute) else { return nil }
    return (val as! AXUIElement)
}

func getChildren(_ element: AXUIElement) -> [AXUIElement] {
    if let arr = getAttr(element, kAXChildrenAttribute) as? [AXUIElement] {
        return arr
    }
    return []
}

// MARK: - Audit Summary Extraction

func collectTexts(_ element: AXUIElement, depth: Int = 0, limit: Int = 12, results: inout [String]) {
    if depth > 6 || results.count >= limit { return }
    let role = getStringAttr(element, kAXRoleAttribute) ?? ""
    if role == kAXStaticTextRole || role == kAXTextAreaRole || role == "AXHeading" {
        let candidates = [
            getStringAttr(element, kAXValueAttribute) ?? "",
            getStringAttr(element, kAXTitleAttribute) ?? "",
            getStringAttr(element, kAXDescriptionAttribute) ?? ""
        ]
        for raw in candidates {
            let trimmed = raw
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty,
               trimmed != "Allow", trimmed != "允许",
               trimmed != "Deny", trimmed != "拒绝",
               trimmed != "继续", trimmed != "Continue",
               trimmed != "停止", trimmed != "Stop",
               !results.contains(trimmed) {
                results.append(trimmed)
                break
            }
        }
    }
    for child in getChildren(element) {
        collectTexts(child, depth: depth + 1, limit: limit, results: &results)
        if results.count >= limit { break }
    }
}

func extractCardSummary(for button: AXUIElement) -> String {
    var container = button
    for _ in 0..<4 {
        guard let parent = getParent(container) else { break }
        let role = getStringAttr(parent, kAXRoleAttribute) ?? ""
        if role == kAXWindowRole || role == kAXApplicationRole || role == kAXScrollAreaRole {
            break
        }
        container = parent
    }
    var texts: [String] = []
    collectTexts(container, results: &texts)
    if texts.isEmpty { return "(无摘要)" }
    let joined = texts.joined(separator: " | ")
    if joined.count > 160 {
        return String(joined.prefix(160)) + "..."
    }
    return joined
}

// MARK: - Button & Sidebar Detection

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
    let isSelected: Bool
    let element: AXUIElement
}

struct WindowScanResult {
    var pauseReason: String?
    var hasTryAgainBtn = false
    var hasGoBackBtn = false
    var allowButton: (element: AXUIElement, label: String)?
    var hasDraft = false
    var composeBox: AXUIElement?
    var sendButton: AXUIElement?
    var hasStopButton = false
    var autoContinueMessage: String?
    var sidebarChatCount = 0
    var selectedChat: SidebarChat?
    var allSidebarChats: [SidebarChat] = []
    var pendingChats: [SidebarChat] = []
    var visitedChatNodes = 0
}

func isAutoContinuePrompt(_ raw: String) -> Bool {
    let lower = raw.lowercased()
    let limitKeywords = [
        "工具调用次数已达上限",
        "工具调用已达上限",
        "调用次数已达上限",
        "tool call limit",
        "tool-call limit",
        "maximum tool calls"
    ]
    let replyKeywords = [
        "请回复「继续」",
        "请回复“继续”",
        "请回复\"继续\"",
        "回复「继续」",
        "回复“继续”",
        "reply \"continue\"",
        "reply 'continue'",
        "reply continue"
    ]
    let hasLimit = limitKeywords.contains { lower.contains($0) }
    let hasReply = replyKeywords.contains { lower.contains($0) }
    return hasLimit && hasReply
}

func findEnabledSendButton(_ element: AXUIElement, depth: Int = 0) -> AXUIElement? {
    if depth > 30 { return nil }
    let role = getStringAttr(element, kAXRoleAttribute) ?? ""
    if role == kAXOutlineRole || role == kAXMenuBarRole || role == "AXToolbar" || role == kAXScrollBarRole {
        return nil
    }
    if role == kAXButtonRole && isElementEnabled(element) {
        if matchLabel(element, targets: ["Send", "发送", "Send message", "发送消息", "Submit", "提交"], prefixes: ["Send,", "发送,"]) != nil {
            return element
        }
        return nil
    }
    for child in getChildren(element).reversed() {
        if let btn = findEnabledSendButton(child, depth: depth + 1) {
            return btn
        }
    }
    return nil
}

func isElementOrRowSelected(_ element: AXUIElement) -> Bool {
    if (getBoolAttr(element, kAXSelectedAttribute) ?? false) || (getBoolAttr(element, kAXValueAttribute) ?? false) {
        return true
    }
    var current: AXUIElement = element
    for _ in 0..<2 {
        guard let parent = getParent(current) else { break }
        let role = getStringAttr(parent, kAXRoleAttribute) ?? ""
        if role == kAXRowRole || role == "AXGroup" {
            if getBoolAttr(parent, kAXSelectedAttribute) ?? false {
                return true
            }
        }
        if role == kAXOutlineRole || role == kAXWindowRole || role == kAXApplicationRole {
            break
        }
        current = parent
    }
    return false
}

func isNewChatWindowTitle(_ title: String) -> Bool {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return true }
    let newChatTitles: Set<String> = ["Gemini", "New chat", "New Chat", "新对话", "新建对话", "Gemini — New chat", "Gemini — 新对话"]
    return newChatTitles.contains(trimmed)
}

func matchChatByWindowTitle(_ winTitle: String, chats: [SidebarChat]) -> SidebarChat? {
    let trimmed = winTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return nil }
    for chat in chats where !chat.label.isEmpty {
        if trimmed == chat.label || trimmed == "Gemini — \(chat.label)" || trimmed == "Gemini - \(chat.label)" || trimmed.hasSuffix(" — \(chat.label)") {
            return chat
        }
    }
    return nil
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

    // 2. Computer use / MCP 授权卡片：Always allow / 在此对话中允许 / Allow once
    switch appPolicy {
    case .always:
        if let label = matchLabel(
            element,
            targets: [
                "Always allow", "始终允许", "总是允许",
                "在此对话中允许", "Allow for this chat", "Allow in this chat",
                "Allow for this conversation", "Allow in this conversation"
            ],
            prefixes: [
                "Always allow,", "始终允许,", "总是允许,",
                "Always allow ", "始终允许 ", "总是允许 ",
                "在此对话中允许,", "在此对话中允许 ",
                "Allow for this chat", "Allow in this chat",
                "Allow for this conversation", "Allow in this conversation"
            ]
        ) {
            return label
        }
    case .once:
        if let label = matchLabel(
            element,
            targets: ["Allow once", "允许一次"],
            prefixes: ["Allow once,", "允许一次,", "Allow once ", "允许一次 "]
        ) {
            return label
        }
    case .off:
        break
    }

    // 3. 备份失败提示卡片（Backup can't be completed）：继续 / Continue
    if let label = matchLabel(
        element,
        targets: ["继续", "Continue"],
        prefixes: ["继续,", "Continue,", "继续 ", "Continue "]
    ) {
        let summary = extractCardSummary(for: element).lowercased()
        if summary.contains("backup") || summary.contains("备份") {
            return label
        }
    }

    return nil
}

func isSessionErrorCard(for button: AXUIElement) -> Bool {
    let summary = extractCardSummary(for: button).lowercased()
    let hasErrorPhrase =
        summary.contains("something went wrong") ||
        summary.contains("ended unexpectedly") ||
        summary.contains("会话异常") ||
        summary.contains("出错了") ||
        summary.contains("出现错误") ||
        summary.contains("发生错误")
    return hasErrorPhrase
}

// In scanWindow button check:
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
            let selected = isElementOrRowSelected(element)
            let needsAttention = text.contains("Needs attention") || text.contains("需要注意")
            let inProgress = text.contains("In progress") || text.contains("进行中")
            let shortName = normalizeChatTitle(text)
            let chat = SidebarChat(id: ident, label: shortName, isNeedsAttention: needsAttention, isSelected: selected, element: element)
            result.sidebarChatCount += 1
            result.allSidebarChats.append(chat)
            if selected && result.selectedChat == nil {
                result.selectedChat = chat
            }
            if needsAttention || inProgress {
                result.pendingChats.append(chat)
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
        if !result.hasStopButton && matchLabel(element, targets: ["Stop", "停止", "Stop generating", "停止生成", "停止回复"]) != nil {
            result.hasStopButton = true
        }
        if result.sendButton == nil && isElementEnabled(element) && matchLabel(element, targets: ["Send", "发送", "Send message", "发送消息", "Submit", "提交"], prefixes: ["Send,", "发送,"]) != nil {
            result.sendButton = element
        }
        if result.pauseReason == nil && depth <= 45 {
            let isRetry = matchLabel(element, targets: ["Try again", "重试"]) != nil
            let isGoBack = matchLabel(element, targets: ["Go back", "返回"]) != nil
            if isRetry || isGoBack {
                if isSessionErrorCard(for: element) {
                    result.pauseReason = "会话异常结束 (Something went wrong)"
                }
            }
        }
        return
    }

    if role == kAXStaticTextRole {
        let raw = (getStringAttr(element, kAXValueAttribute) ?? getStringAttr(element, kAXTitleAttribute) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty {
            if result.pauseReason == nil && depth <= 45 && raw.count <= 180 {
                if raw == "Limit reached" ||
                   raw.hasPrefix("You've reached your") ||
                   raw.hasPrefix("You reached your") ||
                   raw.hasPrefix("The session ended unexpectedly.") ||
                   raw.hasPrefix("已达到使用上限") ||
                   raw.hasPrefix("额度已用完") {
                    result.pauseReason = raw
                }
            }
            if result.autoContinueMessage == nil && depth <= 55 && raw.count <= 400 && isAutoContinuePrompt(raw) {
                result.autoContinueMessage = raw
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
                result.composeBox = element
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

// 独立扫描侧边栏会话列表（不受聊天区 260 节点早停上限影响）
func scanSidebarChats(
    _ element: AXUIElement,
    depth: Int = 0,
    inSidebar: Bool = false,
    result: inout WindowScanResult
) {
    if depth > 35 { return }
    let role = getStringAttr(element, kAXRoleAttribute) ?? ""

    if !inSidebar {
        if role == kAXMenuBarRole || role == "AXToolbar" || role == kAXScrollBarRole || role == kAXImageRole || role == "AXLink" || role == kAXStaticTextRole || role == kAXTextAreaRole {
            return
        }
        if role == kAXOutlineRole {
            for child in getChildren(element) {
                scanSidebarChats(child, depth: depth + 1, inSidebar: true, result: &result)
            }
            return
        }
        // 只在浅层结构容器里寻找侧边栏，避免钻进聊天消息子树
        if depth <= 10 {
            for child in getChildren(element) {
                scanSidebarChats(child, depth: depth + 1, inSidebar: false, result: &result)
            }
        }
        return
    }

    if role == kAXButtonRole,
       let ident = getStringAttr(element, kAXIdentifierAttribute),
       ident.hasPrefix("sidebar.conversation.") {
        let title = getStringAttr(element, kAXTitleAttribute) ?? ""
        let desc = getStringAttr(element, kAXDescriptionAttribute) ?? ""
        let text = !title.isEmpty ? title : desc
        let selected = isElementOrRowSelected(element)
        let needsAttention = text.contains("Needs attention") || text.contains("需要注意")
        let inProgress = text.contains("In progress") || text.contains("进行中")
        let shortName = normalizeChatTitle(text)
        let chat = SidebarChat(id: ident, label: shortName, isNeedsAttention: needsAttention, isSelected: selected, element: element)
        result.sidebarChatCount += 1
        result.allSidebarChats.append(chat)
        if selected && result.selectedChat == nil {
            result.selectedChat = chat
        }
        if needsAttention || inProgress {
            result.pendingChats.append(chat)
        }
        return
    }
    if depth < 30 {
        for child in getChildren(element) {
            scanSidebarChats(child, depth: depth + 1, inSidebar: true, result: &result)
        }
    }
}

// MARK: - App Discovery & Interaction Check

func getGeminiApps() -> [NSRunningApplication] {
    let byBundle = NSWorkspace.shared.runningApplications.filter {
        $0.bundleIdentifier == geminiBundleID
    }
    if !byBundle.isEmpty {
        return byBundle
    }
    return NSWorkspace.shared.runningApplications.filter {
        $0.localizedName == "Gemini" && !($0.bundleIdentifier?.contains("FinderSync") ?? false)
    }
}

func isGeminiFrontmost() -> Bool {
    guard let front = NSWorkspace.shared.frontmostApplication else { return false }
    return front.bundleIdentifier == geminiBundleID || front.localizedName == "Gemini"
}

func isUserInteractingWithGemini(idleThreshold: TimeInterval) -> Bool {
    guard isGeminiFrontmost() else {
        return false
    }
    let keyIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    let leftClickIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
    let rightClickIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseDown)
    let scrollIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .scrollWheel)
    let minIdle = min(keyIdle, min(leftClickIdle, min(rightClickIdle, scrollIdle)))
    if minIdle < idleThreshold {
        return true
    }
    return false
}

func getGeminiWindows() -> [AXUIElement] {
    var allWindows: [AXUIElement] = []
    for app in getGeminiApps() {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        if let windows = getAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] {
            allWindows.append(contentsOf: windows)
        }
    }
    return allWindows
}

// MARK: - AXObserver Event Manager

class AXEventBridge {
    private var observers: [pid_t: AXObserver] = [:]
    var eventTriggered = false

    func refreshObservers() {
        let apps = getGeminiApps()
        let activePids = Set(apps.map { $0.processIdentifier })

        for pid in Array(observers.keys) where !activePids.contains(pid) {
            if let obs = observers.removeValue(forKey: pid) {
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), .defaultMode)
            }
        }

        let notifications: [String] = [
            kAXCreatedNotification,
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            kAXTitleChangedNotification,
            kAXSelectedChildrenChangedNotification,
            kAXFocusedUIElementChangedNotification
        ]

        for app in apps {
            let pid = app.processIdentifier
            if observers[pid] != nil { continue }

            var obsOpt: AXObserver?
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            let err = AXObserverCreate(pid, { _, _, _, refcon in
                guard let refcon = refcon else { return }
                let bridge = Unmanaged<AXEventBridge>.fromOpaque(refcon).takeUnretainedValue()
                bridge.eventTriggered = true
            }, &obsOpt)

            guard err == .success, let obs = obsOpt else { continue }
            let axApp = AXUIElementCreateApplication(pid)
            for notif in notifications {
                AXObserverAddNotification(obs, axApp, notif as CFString, selfPtr)
            }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), .defaultMode)
            observers[pid] = obs
        }
    }
}

// MARK: - CLI Args & Env

var interval: Double = 3.0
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
var inProgressPolicy: InProgressPolicy = {
    if let env = ProcessInfo.processInfo.environment["GEMINI_IN_PROGRESS_POLICY"]?.lowercased(),
       let parsed = InProgressPolicy(rawValue: env) {
        return parsed
    }
    return .background
}()
var autoContinueEnabled: Bool = {
    guard let env = ProcessInfo.processInfo.environment["GEMINI_AUTO_CONTINUE"]?.lowercased() else {
        return false
    }
    return env == "1" || env == "true" || env == "yes" || env == "on"
}()
var autoContinueMax: Int = {
    if let env = ProcessInfo.processInfo.environment["GEMINI_AUTO_CONTINUE_MAX"],
       let val = Int(env), val >= 1 {
        return val
    }
    return 3
}()
let chatPrefixFilter = ProcessInfo.processInfo.environment["GEMINI_AUTO_ALLOW_CHAT_PREFIX"]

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
    } else if (arg == "--in-progress-policy" || arg == "-i"), i + 1 < args.count {
        if let parsed = InProgressPolicy(rawValue: args[i + 1].lowercased()) {
            inProgressPolicy = parsed
        }
        i += 2
        continue
    } else if arg.hasPrefix("--in-progress-policy=") {
        let val = String(arg.dropFirst("--in-progress-policy=".count)).lowercased()
        if let parsed = InProgressPolicy(rawValue: val) {
            inProgressPolicy = parsed
        }
    } else if arg == "--auto-continue" {
        autoContinueEnabled = true
    } else if arg == "--auto-continue-max", i + 1 < args.count {
        if let val = Int(args[i + 1]), val >= 1 {
            autoContinueMax = val
        }
        i += 2
        continue
    } else if arg.hasPrefix("--auto-continue-max=") {
        let valStr = String(arg.dropFirst("--auto-continue-max=".count))
        if let val = Int(valStr), val >= 1 {
            autoContinueMax = val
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
var autoContinueCounts: [String: Int] = [:]
var lastAutoContinueSignatures: [String: String] = [:]
var lastLoggedPauseReason: String?
var wasLocked = false

let axBridge = AXEventBridge()
axBridge.refreshObservers()

let trusted = AXIsProcessTrusted()
let initialApps = getGeminiApps()
let initialWindows = getGeminiWindows()

print("[gemini_auto_allow] AXIsProcessTrusted=\(trusted), Gemini进程数=\(initialApps.count), 窗口数=\(initialWindows.count), AXObserver事件唤醒=已开启, 切回原会话=已开启, App授权策略=\(appPolicy.rawValue), InProgress巡检=\(inProgressPolicy.rawValue), AutoContinue=\(autoContinueEnabled ? "on(max=\(autoContinueMax))" : "off"), 兜底轮询=\(interval)s, 审计日志=\(logFilePath)")
if let p = chatPrefixFilter, !p.isEmpty {
    print("[gemini_auto_allow] 会话前缀过滤=\(p)")
}
if !trusted {
    fputs("[gemini_auto_allow] 警告: 当前终端尚未获得辅助功能权限，请按 ⌘Q 完全重启终端后再运行。\n", stderr)
}
fflush(stdout)

var wasGeminiFrontmost = isGeminiFrontmost()

func waitUntilNextPoll(interval: TimeInterval) {
    let deadline = Date().addingTimeInterval(interval)
    axBridge.eventTriggered = false
    while Date() < deadline {
        let isFrontmost = isGeminiFrontmost()
        if isFrontmost && !wasGeminiFrontmost {
            wasGeminiFrontmost = true
            return
        }
        wasGeminiFrontmost = isFrontmost
        if axBridge.eventTriggered {
            // 120ms 轻量防抖，合并同一波 UI 刷新事件
            runLoopSleep(0.12)
            axBridge.eventTriggered = false
            return
        }
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 { break }
        runLoopSleep(min(remaining, 0.15))
    }
}

while true {
    if isScreenLocked() {
        if !wasLocked {
            auditLog("检测到锁屏，暂停轮询（解锁后自动恢复）")
            wasLocked = true
        }
        runLoopSleep(max(interval, 1.5))
        continue
    }

    if wasLocked {
        wasLocked = false
        cooldownUntil.removeAll()
        lastLoggedPauseReason = nil
        auditLog("检测到屏幕已解锁，已重置状态并恢复监听")
        runLoopSleep(0.8)
    }

    axBridge.refreshObservers()
    let windows = getGeminiWindows()
    var scans: [(win: AXUIElement, result: WindowScanResult)] = []
    var clickedAny = false
    var activePauseReason: String?

    // 1. 单次遍历所有已打开窗口（若当前视图已报额度上限或会话异常，则暂停点击 Allow）
    for win in windows {
        var scan = WindowScanResult()
        scanWindow(win, appPolicy: appPolicy, scanSidebar: false, result: &scan)
        if scan.allowButton == nil {
            scanSidebarChats(win, result: &scan)
        }
        scans.append((win, scan))

        if let pauseReason = scan.pauseReason {
            activePauseReason = pauseReason
            continue
        }
        if let btn = scan.allowButton {
            let summary = extractCardSummary(for: btn.element)
            let res = AXUIElementPerformAction(btn.element, kAXPressAction as CFString)
            if res == .success {
                lastLoggedPauseReason = nil
                auditLog("已自动点击 [当前视图] \(btn.label) | 摘要: \(summary)")
                clickedAny = true
                runLoopSleep(0.8)
                break
            }
        }
    }

    if let reason = activePauseReason, !clickedAny {
        if lastLoggedPauseReason != reason {
            auditLog("检测到「\(reason)」，已跳过当前异常会话（仍继续巡检其他正常后台会话）")
            lastLoggedPauseReason = reason
        }
    } else if activePauseReason == nil {
        if lastLoggedPauseReason != nil {
            auditLog("异常状态已清除，已恢复正常监听")
        }
        lastLoggedPauseReason = nil
    }

    // 1.5 若开启 --auto-continue，且该窗口未暂停、无待审批按钮、未流式输出、无草稿、用户空闲，检测到工具调用次数上限提示则自动回复「继续」
    if autoContinueEnabled && !clickedAny && !isUserInteractingWithGemini(idleThreshold: idleThreshold) {
        for (win, scan) in scans {
            guard scan.pauseReason == nil,
                  !scan.hasDraft, !scan.hasStopButton,
                  let promptText = scan.autoContinueMessage,
                  let box = scan.composeBox else {
                continue
            }
            let winTitle = getStringAttr(win, kAXTitleAttribute) ?? ""
            let currentChat = scan.selectedChat ?? matchChatByWindowTitle(winTitle, chats: scan.allSidebarChats)
            let chatKey = currentChat?.id ?? (winTitle.isEmpty ? "default" : winTitle)
            if lastAutoContinueSignatures[chatKey] == promptText {
                continue
            }
            let used = autoContinueCounts[chatKey] ?? 0
            if used >= autoContinueMax {
                continue
            }
            let setRes = AXUIElementSetAttributeValue(box, kAXValueAttribute as CFString, "继续" as CFTypeRef)
            if setRes == .success {
                runLoopSleep(0.2)
                if let sendBtn = findEnabledSendButton(win) ?? scan.sendButton {
                    if AXUIElementPerformAction(sendBtn, kAXPressAction as CFString) == .success {
                        lastAutoContinueSignatures[chatKey] = promptText
                        autoContinueCounts[chatKey] = used + 1
                        let preview = String(promptText.prefix(80)).replacingOccurrences(of: "\n", with: " ")
                        let label = currentChat?.label ?? (winTitle.isEmpty ? "当前视图" : winTitle)
                        auditLog("已自动回复「继续」 [\(String(label.prefix(24)))] (\(used + 1)/\(autoContinueMax)) | 命中: \(preview)")
                        clickedAny = true
                        runLoopSleep(1.0)
                        break
                    }
                }
            }
        }
    }

    // 2. 若当前视图无待审批按钮，在用户未打字且无草稿时巡检后台会话（即使当前窗口报错也跳过它并继续巡检其他正常会话）
    if !clickedAny && !isUserInteractingWithGemini(idleThreshold: idleThreshold) {
        let now = Date()
        let allowInProgressSwitch: Bool = {
            switch inProgressPolicy {
            case .background: return !isGeminiFrontmost()
            case .always: return true
            case .off: return false
            }
        }()
        for (win, scan) in scans {
            let winTitle = getStringAttr(win, kAXTitleAttribute) ?? ""
            let originalChat = scan.selectedChat ?? matchChatByWindowTitle(winTitle, chats: scan.allSidebarChats)
            let isCurrentWindowPaused = (scan.pauseReason != nil)
            if isCurrentWindowPaused, let orig = originalChat {
                cooldownUntil[orig.id] = Date().addingTimeInterval(brokenChatCooldown)
            }
            let isNewChat = (scan.sidebarChatCount > 0 && originalChat == nil && isNewChatWindowTitle(winTitle))
            if scan.hasDraft || isNewChat {
                continue
            }

            var pendingChats = scan.pendingChats
            pendingChats.sort { $0.isNeedsAttention && !$1.isNeedsAttention }

            for chat in pendingChats {
                if !chat.isNeedsAttention && !allowInProgressSwitch {
                    continue
                }
                if let orig = originalChat, orig.id == chat.id {
                    continue
                }
                if !chat.label.isEmpty && (winTitle == "Gemini — \(chat.label)" || winTitle == chat.label) {
                    continue
                }
                if let prefix = chatPrefixFilter, !prefix.isEmpty, !chat.label.hasPrefix(prefix) {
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
                        runLoopSleep(0.45)
                        switchedScan = WindowScanResult()
                        scanWindow(win, appPolicy: appPolicy, scanSidebar: false, result: &switchedScan)
                    }
                    if let pauseReason = switchedScan.pauseReason {
                        let preview = String(chat.label.prefix(24))
                        auditLog("会话「\(preview)」处于「\(pauseReason)」，跳过并冷却 60s")
                        cooldownUntil[chat.id] = Date().addingTimeInterval(brokenChatCooldown)
                        if !isCurrentWindowPaused, let orig = originalChat, orig.id != chat.id {
                            _ = AXUIElementPerformAction(orig.element, kAXPressAction as CFString)
                        }
                        continue
                    }
                    if let btn = switchedScan.allowButton {
                        let summary = extractCardSummary(for: btn.element)
                        if AXUIElementPerformAction(btn.element, kAXPressAction as CFString) == .success {
                            let preview = String(chat.label.prefix(24))
                            auditLog("已自动点击 [\(preview)] \(btn.label) | 摘要: \(summary)")
                            clickedAny = true
                            runLoopSleep(0.6)
                            if !isCurrentWindowPaused, let orig = originalChat, orig.id != chat.id {
                                _ = AXUIElementPerformAction(orig.element, kAXPressAction as CFString)
                            }
                            break
                        }
                    } else {
                        let cd = chat.isNeedsAttention ? nonApprovalCooldown : inProgressCooldown
                        cooldownUntil[chat.id] = Date().addingTimeInterval(cd)
                        if !isCurrentWindowPaused, let orig = originalChat, orig.id != chat.id {
                            _ = AXUIElementPerformAction(orig.element, kAXPressAction as CFString)
                        }
                    }
                }
            }
            if clickedAny { break }
        }
    }

    waitUntilNextPoll(interval: interval)
}
