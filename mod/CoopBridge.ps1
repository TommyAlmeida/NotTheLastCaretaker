# The Last Caretaker Co-op - TCP bridge. Usage: -Role H (host)  or  -Role C -Ip <host address>
# Optional: -Name <nick>  -Save <slot|none> (host)  -Receive <y|n> (guest)  -Strict (refuse a different game version)
# The launcher passes the password in the COOP_PASSWORD environment variable.
param([ValidateSet('H','C')][string]$Role, [string]$Ip, [int]$Port = 27015, [string]$Password, [string]$Dir = $PSScriptRoot,
  [string]$Name, [string]$Save, [string]$Receive, [switch]$Strict, [string]$SaveRoot = (Join-Path $env:LOCALAPPDATA 'Voyage\Saved\SaveGames'))
$Dir = (Resolve-Path $Dir).Path
if (-not $Role) { $Role = if ((Read-Host '[H]ost or [J]oin?') -match '^[hH]') { 'H' } else { 'C' } }
if ($Role -eq 'C' -and -not $Ip) { $Ip = Read-Host "Host address (IP or name, with :port if it is not $Port)" }
# an address typed with its port, for example 0.tcp.ngrok.io:12345 or tcp://0.tcp.ngrok.io:12345
if ($Ip -and $Ip.Trim() -match '^(?:[A-Za-z][A-Za-z0-9+.\-]*://)?([^:/\s]+)(?::(\d{1,5}))?/?$') { $Ip = $Matches[1]; if ($Matches[2]) { $Port = [int]$Matches[2] } }
if (-not $Password -and $env:COOP_PASSWORD) { $Password = $env:COOP_PASSWORD }
if (-not $Password) { $Password = Read-Host "Password (the same for both players)" }

# settings remembered between sessions
$cfgFile = Join-Path $Dir 'coop_settings.txt'
$cfg = @{}
if (Test-Path $cfgFile) { Get-Content $cfgFile -Encoding UTF8 | ForEach-Object { $k, $v = $_ -split '=', 2; if ($v) { $cfg[$k] = $v } } }
if (-not $Name) {
  $def = if ($cfg.name) { $cfg.name } elseif ($Role -eq 'H') { 'Player 1' } else { 'Player 2' }
  $Name = Read-Host "Your name in game [$def]"
  if (-not $Name) { $Name = $def }
}
$Name = ($Name -replace '[^\p{L}\p{N} _.\-]', '').Trim(); if ($Name.Length -gt 20) { $Name = $Name.Substring(0, 20) }
if (-not $Name) { $Name = 'Player' }
$cfg.name = $Name
$cfg.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" } | Set-Content $cfgFile -Encoding UTF8

# the fingerprints of the mod and of the game must match on both PCs
function Get-ModVersion {
  foreach ($m in 'LastCaretakerCoop', 'MultiplayerSync') {
    foreach ($b in 'ue4ss\Mods', 'Mods') {
      $p = Join-Path $Dir "$b\$m\Scripts"
      if (Test-Path $p) {
        $t = Get-ChildItem $p -Filter *.lua | Sort-Object Name | ForEach-Object { $_.Name + ([IO.File]::ReadAllText($_.FullName) -replace "`r", '') }
        $h = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes(($t -join "`n")))
        return [BitConverter]::ToString($h, 0, 4).Replace('-', '')
      }
    }
  }
  'none'
}
$modVersion = Get-ModVersion
$exe = Join-Path $Dir 'VoyageSteam-Win64-Shipping.exe'
$gameVersion = if (Test-Path $exe) { [string](Get-Item $exe).Length } else { '0' }

