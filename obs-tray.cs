// Tray icon and notifications for the OBS replay buffer setup.
//
//   obs-tray.exe                     tray icon: shows whether clipping is on,
//                                    pause for a while, turn off, resume
//   obs-tray.exe --notify <kind> ..  show one Windows notification and exit
//                                    (the watchdog uses this for all of its)
//   obs-tray.exe --clear             remove the "OBS closed" notification
//
// Built by setup.ps1 with the C# compiler that ships with Windows (.NET
// Framework 4.x csc.exe, C# 5) against the WinRT metadata in
// System32\WinMetadata, so no SDK or download is needed. See Get-TrayBuildArgs
// in setup.ps1 for the exact command. Started at logon from HKCU\...\Run.
//
// Notifications go out under this app's own AppUserModelID (registered in
// HKCU\Software\Classes\AppUserModelId), so Windows shows them as "OBS Replay
// Buffer" with its own icon and its own entry in Settings > Notifications.
// Buttons use the obs-watchdog: URL protocol, handled by
// obs-watchdog-action.ps1, so they work after this process has exited.
//
// The tray only reads state. Every change goes through
// obs-watchdog-action.ps1 -Tray <pause:N|off|resume>, the same code (and lock)
// the watchdog uses, so the two can never disagree. Idle cost: one state-file
// read and one process lookup every 3 s.
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;
using Windows.Data.Xml.Dom;
using Windows.UI.Notifications;

static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
        if (args.Length > 0) return Cli(args);
        bool created;
        using (var one = new Mutex(true, @"Local\obs-replay-tray", out created))
        {
            if (!created) return 0;   // already running
            try { Toasts.EnsureRegistered(); } catch { }   // only affects how notifications look
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new TrayContext());
        }
        return 0;
    }

    // Exit codes: 0 shown, 1 failed, 2 bad arguments. The watchdog logs non-zero.
    static int Cli(string[] a)
    {
        try
        {
            if (a[0] == "--clear" && a.Length == 1) { Toasts.Clear(Toasts.ClosedTag); return 0; }
            if (a[0] != "--notify" || a.Length < 2) return 2;
            int grace, snooze;
            string kind = a[1];
            if (kind == "closed")
            {
                if (a.Length != 4 || !int.TryParse(a[2], out grace) || !int.TryParse(a[3], out snooze)) return 2;
            }
            else if ((kind != "giveup" && kind != "pause-over") || a.Length != 2) return 2;
            else grace = snooze = 0;

            // Only a valid request touches the registry.
            Toasts.EnsureRegistered();
            if (kind == "closed")
                Toasts.Show(Toasts.ClosedTag, "OBS closed - replay buffer is OFF",
                    "Auto-restarts in " + grace + " minutes unless you pick.",
                    "obs-watchdog:relaunch", true, false,
                    new[] { "Relaunch now", "obs-watchdog:relaunch", "Stay off " + snooze + " min", "obs-watchdog:snooze" });
            else if (kind == "giveup")
                Toasts.Show(Toasts.NoticeTag, "OBS replay buffer is NOT running",
                    "Restarting OBS did not fix it. Open OBS to see the error. Clips are not being saved.",
                    null, false, false, null);
            else
                Toasts.Show(Toasts.NoticeTag, "Pause is over",
                    "OBS is back and the replay buffer is recording again.", null, false, true, null);
            return 0;
        }
        catch { return 1; }
    }
}

static class Toasts
{
    public const string AppId = "OBSReplayBuffer";
    public const string ClosedTag = "obs-watchdog";
    public const string NoticeTag = "obs-notice";
    const string Group = "obs-watchdog";

