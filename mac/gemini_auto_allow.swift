import Cocoa
import ApplicationServices

func getStringAttr(_ element: AXUIElement, _ attr: String) -> String? {
    var value: AnyObject?
    let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
    if err == .success, let str = value as? String {
        return str
    }
    return nil
}

func getChildren(_ element: AXUIElement) -> [AXUIElement] {
    var value: AnyObject?
    let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
    if err == .success, let arr = value as? [AXUIElement] {
        return arr
    }
    return []
}

func isAllowButton(_ element: AXUIElement) -> String? {
    guard let role = getStringAttr(element, kAXRoleAttribute), role == kAXButtonRole else {
        return nil
    }
    if let ident = getStringAttr(element, kAXIdentifierAttribute), ident == "tab_stop_Allow" {
        return "Allow(id)"
    }
    let candidates = [
        getStringAttr(element, kAXTitleAttribute) ?? "",
        getStringAttr(element, kAXDescriptionAttribute) ?? "",
        getStringAttr(element, kAXValueAttribute) ?? ""
    ]
    for c in candidates {
        let trimmed = c.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "Allow" || trimmed == "允许" ||
           trimmed.hasPrefix("Allow,") || trimmed.hasPrefix("允许,") {
            return trimmed
        }
    }
    return nil
}

func findAndClickAllow(_ element: AXUIElement, depth: Int = 0) -> String? {
    if depth > 60 { return nil }

    if let label = isAllowButton(element) {
        let res = AXUIElementPerformAction(element, kAXPressAction as CFString)
        if res == .success {
            return label
        }
    }

    for child in getChildren(element) {
        if let clicked = findAndClickAllow(child, depth: depth + 1) {
            return clicked
        }
    }
    return nil
}

struct SidebarChat {
    let id: String
    let label: String
    let element: AXUIElement
}

func findNeedsAttentionChats(_ element: AXUIElement, depth: Int = 0, results: inout [SidebarChat]) {
    if depth > 25 { return }

    if let role = getStringAttr(element, kAXRoleAttribute), role == kAXButtonRole,
       let ident = getStringAttr(element, kAXIdentifierAttribute),
       ident.hasPrefix("sidebar.conversation.") {
        let title = getStringAttr(element, kAXTitleAttribute) ?? ""
        let desc = getStringAttr(element, kAXDescriptionAttribute) ?? ""
        let text = !title.isEmpty ? title : desc
        if text.contains("Needs attention") || text.contains("需要注意") {
            let shortName = text
                .replacingOccurrences(of: ", Needs attention", with: "")
                .replacingOccurrences(of: ", 需要注意", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            results.append(SidebarChat(id: ident, label: shortName, element: element))
            return
        }
    }

    for child in getChildren(element) {
        findNeedsAttentionChats(child, depth: depth + 1, results: &results)
    }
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

let interval = Double(CommandLine.arguments.dropFirst().first ?? "1.0") ?? 1.0
let nonApprovalCooldown: TimeInterval = 15.0
var cooldownUntil: [String: Date] = [:]

let trusted = AXIsProcessTrusted()
let initialWindows = getGeminiWindows()

print("[gemini_auto_allow] AXIsProcessTrusted=\(trusted), Gemini窗口数=\(initialWindows.count), 多会话自动切换=已开启, 轮询间隔=\(interval)s")
if !trusted {
    fputs("[gemini_auto_allow] 警告: 当前终端尚未获得辅助功能权限，请按 ⌘Q 完全重启终端后再运行。\n", stderr)
}
fflush(stdout)

let df = DateFormatter()
df.dateFormat = "HH:mm:ss"

while true {
    let windows = getGeminiWindows()
    var clickedAny = false

    // 1. 优先检查所有已打开窗口的当前视图
    for win in windows {
        if let clicked = findAndClickAllow(win) {
            print("[\(df.string(from: Date()))] 已自动点击: \(clicked)")
            fflush(stdout)
            clickedAny = true
            Thread.sleep(forTimeInterval: 1.5)
            break
        }
    }

    // 2. 若当前视图无 Allow，再巡检侧边栏带 Needs attention 的后台会话
    if !clickedAny {
        let now = Date()
        for win in windows {
            var pendingChats: [SidebarChat] = []
            findNeedsAttentionChats(win, results: &pendingChats)

            for chat in pendingChats {
                if let until = cooldownUntil[chat.id], now < until {
                    continue
                }
                let pressRes = AXUIElementPerformAction(chat.element, kAXPressAction as CFString)
                if pressRes == .success {
                    Thread.sleep(forTimeInterval: 0.35)
                    if let clicked = findAndClickAllow(win) {
                        let preview = String(chat.label.prefix(24))
                        print("[\(df.string(from: Date()))] 已切换至「\(preview)」并自动点击: \(clicked)")
                        fflush(stdout)
                        clickedAny = true
                        Thread.sleep(forTimeInterval: 1.5)
                        break
                    } else {
                        // 非审批类 Needs attention（如等待文字回复），冷却 15 秒避免反复切屏
                        cooldownUntil[chat.id] = Date().addingTimeInterval(nonApprovalCooldown)
                    }
                }
            }
            if clickedAny { break }
        }
    }

    Thread.sleep(forTimeInterval: interval)
}