# saves
# The game reads the folder of the Steam account that is logged in. Steam touches steam_autocloud.vdf there at every
# start, so that folder wins; the newest save only decides when no folder has that file.
$userDir = Get-ChildItem $SaveRoot -Directory -ErrorAction SilentlyContinue | Where-Object Name -match '^\d{17}$' |
  Sort-Object -Descending -Property `
    { $v = Join-Path $_.FullName 'steam_autocloud.vdf'; if (Test-Path $v) { (Get-Item $v).LastWriteTime } else { [datetime]::MinValue } },
    { $m = (Get-ChildItem $_.FullName -Filter *.sav | Measure-Object LastWriteTime -Maximum).Maximum; if ($m) { $m } else { [datetime]::MinValue } } |
  Select-Object -First 1
$sendPath = ''; $saveDir = ''
if ($userDir) { $saveDir = $userDir.FullName }
if ($Role -eq 'H') {
  Write-Host "Your IP addresses (give your friend the right one):"
  Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notmatch '^(127|169\.254)\.' } | ForEach-Object { Write-Host ("  {0}  ({1})" -f $_.IPAddress, $_.InterfaceAlias) }
  $list = @(if ($userDir) { Get-ChildItem $saveDir -Filter *.sav | Where-Object Name -match '^\d{17}_\d\.sav$' | Sort-Object LastWriteTime -Descending })
  if ($list.Count) {
    if (-not $Save) {
      Write-Host "Which save do you want to play together? Your friend receives a copy."
      foreach ($f in $list) { Write-Host ("  {0} = slot {0}, saved {1:dd MMM HH:mm}, {2:n1} MB" -f $f.BaseName.Split('_')[1], $f.LastWriteTime, ($f.Length / 1MB)) }
      $def = $list[0].BaseName.Split('_')[1]
      $Save = Read-Host "Slot number, or N to send nothing [$def]"
      if (-not $Save) { $Save = $def }
    }
    $pick = $list | Where-Object { $_.BaseName.Split('_')[1] -eq $Save } | Select-Object -First 1
    if ($pick) { $sendPath = $pick.FullName; Write-Host "Your friend will receive slot $Save. Load slot $Save in the game." }
    elseif ($Save -match "^(?i:n|none)$") { Write-Host "No save will be sent (explicit choice)." }
    else { throw "Selected save not found. Choose an existing slot, or N explicitly." }
  } elseif ($Save -notmatch "^(?i:n|none)$") { throw "No host save found. Start and save a game first, or choose -Save none explicitly." }
} else {
  if (-not $userDir) { Write-Host "[!] No save folder yet: start the game once, then run Play Coop again to receive the host's save." }
  else {
    if (-not $Receive) { $Receive = Read-Host "Receive the host's save? It goes into its own slot, nothing of yours is lost [Y/n]" }
    if ($Receive -match '^[nN]') { $saveDir = '' }
  }
}
Add-Type -TypeDefinition @"
using System; using System.Collections.Generic; using System.Diagnostics; using System.IO; using System.IO.Compression; using System.Net; using System.Net.Sockets; using System.Security.Cryptography; using System.Text; using System.Text.RegularExpressions; using System.Threading;
// Compression-independent transport. Only the game decodes and rewrites saves.
public static class CoopSave {
  public const int Max = 256 * 1024 * 1024;
  static readonly byte[] Magic = { 0xC1, 0x83, 0x2A, 0x9E, 0x22, 0x22, 0x22, 0x22 };
  public static string Hash(byte[] data) {
    using (var h = SHA256.Create()) return BitConverter.ToString(h.ComputeHash(data)).Replace("-", "");
  }
  public static byte[] Read(string path) {
    using (var s = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read)) {
      if (s.Length < 4 || s.Length > Max) throw new IOException("invalid save size");
      var data = new byte[s.Length]; int offset = 0, n;
      while (offset < data.Length && (n = s.Read(data, offset, data.Length - offset)) > 0) offset += n;
      if (offset != data.Length) throw new IOException("save read interrupted");
      Validate(data); return data;
    }
  }
  public static void Validate(byte[] data) {
    if (data == null || data.Length < 4 || data.Length > Max) throw new IOException("invalid save size");
    if (data[0] == 'G' && data[1] == 'V' && data[2] == 'A' && data[3] == 'S') return;
    // Validate framing without making assumptions about the compression codec.
    int pos = 0;
    while (pos < data.Length) {
      if (data.Length - pos < 49) throw new IOException("truncated save header");
      for (int i = 0; i < Magic.Length; i++) if (data[pos + i] != Magic[i]) throw new IOException("unknown save format");
      long c = BitConverter.ToInt64(data, pos + 17), u = BitConverter.ToInt64(data, pos + 25);
      if (c < 1 || c > data.Length - pos - 49 || u < 1 || u > (1 << 20) ||
          BitConverter.ToInt64(data, pos + 33) != c || BitConverter.ToInt64(data, pos + 41) != u)
        throw new IOException("invalid save chunk");
      pos += 49 + (int)c;
    }
  }
  static void DurableWrite(string path, byte[] data) {
    using (var f = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None)) {
      f.Write(data, 0, data.Length); f.Flush(true);
    }
  }
  public static string Store(byte[] data, string hash, string dir, string backups, string memo, string pending) {
    if (!Regex.IsMatch(hash, "^[0-9A-F]{64}$") || Hash(data) != hash) throw new IOException("the received save is damaged");
    Validate(data);
    dir = Path.GetFullPath(dir);
    string id = Path.GetFileName(dir), slot = null;
    if (!Regex.IsMatch(id, "^\\d{17}$")) throw new IOException("invalid local player save folder");
    if (File.Exists(memo)) {
      string previous = File.ReadAllText(memo).Trim();
      var match = Regex.Match(previous, "^" + id + "/" + id + "_(\\d)$");
      if (match.Success) slot = match.Groups[1].Value;
    }
    if (slot == null) for (int i = 0; i < 10 && slot == null; i++)
      if (!File.Exists(Path.Combine(dir, id + "_" + i + ".sav"))) slot = i.ToString();
    if (slot == null) throw new IOException("all 10 save slots are in use: free one and try again");
    string transfer = Guid.NewGuid().ToString("N");
    string source = id + "/coop_incoming_" + transfer, target = id + "/" + id + "_" + slot;
    string stage = Path.Combine(dir, "coop_incoming_" + transfer + ".sav");
    string to = Path.Combine(dir, id + "_" + slot + ".sav"), backup = "";
    if (File.Exists(to)) {
      Directory.CreateDirectory(backups);
      backup = Path.GetFullPath(Path.Combine(backups, transfer + "_slot" + slot + ".sav"));
      File.Copy(to, backup, false);
    }
    DurableWrite(stage, data);
    string tmp = pending + "." + transfer + ".tmp";
    string record = "version=1\nsource=" + source + "\nslot=" + target + "\nroot=" + Path.GetDirectoryName(dir).Replace('\\', '/') +
      "\ntransfer=" + transfer + "\nbackup=" + backup.Replace('\\', '/') + "\n";
    try {
      DurableWrite(tmp, new UTF8Encoding(false).GetBytes(record));
      if (File.Exists(pending)) File.Replace(tmp, pending, pending + ".previous");
      else File.Move(tmp, pending);
      // Separate from the legacy digit-only memo: never claim an existing unrelated slot.
      File.WriteAllText(memo, target, new UTF8Encoding(false));
    } catch { if (File.Exists(tmp)) File.Delete(tmp); throw; }
    return slot;
  }
}

public static class CoopBridge {
  public static string Nick = "", Mod = "", Game = "", SavePath = "", SaveDir = "", GameProcess = "VoyageSteam-Win64-Shipping"; public static bool Strict = false;
  static string dir, sid, role, pass, peer = ""; static long outPos; static readonly Encoding U = new UTF8Encoding(false);
  static void Status(bool on) {
    string p = Path.Combine(dir, "coop_session.txt");
    for (int i = 0; i < 20; i++) { try { File.WriteAllText(p, sid + " " + role + " " + (on ? "1" : "0") + "\n" + peer + "\n", U); return; } catch (IOException) { Thread.Sleep(20); } }
  }
  static string F(string n) { return Path.Combine(dir, "coop_" + n + "_" + sid + ".log"); }
  static FileStream Open(string p, FileAccess a) { return new FileStream(p, FileMode.OpenOrCreate, a, FileShare.ReadWrite); }
  static string Hmac(string m) { using (var h = new HMACSHA256(U.GetBytes(pass))) return BitConverter.ToString(h.ComputeHash(U.GetBytes(m))); }
  static string ReadLine(Stream s) {
    var b = new MemoryStream(); int c;
    while ((c = s.ReadByte()) != 10) { if (c < 0 || b.Length > 400) throw new IOException("handshake interrupted"); b.WriteByte((byte)c); }
    return U.GetString(b.ToArray());
  }
  static void WriteLine(Stream s, string l) { var b = U.GetBytes(l + "\n"); s.Write(b, 0, b.Length); }
  static bool Handshake(Stream s) {
    var r = new byte[16]; using (var g = RandomNumberGenerator.Create()) g.GetBytes(r);
    string mine = BitConverter.ToString(r); WriteLine(s, "COOP3 " + role + " " + mine);
    string[] h = ReadLine(s).Split(' ');
    if (h.Length == 3 && h[0] != "COOP3" && h[0].StartsWith("COOP")) { Console.WriteLine("[!] Your friend has a different version of the mod: install the same one on both PCs"); return false; }
    if (h.Length != 3 || h[0] != "COOP3" || h[1] == role) { Console.WriteLine("[!] Both players chose the same role: one hosts, the other joins"); return false; }
    WriteLine(s, Hmac(role + mine + h[2]));
    string a; try { a = ReadLine(s); } catch (IOException) { a = ""; }
    if (a != Hmac(h[1] + h[2] + mine)) { Console.WriteLine("[!] Wrong password"); return false; }
    return true;
  }
  static bool Hello(Stream s) {
    WriteLine(s, "INFO " + Mod + " " + Game + " " + Convert.ToBase64String(U.GetBytes(Nick)));
    string[] i = ReadLine(s).Split(' '); if (i.Length != 4 || i[0] != "INFO") return false;
    if (i[1] != Mod) { Console.WriteLine("[!] DIFFERENT MOD VERSIONS (you " + Mod + ", your friend " + i[1] + "): install the same version on both PCs"); return false; }
    if (i[2] != Game && i[2] != "0" && Game != "0") {
      if (Strict) { Console.WriteLine("[!] DIFFERENT GAME VERSIONS (you " + Game + ", your friend " + i[2] + "): update the game on both PCs"); return false; }
      Console.WriteLine("[!] Your game versions look different: if something is out of sync, update both games");
    }
    string n = Regex.Replace(U.GetString(Convert.FromBase64String(i[3])), "[^\\p{L}\\p{N} _.\\-]", ""); peer = n.Length > 20 ? n.Substring(0, 20) : n;
    return true;
  }
  static bool Playing() { return Process.GetProcessesByName(GameProcess).Length > 0; }
  static void SendSave(Stream s) {
    if (SavePath == "") {
      WriteLine(s, "NOSAVE");
      if (ReadLine(s) != "SKIP") throw new IOException("save negotiation failed");
      return;
    }
    byte[] data;
    try { data = CoopSave.Read(SavePath); }
    catch (Exception e) {
      WriteLine(s, "SAVEERROR");
      throw new IOException("save not sent: " + e.Message);
    }
    WriteLine(s, "SAVE3 " + data.Length + " " + CoopSave.Hash(data));
    string response = ReadLine(s);
    if (response == "SKIP") { Console.WriteLine("[save] skipped: your friend's game is already open"); return; }
    if (response != "GET") throw new IOException("your friend could not receive the save; game will not start");
    Console.WriteLine("[save] sending " + (data.Length / 1024) + " KB...");
    for (int i = 0; i < data.Length; i += 32768) s.Write(data, i, Math.Min(32768, data.Length - i));
    string ready = ReadLine(s);
    if (!Regex.IsMatch(ready, "^READY [0-9]$")) throw new IOException("your friend could not store the save; game will not start");
    Console.WriteLine("[save] your friend received the save, in slot " + ready.Substring(6));
  }
  static void ReceiveSave(Stream s) {
    string line = ReadLine(s);
    if (line == "NOSAVE") { WriteLine(s, "SKIP"); return; } // host explicitly opted out
    string[] header = line.Split(' '); int len;
    if (header.Length != 3 || header[0] != "SAVE3" || !int.TryParse(header[1], out len) ||
        len < 4 || len > CoopSave.Max || !Regex.IsMatch(header[2], "^[0-9A-F]{64}$")) {
      WriteLine(s, "ERROR"); throw new IOException("host could not provide a valid save; game will not start");
    }
    if (Playing()) {
      WriteLine(s, "SKIP");
      Console.WriteLine("[save] skipped: game already open; reconnecting without importing a save");
      return;
    }
    if (SaveDir == "") {
      WriteLine(s, "ERROR");
      throw new IOException("no local save folder: start the game once first");
    }
    WriteLine(s, "GET"); var data = new byte[len]; int got = 0, n;
    while (got < len) {
      if ((n = s.Read(data, got, Math.Min(65536, len - got))) <= 0) throw new IOException("save transfer interrupted");
      got += n;
    }
    try {
      string slot = CoopSave.Store(data, header[2], SaveDir, Path.Combine(dir, "coop_backups"),
        Path.Combine(dir, "coop_native_slot.txt"), Path.Combine(dir, "coop_import.txt"));
      string id = Path.GetFileName(SaveDir);
      long now = (long)(DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalSeconds;
      File.WriteAllText(Path.Combine(dir, "coop_autoload.txt"), "slot=" + id + "/" + id + "_" + slot + "\ntime=" + now + "\n", new UTF8Encoding(false));
      Console.WriteLine("[save] ready: start the game and load SLOT " + slot);
      WriteLine(s, "READY " + slot);
    } catch (Exception e) {
      WriteLine(s, "ERROR"); throw new IOException("save not stored: " + e.Message);
    }
  }
  static void Session(TcpClient c) {
    c.NoDelay = true; var s = c.GetStream(); s.ReadTimeout = 8000; s.WriteTimeout = 8000;
    if (!Handshake(s) || !Hello(s)) { Thread.Sleep(3000); return; }
    s.ReadTimeout = 30000; s.WriteTimeout = 30000; if (role == "H") SendSave(s); else ReceiveSave(s); s.ReadTimeout = 8000; s.WriteTimeout = 8000;
    outPos = new FileInfo(F("out")).Length; Status(true); Console.WriteLine("[ONLINE] connected to " + peer + " (" + c.Client.RemoteEndPoint + ")");
    bool dead = false;
    var t = new Thread(() => { try {
        using (var f = Open(F("in"), FileAccess.Write)) { f.Seek(0, SeekOrigin.End); var b = new byte[65536]; var line = new MemoryStream(); int n;
          while (!dead && (n = s.Read(b, 0, b.Length)) > 0) {
            for (int i = 0; i < n; i++) {
              if (b[i] != 10) { line.WriteByte(b[i]); if (line.Length > 65536) throw new IOException("line too long"); continue; }
              if (line.Length > 0) { line.WriteByte(10); line.WriteTo(f); } // empty line = heartbeat
              line.SetLength(0);
            }
            f.Flush();
          } }
      } catch (Exception e) { if (!dead) Console.WriteLine("[network] " + e.Message); } dead = true; });
    t.IsBackground = true; t.Start();
    try {
      using (var f = Open(F("out"), FileAccess.Read)) { var b = new byte[65536]; DateTime last = DateTime.UtcNow;
        while (!dead) {
          f.Seek(outPos, SeekOrigin.Begin); int n = f.Read(b, 0, b.Length);
          while (n > 0 && b[n - 1] != 10) n--; // complete lines only
          if (n > 0) { s.Write(b, 0, n); outPos += n; last = DateTime.UtcNow; }
          else { if ((DateTime.UtcNow - last).TotalSeconds > 2) { s.WriteByte(10); last = DateTime.UtcNow; } Thread.Sleep(8); }
        } }
    } catch (Exception e) { Console.WriteLine("[network] " + e.Message); }
    dead = true; c.Close(); t.Join(2000);
  }
  public static void Run(string r, string ip, int port, string p, string d) {
    role = r; pass = p; dir = d; sid = DateTime.UtcNow.Ticks.ToString();
    // one bridge per folder, and the port is opened BEFORE touching the files of a running session
    FileStream lk; try { lk = new FileStream(Path.Combine(dir, "coop_bridge.lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None); }
    catch (IOException) { Console.WriteLine("[!] Play Coop is already running: use that window, or close it and try again."); return; }
    TcpListener l = null; if (role == "H") {
      l = new TcpListener(IPAddress.Any, port);
      try { l.Start(1); } catch (SocketException) { Console.WriteLine("[!] TCP port " + port + " is already in use: close the other Play Coop window and try again."); lk.Close(); return; } }
    foreach (var f in Directory.GetFiles(dir, "coop_*_*.log")) { try { File.Delete(f); } catch (IOException) { } }
    Open(F("out"), FileAccess.Write).Close(); Open(F("in"), FileAccess.Write).Close(); Status(false);
    if (l != null) { Console.WriteLine("Waiting for your friend on TCP port " + port + "..."); }
    while (true) {
      GC.KeepAlive(lk);
      try {
        TcpClient c; if (l != null) c = l.AcceptTcpClient(); else { Console.WriteLine("Connecting to " + ip + "..."); c = new TcpClient(); c.Connect(ip, port); }
        using (c) Session(c);
      } catch (Exception e) { Console.WriteLine("[network] " + e.Message); }
      Status(false); Console.WriteLine("[OFFLINE]"); Thread.Sleep(1500);
    }

  }
}
"@
Write-Host "Wait for [ONLINE], then start the game and load the shared save (never New game). Keep this window open."
[CoopBridge]::Nick = $Name; [CoopBridge]::Mod = $modVersion; [CoopBridge]::Game = $gameVersion; [CoopBridge]::SavePath = $sendPath; [CoopBridge]::SaveDir = $saveDir; [CoopBridge]::Strict = [bool]$Strict
[CoopBridge]::Run($Role, $Ip, $Port, $Password, $Dir)