    // An unpackaged app gets a name and icon on its notifications from this
    // key; no Start menu shortcut needed. Cheap, so it is simply rewritten on
    // every start: moving the folder fixes itself.
    public static void EnsureRegistered()
    {
        string png = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "obs-replay.png");
        if (!File.Exists(png))
            using (Bitmap b = Dot.Draw(Color.FromArgb(220, 40, 40), 64)) b.Save(png, System.Drawing.Imaging.ImageFormat.Png);
        using (RegistryKey k = Registry.CurrentUser.CreateSubKey(@"Software\Classes\AppUserModelId\" + AppId))
        {
            k.SetValue("DisplayName", "OBS Replay Buffer");
            k.SetValue("IconUri", png);
        }
    }

    // buttons: label, protocol URI, label, protocol URI, ...
    public static void Show(string tag, string title, string body, string launch, bool reminder, bool silent, string[] buttons)
    {
        var x = new StringBuilder("<toast");
        if (reminder) x.Append(" scenario=\"reminder\"");
        if (launch != null) x.Append(" activationType=\"protocol\" launch=\"").Append(SecurityElement.Escape(launch)).Append('"');
        x.Append("><visual><binding template=\"ToastGeneric\"><text>").Append(SecurityElement.Escape(title))
         .Append("</text><text>").Append(SecurityElement.Escape(body)).Append("</text></binding></visual>");
        if (buttons != null)
        {
            x.Append("<actions>");
            for (int i = 0; i + 1 < buttons.Length; i += 2)
                x.Append("<action activationType=\"protocol\" content=\"").Append(SecurityElement.Escape(buttons[i]))
                 .Append("\" arguments=\"").Append(SecurityElement.Escape(buttons[i + 1])).Append("\"/>");
            x.Append("</actions>");
        }
        x.Append(silent ? "<audio silent=\"true\"/>" : "<audio src=\"ms-winsoundevent:Notification.Default\"/>");
        x.Append("</toast>");

        var doc = new XmlDocument();
        doc.LoadXml(x.ToString());
        var toast = new ToastNotification(doc);
        toast.Tag = tag;
        toast.Group = Group;
        ToastNotificationManager.CreateToastNotifier(AppId).Show(toast);
    }

    public static void Clear(string tag)
    {
        ToastNotificationManager.History.Remove(tag, Group, AppId);
    }
}

static class Dot
{
    // A filled circle with a thin light outline.
    public static Bitmap Draw(Color fill, int size)
    {
        var bmp = new Bitmap(size, size);
        using (var g = Graphics.FromImage(bmp))
        using (var brush = new SolidBrush(fill))
        using (var pen = new Pen(Color.FromArgb(230, 255, 255, 255), Math.Max(1f, size / 16f)))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            float pad = size / 8f;
            var r = new RectangleF(pad, pad, size - 2 * pad - 1, size - 2 * pad - 1);
            g.FillEllipse(brush, r);
            g.DrawEllipse(pen, r);
        }
        return bmp;
    }
}

enum Mode { On, Starting, Paused, Off }

sealed class TrayContext : ApplicationContext
{
    [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr handle);

    readonly string dir = AppDomain.CurrentDomain.BaseDirectory;
    readonly string stateFile, actionScript, logFile;
    readonly NotifyIcon tray = new NotifyIcon();
    readonly ContextMenuStrip menu = new ContextMenuStrip();
    readonly ToolStripMenuItem statusItem, resumeItem, offItem, pauseMenu;
    readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();
    readonly Icon iconOn, iconStarting, iconPaused, iconOff;
    readonly IntPtr[] iconHandles = new IntPtr[4];
    string stateText = "";
    Process running;   // the action in flight (closing OBS can take ~20 s)
    bool busy { get { return running != null; } }

