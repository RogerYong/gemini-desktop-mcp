using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Automation;

namespace GeminiAutoAllow
{
    enum AppPolicy
    {
        Always,
        Once,
        Off
    }

    class SidebarChat
    {
        public string Id;
        public string Label;
        public bool IsNeedsAttention;
        public AutomationElement Element;
    }

    class AllowTarget
    {
        public AutomationElement Element;
        public string Label;
    }

    class WindowScanResult
    {
        public string PauseReason;
        public bool HasTryAgainBtn;
        public bool HasGoBackBtn;
        public AllowTarget AllowButton;
        public bool HasDraft;
        public List<SidebarChat> PendingChats = new List<SidebarChat>();
        public int VisitedChatNodes;
    }

    class WindowEntry
    {
        public IntPtr Handle;
        public string ProcessName;
        public string Title;
        public uint ProcessId;
    }

    class Program
    {
        #region Win32 Interop

        private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern bool IsWindowVisible(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool IsIconic(IntPtr hWnd);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

        [DllImport("user32.dll")]
        private static extern int GetWindowTextLength(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

        [DllImport("user32.dll")]
        private static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern IntPtr OpenInputDesktop(uint dwFlags, bool fInherit, uint dwDesiredAccess);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool CloseDesktop(IntPtr hDesktop);

        private const uint DESKTOP_SWITCHDESKTOP = 0x0100;

        [StructLayout(LayoutKind.Sequential)]
        private struct LASTINPUTINFO
        {
            public uint cbSize;
            public uint dwTime;
        }

        #endregion

        private const int MaxDepth = 80;
        private const int MaxChatNodes = 260;

        private static readonly string[] AllowTargets = new string[] { "Allow", "允许" };
        private static readonly string[] AllowPrefixes = new string[] { "Allow,", "允许," };
        private static readonly string[] AlwaysTargets = new string[] { "Always allow", "始终允许", "总是允许" };
        private static readonly string[] AlwaysPrefixes = new string[] { "Always allow,", "始终允许,", "总是允许," };
        private static readonly string[] OnceTargets = new string[] { "Allow once", "允许一次" };
        private static readonly string[] OncePrefixes = new string[] { "Allow once,", "允许一次," };
        private static readonly string[] TryAgainTargets = new string[] { "Try again", "重试" };
        private static readonly string[] GoBackTargets = new string[] { "Go back", "返回" };
        private static readonly string[] ChatStatusSuffixes = new string[]
        {
            ", Needs attention", ", 需要注意",
            ", In progress", ", 进行中",
            ", Pinned", ", 已置顶"
        };
        private static readonly string[] BrowserProcessNames = new string[]
        {
            "chrome", "msedge", "brave", "electron", "msedgewebview2", "firefox"
        };

        private static bool IsScreenLocked()
        {
            IntPtr hDesktop = IntPtr.Zero;
            try
            {
                hDesktop = OpenInputDesktop(0, false, DESKTOP_SWITCHDESKTOP);
                return hDesktop == IntPtr.Zero;
            }
            catch
            {
                return false;
            }
            finally
            {
                if (hDesktop != IntPtr.Zero)
                {
                    CloseDesktop(hDesktop);
                }
            }
        }

        private static double GetSecondsSinceLastInput()
        {
            LASTINPUTINFO lii = new LASTINPUTINFO();
            lii.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
            if (!GetLastInputInfo(ref lii))
            {
                return double.MaxValue;
            }
            uint elapsedMs = unchecked((uint)Environment.TickCount - lii.dwTime);
            return elapsedMs / 1000.0;
        }

        private static string GetWindowTitle(IntPtr hWnd)
        {
            int len = GetWindowTextLength(hWnd);
            if (len <= 0) return string.Empty;
            StringBuilder sb = new StringBuilder(len + 1);
            GetWindowText(hWnd, sb, sb.Capacity);
            return sb.ToString();
        }

        private static string GetProcessNameSafe(uint pid)
        {
            try
            {
                using (Process p = Process.GetProcessById((int)pid))
                {
                    return p.ProcessName ?? string.Empty;
                }
            }
            catch
            {
                return string.Empty;
            }
        }

        private static bool IsGeminiWindowMatch(string processName, string title, string customTitleFilter)
        {
            if (string.IsNullOrEmpty(processName)) return false;
            string procLower = processName.ToLowerInvariant();
            string trimmedTitle = (title ?? string.Empty).Trim();

            if (!string.IsNullOrEmpty(customTitleFilter))
            {
                return trimmedTitle.IndexOf(customTitleFilter, StringComparison.OrdinalIgnoreCase) >= 0;
            }

            if (procLower == "gemini")
            {
                return true;
            }

            bool isBrowserHost = false;
            for (int i = 0; i < BrowserProcessNames.Length; i++)
            {
                if (procLower == BrowserProcessNames[i])
                {
                    isBrowserHost = true;
                    break;
                }
            }

            if (isBrowserHost && !string.IsNullOrEmpty(trimmedTitle))
            {
                if (string.Equals(trimmedTitle, "Gemini", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(trimmedTitle, "Google Gemini", StringComparison.OrdinalIgnoreCase) ||
                    trimmedTitle.StartsWith("Gemini -", StringComparison.OrdinalIgnoreCase) ||
                    trimmedTitle.StartsWith("Gemini —", StringComparison.OrdinalIgnoreCase) ||
                    trimmedTitle.StartsWith("Google Gemini -", StringComparison.OrdinalIgnoreCase) ||
                    trimmedTitle.StartsWith("Google Gemini —", StringComparison.OrdinalIgnoreCase) ||
                    trimmedTitle.EndsWith("- Gemini", StringComparison.OrdinalIgnoreCase) ||
                    trimmedTitle.EndsWith("— Gemini", StringComparison.OrdinalIgnoreCase) ||
                    trimmedTitle.EndsWith("- Google Gemini", StringComparison.OrdinalIgnoreCase) ||
                    trimmedTitle.EndsWith("— Google Gemini", StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }

            return false;
        }

        private static List<WindowEntry> GetGeminiWindows(string customTitleFilter, bool includeHiddenTitle)
        {
            List<WindowEntry> results = new List<WindowEntry>();
            EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
            {
                if (!IsWindowVisible(hWnd) || IsIconic(hWnd))
                {
                    return true;
                }

                uint pid;
                GetWindowThreadProcessId(hWnd, out pid);
                if (pid == 0) return true;

                string title = GetWindowTitle(hWnd);
                if (!includeHiddenTitle && string.IsNullOrEmpty(title))
                {
                    return true;
                }

                string procName = GetProcessNameSafe(pid);
                if (IsGeminiWindowMatch(procName, title, customTitleFilter))
                {
                    WindowEntry entry = new WindowEntry();
                    entry.Handle = hWnd;
                    entry.ProcessId = pid;
                    entry.ProcessName = procName;
                    entry.Title = title;
                    results.Add(entry);
                }
                return true;
            }, IntPtr.Zero);
            return results;
        }

        private static bool IsGeminiForeground(List<WindowEntry> geminiWindows)
        {
            IntPtr fg = GetForegroundWindow();
            if (fg == IntPtr.Zero) return false;
            for (int i = 0; i < geminiWindows.Count; i++)
            {
                if (geminiWindows[i].Handle == fg) return true;
            }
            return false;
        }

        private static bool IsUserInteractingWithGemini(List<WindowEntry> geminiWindows, double idleThreshold)
        {
            if (idleThreshold <= 0) return false;
            if (!IsGeminiForeground(geminiWindows)) return false;
            return GetSecondsSinceLastInput() < idleThreshold;
        }

        #region UI Automation Helpers

        private static string GetNameSafe(AutomationElement el)
        {
            try { return el.Current.Name ?? string.Empty; }
            catch { return string.Empty; }
        }

        private static string GetAutomationIdSafe(AutomationElement el)
        {
            try { return el.Current.AutomationId ?? string.Empty; }
            catch { return string.Empty; }
        }

        private static string GetHelpTextSafe(AutomationElement el)
        {
            try { return el.Current.HelpText ?? string.Empty; }
            catch { return string.Empty; }
        }

        private static ControlType GetControlTypeSafe(AutomationElement el)
        {
            try { return el.Current.ControlType; }
            catch { return null; }
        }

        private static bool IsEnabledSafe(AutomationElement el)
        {
            try { return el.Current.IsEnabled; }
            catch { return false; }
        }

        private static string GetValueTextSafe(AutomationElement el)
        {
            try
            {
                object patObj;
                if (el.TryGetCurrentPattern(ValuePattern.Pattern, out patObj))
                {
                    ValuePattern vp = (ValuePattern)patObj;
                    return vp.Current.Value ?? string.Empty;
                }
                if (el.TryGetCurrentPattern(TextPattern.Pattern, out patObj))
                {
                    TextPattern tp = (TextPattern)patObj;
                    return tp.DocumentRange.GetText(120) ?? string.Empty;
                }
            }
            catch
            {
                // Ignore transient UIA failures
            }
            return string.Empty;
        }

        private static bool InvokeElement(AutomationElement el)
        {
            try
            {
                object patObj;
                if (el.TryGetCurrentPattern(InvokePattern.Pattern, out patObj))
                {
                    InvokePattern ip = (InvokePattern)patObj;
                    ip.Invoke();
                    return true;
                }
                if (el.TryGetCurrentPattern(SelectionItemPattern.Pattern, out patObj))
                {
                    SelectionItemPattern sip = (SelectionItemPattern)patObj;
                    sip.Select();
                    return true;
                }
            }
            catch
            {
                return false;
            }
            return false;
        }

        private static string MatchLabel(AutomationElement el, string[] targets, string[] prefixes)
        {
            string[] candidates = new string[]
            {
                GetNameSafe(el),
                GetHelpTextSafe(el),
                GetValueTextSafe(el)
            };

            for (int i = 0; i < candidates.Length; i++)
            {
                string trimmed = (candidates[i] ?? string.Empty).Trim();
                if (trimmed.Length == 0) continue;

                for (int t = 0; t < targets.Length; t++)
                {
                    if (string.Equals(trimmed, targets[t], StringComparison.Ordinal))
                    {
                        return trimmed;
                    }
                }
                if (prefixes != null)
                {
                    for (int p = 0; p < prefixes.Length; p++)
                    {
                        if (trimmed.StartsWith(prefixes[p], StringComparison.Ordinal))
                        {
                            return trimmed;
                        }
                    }
                }
            }
            return null;
        }

        private static string NormalizeChatTitle(string text)
        {
            string s = text ?? string.Empty;
            for (int i = 0; i < ChatStatusSuffixes.Length; i++)
            {
                s = s.Replace(ChatStatusSuffixes[i], string.Empty);
            }
            return s.Trim();
        }

        private static string CheckApprovalButton(AutomationElement el, AppPolicy appPolicy)
        {
            if (!IsEnabledSafe(el)) return null;

            string autoId = GetAutomationIdSafe(el);
            if (autoId == "tab_stop_Allow")
            {
                return "Allow(id)";
            }

            string allowLabel = MatchLabel(el, AllowTargets, AllowPrefixes);
            if (allowLabel != null)
            {
                return allowLabel;
            }

            if (appPolicy == AppPolicy.Always)
            {
                return MatchLabel(el, AlwaysTargets, AlwaysPrefixes);
            }
            if (appPolicy == AppPolicy.Once)
            {
                return MatchLabel(el, OnceTargets, OncePrefixes);
            }
            return null;
        }

        private static List<AutomationElement> GetChildren(AutomationElement el)
        {
            List<AutomationElement> children = new List<AutomationElement>();
            try
            {
                TreeWalker walker = TreeWalker.ControlViewWalker;
                AutomationElement child = walker.GetFirstChild(el);
                int guard = 0;
                while (child != null && guard < 200)
                {
                    children.Add(child);
                    child = walker.GetNextSibling(child);
                    guard++;
                }
            }
            catch
            {
                // Ignore transient UIA failures
            }
            return children;
        }

        private static void ScanElement(
            AutomationElement el,
            AppPolicy appPolicy,
            int depth,
            bool inSidebar,
            bool scanSidebar,
            WindowScanResult result)
        {
            if (el == null || depth > MaxDepth) return;
            if (!inSidebar)
            {
                if (result.AllowButton != null || result.VisitedChatNodes >= MaxChatNodes)
                {
                    return;
                }
                result.VisitedChatNodes++;
            }

            ControlType ct = GetControlTypeSafe(el);
            if (ct == null) return;

            if (ct == ControlType.MenuBar ||
                ct == ControlType.ToolBar ||
                ct == ControlType.ScrollBar ||
                ct == ControlType.Image ||
                ct == ControlType.Hyperlink)
            {
                return;
            }

            if (!inSidebar && (ct == ControlType.Tree || ct == ControlType.List))
            {
                string listAutoId = GetAutomationIdSafe(el);
                string listName = GetNameSafe(el);
                if (listAutoId.IndexOf("sidebar", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    listName.IndexOf("Conversations", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    listName.IndexOf("Chats", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    listName.IndexOf("对话", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    if (scanSidebar)
                    {
                        List<AutomationElement> sbChildren = GetChildren(el);
                        for (int i = 0; i < sbChildren.Count; i++)
                        {
                            ScanElement(sbChildren[i], appPolicy, depth + 1, true, scanSidebar, result);
                        }
                    }
                    return;
                }
            }

            if (inSidebar)
            {
                if (ct == ControlType.Button || ct == ControlType.ListItem || ct == ControlType.TreeItem)
                {
                    string ident = GetAutomationIdSafe(el);
                    string text = GetNameSafe(el);
                    bool isSidebarChat = ident.StartsWith("sidebar.conversation.", StringComparison.OrdinalIgnoreCase);
                    bool needsAttention = text.IndexOf("Needs attention", StringComparison.OrdinalIgnoreCase) >= 0 ||
                                          text.IndexOf("需要注意", StringComparison.OrdinalIgnoreCase) >= 0;
                    bool inProgress = text.IndexOf("In progress", StringComparison.OrdinalIgnoreCase) >= 0 ||
                                      text.IndexOf("进行中", StringComparison.OrdinalIgnoreCase) >= 0;

                    if (isSidebarChat || needsAttention || inProgress)
                    {
                        if (needsAttention || inProgress)
                        {
                            SidebarChat chat = new SidebarChat();
                            chat.Id = !string.IsNullOrEmpty(ident) ? ident : ("title:" + NormalizeChatTitle(text));
                            chat.Label = NormalizeChatTitle(text);
                            chat.IsNeedsAttention = needsAttention;
                            chat.Element = el;
                            result.PendingChats.Add(chat);
                        }
                        if (isSidebarChat) return;
                    }
                }
                if (depth < 25)
                {
                    List<AutomationElement> sbChildren = GetChildren(el);
                    for (int i = 0; i < sbChildren.Count; i++)
                    {
                        ScanElement(sbChildren[i], appPolicy, depth + 1, true, scanSidebar, result);
                    }
                }
                return;
            }

            if (ct == ControlType.Button)
            {
                if (result.AllowButton == null)
                {
                    string label = CheckApprovalButton(el, appPolicy);
                    if (label != null)
                    {
                        AllowTarget target = new AllowTarget();
                        target.Element = el;
                        target.Label = label;
                        result.AllowButton = target;
                        return;
                    }
                }

                // 兼容某些 Web/Electron 渲染下侧边栏按钮直接出现在非 List 容器中的情况
                string btnId = GetAutomationIdSafe(el);
                if (scanSidebar && btnId.StartsWith("sidebar.conversation.", StringComparison.OrdinalIgnoreCase))
                {
                    string text = GetNameSafe(el);
                    bool needsAttention = text.IndexOf("Needs attention", StringComparison.OrdinalIgnoreCase) >= 0 ||
                                          text.IndexOf("需要注意", StringComparison.OrdinalIgnoreCase) >= 0;
                    bool inProgress = text.IndexOf("In progress", StringComparison.OrdinalIgnoreCase) >= 0 ||
                                      text.IndexOf("进行中", StringComparison.OrdinalIgnoreCase) >= 0;
                    if (needsAttention || inProgress)
                    {
                        SidebarChat chat = new SidebarChat();
                        chat.Id = btnId;
                        chat.Label = NormalizeChatTitle(text);
                        chat.IsNeedsAttention = needsAttention;
                        chat.Element = el;
                        result.PendingChats.Add(chat);
                    }
                    return;
                }

                if (result.PauseReason == null && depth <= 45)
                {
                    if (MatchLabel(el, TryAgainTargets, null) != null)
                    {
                        result.HasTryAgainBtn = true;
                    }
                    else if (MatchLabel(el, GoBackTargets, null) != null)
                    {
                        result.HasGoBackBtn = true;
                    }
                    if (result.HasTryAgainBtn && result.HasGoBackBtn)
                    {
                        result.PauseReason = "会话异常结束 (Something went wrong)";
                    }
                }
                return;
            }

            if (ct == ControlType.Text)
            {
                if (result.PauseReason == null && depth <= 45)
                {
                    string raw = GetNameSafe(el).Trim();
                    if (raw.Length > 0 && raw.Length <= 180)
                    {
                        if (raw == "Limit reached" ||
                            raw.StartsWith("You've reached your", StringComparison.Ordinal) ||
                            raw.StartsWith("You reached your", StringComparison.Ordinal) ||
                            raw.StartsWith("The session ended unexpectedly.", StringComparison.Ordinal) ||
                            raw.StartsWith("已达到使用上限", StringComparison.Ordinal) ||
                            raw.StartsWith("额度已用完", StringComparison.Ordinal))
                        {
                            result.PauseReason = raw;
                        }
                    }
                }
                return;
            }

            if (ct == ControlType.Edit || ct == ControlType.Document)
            {
                if (!result.HasDraft && depth <= 25)
                {
                    string help = GetHelpTextSafe(el);
                    string name = GetNameSafe(el);
                    string combined = help + " " + name;
                    bool isComposeBox =
                        combined.IndexOf("Enter your prompt", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        combined.IndexOf("输入", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        combined.IndexOf("What's next", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        combined.IndexOf("What’s next", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        combined.IndexOf("Ask Gemini", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        combined.IndexOf("问问", StringComparison.OrdinalIgnoreCase) >= 0;

                    if (isComposeBox)
                    {
                        string val = GetValueTextSafe(el).Trim();
                        if (val.Length > 0 &&
                            !string.Equals(val, help.Trim(), StringComparison.Ordinal) &&
                            !string.Equals(val, name.Trim(), StringComparison.Ordinal))
                        {
                            result.HasDraft = true;
                        }
                    }
                }
                if (ct == ControlType.Edit) return;
            }

            // 逆序遍历子节点，优先命中最新一轮的 Allow/允许 按钮
            List<AutomationElement> children = GetChildren(el);
            for (int i = children.Count - 1; i >= 0; i--)
            {
                if (result.AllowButton != null || result.VisitedChatNodes >= MaxChatNodes)
                {
                    break;
                }
                ScanElement(children[i], appPolicy, depth + 1, false, scanSidebar, result);
            }
        }

        private static WindowScanResult ScanWindowHandle(IntPtr hWnd, AppPolicy appPolicy, bool scanSidebar)
        {
            WindowScanResult result = new WindowScanResult();
            try
            {
                AutomationElement root = AutomationElement.FromHandle(hWnd);
                if (root != null)
                {
                    ScanElement(root, appPolicy, 0, false, scanSidebar, result);
                }
            }
            catch
            {
                // Window closed or UIA temporarily unavailable
            }
            return result;
        }

        #endregion

        private static bool TryParsePolicy(string value, out AppPolicy policy)
        {
            policy = AppPolicy.Always;
            if (string.IsNullOrEmpty(value)) return false;
            string lower = value.Trim().ToLowerInvariant();
            if (lower == "always") { policy = AppPolicy.Always; return true; }
            if (lower == "once") { policy = AppPolicy.Once; return true; }
            if (lower == "off") { policy = AppPolicy.Off; return true; }
            return false;
        }

        private static void PrintUsage()
        {
            Console.WriteLine("用法: gemini_auto_allow.exe [轮询秒数] [选项]");
            Console.WriteLine("选项:");
            Console.WriteLine("  -p, --app-policy <always|once|off>  第三方 App 授权策略 (默认: always, 环境变量: GEMINI_APP_POLICY)");
            Console.WriteLine("  --idle-seconds <秒>                 用户操作 Gemini 时暂停切会话的空闲阈值 (默认: 5, 环境变量: GEMINI_IDLE_SECONDS)");
            Console.WriteLine("  --window-title <关键词>             自定义匹配的窗口标题关键词 (环境变量: GEMINI_WINDOW_TITLE)");
            Console.WriteLine("  --list-windows                      列出当前匹配到的 Gemini 窗口并退出");
            Console.WriteLine("  -h, --help                          显示帮助信息");
        }

        private static string Timestamp()
        {
            return DateTime.Now.ToString("HH:mm:ss", CultureInfo.InvariantCulture);
        }

        private static void WaitUntilNextPoll(double intervalSeconds, string customTitleFilter, ref bool wasGeminiFrontmost)
        {
            Stopwatch sw = Stopwatch.StartNew();
            int totalMs = (int)Math.Max(100, intervalSeconds * 1000.0);
            while (sw.ElapsedMilliseconds < totalMs)
            {
                List<WindowEntry> wins = GetGeminiWindows(customTitleFilter, true);
                bool isFront = IsGeminiForeground(wins);
                if (isFront && !wasGeminiFrontmost)
                {
                    wasGeminiFrontmost = true;
                    return;
                }
                wasGeminiFrontmost = isFront;

                int remaining = totalMs - (int)sw.ElapsedMilliseconds;
                if (remaining <= 0) break;
                Thread.Sleep(Math.Min(remaining, 150));
            }
        }

        static int Main(string[] args)
        {
            Console.OutputEncoding = Encoding.UTF8;

            double interval = 1.0;
            double idleThreshold = 5.0;
            AppPolicy appPolicy = AppPolicy.Always;
            string customTitleFilter = Environment.GetEnvironmentVariable("GEMINI_WINDOW_TITLE");
            bool listWindowsOnly = false;

            string envIdle = Environment.GetEnvironmentVariable("GEMINI_IDLE_SECONDS");
            double parsedEnvIdle;
            if (!string.IsNullOrEmpty(envIdle) &&
                double.TryParse(envIdle, NumberStyles.Float, CultureInfo.InvariantCulture, out parsedEnvIdle) &&
                parsedEnvIdle >= 0)
            {
                idleThreshold = parsedEnvIdle;
            }

            string envPolicy = Environment.GetEnvironmentVariable("GEMINI_APP_POLICY");
            AppPolicy parsedEnvPolicy;
            if (TryParsePolicy(envPolicy, out parsedEnvPolicy))
            {
                appPolicy = parsedEnvPolicy;
            }

            for (int i = 0; i < args.Length; i++)
            {
                string arg = args[i];
                if (arg == "-h" || arg == "--help")
                {
                    PrintUsage();
                    return 0;
                }
                else if (arg == "--list-windows")
                {
                    listWindowsOnly = true;
                }
                else if ((arg == "--app-policy" || arg == "-p") && i + 1 < args.Length)
                {
                    AppPolicy p;
                    if (TryParsePolicy(args[i + 1], out p)) appPolicy = p;
                    i++;
                }
                else if (arg.StartsWith("--app-policy=", StringComparison.Ordinal))
                {
                    AppPolicy p;
                    if (TryParsePolicy(arg.Substring("--app-policy=".Length), out p)) appPolicy = p;
                }
                else if (arg == "--idle-seconds" && i + 1 < args.Length)
                {
                    double v;
                    if (double.TryParse(args[i + 1], NumberStyles.Float, CultureInfo.InvariantCulture, out v) && v >= 0)
                    {
                        idleThreshold = v;
                    }
                    i++;
                }
                else if (arg.StartsWith("--idle-seconds=", StringComparison.Ordinal))
                {
                    double v;
                    if (double.TryParse(arg.Substring("--idle-seconds=".Length), NumberStyles.Float, CultureInfo.InvariantCulture, out v) && v >= 0)
                    {
                        idleThreshold = v;
                    }
                }
                else if (arg == "--window-title" && i + 1 < args.Length)
                {
                    customTitleFilter = args[i + 1];
                    i++;
                }
                else if (arg.StartsWith("--window-title=", StringComparison.Ordinal))
                {
                    customTitleFilter = arg.Substring("--window-title=".Length);
                }
                else
                {
                    double v;
                    if (double.TryParse(arg, NumberStyles.Float, CultureInfo.InvariantCulture, out v) && v > 0)
                    {
                        interval = v;
                    }
                }
            }

            List<WindowEntry> initialWindows = GetGeminiWindows(customTitleFilter, true);

            if (listWindowsOnly)
            {
                Console.WriteLine(string.Format("[gemini_auto_allow] 当前匹配到 {0} 个 Gemini 窗口:", initialWindows.Count));
                for (int i = 0; i < initialWindows.Count; i++)
                {
                    WindowEntry w = initialWindows[i];
                    Console.WriteLine(string.Format("  [{0}] PID={1} Process={2} Title=\"{3}\"", i + 1, w.ProcessId, w.ProcessName, w.Title));
                }
                return 0;
            }

            const double nonApprovalCooldown = 15.0;
            const double inProgressCooldown = 20.0;
            const double brokenChatCooldown = 60.0;

            Dictionary<string, DateTime> cooldownUntil = new Dictionary<string, DateTime>();
            string lastLoggedPauseReason = null;
            bool wasLocked = false;
            bool wasGeminiFrontmost = IsGeminiForeground(initialWindows);

            string titleFilterDesc = string.IsNullOrEmpty(customTitleFilter) ? "默认" : customTitleFilter;
            Console.WriteLine(string.Format(
                "[gemini_auto_allow] Gemini窗口数={0}, 标题过滤={1}, 多会话自动切换=已开启(防打断={2}s, 锁屏解锁自动恢复), App授权策略={3}, 轮询间隔={4}s",
                initialWindows.Count, titleFilterDesc, idleThreshold, appPolicy.ToString().ToLowerInvariant(), interval));

            while (true)
            {
                if (IsScreenLocked())
                {
                    if (!wasLocked)
                    {
                        Console.WriteLine(string.Format("[{0}] 检测到锁屏，暂停轮询（解锁后自动恢复）", Timestamp()));
                        wasLocked = true;
                    }
                    Thread.Sleep((int)(Math.Max(interval, 1.5) * 1000.0));
                    continue;
                }

                if (wasLocked)
                {
                    wasLocked = false;
                    cooldownUntil.Clear();
                    lastLoggedPauseReason = null;
                    Console.WriteLine(string.Format("[{0}] 检测到屏幕已解锁，已重置状态并恢复监听", Timestamp()));
                    Thread.Sleep(800);
                }

                List<WindowEntry> windows = GetGeminiWindows(customTitleFilter, true);
                List<KeyValuePair<WindowEntry, WindowScanResult>> scans = new List<KeyValuePair<WindowEntry, WindowScanResult>>();
                bool clickedAny = false;
                string activePauseReason = null;

                // 1. 单次遍历所有已打开窗口（若当前视图已报额度上限或会话异常，则暂停点击 Allow）
                for (int i = 0; i < windows.Count; i++)
                {
                    WindowEntry win = windows[i];
                    WindowScanResult scan = ScanWindowHandle(win.Handle, appPolicy, true);
                    scans.Add(new KeyValuePair<WindowEntry, WindowScanResult>(win, scan));

                    if (scan.PauseReason != null)
                    {
                        activePauseReason = scan.PauseReason;
                        continue;
                    }
                    if (scan.AllowButton != null)
                    {
                        if (InvokeElement(scan.AllowButton.Element))
                        {
                            lastLoggedPauseReason = null;
                            Console.WriteLine(string.Format("[{0}] 已自动点击: {1}", Timestamp(), scan.AllowButton.Label));
                            clickedAny = true;
                            Thread.Sleep(800);
                            break;
                        }
                    }
                }

                if (activePauseReason != null && !clickedAny)
                {
                    if (lastLoggedPauseReason != activePauseReason)
                    {
                        Console.WriteLine(string.Format("[{0}] 检测到「{1}」，已暂停自动点击 Allow（恢复或切走后自动继续）", Timestamp(), activePauseReason));
                        lastLoggedPauseReason = activePauseReason;
                    }
                }
                else if (activePauseReason == null)
                {
                    lastLoggedPauseReason = null;
                }

                // 2. 若当前视图无待审批按钮（且未处于限额/异常暂停），在用户未操作且无草稿时巡检后台会话
                if (!clickedAny && activePauseReason == null && !IsUserInteractingWithGemini(windows, idleThreshold))
                {
                    DateTime now = DateTime.UtcNow;
                    for (int s = 0; s < scans.Count; s++)
                    {
                        WindowEntry win = scans[s].Key;
                        WindowScanResult scan = scans[s].Value;
                        if (scan.HasDraft) continue;

                        List<SidebarChat> pendingChats = new List<SidebarChat>(scan.PendingChats);
                        pendingChats.Sort(delegate(SidebarChat a, SidebarChat b)
                        {
                            if (a.IsNeedsAttention == b.IsNeedsAttention) return 0;
                            return a.IsNeedsAttention ? -1 : 1;
                        });

                        for (int c = 0; c < pendingChats.Count; c++)
                        {
                            SidebarChat chat = pendingChats[c];
                            if (!string.IsNullOrEmpty(chat.Label) &&
                                (win.Title == "Gemini — " + chat.Label ||
                                 win.Title == "Gemini - " + chat.Label ||
                                 win.Title == chat.Label))
                            {
                                continue;
                            }

                            DateTime until;
                            if (cooldownUntil.TryGetValue(chat.Id, out until) && now < until)
                            {
                                continue;
                            }

                            if (InvokeElement(chat.Element))
                            {
                                Thread.Sleep(450);
                                WindowScanResult switchedScan = ScanWindowHandle(win.Handle, appPolicy, false);
                                if (switchedScan.AllowButton == null && switchedScan.PauseReason == null)
                                {
                                    Thread.Sleep(450);
                                    switchedScan = ScanWindowHandle(win.Handle, appPolicy, false);
                                }

                                string preview = chat.Label.Length > 24 ? chat.Label.Substring(0, 24) : chat.Label;

                                if (switchedScan.PauseReason != null)
                                {
                                    Console.WriteLine(string.Format("[{0}] 会话「{1}」处于「{2}」，跳过并冷却 60s", Timestamp(), preview, switchedScan.PauseReason));
                                    cooldownUntil[chat.Id] = DateTime.UtcNow.AddSeconds(brokenChatCooldown);
                                    continue;
                                }

                                if (switchedScan.AllowButton != null && InvokeElement(switchedScan.AllowButton.Element))
                                {
                                    Console.WriteLine(string.Format("[{0}] 已切换至「{1}」并自动点击: {2}", Timestamp(), preview, switchedScan.AllowButton.Label));
                                    clickedAny = true;
                                    Thread.Sleep(800);
                                    break;
                                }
                                else
                                {
                                    double cd = chat.IsNeedsAttention ? nonApprovalCooldown : inProgressCooldown;
                                    cooldownUntil[chat.Id] = DateTime.UtcNow.AddSeconds(cd);
                                }
                            }
                        }

                        if (clickedAny) break;
                    }
                }

                WaitUntilNextPoll(interval, customTitleFilter, ref wasGeminiFrontmost);
            }
        }
    }
}
