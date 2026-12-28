using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Management;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace McpControlPanel
{
    static class Program
    {
        [STAThread]
        static void Main()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new MainForm());
        }
    }

    public class StackStatus
    {
        public bool ProxyUp;
        public int ProxyPid;
        public bool AuthUp;
        public int AuthPid;
        public int AuthProcCount;
        public int AuthElevatedCount;
        public string AuthVersion = "-";
        public string TailscaleDomain = "-";
        public bool FunnelOn;
        public string FunnelTarget = "-";
        public string TaskState = "-";
        public string TaskDelay = "-";
        public string TaskRestartCount = "-";
        public string TaskLastRun = "-";
        public string TaskLastResult = "-";
        public string LiveServers = "-";
        public string ConfigServers = "-";
        public bool ServersMismatch;
        public bool GeminiAutoUp;
        public int GeminiAutoPid;
        public bool CodexAutoUp;
        public int CodexAutoPid;
        public string RecentLog = "";
    }

    public class MainForm : Form
    {
        private readonly string _root;
        private readonly string _startScript;
        private readonly string _stopScript;
        private readonly string _registerScript;
        private readonly string _geminiAutoScript;
        private readonly string _codexAutoScript;
        private readonly string _logDir;
        private readonly string _versionFile;
        private readonly string _passwordFile;
        private readonly string _serversFile;

        private Label _lblBanner;
        private Label _lblProxy;
        private Label _lblAuth;
        private Label _lblEndpoints;
        private Label _lblFunnel;
        private Label _lblTask;
        private Label _lblHelpers;
        private TextBox _txtLog;

        private Button _btnStart;
        private Button _btnStop;
        private Button _btnRestart;
        private Button _btnRefresh;
        private Button _btnRegisterTask;
        private Button _btnOpenLogs;
        private Button _btnCopyAll;
        private Button _btnCopyCommander;
        private Button _btnCopyDesktop;
        private Button _btnCopyPassword;
        private Button _btnGeminiAuto;
        private Button _btnCodexAuto;

        private Timer _timer;
        private bool _isBusy;
        private string _lastDomain = "";
        private StackStatus _lastStatus = new StackStatus();

        public MainForm()
        {
            _root = AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\');
            _startScript = Path.Combine(_root, "start-all.ps1");
            _stopScript = Path.Combine(_root, "stop-stack.ps1");
            _registerScript = Path.Combine(_root, "register-task.ps1");
            _geminiAutoScript = Path.Combine(_root, "gemini_auto_allow.ps1");
            _codexAutoScript = Path.Combine(_root, "codex_auto_resume.ps1");
            _logDir = Path.Combine(_root, "logs");
            _versionFile = Path.Combine(_root, "mcp-auth-proxy.exe.version.json");
            _passwordFile = Path.Combine(_root, "auth-password.txt");
            _serversFile = Path.Combine(_root, "servers.json");

            InitializeUi();
            _timer = new Timer { Interval = 4000 };
            _timer.Tick += async (s, e) => { if (!_isBusy) await RefreshStatusAsync(false); };
            _timer.Start();

            Shown += async (s, e) => await RefreshStatusAsync(true);
        }

        private void InitializeUi()
        {
            Text = "MCP 控制台 (" + _root + ")";
            Size = new Size(684, 648);
            MinimumSize = new Size(650, 580);
            StartPosition = FormStartPosition.CenterScreen;
            Font = new Font("Microsoft YaHei UI", 9.5f);
            BackColor = Color.FromArgb(24, 24, 28);
            ForeColor = Color.FromArgb(236, 236, 240);
            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }

            _lblBanner = new Label
            {
                Text = "正在检测 MCP 状态...",
                Dock = DockStyle.Top,
                Height = 48,
                TextAlign = ContentAlignment.MiddleLeft,
                Padding = new Padding(16, 0, 16, 0),
                Font = new Font("Microsoft YaHei UI", 11.5f, FontStyle.Bold),
                BackColor = Color.FromArgb(55, 55, 65),
                ForeColor = Color.White
            };

            var infoPanel = new TableLayoutPanel
            {
                Location = new Point(16, 62),
                Size = new Size(636, 186),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right,
                ColumnCount = 2,
                RowCount = 6,
                BackColor = Color.FromArgb(34, 34, 40),
                Padding = new Padding(12, 8, 12, 8)
            };
            infoPanel.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 148));
            infoPanel.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));

            _lblProxy = AddInfoRow(infoPanel, 0, "mcp-proxy (8080)");
            _lblAuth = AddInfoRow(infoPanel, 1, "mcp-auth-proxy (8443)");
            _lblEndpoints = AddInfoRow(infoPanel, 2, "MCP 端点");
            _lblFunnel = AddInfoRow(infoPanel, 3, "Tailscale Funnel");
            _lblTask = AddInfoRow(infoPanel, 4, "开机自启任务");
            _lblHelpers = AddInfoRow(infoPanel, 5, "辅助自动化工具");

            var btnRow1 = new FlowLayoutPanel
            {
                Location = new Point(16, 260),
                Size = new Size(636, 40),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right,
                FlowDirection = FlowDirection.LeftToRight,
                WrapContents = false
            };

            _btnStart = MakeButton("启动 MCP", Color.FromArgb(34, 139, 84), 96);
            _btnStop = MakeButton("停止 MCP", Color.FromArgb(185, 55, 55), 96);
            _btnRestart = MakeButton("重启 MCP", Color.FromArgb(52, 108, 185), 96);
            _btnRefresh = MakeButton("刷新", Color.FromArgb(70, 70, 82), 72);
            _btnOpenLogs = MakeButton("打开日志", Color.FromArgb(70, 70, 82), 88);
            _btnRegisterTask = MakeButton("重注册自启", Color.FromArgb(145, 98, 30), 104);

            _btnStart.Click += async (s, e) => await StartOrRestartAsync("启动 MCP", false);
            _btnStop.Click += async (s, e) => await RunScriptAsync("停止 MCP", _stopScript, "");
            _btnRestart.Click += async (s, e) => await StartOrRestartAsync("重启 MCP", true);
            _btnRefresh.Click += async (s, e) => await RefreshStatusAsync(true);
            _btnOpenLogs.Click += (s, e) => OpenLogs();
            _btnRegisterTask.Click += async (s, e) => await RunElevatedRegisterTaskAsync();

            btnRow1.Controls.AddRange(new Control[] { _btnStart, _btnStop, _btnRestart, _btnRefresh, _btnOpenLogs, _btnRegisterTask });

            var btnRow2 = new FlowLayoutPanel
            {
                Location = new Point(16, 304),
                Size = new Size(636, 40),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right,
                FlowDirection = FlowDirection.LeftToRight,
                WrapContents = false
            };

            _btnCopyAll = MakeButton("复制 All 地址", Color.FromArgb(62, 92, 132), 118);
            _btnCopyCommander = MakeButton("复制 Commander 地址", Color.FromArgb(55, 58, 72), 162);
            _btnCopyDesktop = MakeButton("复制 Desktop 地址", Color.FromArgb(55, 58, 72), 146);
            _btnCopyPassword = MakeButton("复制 OAuth 密码", Color.FromArgb(55, 58, 72), 132);

            _btnCopyAll.Click += (s, e) => CopyEndpoint("/servers/all/mcp", "All 聚合地址");
            _btnCopyCommander.Click += (s, e) => CopyEndpoint("/servers/commander/mcp", "Commander 地址");
            _btnCopyDesktop.Click += (s, e) => CopyEndpoint("/servers/desktop/mcp", "Desktop 地址");
            _btnCopyPassword.Click += (s, e) => CopyPassword();

            btnRow2.Controls.AddRange(new Control[] { _btnCopyAll, _btnCopyCommander, _btnCopyDesktop, _btnCopyPassword });

            var btnRow3 = new FlowLayoutPanel
            {
                Location = new Point(16, 348),
                Size = new Size(636, 40),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right,
                FlowDirection = FlowDirection.LeftToRight,
                WrapContents = false
            };

            _btnGeminiAuto = MakeButton("启动 Gemini 自动审批", Color.FromArgb(34, 139, 84), 178);
            _btnCodexAuto = MakeButton("启动 Codex 自动续跑", Color.FromArgb(34, 139, 84), 178);

            _btnGeminiAuto.Click += async (s, e) => await ToggleHelperToolAsync("Gemini 自动审批", _geminiAutoScript, "gemini_auto_allow", _lastStatus.GeminiAutoUp);
            _btnCodexAuto.Click += async (s, e) => await ToggleHelperToolAsync("Codex 自动续跑", _codexAutoScript, "codex_auto_resume", _lastStatus.CodexAutoUp);

            btnRow3.Controls.AddRange(new Control[] { _btnGeminiAuto, _btnCodexAuto });

            var lblLogTitle = new Label
            {
                Text = "运行输出 / 最近启动日志 (start-all.log)",
                Location = new Point(16, 396),
                Size = new Size(420, 22),
                ForeColor = Color.FromArgb(170, 170, 185)
            };

            _txtLog = new TextBox
            {
                Location = new Point(16, 420),
                Size = new Size(636, 176),
                Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right,
                Multiline = true,
                ReadOnly = true,
                ScrollBars = ScrollBars.Vertical,
                BackColor = Color.FromArgb(16, 16, 20),
                ForeColor = Color.FromArgb(205, 214, 224),
                Font = new Font("Consolas", 9f),
                BorderStyle = BorderStyle.FixedSingle
            };

            Controls.Add(_txtLog);
            Controls.Add(lblLogTitle);
            Controls.Add(btnRow3);
            Controls.Add(btnRow2);
            Controls.Add(btnRow1);
            Controls.Add(infoPanel);
            Controls.Add(_lblBanner);
        }

        private Label AddInfoRow(TableLayoutPanel panel, int row, string title)
        {
            panel.RowStyles.Add(new RowStyle(SizeType.Percent, 100f / 6f));
            var k = new Label
            {
                Text = title,
                Dock = DockStyle.Fill,
                TextAlign = ContentAlignment.MiddleLeft,
                ForeColor = Color.FromArgb(165, 168, 182)
            };
            var v = new Label
            {
                Text = "-",
                Dock = DockStyle.Fill,
                TextAlign = ContentAlignment.MiddleLeft,
                ForeColor = Color.White,
                AutoEllipsis = true
            };
            panel.Controls.Add(k, 0, row);
            panel.Controls.Add(v, 1, row);
            return v;
        }

        private Button MakeButton(string text, Color back, int width)
        {
            var b = new Button
            {
                Text = text,
                Width = width,
                Height = 32,
                BackColor = back,
                ForeColor = Color.White,
                FlatStyle = FlatStyle.Flat,
                Margin = new Padding(0, 0, 8, 0),
                Cursor = Cursors.Hand
            };
            b.FlatAppearance.BorderSize = 0;
            return b;
        }

        private void SetButtonsEnabled(bool enabled)
        {
            _btnStart.Enabled = enabled;
            _btnStop.Enabled = enabled;
            _btnRestart.Enabled = enabled;
            _btnRefresh.Enabled = enabled;
            _btnRegisterTask.Enabled = enabled;
        }

        private async Task StartOrRestartAsync(string actionName, bool restart)
        {
            if (!_lastStatus.AuthUp && _lastStatus.AuthElevatedCount > 0)
            {
                var ans = MessageBox.Show(
                    "检测到 " + _lastStatus.AuthElevatedCount + " 个提权残留的 mcp-auth-proxy.exe 进程（可能锁住了 auth-data\\db，导致 8443 无法绑定）。\r\n\r\n是否先以管理员权限强制清理，再执行「" + actionName + "」？",
                    "检测到提权残留进程",
                    MessageBoxButtons.YesNoCancel,
                    MessageBoxIcon.Warning);
                if (ans == DialogResult.Cancel) return;
                if (ans == DialogResult.Yes)
                {
                    await RunElevatedKillAuthProxyAsync();
                }
            }
            await RunScriptAsync(actionName, _startScript, restart ? "-Restart" : "");
        }

        private async Task RefreshStatusAsync(bool updateLog)
        {
            var status = await Task.Run(() => CollectStatus(updateLog));
            if (IsDisposed) return;

            _lastStatus = status;
            if (status.TailscaleDomain != "-" && !string.IsNullOrEmpty(status.TailscaleDomain))
                _lastDomain = status.TailscaleDomain;

            bool hasStaleAuth = !status.AuthUp && status.AuthProcCount > 0;
            if (status.ProxyUp && status.AuthUp)
            {
                if (status.ServersMismatch)
                {
                    _lblBanner.Text = "▲  MCP 运行中，但 servers.json 与运行端点不一致（建议点「重启 MCP」）";
                    _lblBanner.BackColor = Color.FromArgb(176, 108, 22);
                }
                else
                {
                    _lblBanner.Text = "●  MCP 运行中" + (status.FunnelOn ? "（公网 Funnel 已开启）" : "（本地已就绪，Funnel 未开启）");
                    _lblBanner.BackColor = Color.FromArgb(28, 118, 72);
                }
            }
            else if (hasStaleAuth)
            {
                string extra = status.AuthElevatedCount > 0 ? "（含提权残留，可能锁住 db）" : "（建议点「重启 MCP」）";
                _lblBanner.Text = "▲  8443 未监听，但有 " + status.AuthProcCount + " 个残留 mcp-auth-proxy" + extra;
                _lblBanner.BackColor = Color.FromArgb(176, 86, 22);
            }
            else if (status.ProxyUp || status.AuthUp)
            {
                _lblBanner.Text = "▲  MCP 部分运行（建议点「重启 MCP」）";
                _lblBanner.BackColor = Color.FromArgb(176, 108, 22);
            }
            else
            {
                _lblBanner.Text = "○  MCP 已停止";
                _lblBanner.BackColor = Color.FromArgb(95, 48, 48);
            }

            _lblProxy.Text = status.ProxyUp ? "运行中  (PID " + status.ProxyPid + ")" : "未运行";
            _lblProxy.ForeColor = status.ProxyUp ? Color.FromArgb(120, 235, 165) : Color.FromArgb(245, 130, 130);

            if (status.AuthUp)
            {
                _lblAuth.Text = "运行中  (PID " + status.AuthPid + ")   版本: " + status.AuthVersion;
                _lblAuth.ForeColor = Color.FromArgb(120, 235, 165);
            }
            else if (hasStaleAuth)
            {
                string tag = status.AuthElevatedCount > 0 ? ("含 " + status.AuthElevatedCount + " 个提权") : "普通权限";
                _lblAuth.Text = "未监听（残留 " + status.AuthProcCount + " 进程，" + tag + "）   版本: " + status.AuthVersion;
                _lblAuth.ForeColor = Color.FromArgb(250, 175, 95);
            }
            else
            {
                _lblAuth.Text = "未运行   版本: " + status.AuthVersion;
                _lblAuth.ForeColor = Color.FromArgb(245, 130, 130);
            }

            if (status.ServersMismatch)
            {
                _lblEndpoints.Text = "运行中: " + status.LiveServers + "  |  配置: " + status.ConfigServers + "（不一致）";
                _lblEndpoints.ForeColor = Color.FromArgb(250, 185, 110);
            }
            else
            {
                _lblEndpoints.Text = status.LiveServers;
                _lblEndpoints.ForeColor = status.ProxyUp ? Color.FromArgb(165, 220, 185) : Color.FromArgb(200, 200, 210);
            }

            _lblFunnel.Text = status.FunnelOn
                ? "已开启   " + status.TailscaleDomain + " -> " + status.FunnelTarget
                : "未开启   " + status.TailscaleDomain;
            _lblFunnel.ForeColor = status.FunnelOn ? Color.FromArgb(120, 235, 165) : Color.FromArgb(245, 200, 120);

            _lblTask.Text = status.TaskState + " | 延迟:" + status.TaskDelay + " | 重试:" + status.TaskRestartCount + " | 上次结果:" + status.TaskLastResult + " (" + status.TaskLastRun + ")";
            _lblTask.ForeColor = status.TaskLastResult == "0" ? Color.FromArgb(165, 220, 185) :
                                 status.TaskLastResult == "-" ? Color.FromArgb(200, 200, 210) :
                                 Color.FromArgb(250, 185, 110);

            if (updateLog && !string.IsNullOrEmpty(status.RecentLog))
            {
                _txtLog.Text = status.RecentLog;
                _txtLog.SelectionStart = _txtLog.TextLength;
                _txtLog.ScrollToCaret();
            }
        }

        private StackStatus CollectStatus(bool readLog)
        {
            var st = new StackStatus();
            var p8080 = GetListeningPid(8080);
            var p8443 = GetListeningPid(8443);
            st.ProxyUp = p8080 > 0;
            st.ProxyPid = p8080;
            st.AuthUp = p8443 > 0;
            st.AuthPid = p8443;

            try
            {
                var gemProcs = Process.GetProcessesByName("gemini_auto_allow");
                if (gemProcs.Length > 0)
                {
                    st.GeminiAutoUp = true;
                    st.GeminiAutoPid = gemProcs[0].Id;
                }
                foreach (var p in gemProcs) p.Dispose();
            }
            catch { }

            try
            {
                var codexProcs = Process.GetProcessesByName("codex_auto_resume");
                if (codexProcs.Length > 0)
                {
                    st.CodexAutoUp = true;
                    st.CodexAutoPid = codexProcs[0].Id;
                }
                foreach (var p in codexProcs) p.Dispose();
            }
            catch { }

            try
            {
                using (var searcher = new ManagementObjectSearcher("SELECT ProcessId, CommandLine FROM Win32_Process WHERE Name='mcp-auth-proxy.exe'"))
                {
                    foreach (ManagementObject obj in searcher.Get())
                    {
                        st.AuthProcCount++;
                        string cmd = obj["CommandLine"] as string;
                        if (string.IsNullOrWhiteSpace(cmd))
                            st.AuthElevatedCount++;
                    }
                }
            }
            catch { }

            try
            {
                if (File.Exists(_versionFile))
                {
                    var js = new JavaScriptSerializer();
                    var dict = js.Deserialize<Dictionary<string, object>>(File.ReadAllText(_versionFile, Encoding.UTF8));
                    if (dict != null && dict.ContainsKey("tag"))
                        st.AuthVersion = Convert.ToString(dict["tag"]);
                }
            }
            catch { }

            var cfgSet = new SortedSet<string>(StringComparer.OrdinalIgnoreCase);
            try
            {
                if (File.Exists(_serversFile))
                {
                    var js = new JavaScriptSerializer();
                    var dict = js.Deserialize<Dictionary<string, object>>(File.ReadAllText(_serversFile, Encoding.UTF8));
                    if (dict != null && dict.ContainsKey("mcpServers"))
                    {
                        var servers = dict["mcpServers"] as Dictionary<string, object>;
                        if (servers != null)
                        {
                            foreach (var kv in servers)
                            {
                                var entry = kv.Value as Dictionary<string, object>;
                                bool enabled = true;
                                if (entry != null && entry.ContainsKey("enabled"))
                                    enabled = Convert.ToBoolean(entry["enabled"]);
                                if (enabled) cfgSet.Add(kv.Key);
                            }
                        }
                    }
                }
            }
            catch { }
            st.ConfigServers = cfgSet.Count > 0 ? string.Join(", ", cfgSet) : "-";

            var liveSet = new SortedSet<string>(StringComparer.OrdinalIgnoreCase);
            try
            {
                string proxyLog = Path.Combine(_logDir, "mcp-proxy.err.log");
                if (File.Exists(proxyLog))
                {
                    using (var fs = new FileStream(proxyLog, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                    using (var sr = new StreamReader(fs, Encoding.UTF8))
                    {
                        string content = sr.ReadToEnd();
                        var matches = Regex.Matches(content, @"/servers/([A-Za-z0-9._-]+)/mcp");
                        foreach (Match m in matches)
                            liveSet.Add(m.Groups[1].Value);
                    }
                }
            }
            catch { }
            st.LiveServers = liveSet.Count > 0 ? string.Join(", ", liveSet) : "-";
            st.ServersMismatch = st.ProxyUp && cfgSet.Count > 0 && liveSet.Count > 0 && !cfgSet.SetEquals(liveSet);

            try
            {
                string tsJson = RunCapture("tailscale", "status --json", 4000);
                if (!string.IsNullOrWhiteSpace(tsJson))
                {
                    var js = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
                    var root = js.Deserialize<Dictionary<string, object>>(tsJson);
                    if (root != null && root.ContainsKey("Self"))
                    {
                        var self = root["Self"] as Dictionary<string, object>;
                        if (self != null && self.ContainsKey("DNSName"))
                            st.TailscaleDomain = Convert.ToString(self["DNSName"]).TrimEnd('.');
                    }
                }
            }
            catch { }

            try
            {
                string funnelOut = RunCapture("tailscale", "funnel status", 4000);
                if (!string.IsNullOrWhiteSpace(funnelOut) && funnelOut.IndexOf("Funnel on", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    st.FunnelOn = true;
                    foreach (var line in funnelOut.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
                    {
                        if (line.Contains("proxy "))
                        {
                            int idx = line.IndexOf("proxy ");
                            st.FunnelTarget = line.Substring(idx + 6).Trim();
                            break;
                        }
                    }
                }
            }
            catch { }

            try
            {
                string psCmd = "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; " +
                               "$t=Get-ScheduledTask -TaskName 'MCP-Stack-AutoStart' -ErrorAction SilentlyContinue; " +
                               "if($t){$i=Get-ScheduledTaskInfo -TaskName 'MCP-Stack-AutoStart'; " +
                               "Write-Output ($t.State.ToString()+'|'+$t.Triggers[0].Delay+'|'+$t.Settings.RestartCount+'|'+$i.LastRunTime.ToString('yyyy-MM-dd HH:mm')+'|'+$i.LastTaskResult)}";
                string taskOut = RunCapture("powershell.exe", "-NoProfile -Command \"" + psCmd + "\"", 5000).Trim();
                if (!string.IsNullOrEmpty(taskOut))
                {
                    var parts = taskOut.Split('|');
                    if (parts.Length >= 5)
                    {
                        st.TaskState = parts[0];
                        st.TaskDelay = string.IsNullOrEmpty(parts[1]) ? "无" : parts[1];
                        st.TaskRestartCount = string.IsNullOrEmpty(parts[2]) ? "0" : parts[2];
                        st.TaskLastRun = parts[3];
                        st.TaskLastResult = parts[4];
                    }
                }
                else
                {
                    st.TaskState = "未注册";
                }
            }
            catch { }

            if (readLog)
            {
                try
                {
                    string logFile = Path.Combine(_logDir, "start-all.log");
                    if (File.Exists(logFile))
                    {
                        var lines = File.ReadAllLines(logFile, Encoding.UTF8);
                        int start = Math.Max(0, lines.Length - 20);
                        var sb = new StringBuilder();
                        for (int i = start; i < lines.Length; i++) sb.AppendLine(lines[i]);
                        st.RecentLog = sb.ToString();
                    }
                }
                catch { }
            }

            return st;
        }

        private int GetListeningPid(int port)
        {
            try
            {
                string output = RunCapture("netstat.exe", "-ano -p TCP", 4000);
                foreach (var raw in output.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
                {
                    var line = raw.Trim();
                    if (line.IndexOf("LISTENING", StringComparison.OrdinalIgnoreCase) < 0) continue;
                    var parts = line.Split(new[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
                    if (parts.Length >= 5)
                    {
                        string local = parts[1];
                        if (local.EndsWith(":" + port, StringComparison.Ordinal))
                        {
                            bool loopback = local.StartsWith("127.0.0.1:", StringComparison.Ordinal) ||
                                            local.StartsWith("[::1]:", StringComparison.Ordinal) ||
                                            local.StartsWith("::1:", StringComparison.Ordinal);
                            if (!loopback) continue;
                            int pid;
                            if (int.TryParse(parts[parts.Length - 1], out pid))
                                return pid;
                        }
                    }
                }
            }
            catch { }
            return 0;
        }

        private string RunCapture(string fileName, string args, int timeoutMs)
        {
            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = fileName,
                    Arguments = args,
                    UseShellExecute = false,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true,
                    CreateNoWindow = true,
                    StandardOutputEncoding = Encoding.UTF8,
                    StandardErrorEncoding = Encoding.UTF8
                };
                using (var p = Process.Start(psi))
                {
                    string stdout = p.StandardOutput.ReadToEnd();
                    p.WaitForExit(timeoutMs);
                    return stdout ?? "";
                }
            }
            catch
            {
                return "";
            }
        }

        private async Task RunScriptAsync(string actionName, string scriptPath, string extraArgs)
        {
            _isBusy = true;
            SetButtonsEnabled(false);
            _lblBanner.Text = "… 正在" + actionName + "，请稍候";
            _lblBanner.BackColor = Color.FromArgb(65, 85, 130);
            _txtLog.AppendText("\r\n=== " + DateTime.Now.ToString("HH:mm:ss") + " " + actionName + " ===\r\n");

            string safePath = scriptPath.Replace("'", "''");
            string cmd = "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; " +
                         "$OutputEncoding=[System.Text.Encoding]::UTF8; " +
                         "& '" + safePath + "'" + (string.IsNullOrEmpty(extraArgs) ? "" : " " + extraArgs);

            string result = await Task.Run(() =>
            {
                try
                {
                    var psi = new ProcessStartInfo
                    {
                        FileName = "powershell.exe",
                        Arguments = "-NoProfile -ExecutionPolicy Bypass -Command \"" + cmd + "\"",
                        WorkingDirectory = _root,
                        UseShellExecute = false,
                        RedirectStandardOutput = true,
                        RedirectStandardError = true,
                        CreateNoWindow = true,
                        StandardOutputEncoding = Encoding.UTF8,
                        StandardErrorEncoding = Encoding.UTF8
                    };
                    using (var p = Process.Start(psi))
                    {
                        string o = p.StandardOutput.ReadToEnd();
                        string e = p.StandardError.ReadToEnd();
                        p.WaitForExit(60000);
                        var sb = new StringBuilder();
                        if (!string.IsNullOrWhiteSpace(o)) sb.AppendLine(o.Trim());
                        if (!string.IsNullOrWhiteSpace(e)) sb.AppendLine("[STDERR]\r\n" + e.Trim());
                        sb.AppendLine("(ExitCode=" + p.ExitCode + ")");
                        return sb.ToString();
                    }
                }
                catch (Exception ex)
                {
                    return "执行失败: " + ex.Message;
                }
            });

            _txtLog.AppendText(result + "\r\n");
            _txtLog.SelectionStart = _txtLog.TextLength;
            _txtLog.ScrollToCaret();

            SetButtonsEnabled(true);
            _isBusy = false;
            await RefreshStatusAsync(false);

            if (!_lastStatus.AuthUp && _lastStatus.AuthElevatedCount > 0 && actionName != "停止 MCP")
            {
                _txtLog.AppendText("[提示] 8443 仍未监听，检测到 " + _lastStatus.AuthElevatedCount + " 个提权残留 mcp-auth-proxy.exe（可能锁住 auth-data\\db）。请再点「重启 MCP」并同意提权清理。\r\n");
                _txtLog.SelectionStart = _txtLog.TextLength;
                _txtLog.ScrollToCaret();
            }
        }

        private async Task RunElevatedKillAuthProxyAsync()
        {
            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = "powershell.exe",
                    Arguments = "-NoProfile -Command \"Stop-Process -Name mcp-auth-proxy -Force -ErrorAction SilentlyContinue\"",
                    UseShellExecute = true,
                    Verb = "runas"
                };
                var p = Process.Start(psi);
                if (p != null)
                {
                    _txtLog.AppendText("\r\n=== 已发起管理员权限清理残留 mcp-auth-proxy.exe ===\r\n");
                    await Task.Run(() => p.WaitForExit(15000));
                }
            }
            catch (Exception ex)
            {
                MessageBox.Show("已取消或清理失败：" + ex.Message, "清理残留进程", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            }
        }

        private async Task RunElevatedRegisterTaskAsync()
        {
            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = "powershell.exe",
                    Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + _registerScript + "\"",
                    WorkingDirectory = _root,
                    UseShellExecute = true,
                    Verb = "runas"
                };
                var p = Process.Start(psi);
                if (p != null)
                {
                    _txtLog.AppendText("\r\n=== 已发起管理员权限重新注册计划任务 ===\r\n");
                    await Task.Run(() => p.WaitForExit(20000));
                }
                await RefreshStatusAsync(false);
            }
            catch (Exception ex)
            {
                MessageBox.Show("已取消或失败：" + ex.Message, "重新注册自启", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            }
        }

        private async Task ToggleHelperToolAsync(string displayName, string scriptPath, string procName, bool isRunning)
        {
            if (isRunning)
            {
                try
                {
                    int killed = 0;
                    foreach (var p in Process.GetProcessesByName(procName))
                    {
                        try { p.Kill(); killed++; } catch { }
                        p.Dispose();
                    }
                    _txtLog.AppendText("\r\n=== 已停止 " + displayName + " (" + killed + " 个进程) ===\r\n");
                    _txtLog.SelectionStart = _txtLog.TextLength;
                    _txtLog.ScrollToCaret();
                }
                catch (Exception ex)
                {
                    MessageBox.Show("停止失败：" + ex.Message, displayName, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                }
                await Task.Delay(300);
                await RefreshStatusAsync(false);
                return;
            }

            if (!File.Exists(scriptPath))
            {
                MessageBox.Show("找不到启动脚本：" + scriptPath, displayName, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }

            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = "powershell.exe",
                    Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + scriptPath + "\"",
                    WorkingDirectory = _root,
                    UseShellExecute = true
                };
                Process.Start(psi);
                _txtLog.AppendText("\r\n=== 已启动 " + displayName + "（首次运行会自动编译）===\r\n");
                _txtLog.SelectionStart = _txtLog.TextLength;
                _txtLog.ScrollToCaret();
            }
            catch (Exception ex)
            {
                MessageBox.Show("启动失败：" + ex.Message, displayName, MessageBoxButtons.OK, MessageBoxIcon.Error);
            }

            await Task.Delay(1200);
            await RefreshStatusAsync(false);
        }

        private void OpenLogs()
        {
            try
            {
                if (Directory.Exists(_logDir))
                    Process.Start("explorer.exe", _logDir);
                else
                    MessageBox.Show("日志目录不存在：" + _logDir, "提示", MessageBoxButtons.OK, MessageBoxIcon.Information);
            }
            catch (Exception ex)
            {
                MessageBox.Show(ex.Message, "打开日志失败", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }

        private void CopyEndpoint(string path, string label)
        {
            if (string.IsNullOrEmpty(_lastDomain) || _lastDomain == "-")
            {
                MessageBox.Show("尚未获取到 Tailscale 域名，请先刷新状态。", "提示", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
            string url = "https://" + _lastDomain + path;
            Clipboard.SetText(url);
            _txtLog.AppendText("已复制 " + label + ": " + url + "\r\n");
        }

        private void CopyPassword()
        {
            try
            {
                if (!File.Exists(_passwordFile))
                {
                    MessageBox.Show("找不到 " + _passwordFile, "提示", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    return;
                }
                string pwd = File.ReadAllText(_passwordFile).Trim();
                Clipboard.SetText(pwd);
                _txtLog.AppendText("已将 OAuth 密码复制到剪贴板。\r\n");
            }
            catch (Exception ex)
            {
                MessageBox.Show(ex.Message, "复制密码失败", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }
    }
}
