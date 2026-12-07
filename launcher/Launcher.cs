// Not the Last Caretaker - launcher. MIT license.
// One window for everything: host or join, friends found on the local network or VPN, version checks,
// the save sent to the friend, the game started and the save loaded by itself, mod updates from GitHub.
// Built with the C# compiler that ships with Windows (.NET Framework 4.x): see build_launcher.cmd.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Documents;
using Ellipse = System.Windows.Shapes.Ellipse;
using System.Windows.Input;
using System.Windows.Markup;
using System.Windows.Media;
using System.Windows.Threading;

[assembly: AssemblyTitle("Not the Last Caretaker")]
[assembly: AssemblyProduct("Not the Last Caretaker")]
[assembly: AssemblyVersion("1.0.1.0")]
[assembly: AssemblyFileVersion("1.0.1.0")]

namespace NotTheLastCaretaker
{
    // the bridge dies with the launcher, even if the launcher is killed or crashes
    static class Job
    {
        [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
        struct Basic { public long A, B; public uint LimitFlags; public UIntPtr C, D; public uint E; public UIntPtr F; public uint G, H; }
        [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
        struct Io { public ulong A, B, C, D, E, F; }
        [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
        struct Extended { public Basic B; public Io I; public UIntPtr P1, P2, P3, P4; }
        [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
        static extern IntPtr CreateJobObject(IntPtr a, string name);
        [System.Runtime.InteropServices.DllImport("kernel32.dll")]
        static extern bool SetInformationJobObject(IntPtr job, int cls, ref Extended info, int size);
        [System.Runtime.InteropServices.DllImport("kernel32.dll")]
        static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        static IntPtr handle;

        public static void Add(Process p)
        {
            try
            {
                if (handle == IntPtr.Zero)
                {
                    handle = CreateJobObject(IntPtr.Zero, null);
                    var info = new Extended();
                    info.B.LimitFlags = 0x2000; // kill on job close
                    SetInformationJobObject(handle, 9, ref info, System.Runtime.InteropServices.Marshal.SizeOf(typeof(Extended)));
                }
                AssignProcessToJobObject(handle, p.Handle);
            }
            catch (Exception) { }
        }
    }

    public class Peer
    {
        public string Name, Ip, State, Mod, Game, Nonce;
        public int Port;
        public DateTime Seen;
    }

    // The launcher lives next to the game, where UE4SS puts its own dwmapi.dll. Windows would load that one
    // (the program's folder comes first) and UE4SS would start inside the launcher. So the real system DLLs
    // are loaded by full path before any window code runs, and the program's folder is taken out of the search.
    static class Program
    {
        [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
        static extern IntPtr LoadLibraryW(string path);
        [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetDefaultDllDirectories(uint flags);

        [STAThread]
        static void Main()
        {
            var sys = Environment.SystemDirectory;
            foreach (var n in new[] { "dwmapi.dll", "uxtheme.dll", "version.dll", "winmm.dll", "dxgi.dll", "d3d9.dll", "d3d11.dll", "xinput1_3.dll", "xinput1_4.dll", "dinput8.dll" })
                LoadLibraryW(System.IO.Path.Combine(sys, n));
            try { SetDefaultDllDirectories(0x00000800); } catch (EntryPointNotFoundException) { } // system32 only
            Launcher.Start();
        }
    }

    public class Launcher : Application
    {
        const string Repo = "MrSkelee/NotTheLastCaretaker";
        const string Site = "https://mrskelee.github.io/NotTheLastCaretaker/";
        const string GameExe = "VoyageSteam-Win64-Shipping.exe";
        const string LauncherVersion = "1.0.1";
        const int TcpPort = 27015, UdpPort = 27016;

        string self, dir, modVersion = "none", modTag = "", gameBuild = "0", userDir = "";
        readonly string nonce = Guid.NewGuid().ToString("N").Substring(0, 12);
        Window win;
        Process bridge;
        string role = "";            // "" idle, "H" hosting, "C" joining
        bool online, startedGame;
        string playSlot = "";        // slot to load in the game for this session
        string peerName = "";
        readonly Dictionary<string, Peer> peers = new Dictionary<string, Peer>();
        UdpClient udp;
        string remoteTag = "", remoteZip = "";
        readonly object peerLock = new object();

        [System.Runtime.InteropServices.DllImport("dwmapi.dll")]
        static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);

        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.NoInlining)]
        public static void Start()
        {
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
            var app = new Launcher();
            app.DispatcherUnhandledException += (s, e) => { MessageBox.Show(e.Exception.Message, "Not the Last Caretaker"); e.Handled = true; };
            app.Run();
        }

        T F<T>(string name) where T : class { return win.FindName(name) as T; }

        protected override void OnStartup(StartupEventArgs e)
        {
            base.OnStartup(e);
            // the launcher sits in <game>\Voyage\Binaries\Win64\Launcher: next to the game UE4SS would start inside it
            self = Assembly.GetExecutingAssembly().Location;
            dir = Path.GetDirectoryName(self);
            if (!File.Exists(Path.Combine(dir, GameExe)) && File.Exists(Path.Combine(Path.GetDirectoryName(dir), GameExe))) dir = Path.GetDirectoryName(dir);
            try { File.Delete(self + ".old"); } catch (Exception) { }
            // a launcher left next to the game by version 0.3.0 would start UE4SS: remove it
            var stale = Path.Combine(dir, "NotTheLastCaretaker.exe");
            if (!string.Equals(stale, self, StringComparison.OrdinalIgnoreCase)) { try { File.Delete(stale); File.Delete(stale + ".old"); } catch (Exception) { } }
            win = (Window)XamlReader.Parse(Ui.Xaml);
            win.Closing += (s, a) => { StopBridge(); };
            win.SourceInitialized += (s, a) => { try { int on = 1; DwmSetWindowAttribute(new System.Windows.Interop.WindowInteropHelper(win).Handle, 20, ref on, 4); } catch (Exception) { } };
            BindUi();
            MainWindow = win;
            win.Show();
            if (!File.Exists(Path.Combine(dir, GameExe)) || !File.Exists(Path.Combine(dir, "CoopBridge.ps1")))
            {
                Banner("Extract the whole zip into the game folder <game>\\Voyage\\Binaries\\Win64, then open Launcher\\NotTheLastCaretaker.exe.", null, null);
                F<Button>("HostBtn").IsEnabled = false; F<Button>("JoinBtn").IsEnabled = false;
                return;
            }
            ReadVersions();
            LoadSaves();
            StartDiscovery();
            var t = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
            t.Tick += (s, a) => { Announce(); RefreshPeers(); };
            t.Start();
            CheckUpdate();
        }

        // ---------------------------------------------------------------- versions
        void ReadVersions()
        {
            modVersion = ModFingerprint(dir);
            var exe = new FileInfo(Path.Combine(dir, GameExe));
            gameBuild = exe.Exists ? exe.Length.ToString() : "0";
            var vf = Path.Combine(dir, "NotTheLastCaretaker.version");
            if (File.Exists(vf)) modTag = File.ReadAllText(vf).Trim();
            F<TextBlock>("Versions").Text = string.Format("Mod {0}   ·   Game {1}   ·   Launcher {2}",
                modTag != "" ? modTag : modVersion, GameName(gameBuild), LauncherVersion);
        }

        public static string GameName(string build)
        {
            if (build == "198655048") return "0.8.5.651027";
            if (build == "189165352") return "0.8.0.612251";
            return build == "0" ? "not found" : "build " + build;
        }

        // the same fingerprint the bridge sends: only the Lua files count
        public static string ModFingerprint(string d)
        {
            foreach (var m in new[] { "LastCaretakerCoop", "MultiplayerSync" })
                foreach (var b in new[] { "ue4ss\\Mods", "Mods" })
                {
                    var p = Path.Combine(d, b, m, "Scripts");
                    if (!Directory.Exists(p)) continue;
                    var files = Directory.GetFiles(p, "*.lua").Select(f => new FileInfo(f)).OrderBy(f => f.Name, StringComparer.OrdinalIgnoreCase);
                    var parts = files.Select(f => f.Name + File.ReadAllText(f.FullName).Replace("\r", ""));
                    using (var h = SHA256.Create())
                    {
                        var hash = h.ComputeHash(new UTF8Encoding(false).GetBytes(string.Join("\n", parts)));
                        return BitConverter.ToString(hash, 0, 4).Replace("-", "");
                    }
                }
            return "none";
        }

        // ---------------------------------------------------------------- saves
        class SaveItem { public string Slot, Label; public override string ToString() { return Label; } }

        void LoadSaves()
        {
            var cb = F<ComboBox>("Saves");
            cb.Items.Clear();
            var root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Voyage", "Saved", "SaveGames");
            // The game reads the folder of the Steam account that is logged in. Steam touches steam_autocloud.vdf there at
            // every start, so that is the folder to trust; the newest save only decides when no folder has that file.
            // (An old account's folder can hold newer saves than a new player's still empty one.)
            DirectoryInfo best = null; DateTime bestV = DateTime.MinValue, bestT = DateTime.MinValue;
            if (Directory.Exists(root))
                foreach (var d in new DirectoryInfo(root).GetDirectories())
                {
                    if (!Regex.IsMatch(d.Name, "^\\d{17}$")) continue;
                    var vdf = new FileInfo(Path.Combine(d.FullName, "steam_autocloud.vdf"));
                    var v = vdf.Exists ? vdf.LastWriteTime : DateTime.MinValue;
                    var fs = d.GetFiles("*.sav");
                    var t = fs.Length > 0 ? fs.Max(f => f.LastWriteTime) : DateTime.MinValue;
                    if (best == null || v > bestV || (v == bestV && t > bestT)) { best = d; bestV = v; bestT = t; }
                }
            if (best == null) { cb.Items.Add(new SaveItem { Slot = "N", Label = "No saves yet: start the game once" }); cb.SelectedIndex = 0; return; }
            userDir = best.Name;
            foreach (var f in best.GetFiles("*.sav").Where(f => Regex.IsMatch(f.Name, "^\\d{17}_\\d\\.sav$")).OrderByDescending(f => f.LastWriteTime))
            {
                var slot = Path.GetFileNameWithoutExtension(f.Name).Split('_')[1];
                cb.Items.Add(new SaveItem { Slot = slot, Label = string.Format("Slot {0}   ·   {1:dd MMM, HH:mm}   ·   {2:0.0} MB", slot, f.LastWriteTime, f.Length / 1048576.0) });
            }
            cb.Items.Add(new SaveItem { Slot = "N", Label = "Don't send a save (we both have it already)" });
            cb.SelectedIndex = 0;
        }

        // ---------------------------------------------------------------- settings
        Dictionary<string, string> ReadSettings(string file)
        {
            var d = new Dictionary<string, string>();
            var p = Path.Combine(dir, file);
            if (File.Exists(p))
                foreach (var l in File.ReadAllLines(p, Encoding.UTF8))
                {
                    var i = l.IndexOf('=');
                    if (i > 0) d[l.Substring(0, i)] = l.Substring(i + 1);
                }
            return d;
        }

        void SaveSettings()
        {
            try
            {
                File.WriteAllLines(Path.Combine(dir, "coop_launcher.txt"), new[] {
                    "password=" + F<TextBox>("Password").Text,
                    "autostart=" + (F<CheckBox>("AutoStart").IsChecked == true ? "1" : "0"),
                    "lastjoin=" + F<TextBox>("JoinAddress").Text }, Encoding.UTF8);
            }
            catch (IOException) { }
        }

        // ---------------------------------------------------------------- UI
        void BindUi()
        {
            var bridgeCfg = ReadSettings("coop_settings.txt");
            var cfg = ReadSettings("coop_launcher.txt");
            F<TextBox>("Name").Text = bridgeCfg.ContainsKey("name") ? bridgeCfg["name"] : Environment.UserName;
            F<TextBox>("Password").Text = cfg.ContainsKey("password") ? cfg["password"] : RandomCode();
            F<CheckBox>("AutoStart").IsChecked = !cfg.ContainsKey("autostart") || cfg["autostart"] == "1";
            if (cfg.ContainsKey("lastjoin")) F<TextBox>("JoinAddress").Text = cfg["lastjoin"];
            F<Button>("HostBtn").Click += (s, e) => Host();
            F<Button>("JoinBtn").Click += (s, e) => JoinTyped();
            F<Button>("StopBtn").Click += (s, e) => { StopBridge(); SetState("Stopped. Host or join again whenever you want.", false); };
            F<Button>("PlayBtn").Click += (s, e) => StartGame();
            F<Button>("CopyCode").Click += (s, e) => { try { Clipboard.SetText(F<TextBlock>("InviteCode").Text); F<Button>("CopyCode").Content = "Copied"; } catch (Exception) { } };
            F<Button>("RefreshSaves").Click += (s, e) => LoadSaves();
            F<Hyperlink>("LogsLink").Click += (s, e) => SaveLogs();
            F<Hyperlink>("BugLink").Click += (s, e) => Open("https://github.com/" + Repo + "/issues/new?template=bug_report.yml");
            F<Hyperlink>("SiteLink").Click += (s, e) => Open(Site);
            F<Hyperlink>("FolderLink").Click += (s, e) => Open(dir);
            F<TextBox>("JoinAddress").KeyDown += (s, e) => { if (e.Key == Key.Enter) JoinTyped(); };
            F<TextBlock>("InviteCode").Text = InviteCode();
            F<TextBlock>("Addresses").Text = string.Join("   ", LocalAddresses().Select(a => a.Item1.ToString()));
            SetState("Choose: host a game, or join a friend.", false);
        }

        static string RandomCode()
        {
            const string abc = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
            var b = new byte[6]; using (var r = RandomNumberGenerator.Create()) r.GetBytes(b);
            return new string(b.Select(x => abc[x % abc.Length]).ToArray());
        }

        static void Open(string target) { try { Process.Start(new ProcessStartInfo(target) { UseShellExecute = true }); } catch (Exception) { } }

        void Banner(string text, string button, Action act)
        {
            F<Border>("BannerBox").Visibility = Visibility.Visible;
            F<TextBlock>("BannerText").Text = text;
            var b = F<Button>("BannerBtn");
            if (button == null) { b.Visibility = Visibility.Collapsed; return; }
            b.Visibility = Visibility.Visible; b.Content = button;
            b.Click += (s, e) => act();
        }

        void SetState(string text, bool good)
        {
            F<TextBlock>("StateText").Text = text;
            F<Ellipse>("StateDot").Fill = new SolidColorBrush(good ? Color.FromRgb(0x5c, 0xd6, 0x7a) : role != "" ? Color.FromRgb(0xff, 0x9d, 0x1e) : Color.FromRgb(0x6b, 0x6f, 0x76));
            bool busy = role != "";
            F<Button>("HostBtn").IsEnabled = !busy; F<Button>("JoinBtn").IsEnabled = !busy;
            F<Button>("StopBtn").Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
            F<Button>("PlayBtn").IsEnabled = online || role == "";
        }

        void Log(string line)
        {
            var box = F<TextBox>("LogBox");
            box.AppendText(line + "\n");
            if (box.LineCount > 400) box.Text = string.Join("\n", box.Text.Split('\n').Skip(200));
            box.ScrollToEnd();
        }

        // ---------------------------------------------------------------- bridge
        string CleanName() { var n = Regex.Replace(F<TextBox>("Name").Text, "[^\\p{L}\\p{N} _.\\-]", "").Trim(); return n == "" ? "Player" : (n.Length > 20 ? n.Substring(0, 20) : n); }

        bool ReadyToPlay()
        {
            if (F<TextBox>("Password").Text.Trim().Length < 3) { MessageBox.Show(win, "Choose a password of at least 3 characters. Your friend uses the same one.", "Not the Last Caretaker"); return false; }
            if (Process.GetProcessesByName(Path.GetFileNameWithoutExtension(GameExe)).Length > 0)
            {
                var r = MessageBox.Show(win, "The game is already open. Close it first, so the save can be sent and loaded.\n\nContinue anyway?", "Not the Last Caretaker", MessageBoxButton.YesNo);
                if (r != MessageBoxResult.Yes) return false;
            }
            return true;
        }

        void Host()
        {
            if (!ReadyToPlay()) return;
            var item = F<ComboBox>("Saves").SelectedItem as SaveItem;
            string slot = item == null ? "N" : item.Slot;
            playSlot = slot == "N" ? "" : slot;
            RunBridge("H", null, F<TextBox>("Password").Text.Trim(), slot);
        }

        void JoinTyped()
        {
            var t = F<TextBox>("JoinAddress").Text.Trim();
            string ip; int port;
            if (!ParseAddress(t, out ip, out port)) { MessageBox.Show(win, "Type the host's address (for example 25.12.34.56 or 0.tcp.ngrok.io:12345) or the invite code they gave you.", "Not the Last Caretaker"); return; }
            Join(ip, port, F<TextBox>("Password").Text.Trim());
        }

        void Join(string ip, int port, string password)
        {
            if (!ReadyToPlay()) return;
            playSlot = "";
            RunBridge("C", ip + (port != TcpPort ? ":" + port : ""), password, null);
        }

        void RunBridge(string r, string ip, string password, string slot)
        {
            StopBridge();
            SaveSettings();
            int port = TcpPort;
            if (ip != null && ip.Contains(":")) { port = int.Parse(ip.Split(':')[1]); ip = ip.Split(':')[0]; }
            var args = new StringBuilder("-NoProfile -ExecutionPolicy Bypass -File \"" + Path.Combine(dir, "CoopBridge.ps1") + "\" -Role " + r);
            args.Append(" -Name \"" + CleanName() + "\" -Strict -Port " + port);
            if (r == "H") args.Append(" -Save " + slot); else args.Append(" -Ip " + ip + " -Receive y");
            var psi = new ProcessStartInfo("powershell.exe", args.ToString())
            {
                UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = dir,
                RedirectStandardOutput = true, RedirectStandardError = true
            };
            psi.EnvironmentVariables["COOP_PASSWORD"] = password;
            role = r; online = false; startedGame = false; peerName = "";
            F<TextBox>("LogBox").Clear();
            bridge = new Process { StartInfo = psi, EnableRaisingEvents = true };
            bridge.OutputDataReceived += (s, e) => { if (e.Data != null) win.Dispatcher.BeginInvoke(new Action(() => OnBridgeLine(e.Data))); };
            bridge.ErrorDataReceived += (s, e) => { if (!string.IsNullOrWhiteSpace(e.Data)) win.Dispatcher.BeginInvoke(new Action(() => Log("! " + e.Data))); };
            var me = bridge;
            bridge.Exited += (s, e) => win.Dispatcher.BeginInvoke(new Action(() => { if (bridge == me) { bridge = null; role = ""; online = false; SetState("The connection window closed. Look at the log below.", false); } }));
            bridge.Start();
            Job.Add(bridge);
            bridge.BeginOutputReadLine(); bridge.BeginErrorReadLine();
            SetState(r == "H" ? "Waiting for your friend..." : "Connecting to " + ip + "...", false);
        }

        void OnBridgeLine(string l)
        {
            Log(l);
            Match m;
            if (l.StartsWith("[ONLINE]"))
            {
                online = true;
                m = Regex.Match(l, "connected to (.*) \\(");
                peerName = m.Success ? m.Groups[1].Value : "your friend";
                SetState("Online with " + peerName + ".", true);
                if (F<CheckBox>("AutoStart").IsChecked == true && !startedGame) StartGame();
            }
            else if (l.StartsWith("[OFFLINE]"))
            {
                online = false;
                SetState(role == "H" ? "Waiting for your friend..." : "Connection lost: trying again...", false);
            }
            else if ((m = Regex.Match(l, "load SLOT (\\d)")).Success) playSlot = m.Groups[1].Value;
            else if (l.Contains("DIFFERENT MOD VERSIONS")) Fatal("Different mod versions: both players need the same one. Update with the button at the top.");
            else if (l.Contains("DIFFERENT GAME VERSIONS")) Fatal("Different game versions: update the game on both PCs.");
            else if (l.Contains("Wrong password")) Fatal("Wrong password: use the same one on both PCs.");
            else if (l.Contains("same role")) Fatal("You both chose the same thing: one hosts, the other joins.");
        }

        // the guest stops trying again; the host keeps waiting, another friend may come
        void Fatal(string text)
        {
            if (role == "C") StopBridge();
            SetState(text, false);
        }

        void StopBridge()
        {
            var b = bridge; bridge = null; role = ""; online = false;
            if (b != null) { try { if (!b.HasExited) b.Kill(); b.WaitForExit(3000); } catch (Exception) { } }
            // tell the mod the session is over
            try
            {
                var p = Path.Combine(dir, "coop_session.txt");
                if (File.Exists(p))
                {
                    var lines = File.ReadAllLines(p);
                    if (lines.Length > 0 && lines[0].EndsWith(" 1")) { lines[0] = lines[0].Substring(0, lines[0].Length - 1) + "0"; File.WriteAllLines(p, lines); }
                }
            }
            catch (IOException) { }
        }

        // ---------------------------------------------------------------- game
        void StartGame()
        {
            if (Process.GetProcessesByName(Path.GetFileNameWithoutExtension(GameExe)).Length > 0) { Log("The game is already open."); startedGame = true; return; }
            startedGame = true;
            try
            {
                if (playSlot != "" && userDir != "")
                {
                    var unix = (long)(DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalSeconds;
                    File.WriteAllText(Path.Combine(dir, "coop_autoload.txt"), "slot=" + userDir + "/" + userDir + "_" + playSlot + "\ntime=" + unix + "\n");
                    Log("The game will load slot " + playSlot + " by itself.");
                }
                Process.Start(new ProcessStartInfo(Path.Combine(dir, GameExe)) { WorkingDirectory = dir, UseShellExecute = true });
                Log("Game started.");
            }
            catch (Exception ex) { Log("! Could not start the game: " + ex.Message); }
        }

        // ---------------------------------------------------------------- friends on the network
        static List<Tuple<IPAddress, IPAddress>> LocalAddresses()
        {
            var r = new List<Tuple<IPAddress, IPAddress>>();
            foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (ni.OperationalStatus != OperationalStatus.Up || ni.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                foreach (var a in ni.GetIPProperties().UnicastAddresses)
                {
                    if (a.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                    var s = a.Address.ToString();
                    if (s.StartsWith("169.254.") || s.StartsWith("127.")) continue;
                    var mask = a.IPv4Mask ?? IPAddress.Parse("255.255.255.0");
                    var ip = a.Address.GetAddressBytes(); var mk = mask.GetAddressBytes(); var bc = new byte[4];
                    for (int i = 0; i < 4; i++) bc[i] = (byte)(ip[i] | ~mk[i]);
                    r.Add(Tuple.Create(a.Address, new IPAddress(bc)));
                }
            }
            return r;
        }

        // VPN addresses first: those are the ones a friend outside the house can reach
        string InviteCode()
        {
            var all = LocalAddresses().Select(a => a.Item1.ToString()).ToList();
            var pick = all.FirstOrDefault(a => a.StartsWith("25.") || a.StartsWith("26.") || a.StartsWith("100.")) ?? all.FirstOrDefault();
            if (pick == null) return "no network";
            var b = IPAddress.Parse(pick).GetAddressBytes();
            return "NTLC-" + string.Concat(b.Select(x => x.ToString("X2")));
        }

        public static bool ParseAddress(string t, out string ip, out int port)
        {
            ip = null; port = TcpPort;
            t = t.Trim();
            var m = Regex.Match(t, "^NTLC-([0-9A-Fa-f]{8})$");
            if (m.Success)
            {
                var h = m.Groups[1].Value;
                ip = string.Join(".", Enumerable.Range(0, 4).Select(i => Convert.ToInt32(h.Substring(i * 2, 2), 16).ToString()));
                return true;
            }
            if (t.StartsWith("NTLC-", StringComparison.OrdinalIgnoreCase)) return false; // a mistyped invite code, not a host name
            // a pasted tunnel address, for example tcp://0.tcp.ngrok.io:12345
            t = Regex.Replace(t, "^[A-Za-z][A-Za-z0-9+.\\-]*://", "").TrimEnd('/');
            // numbers (10.0.0.5) or a host name (0.tcp.ngrok.io, my-pc), with an optional :port. Only letters, digits, dots and
            // dashes get through, and never a leading dash: the result goes on the bridge's command line
            const string label = "[A-Za-z0-9](?:[A-Za-z0-9\\-]{0,61}[A-Za-z0-9])?";
            m = Regex.Match(t, "^(" + label + "(?:\\." + label + ")*)(?::(\\d{1,5}))?$");
            if (!m.Success) return false;
            var host = m.Groups[1].Value;
            if (host.Length > 253) return false;
            if (m.Groups[2].Success) { port = int.Parse(m.Groups[2].Value); if (port < 1 || port > 65535) { port = TcpPort; return false; } }
            if (Regex.IsMatch(host, "^[0-9.]+$"))
            {
                // all numbers: it must be a full, valid IPv4 address
                IPAddress a;
                if (!Regex.IsMatch(host, "^\\d{1,3}(?:\\.\\d{1,3}){3}$") || !IPAddress.TryParse(host, out a)) { port = TcpPort; return false; }
                ip = a.ToString();
                return true;
            }
            ip = host.ToLowerInvariant();
            return true;
        }

        void StartDiscovery()
        {
            try
            {
                udp = new UdpClient();
                udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                udp.Client.Bind(new IPEndPoint(IPAddress.Any, UdpPort));
                udp.EnableBroadcast = true;
                var th = new Thread(Listen) { IsBackground = true };
                th.Start();
            }
            catch (SocketException ex) { Log("Friends on the network are not available: " + ex.Message); }
        }

        string MyState() { return role == "" ? "I" : online ? "O" : role; }

        void Announce()
        {
            if (udp == null) return;
            var msg = string.Join("\t", "NTLC1", "HELLO", nonce, B64(CleanName()), MyState(), modVersion, gameBuild, TcpPort.ToString());
            var data = Encoding.UTF8.GetBytes(msg);
            var targets = LocalAddresses().Select(a => a.Item2).Concat(new[] { IPAddress.Broadcast }).Distinct();
            foreach (var t in targets) { try { udp.Send(data, data.Length, new IPEndPoint(t, UdpPort)); } catch (Exception) { } }
        }

        static string B64(string s) { return Convert.ToBase64String(Encoding.UTF8.GetBytes(s)); }
        static string UnB64(string s) { try { return Encoding.UTF8.GetString(Convert.FromBase64String(s)); } catch (FormatException) { return "?"; } }

        void Listen()
        {
            var any = new IPEndPoint(IPAddress.Any, 0);
            while (true)
            {
                byte[] d;
                try { d = udp.Receive(ref any); } catch (Exception) { return; }
                if (d.Length > 600) continue;
                var f = Encoding.UTF8.GetString(d).Split('\t');
                if (f.Length < 3 || f[0] != "NTLC1" || f[2] == nonce) continue;
                var from = any.Address.ToString();
                if (f[1] == "HELLO" && f.Length >= 8)
                {
                    var p = new Peer { Nonce = f[2], Name = UnB64(f[3]), State = f[4], Mod = f[5], Game = f[6], Ip = from, Seen = DateTime.UtcNow };
                    int.TryParse(f[7], out p.Port);
                    lock (peerLock) peers[p.Nonce] = p;
                }
                else if (f[1] == "INVITE" && f.Length >= 7 && f[6] == nonce)
                {
                    string name = UnB64(f[3]), pass = UnB64(f[5]); int port; int.TryParse(f[4], out port);
                    win.Dispatcher.BeginInvoke(new Action(() => OnInvite(from, name, port, pass)));
                }
            }
        }

        bool asking;
        void OnInvite(string ip, string name, int port, string pass)
        {
            if (role != "" || asking) return;
            asking = true;
            Log("Invite from " + name + " (" + ip + ").");
            win.Activate();
            var r = MessageBox.Show(win, name + " invites you to play together. Join now?", "Not the Last Caretaker", MessageBoxButton.YesNo);
            asking = false;
            if (r != MessageBoxResult.Yes || role != "") return;
            F<TextBox>("Password").Text = pass;
            F<TextBox>("JoinAddress").Text = ip;
            Join(ip, port <= 0 ? TcpPort : port, pass);
        }

        void Invite(Peer p)
        {
            // addressed to that launcher only, sent to it and to the whole network (two launchers on one PC share the port)
            var msg = string.Join("\t", "NTLC1", "INVITE", nonce, B64(CleanName()), TcpPort.ToString(), B64(F<TextBox>("Password").Text.Trim()), p.Nonce);
            var data = Encoding.UTF8.GetBytes(msg);
            var targets = new[] { IPAddress.Parse(p.Ip) }.Concat(LocalAddresses().Select(a => a.Item2)).Concat(new[] { IPAddress.Broadcast }).Distinct();
            int sent = 0;
            foreach (var t in targets) { try { udp.Send(data, data.Length, new IPEndPoint(t, UdpPort)); sent++; } catch (Exception) { } }
            Log(sent > 0 ? "Invite sent to " + p.Name + "." : "! Invite not sent.");
        }

        string Problem(Peer p)
        {
            if (p.Mod != modVersion) return "different mod version";
            if (p.Game != gameBuild && p.Game != "0" && gameBuild != "0") return "different game version (" + GameName(p.Game) + ")";
            return null;
        }

        void RefreshPeers()
        {
            List<Peer> list;
            lock (peerLock)
            {
                foreach (var k in peers.Where(x => (DateTime.UtcNow - x.Value.Seen).TotalSeconds > 7).Select(x => x.Key).ToList()) peers.Remove(k);
                list = peers.Values.OrderBy(p => p.Name).ToList();
            }
            var panel = F<StackPanel>("PeerList");
            panel.Children.Clear();
            F<TextBlock>("NoPeers").Visibility = list.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            foreach (var p in list)
            {
                var problem = Problem(p);
                string what = p.State == "H" ? "hosting a game" : p.State == "C" ? "joining someone" : p.State == "O" ? "playing" : "in the launcher";
                var row = new Grid { Margin = new Thickness(0, 0, 0, 8) };
                row.ColumnDefinitions.Add(new ColumnDefinition());
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                var texts = new StackPanel();
                texts.Children.Add(new TextBlock { Text = p.Name, FontSize = 16, FontWeight = FontWeights.SemiBold, Foreground = (Brush)win.FindResource("Ink") });
                texts.Children.Add(new TextBlock
                {
                    Text = p.Ip + "   ·   " + what + (problem != null ? "   ·   " + problem : ""),
                    Foreground = (Brush)win.FindResource(problem != null ? "Warn" : "Muted"), FontSize = 13, Margin = new Thickness(0, 2, 0, 0)
                });
                row.Children.Add(texts);
                Button b = null;
                if (p.State == "H" && role == "") { b = new Button { Content = "Join" }; var pp = p; b.Click += (s, e) => TryJoinPeer(pp); }
                else if (role == "H" && !online && p.State == "I") { b = new Button { Content = "Invite" }; var pp = p; b.Click += (s, e) => Invite(pp); }
                if (b != null)
                {
                    b.Style = (Style)win.FindResource("Small");
                    b.IsEnabled = problem == null;
                    if (problem != null) b.ToolTip = "Both players need the same mod and game version";
                    Grid.SetColumn(b, 1);
                    row.Children.Add(b);
                }
                var card = new Border { Style = (Style)win.FindResource("Row"), Child = row };
                panel.Children.Add(card);
            }
        }

        void TryJoinPeer(Peer p)
        {
            var problem = Problem(p);
            if (problem != null) { MessageBox.Show(win, "You can't join " + p.Name + ": " + problem + ". Both players need the same versions.", "Not the Last Caretaker"); return; }
            F<TextBox>("JoinAddress").Text = p.Ip;
            Join(p.Ip, p.Port <= 0 ? TcpPort : p.Port, F<TextBox>("Password").Text.Trim());
        }

        // ---------------------------------------------------------------- logs for a bug report
        void SaveLogs()
        {
            try
            {
                var info = string.Format("Mod {0} ({1})\r\nGame {2}\r\nLauncher {3}\r\nWindows {4}\r\n", modTag, modVersion, GameName(gameBuild), LauncherVersion, Environment.OSVersion.VersionString);
                var zip = CollectLogs(dir, info + "\r\n--- launcher\r\n" + F<TextBox>("LogBox").Text, Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory));
                Process.Start("explorer.exe", "/select,\"" + zip + "\"");
                MessageBox.Show(win, "The logs are on your desktop:\n" + Path.GetFileName(zip) + "\n\nAttach this zip to your bug report, with a description and a screenshot if you can. Copy the logs before you start the game again: every start erases the old ones.", "Not the Last Caretaker");
            }
            catch (Exception ex) { MessageBox.Show(win, "Could not collect the logs: " + ex.Message, "Not the Last Caretaker"); }
        }

        // the game log, the messages of the last session and the launcher's own log; never the settings (they hold the password)
        public static string CollectLogs(string gameDir, string launcherLog, string outDir)
        {
            var zip = Path.Combine(outDir, "NotTheLastCaretaker_logs_" + DateTime.Now.ToString("yyyyMMdd_HHmmss") + ".zip");
            var ip = new Regex("\\b\\d{1,3}\\.\\d{1,3}\\.\\d{1,3}\\.\\d{1,3}\\b");
            using (var z = ZipFile.Open(zip, ZipArchiveMode.Create))
            {
                Action<string, string> add = (name, text) =>
                {
                    var e = z.CreateEntry(name);
                    using (var w = new StreamWriter(e.Open(), new UTF8Encoding(false))) w.Write(text);
                };
                Func<string, string> read = f =>
                {
                    using (var st = new FileStream(f, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                    using (var rd = new StreamReader(st)) return rd.ReadToEnd();
                };
                add("launcher.txt", ip.Replace(launcherLog ?? "", "x.x.x.x"));
                var ue = Path.Combine(gameDir, "ue4ss", "UE4SS.log");
                if (File.Exists(ue)) add("UE4SS.log", ip.Replace(read(ue), "x.x.x.x"));
                foreach (var kind in new[] { "in", "out" })
                {
                    var f = new DirectoryInfo(gameDir).GetFiles("coop_" + kind + "_*.log").OrderByDescending(x => x.LastWriteTime).FirstOrDefault();
                    if (f != null) add("coop_" + kind + ".log", read(f.FullName));
                }
            }
            return zip;
        }

        // ---------------------------------------------------------------- updates
        public static int[] VersionParts(string tag)
        {
            var m = Regex.Matches(tag ?? "", "\\d+");
            return m.Cast<Match>().Take(3).Select(x => int.Parse(x.Value)).Concat(new[] { 0, 0, 0 }).Take(3).ToArray();
        }

        public static bool Newer(string remote, string local)
        {
            if (string.IsNullOrEmpty(local)) return !string.IsNullOrEmpty(remote);
            var a = VersionParts(remote); var b = VersionParts(local);
            for (int i = 0; i < 3; i++) if (a[i] != b[i]) return a[i] > b[i];
            return false;
        }

        async void CheckUpdate()
        {
            try
            {
                string json = await Task.Run(() =>
                {
                    using (var w = new WebClient())
                    {
                        w.Headers[HttpRequestHeader.UserAgent] = "NotTheLastCaretaker-Launcher";
                        w.Headers[HttpRequestHeader.Accept] = "application/vnd.github+json";
                        return w.DownloadString("https://api.github.com/repos/" + Repo + "/releases/latest");
                    }
                });
                remoteTag = Regex.Match(json, "\"tag_name\"\\s*:\\s*\"([^\"]+)\"").Groups[1].Value;
                remoteZip = Regex.Match(json, "\"browser_download_url\"\\s*:\\s*\"(https://github\\.com/[^\"]+/NotTheLastCaretaker\\.zip)\"").Groups[1].Value;
                if (remoteTag != "" && remoteZip != "" && Newer(remoteTag, modTag))
                    Banner("Version " + remoteTag + " of the mod is out" + (modTag != "" ? " (you have " + modTag + ")" : "") + ". Your friend needs the same version.", "Update now", () => Update());
            }
            catch (Exception ex) { Log("Update check skipped: " + ex.Message); }
        }

        static readonly string[] Allowed = { "ue4ss/Mods/LastCaretakerCoop/", "CoopBridge.ps1", "Play Coop.bat", "README.txt", "LEGGIMI.txt", "Launcher/NotTheLastCaretaker.exe", "NotTheLastCaretaker.version" };

        async void Update()
        {
            if (role != "") { MessageBox.Show(win, "Stop the session first.", "Not the Last Caretaker"); return; }
            if (Process.GetProcessesByName(Path.GetFileNameWithoutExtension(GameExe)).Length > 0) { MessageBox.Show(win, "Close the game first.", "Not the Last Caretaker"); return; }
            F<Button>("BannerBtn").IsEnabled = false;
            F<TextBlock>("BannerText").Text = "Downloading " + remoteTag + "...";
            try
            {
                var tmp = Path.Combine(Path.GetTempPath(), "NotTheLastCaretaker_update.zip");
                await Task.Run(() =>
                {
                    using (var w = new WebClient())
                    {
                        w.Headers[HttpRequestHeader.UserAgent] = "NotTheLastCaretaker-Launcher";
                        w.DownloadFile(remoteZip, tmp);
                    }
                });
                using (var z = ZipFile.OpenRead(tmp))
                {
                    foreach (var e in z.Entries)
                    {
                        var n = e.FullName.Replace('\\', '/');
                        if (n.Contains("..") || n.Contains(":") || n.StartsWith("/") || !Allowed.Any(a => a.EndsWith("/") ? n.StartsWith(a) : n == a))
                            throw new IOException("unexpected file in the update: " + n);
                    }
                    var next = Path.Combine(dir, "Launcher", "NotTheLastCaretaker.exe");
                    if (string.Equals(next, self, StringComparison.OrdinalIgnoreCase) && z.Entries.Any(e => e.FullName == "Launcher/NotTheLastCaretaker.exe"))
                    {
                        File.Delete(self + ".old");
                        File.Move(self, self + ".old"); // a running program can be renamed, not overwritten
                    }
                    foreach (var e in z.Entries)
                    {
                        if (e.FullName.EndsWith("/")) continue;
                        var to = Path.Combine(dir, e.FullName.Replace('/', '\\'));
                        Directory.CreateDirectory(Path.GetDirectoryName(to));
                        e.ExtractToFile(to, true);
                    }
                }
                File.Delete(tmp);
                MessageBox.Show(win, "Updated to " + remoteTag + ". The launcher restarts now.", "Not the Last Caretaker");
                var start = Path.Combine(dir, "Launcher", "NotTheLastCaretaker.exe");
                Process.Start(File.Exists(start) ? start : self);
                Shutdown();
            }
            catch (Exception ex)
            {
                F<TextBlock>("BannerText").Text = "Update failed: " + ex.Message;
                F<Button>("BannerBtn").IsEnabled = true;
            }
        }
    }
}
