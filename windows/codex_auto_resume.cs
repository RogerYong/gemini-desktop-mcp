using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Automation;

namespace CodexAutoResume
{
    class Program
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Auto, SetLastError = true)]
        private static extern uint SetThreadExecutionState(uint esFlags);
        private const uint ES_CONTINUOUS = 0x80000000;
        private const uint ES_SYSTEM_REQUIRED = 0x00000001;

        [DllImport("user32.dll")]
        private static extern bool SetForegroundWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
        private const int SW_RESTORE = 9;

        private static readonly string[] SendNames = { "发送", "发送消息", "发送提示", "Send", "Send message", "Send prompt", "Submit" };
        private static readonly string[] StopNames = { "停止", "停止生成", "Stop", "Stop generating" };
        private static readonly string[] UsageNames = { "用量", "Usage" };
        private static readonly string[] DictateNames = { "听写", "语音", "Dictate", "Voice" };

        private static readonly Regex ResetTimeCn = new Regex(@"(?:重置时间[：:]\s*|将于\s*)(\d{1,2}):(\d{2})(?:\s*重置)?", RegexOptions.Compiled);
        private static readonly Regex ResetTimeEn = new Regex(@"(?:Resets?|Reset)\s+(?:at\s+)?(\d{1,2}):(\d{2})", RegexOptions.Compiled | RegexOptions.IgnoreCase);
        private static readonly Regex RemainCn = new Regex(@"剩余\s*(\d{1,3})\s*%", RegexOptions.Compiled);
        private static readonly Regex RemainEn = new Regex(@"(\d{1,3})\s*%\s*(?:left|remaining)", RegexOptions.Compiled | RegexOptions.IgnoreCase);

        static string LogPath = Path.Combine(Path.GetTempPath(), "codex_auto_resume.log");

        static void Log(string msg)
        {
            string line = string.Format("[{0:yyyy-MM-dd HH:mm:ss}] {1}", DateTime.Now, msg);
            Console.WriteLine(line);
            try { File.AppendAllText(LogPath, line + Environment.NewLine, Encoding.UTF8); } catch { }
        }

        static string FormatDuration(TimeSpan ts)
        {
            if (ts.TotalSeconds < 0) ts = TimeSpan.Zero;
            if (ts.TotalHours >= 1)
                return string.Format("{0}h{1:D2}m{2:D2}s", (int)ts.TotalHours, ts.Minutes, ts.Seconds);
            if (ts.TotalMinutes >= 1)
                return string.Format("{0}m{1:D2}s", ts.Minutes, ts.Seconds);
            return string.Format("{0}s", ts.Seconds);
        }

        static DateTime? ParseAtTime(string raw)
        {
            raw = (raw ?? "").Trim();
            DateTime full;
            if (DateTime.TryParseExact(raw, new[] { "yyyy-MM-dd HH:mm", "yyyy-MM-dd HH:mm:ss" },
                CultureInfo.InvariantCulture, DateTimeStyles.AssumeLocal, out full))
            {
                return full;
            }
            TimeSpan tod;
            if (TimeSpan.TryParseExact(raw, new[] { @"h\:mm", @"hh\:mm", @"h\:mm\:ss", @"hh\:mm\:ss" },
                CultureInfo.InvariantCulture, out tod))
            {
                var now = DateTime.Now;
                var candidate = now.Date.Add(tod);
                if (candidate <= now.AddSeconds(-5)) candidate = candidate.AddDays(1);
                return candidate;
            }
            return null;
        }

        static Process FindCodexProcess()
        {
            var procs = Process.GetProcessesByName("ChatGPT");
            Process fallback = null;
            foreach (var p in procs)
            {
                try
                {
                    if (p.MainWindowHandle == IntPtr.Zero) continue;
                    string path = "";
                    try { path = p.MainModule.FileName ?? ""; } catch { }
                    if (path.IndexOf("OpenAI.Codex", StringComparison.OrdinalIgnoreCase) >= 0)
                        return p;
                    if (fallback == null) fallback = p;
                }
                catch { }
            }
            if (fallback != null) return fallback;
            foreach (var name in new[] { "Codex", "codex" })
            {
                foreach (var p in Process.GetProcessesByName(name))
                {
                    if (p.MainWindowHandle != IntPtr.Zero) return p;
                }
            }
            return null;
        }

        static AutomationElement GetCodexWindow(Process proc)
        {
            if (proc == null) return null;
            var root = AutomationElement.RootElement;
            var cond = new PropertyCondition(AutomationElement.ProcessIdProperty, proc.Id);
            return root.FindFirst(TreeScope.Children, cond);
        }

        static string GetElementText(AutomationElement el)
        {
            object pat;
            if (el.TryGetCurrentPattern(ValuePattern.Pattern, out pat))
            {
                try
                {
                    string v = ((ValuePattern)pat).Current.Value;
                    if (!string.IsNullOrEmpty(v)) return v;
                }
                catch { }
            }
            if (el.TryGetCurrentPattern(TextPattern.Pattern, out pat))
            {
                try
                {
                    string v = ((TextPattern)pat).DocumentRange.GetText(-1);
                    if (!string.IsNullOrEmpty(v)) return v.Trim();
                }
                catch { }
            }
            return "";
        }

        static bool NameEqualsAny(string name, string[] targets)
        {
            if (string.IsNullOrEmpty(name)) return false;
            string t = name.Trim();
            foreach (var target in targets)
            {
                if (string.Equals(t, target, StringComparison.OrdinalIgnoreCase)) return true;
            }
            return false;
        }

        class ScanState
        {
            public AutomationElement InputEdit;
            public string DraftText = "";
            public AutomationElement SendBtn;
            public string SendBtnName = "";
            public AutomationElement StopBtn;
            public AutomationElement UsageBtn;
            public AutomationElement DictateBtn;
            public DateTime? QuotaResetAt;
            public int? QuotaRemainPct;
            public bool QuotaSaw5h;
        }

        static ScanState ScanWindow(AutomationElement win)
        {
            var st = new ScanState();
            var all = win.FindAll(TreeScope.Descendants, Condition.TrueCondition);
            double editY = -1;

            foreach (AutomationElement el in all)
            {
                string ct = "";
                string name = "";
                System.Windows.Rect rect = System.Windows.Rect.Empty;
                try
                {
                    ct = el.Current.ControlType.ProgrammaticName;
                    name = (el.Current.Name ?? "").Trim();
                    rect = el.Current.BoundingRectangle;
                }
                catch { continue; }

                if (ct == "ControlType.Edit")
                {
                    bool looksLikeComposer = name.IndexOf("Codex", StringComparison.OrdinalIgnoreCase) >= 0
                        || name.IndexOf("工作", StringComparison.OrdinalIgnoreCase) >= 0
                        || name.IndexOf("Ask", StringComparison.OrdinalIgnoreCase) >= 0
                        || rect.Width >= 200;
                    if (looksLikeComposer && rect.Y > editY)
                    {
                        st.InputEdit = el;
                        editY = rect.Y;
                        st.DraftText = GetElementText(el);
                    }
                }
                else if (ct == "ControlType.Button")
                {
                    if (NameEqualsAny(name, StopNames))
                        st.StopBtn = el;
                    else if (NameEqualsAny(name, SendNames))
                    {
                        st.SendBtn = el;
                        st.SendBtnName = name;
                    }
                    else if (NameEqualsAny(name, UsageNames))
                        st.UsageBtn = el;
                    else if (NameEqualsAny(name, DictateNames))
                        st.DictateBtn = el;
                }

                // Parse quota text if popover or reset banner is visible
                if (!string.IsNullOrEmpty(name))
                {
                    if (name.IndexOf("5 小时", StringComparison.OrdinalIgnoreCase) >= 0
                        || name.IndexOf("5 hour", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        st.QuotaSaw5h = true;
                    }
                    if (!st.QuotaResetAt.HasValue)
                    {
                        var m = ResetTimeCn.Match(name);
                        if (!m.Success) m = ResetTimeEn.Match(name);
                        if (m.Success)
                        {
                            int hh = int.Parse(m.Groups[1].Value);
                            int mm = int.Parse(m.Groups[2].Value);
                            var now = DateTime.Now;
                            var dt = new DateTime(now.Year, now.Month, now.Day, hh, mm, 0);
                            if (dt <= now.AddMinutes(-2)) dt = dt.AddDays(1);
                            st.QuotaResetAt = dt;
                        }
                    }
                    if (st.QuotaSaw5h && !st.QuotaRemainPct.HasValue)
                    {
                        var rm = RemainCn.Match(name);
                        if (!rm.Success) rm = RemainEn.Match(name);
                        if (rm.Success)
                            st.QuotaRemainPct = int.Parse(rm.Groups[1].Value);
                    }
                }
            }

            // Fallback: rightmost enabled button on the same toolbar row as Dictate
            if (st.SendBtn == null && st.StopBtn == null && st.DictateBtn != null)
            {
                try
                {
                    var dRect = st.DictateBtn.Current.BoundingRectangle;
                    double bestX = dRect.Right - 1;
                    foreach (AutomationElement el in all)
                    {
                        try
                        {
                            if (el.Current.ControlType.ProgrammaticName != "ControlType.Button") continue;
                            if (!el.Current.IsEnabled) continue;
                            var r = el.Current.BoundingRectangle;
                            if (Math.Abs(r.Y - dRect.Y) <= 10 && r.X >= bestX && r.Width <= 80)
                            {
                                bestX = r.X;
                                st.SendBtn = el;
                                st.SendBtnName = el.Current.Name ?? "(toolbar-rightmost)";
                            }
                        }
                        catch { }
                    }
                }
                catch { }
            }

            return st;
        }

        static bool InvokeElement(AutomationElement el)
        {
            if (el == null) return false;
            object pat;
            if (el.TryGetCurrentPattern(InvokePattern.Pattern, out pat))
            {
                try { ((InvokePattern)pat).Invoke(); return true; } catch { }
            }
            if (el.TryGetCurrentPattern(SelectionItemPattern.Pattern, out pat))
            {
                try { ((SelectionItemPattern)pat).Select(); return true; } catch { }
            }
            return false;
        }

        static bool SetElementValue(AutomationElement el, string text)
        {
            if (el == null) return false;
            object pat;
            if (el.TryGetCurrentPattern(ValuePattern.Pattern, out pat))
            {
                try { ((ValuePattern)pat).SetValue(text); return true; } catch { }
            }
            return false;
        }

        static AutomationElement FindSidebarChat(AutomationElement win, string keyword, out string matchedName)
        {
            matchedName = "";
            string kw = (keyword ?? "").Trim();
            if (kw.Length == 0) return null;

            System.Windows.Rect winRect = System.Windows.Rect.Empty;
            try { winRect = win.Current.BoundingRectangle; } catch { }
            double sidebarLimit = winRect.IsEmpty ? 520 : winRect.X + Math.Min(560, Math.Max(420, winRect.Width * 0.28));

            var all = win.FindAll(TreeScope.Descendants, Condition.TrueCondition);
            AutomationElement exactMatch = null;
            string exactLabel = "";
            AutomationElement partialMatch = null;
            string partialLabel = "";

            foreach (AutomationElement el in all)
            {
                string ct = "";
                string name = "";
                System.Windows.Rect rect = System.Windows.Rect.Empty;
                try
                {
                    ct = el.Current.ControlType.ProgrammaticName;
                    name = (el.Current.Name ?? "").Trim();
                    rect = el.Current.BoundingRectangle;
                }
                catch { continue; }

                if (string.IsNullOrEmpty(name)) continue;
                if (rect.IsEmpty || rect.Width <= 0 || rect.Height <= 0) continue;
                if (rect.X >= sidebarLimit) continue;
                if (name.IndexOf(kw, StringComparison.OrdinalIgnoreCase) < 0) continue;

                AutomationElement target = el;
                if (ct == "ControlType.Text")
                {
                    try
                    {
                        var parent = TreeWalker.ControlViewWalker.GetParent(el);
                        if (parent != null)
                        {
                            string pct = parent.Current.ControlType.ProgrammaticName;
                            if (pct == "ControlType.Button" || pct == "ControlType.ListItem" || pct == "ControlType.Hyperlink" || pct == "ControlType.TreeItem" || pct == "ControlType.Custom" || pct == "ControlType.Group")
                                target = parent;
                        }
                    }
                    catch { }
                }
                else if (ct != "ControlType.Button" && ct != "ControlType.ListItem" && ct != "ControlType.Hyperlink" && ct != "ControlType.TreeItem" && ct != "ControlType.Custom" && ct != "ControlType.Group")
                {
                    continue;
                }

                bool isExact = string.Equals(name, kw, StringComparison.OrdinalIgnoreCase);
                if (isExact && exactMatch == null)
                {
                    exactMatch = target;
                    exactLabel = name;
                }
                else if (partialMatch == null)
                {
                    partialMatch = target;
                    partialLabel = name;
                }
            }

            if (exactMatch != null)
            {
                matchedName = exactLabel;
                return exactMatch;
            }
            if (partialMatch != null)
            {
                matchedName = partialLabel;
                return partialMatch;
            }
            return null;
        }

        static void DumpTree(AutomationElement win)
        {
            var all = win.FindAll(TreeScope.Descendants, Condition.TrueCondition);
            Log("TOTAL_UIA_NODES=" + all.Count);
            foreach (AutomationElement el in all)
            {
                try
                {
                    string ct = el.Current.ControlType.ProgrammaticName;
                    string n = (el.Current.Name ?? "").Replace("\r", " ").Replace("\n", " ").Trim();
                    if (string.IsNullOrEmpty(n) && ct != "ControlType.Edit") continue;
                    var r = el.Current.BoundingRectangle;
                    if (ct == "ControlType.Edit" || (ct == "ControlType.Button" && r.Y > 600)
                        || n.IndexOf("限额", StringComparison.OrdinalIgnoreCase) >= 0
                        || n.IndexOf("重置", StringComparison.OrdinalIgnoreCase) >= 0
                        || n.IndexOf("剩余", StringComparison.OrdinalIgnoreCase) >= 0
                        || n.IndexOf("limit", StringComparison.OrdinalIgnoreCase) >= 0
                        || n.IndexOf("reset", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        Console.WriteLine(string.Format("[{0}] Enabled={1} Rect=({2},{3},{4}x{5}) Name='{6}'",
                            ct, el.Current.IsEnabled, (int)r.X, (int)r.Y, (int)r.Width, (int)r.Height, n));
                    }
                }
                catch { }
            }
        }

        static DateTime? ProbeQuotaResetTime(AutomationElement win)
        {
            var st = ScanWindow(win);
            if (st.QuotaResetAt.HasValue)
            {
                Log(string.Format("从当前界面读取到重置时间: {0:yyyy-MM-dd HH:mm} (剩余: {1})",
                    st.QuotaResetAt.Value, st.QuotaRemainPct.HasValue ? st.QuotaRemainPct.Value + "%" : "未知"));
                return st.QuotaResetAt.Value;
            }
            if (st.UsageBtn != null && InvokeElement(st.UsageBtn))
            {
                Thread.Sleep(700);
                var st2 = ScanWindow(win);
                InvokeElement(st.UsageBtn);
                if (st2.QuotaResetAt.HasValue)
                {
                    Log(string.Format("从「用量」弹窗读取到重置时间: {0:yyyy-MM-dd HH:mm} (剩余: {1})",
                        st2.QuotaResetAt.Value, st2.QuotaRemainPct.HasValue ? st2.QuotaRemainPct.Value + "%" : "未知"));
                    return st2.QuotaResetAt.Value;
                }
            }
            return null;
        }

        static bool TriggerSend(Process proc, AutomationElement win, string chatLabel, bool allowEmpty, string fallbackPrompt)
        {
            string tag = string.IsNullOrEmpty(chatLabel) ? "" : "[" + chatLabel + "] ";
            for (int attempt = 1; attempt <= 60; attempt++)
            {
                proc = FindCodexProcess();
                win = GetCodexWindow(proc);
                if (win == null)
                {
                    Log(tag + "警告: 未找到 Codex 窗口，10s 后重试...");
                    Thread.Sleep(10000);
                    continue;
                }

                var st = ScanWindow(win);
                if (st.StopBtn != null)
                {
                    Log(string.Format("{0}等待中 ({1}/60): Codex 仍在生成中（检测到「停止」按钮），10s 后重试...", tag, attempt));
                    Thread.Sleep(10000);
                    continue;
                }

                string currentDraft = st.DraftText ?? "";
                if (string.IsNullOrWhiteSpace(currentDraft) && !string.IsNullOrEmpty(fallbackPrompt) && st.InputEdit != null)
                {
                    if (SetElementValue(st.InputEdit, fallbackPrompt))
                    {
                        Log(string.Format("{0}输入框为空，已填入回退提示词（长度 {1}）", tag, fallbackPrompt.Length));
                        Thread.Sleep(400);
                        currentDraft = fallbackPrompt;
                        st = ScanWindow(win);
                    }
                    else
                    {
                        Log(tag + "警告: 写入回退提示词失败（ValuePattern 不可用）");
                    }
                }

                if (!allowEmpty && st.InputEdit != null && string.IsNullOrWhiteSpace(currentDraft))
                {
                    Log(tag + "中止: 检测到输入框为空且未提供 --fallback-prompt，已跳过。");
                    return false;
                }

                if (st.SendBtn != null && st.SendBtn.Current.IsEnabled)
                {
                    ShowWindow(proc.MainWindowHandle, SW_RESTORE);
                    SetForegroundWindow(proc.MainWindowHandle);
                    Thread.Sleep(250);
                    if (InvokeElement(st.SendBtn))
                    {
                        Log(string.Format("{0}成功: 已点击发送按钮「{1}」（草稿长度 {2}）。", tag, st.SendBtnName, currentDraft.Length));
                        return true;
                    }
                    Log(tag + "警告: Invoke 发送按钮失败，5s 后重试...");
                    Thread.Sleep(5000);
                    continue;
                }

                Log(string.Format("{0}等待中 ({1}/60): 未找到可用的发送按钮，5s 后重试...", tag, attempt));
                Thread.Sleep(5000);
            }

            Log(tag + "ERROR: 超过最大重试次数仍未成功触发发送。");
            return false;
        }

        static int Main(string[] args)
        {
            Console.OutputEncoding = Encoding.UTF8;
            DateTime? targetAt = null;
            int bufferSec = 30;
            bool dryRun = false;
            bool dumpTree = false;
            bool allowEmpty = false;
            bool waitMinutesSet = false;
            var chatKeywords = new List<string>();
            string fallbackPrompt = null;

            for (int i = 0; i < args.Length; i++)
            {
                string a = args[i];
                if (a == "--at" && i + 1 < args.Length)
                {
                    targetAt = ParseAtTime(args[++i]);
                    if (!targetAt.HasValue)
                    {
                        Log("ERROR: 无法解析 --at 时间（格式如 21:28 或 '2026-12-26 21:28'）");
                        return 2;
                    }
                }
                else if (a == "--wait-minutes" && i + 1 < args.Length)
                {
                    double mins;
                    if (!double.TryParse(args[++i], out mins) || mins < 0)
                    {
                        Log("ERROR: --wait-minutes 参数无效");
                        return 2;
                    }
                    targetAt = DateTime.Now.AddMinutes(mins);
                    waitMinutesSet = true;
                }
                else if (a == "--buffer-sec" && i + 1 < args.Length)
                {
                    int.TryParse(args[++i], out bufferSec);
                }
                else if (a == "--chats" && i + 1 < args.Length)
                {
                    string raw = args[++i];
                    foreach (var part in raw.Split(','))
                    {
                        string kw = part.Trim();
                        if (kw.Length > 0) chatKeywords.Add(kw);
                    }
                }
                else if (a == "--fallback-prompt" && i + 1 < args.Length)
                {
                    fallbackPrompt = args[++i];
                }
                else if (a == "--dry-run") dryRun = true;
                else if (a == "--dump-tree") dumpTree = true;
                else if (a == "--allow-empty") allowEmpty = true;
                else if (a == "-h" || a == "--help")
                {
                    Console.WriteLine("用法: codex_auto_resume.exe [--at HH:MM | --wait-minutes N] [--buffer-sec 30] [--chats \"kw1,kw2\"] [--fallback-prompt \"继续\"] [--dry-run] [--dump-tree] [--allow-empty]");
                    Console.WriteLine("不传 --at 时自动读取 Codex 界面横幅或「用量」弹窗中的重置时间；发送前不修改输入框已有提示词。");
                    return 0;
                }
            }

            var proc = FindCodexProcess();
            if (proc == null)
            {
                Log("ERROR: 未找到运行中的 Codex Desktop (ChatGPT.exe / OpenAI.Codex)");
                return 1;
            }
            var win = GetCodexWindow(proc);
            if (win == null)
            {
                Log("ERROR: 未找到 Codex 主窗口 UIA 元素 (PID " + proc.Id + ")");
                return 1;
            }
            Log(string.Format("已锁定 Codex 窗口: PID={0}, Title='{1}'", proc.Id, win.Current.Name));

            if (dumpTree)
            {
                DumpTree(win);
                return 0;
            }

            if (dryRun)
            {
                var st = ScanWindow(win);
                Log(string.Format("DRY-RUN: Input={0} | DraftLen={1} | StopBtn={2} | SendBtn={3}('{4}') | UsageBtn={5} | ResetAt={6}",
                    st.InputEdit != null ? "OK" : "MISSING",
                    st.DraftText.Length,
                    st.StopBtn != null ? "VISIBLE" : "none",
                    st.SendBtn != null ? (st.SendBtn.Current.IsEnabled ? "ENABLED" : "DISABLED") : "MISSING",
                    st.SendBtnName,
                    st.UsageBtn != null ? "OK" : "MISSING",
                    st.QuotaResetAt.HasValue ? st.QuotaResetAt.Value.ToString("yyyy-MM-dd HH:mm") : "none"));
                if (st.DraftText.Length > 0)
                    Log("DRY-RUN 草稿预览: " + (st.DraftText.Length > 80 ? st.DraftText.Substring(0, 80) + "..." : st.DraftText));
                foreach (var kw in chatKeywords)
                {
                    string matched;
                    var el = FindSidebarChat(win, kw, out matched);
                    if (el != null)
                        Log(string.Format("DRY-RUN CHAT '{0}': MATCHED '{1}'", kw, matched));
                    else
                        Log(string.Format("DRY-RUN CHAT '{0}': NOT FOUND", kw));
                }
                return 0;
            }

            SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED);
            try
            {
                if (!targetAt.HasValue)
                {
                    targetAt = ProbeQuotaResetTime(win);
                    if (!targetAt.HasValue)
                    {
                        Log("ERROR: 未能自动读取重置时间，请先传入 --at HH:MM（例如 --at 04:02）");
                        return 3;
                    }
                }

                var fireAt = waitMinutesSet ? targetAt.Value : targetAt.Value.AddSeconds(Math.Max(0, bufferSec));
                Log(string.Format("计划触发时间: {0:yyyy-MM-dd HH:mm:ss}（含缓冲 {1}s），期间不会修改输入框草稿。",
                    fireAt, waitMinutesSet ? 0 : Math.Max(0, bufferSec)));

                while (DateTime.Now < fireAt)
                {
                    var rem = fireAt - DateTime.Now;
                    if (rem.TotalSeconds > 300)
                    {
                        Log("距离恢复发送还剩 " + FormatDuration(rem));
                        Thread.Sleep(TimeSpan.FromMinutes(5));
                    }
                    else if (rem.TotalSeconds > 30)
                    {
                        Log("距离恢复发送还剩 " + FormatDuration(rem));
                        Thread.Sleep(TimeSpan.FromSeconds(30));
                    }
                    else
                    {
                        Thread.Sleep(TimeSpan.FromSeconds(Math.Max(1, rem.TotalSeconds)));
                    }
                }

                Log("已到达恢复时间，正在检查 Codex 状态并准备点击发送...");
                if (chatKeywords.Count == 0)
                {
                    return TriggerSend(proc, win, null, allowEmpty, fallbackPrompt) ? 0 : 4;
                }
                else
                {
                    bool allOk = true;
                    foreach (var kw in chatKeywords)
                    {
                        proc = FindCodexProcess();
                        win = GetCodexWindow(proc);
                        if (win == null)
                        {
                            Log("[" + kw + "] 未找到 Codex 窗口，跳过。");
                            allOk = false;
                            continue;
                        }
                        string matched;
                        var el = FindSidebarChat(win, kw, out matched);
                        if (el == null)
                        {
                            Log("[" + kw + "] 未在左侧边栏找到匹配会话，跳过。");
                            allOk = false;
                            continue;
                        }
                        ShowWindow(proc.MainWindowHandle, SW_RESTORE);
                        SetForegroundWindow(proc.MainWindowHandle);
                        Thread.Sleep(200);
                        if (!InvokeElement(el))
                        {
                            Log("[" + kw + "] 切换到「" + matched + "」失败（Invoke/Select 不可用），跳过。");
                            allOk = false;
                            continue;
                        }
                        Log("[" + kw + "] 已切换到会话「" + matched + "」，等待加载...");
                        Thread.Sleep(1200);
                        if (!TriggerSend(proc, win, kw, allowEmpty, fallbackPrompt))
                            allOk = false;
                        Thread.Sleep(1000);
                    }
                    return allOk ? 0 : 5;
                }
            }
            finally
            {
                SetThreadExecutionState(ES_CONTINUOUS);
            }
        }
    }
}