    public TrayContext()
    {
        stateFile = Path.Combine(dir, "obs-watchdog-state.json");
        actionScript = Path.Combine(dir, "obs-watchdog-action.ps1");
        logFile = Path.Combine(dir, "obs-watchdog.log");

        iconOn = MakeIcon(Color.FromArgb(220, 40, 40), 0);        // red record dot: clipping
        iconStarting = MakeIcon(Color.FromArgb(150, 150, 150), 1); // gray: OBS not up yet
        iconPaused = MakeIcon(Color.FromArgb(240, 170, 0), 2);     // amber: paused
        iconOff = MakeIcon(Color.FromArgb(90, 90, 90), 3);         // dark: off

        statusItem = new ToolStripMenuItem("...") { Enabled = false };
        resumeItem = new ToolStripMenuItem("Resume now", null, delegate { Run("resume"); });
        offItem = new ToolStripMenuItem("Turn off (until I resume)", null, delegate { Run("off"); });
        pauseMenu = new ToolStripMenuItem("Pause for");
        AddPause("15 minutes", 15);
        AddPause("30 minutes", 30);
        AddPause("1 hour", 60);
        AddPause("2 hours", 120);
        AddPause("4 hours", 240);
        pauseMenu.DropDownItems.Add(new ToolStripSeparator());
        pauseMenu.DropDownItems.Add(new ToolStripMenuItem("Custom...", null, delegate { PauseCustom(); }));

        menu.Items.Add(statusItem);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(pauseMenu);
        menu.Items.Add(offItem);
        menu.Items.Add(resumeItem);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(new ToolStripMenuItem("Open clips folder", null, delegate { Open(Environment.GetFolderPath(Environment.SpecialFolder.MyVideos)); }));
        menu.Items.Add(new ToolStripMenuItem("Open watchdog log", null, delegate { if (File.Exists(logFile)) Open(logFile); }));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(new ToolStripMenuItem("Hide this icon", null, delegate { ExitThread(); }));
        menu.Opening += delegate { Refresh(); };

        tray.ContextMenuStrip = menu;
        tray.MouseUp += OnMouseUp;
        Refresh();
        tray.Visible = true;

        timer.Interval = 3000;
        timer.Tick += delegate { Refresh(); };
        timer.Start();
    }

    void AddPause(string label, int minutes)
    {
        pauseMenu.DropDownItems.Add(new ToolStripMenuItem(label, null, delegate { Run("pause:" + minutes); }));
    }

    // Left click opens the same menu as right click.
    void OnMouseUp(object sender, MouseEventArgs e)
    {
        if (e.Button != MouseButtons.Left) return;
        MethodInfo show = typeof(NotifyIcon).GetMethod("ShowContextMenu", BindingFlags.Instance | BindingFlags.NonPublic);
        if (show != null) show.Invoke(tray, null);
    }

