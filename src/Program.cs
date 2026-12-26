using System;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;

[assembly: AssemblyTitle("环带斗牌求解器")]
[assembly: AssemblyDescription("明日方舟：终末地「环带斗牌」零依赖纯本地离线 AI 求解器")]
[assembly: AssemblyProduct("环带斗牌求解器 (Huandai Card Solver)")]
[assembly: AssemblyCopyright("MIT License - qianmohuimen")]
[assembly: AssemblyVersion("6.4.2.0")]
[assembly: AssemblyFileVersion("6.4.2.0")]

public static class HuandaiAppHost {
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AttachConsole(int dwProcessId);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr FindWindow(string lpClassName, string lpWindowName);

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    private const int ATTACH_PARENT_PROCESS = -1;
    private const int SW_RESTORE = 9;

    public static ImageSource LoadWindowIcon() {
        try {
            Assembly asm = Assembly.GetExecutingAssembly();
            using (Stream s = asm.GetManifestResourceStream("app.ico")) {
                if (s == null) return null;
                var ms = new MemoryStream();
                s.CopyTo(ms);
                ms.Position = 0;
                var frame = BitmapFrame.Create(ms, BitmapCreateOptions.None, BitmapCacheOption.OnLoad);
                frame.Freeze();
                return frame;
            }
        } catch {
            return null;
        }
    }

    private static string ReadEmbeddedScript() {
        Assembly asm = Assembly.GetExecutingAssembly();
        using (Stream s = asm.GetManifestResourceStream("huandai-helper.ps1")) {
            if (s == null) {
                throw new FileNotFoundException("Embedded resource 'huandai-helper.ps1' not found.");
            }
            using (var reader = new StreamReader(s, Encoding.UTF8, true)) {
                return reader.ReadToEnd();
            }
        }
    }

    private static void WriteCrashLog(string text) {
        try {
            string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            string logDir = Path.Combine(localApp, "HuandaiCardSolver", "logs");
            Directory.CreateDirectory(logDir);
            string crashPath = Path.Combine(logDir, "crash.log");
            string entry = "[" + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "]" + Environment.NewLine + text + Environment.NewLine + new string('-', 60) + Environment.NewLine;
            File.AppendAllText(crashPath, entry, new UTF8Encoding(false));
        } catch {}
    }

    [STAThread]
    public static int Main(string[] args) {
        bool testOnly = false;
        bool probeLiveScreen = false;
        bool portable = false;

        if (args != null) {
            foreach (string raw in args) {
                if (string.IsNullOrWhiteSpace(raw)) continue;
                string a = raw.Trim().ToLowerInvariant();
                if (a == "-testonly" || a == "--testonly" || a == "/testonly") testOnly = true;
                else if (a == "-probelivescreen" || a == "--probelivescreen") probeLiveScreen = true;
                else if (a == "-portable" || a == "--portable") portable = true;
            }
        }

        if (portable) {
            Environment.SetEnvironmentVariable("HUANDAI_PORTABLE", "1");
        }

        bool cliMode = testOnly || probeLiveScreen;
        if (cliMode) {
            AttachConsole(ATTACH_PARENT_PROCESS);
            try { Console.OutputEncoding = Encoding.UTF8; } catch {}
        }

        Mutex singleInstanceMutex = null;
        if (!cliMode) {
            bool createdNew;
            singleInstanceMutex = new Mutex(true, "Local\\HuandaiCardSolver_SingleInstance_v6", out createdNew);
            if (!createdNew) {
                try {
                    IntPtr existing = FindWindow(null, "环带斗牌求解器");
                    if (existing != IntPtr.Zero) {
                        ShowWindow(existing, SW_RESTORE);
                        SetForegroundWindow(existing);
                    }
                } catch {}
                return 0;
            }
        }

        try {
            string scriptText = ReadEmbeddedScript();

            InitialSessionState iss = InitialSessionState.CreateDefault();
            using (Runspace rs = RunspaceFactory.CreateRunspace(iss)) {
                rs.ApartmentState = ApartmentState.STA;
                rs.ThreadOptions = PSThreadOptions.UseCurrentThread;
                rs.Open();

                using (PowerShell ps = PowerShell.Create()) {
                    ps.Runspace = rs;
                    ps.AddScript(scriptText);
                    if (testOnly) ps.AddParameter("TestOnly", true);
                    if (probeLiveScreen) ps.AddParameter("ProbeLiveScreen", true);

                    var errBuf = new StringBuilder();
                    ps.Streams.Information.DataAdded += (sender, e) => {
                        var rec = ps.Streams.Information[e.Index];
                        if (cliMode && rec != null && rec.MessageData != null) {
                            Console.WriteLine(rec.MessageData.ToString());
                        }
                    };
                    ps.Streams.Warning.DataAdded += (sender, e) => {
                        var rec = ps.Streams.Warning[e.Index];
                        if (cliMode && rec != null) {
                            Console.WriteLine("WARNING: " + rec.Message);
                        }
                    };
                    ps.Streams.Error.DataAdded += (sender, e) => {
                        var rec = ps.Streams.Error[e.Index];
                        if (rec != null) {
                            string msg = rec.ToString();
                            if (rec.ScriptStackTrace != null) msg += Environment.NewLine + rec.ScriptStackTrace;
                            errBuf.AppendLine(msg);
                            if (cliMode) Console.Error.WriteLine(msg);
                        }
                    };

                    var outputs = ps.Invoke();
                    if (cliMode && outputs != null) {
                        foreach (var item in outputs) {
                            if (item != null) Console.WriteLine(item.ToString());
                        }
                    }

                    if (ps.HadErrors || errBuf.Length > 0) {
                        string errText = errBuf.ToString().Trim();
                        if (string.IsNullOrEmpty(errText)) errText = "Unknown PowerShell execution error.";
                        WriteCrashLog(errText);
                        if (!cliMode) {
                            MessageBox.Show(
                                "环带斗牌求解器启动遇到异常：\n\n" + errText + "\n\n详细日志已保存至 %LocalAppData%\\HuandaiCardSolver\\logs\\crash.log",
                                "环带斗牌求解器",
                                MessageBoxButton.OK,
                                MessageBoxImage.Error
                            );
                        }
                        return 1;
                    }
                }
            }
            return 0;
        } catch (Exception ex) {
            string msg = ex.ToString();
            WriteCrashLog(msg);
            if (cliMode) {
                Console.Error.WriteLine(msg);
            } else {
                MessageBox.Show(
                    "环带斗牌求解器启动失败：\n\n" + ex.Message + "\n\n详细日志已保存至 %LocalAppData%\\HuandaiCardSolver\\logs\\crash.log",
                    "环带斗牌求解器",
                    MessageBoxButton.OK,
                    MessageBoxImage.Error
                );
            }
            return 1;
        } finally {
            if (singleInstanceMutex != null) {
                try { singleInstanceMutex.ReleaseMutex(); } catch {}
                singleInstanceMutex.Dispose();
            }
        }
    }
}