    void PauseCustom()
    {
        using (var f = new Form())
        {
            f.Text = "Pause OBS replay buffer";
            f.FormBorderStyle = FormBorderStyle.FixedDialog;
            f.StartPosition = FormStartPosition.CenterScreen;
            f.MinimizeBox = false; f.MaximizeBox = false; f.ShowInTaskbar = true; f.TopMost = true;
            f.AutoSize = true; f.AutoSizeMode = AutoSizeMode.GrowAndShrink;
            f.Padding = new Padding(12);
            var row = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.LeftToRight, WrapContents = false };
            var label = new Label { Text = "Pause for", AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(0, 6, 6, 0) };
            var hours = new NumericUpDown { Minimum = 0, Maximum = 168, Value = 1, Width = 55 };
            var hLabel = new Label { Text = "h", AutoSize = true, Margin = new Padding(2, 6, 10, 0) };
            var mins = new NumericUpDown { Minimum = 0, Maximum = 59, Value = 0, Width = 50 };
            var mLabel = new Label { Text = "min", AutoSize = true, Margin = new Padding(2, 6, 10, 0) };
            var ok = new Button { Text = "Pause", DialogResult = DialogResult.OK };
            var cancel = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel };
            row.Controls.AddRange(new Control[] { label, hours, hLabel, mins, mLabel, ok, cancel });
            f.Controls.Add(row);
            f.AcceptButton = ok; f.CancelButton = cancel;
            if (f.ShowDialog() != DialogResult.OK) return;
            int total = (int)hours.Value * 60 + (int)mins.Value;
            if (total < 1) return;
            Run("pause:" + total);
        }
    }

    void Run(string command)
    {
        if (busy) return;
        try
        {
            var psi = new ProcessStartInfo("powershell.exe",
                "-NoProfile -ExecutionPolicy Bypass -File \"" + actionScript + "\" -Tray " + command);
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            running = Process.Start(psi);
            timer.Interval = 1000;   // follow the action closely, back to 3 s after
            Refresh();
        }
        catch (Exception ex)
        {
            running = null;
            Notify("Could not run the action: " + ex.Message);
        }
    }

    // Called from Refresh, on the UI thread.
    void CheckAction()
    {
        if (running == null || !running.HasExited) return;
        int code = running.ExitCode;
        running.Dispose();
        running = null;
        timer.Interval = 3000;
        if (code != 0) Notify("That did not work. See the watchdog log.");
    }

    void Notify(string message)
    {
        try { Toasts.Show("obs-tray", "OBS replay buffer", message, null, false, false, null); }
        catch { tray.ShowBalloonTip(5000, "OBS replay buffer", message, ToolTipIcon.Warning); }
    }

    static void Open(string path)
    {
        try { Process.Start(new ProcessStartInfo(path) { UseShellExecute = true }); } catch { }
    }

    // ------------------------------------------------------------ state ---

    // Same "name": "value" match the VBS gate uses; the watchdog writes plain
    // string fields.
    static string Field(string text, string name)
    {
        Match m = Regex.Match(text, "\"" + name + "\"\\s*:\\s*\"([^\"]*)\"");
        return m.Success ? m.Groups[1].Value : "";
    }

    void Refresh()
    {
        CheckAction();
        try { stateText = File.ReadAllText(stateFile); }
        catch { }   // missing, or being swapped in right now: keep the last read

        bool obsUp = false;
        Process[] procs = Process.GetProcessesByName("obs64");
        foreach (Process p in procs) p.Dispose();
        obsUp = procs.Length > 0;

        DateTime pauseUntil;
        bool paused = DateTime.TryParse(Field(stateText, "pauseUntil"), CultureInfo.InvariantCulture,
                                        DateTimeStyles.RoundtripKind, out pauseUntil)
                      && pauseUntil.ToLocalTime() > DateTime.Now;

        Mode mode;
        string status;
        if (Field(stateText, "disabled") == "1")
        {
            mode = Mode.Off;
            status = obsUp ? "Off (OBS open by hand, not watched)" : "Off until you resume";
        }
        else if (paused && !obsUp)
        {
            mode = Mode.Paused;
            status = "Paused until " + When(pauseUntil.ToLocalTime());
        }
        else if (obsUp)
        {
            mode = Mode.On;
            status = "Clipping is on";
        }
        else
        {
            mode = Mode.Starting;
            status = "OBS is not running (watchdog restarts it)";
        }
        if (busy) status += " - working...";

        statusItem.Text = status;
        resumeItem.Visible = mode == Mode.Off || mode == Mode.Paused || mode == Mode.Starting;
        offItem.Visible = mode != Mode.Off;
        pauseMenu.Enabled = offItem.Enabled = resumeItem.Enabled = !busy;

        tray.Icon = mode == Mode.On ? iconOn : mode == Mode.Paused ? iconPaused : mode == Mode.Off ? iconOff : iconStarting;
        string tip = "OBS replay buffer: " + status;
        tray.Text = tip.Length > 63 ? tip.Substring(0, 63) : tip;
    }

    static string When(DateTime t)
    {
        if (t.Date == DateTime.Today) return t.ToString("t");
        if (t.Date == DateTime.Today.AddDays(1)) return "tomorrow " + t.ToString("t");
        return t.ToString("ddd MMM d, t");
    }

    // Drawn at the small-icon size so it stays sharp on high-DPI taskbars.
    Icon MakeIcon(Color fill, int slot)
    {
        using (Bitmap bmp = Dot.Draw(fill, SystemInformation.SmallIconSize.Width))
        {
            IntPtr h = bmp.GetHicon();
            iconHandles[slot] = h;
            return Icon.FromHandle(h);
        }
    }

    protected override void ExitThreadCore()
    {
        timer.Stop();
        tray.Visible = false;
        tray.Dispose();
        foreach (IntPtr h in iconHandles) if (h != IntPtr.Zero) DestroyIcon(h);
        base.ExitThreadCore();
    }
}
