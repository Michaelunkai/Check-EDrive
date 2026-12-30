# Scans a drive and repairs what Windows allows on a mounted drive, with live progress in this terminal.
# The scan never locks or dismounts the drive, and changes, moves or deletes no file.
#
# Scan:   boot area check, then every file is read in full from the disk by several threads. A read-only chkdsk runs
#         alongside towards the end, so it adds little time.
# Repair: on exFAT, a damaged backup boot area and the dirty flag. The flag is cleared only after chkdsk is clean
#         and no file was unreadable.
# Windows refuses writes to the file tables, folders and space map of a mounted exFAT drive. If damage is found
# there, the script offers to repair it offline with chkdsk, and checks the drive again after that. This is the only
# step that dismounts the drive, and it only runs after a typed YES or with -Repair.
#
# Other programs keep working: while another program uses the drive, the scan pauses half of the time, in slices of a
# fifth of a second. With nobody else on the drive it runs at full speed. -Fast switches the pauses off.
#
# Nothing waits forever: a read that hangs is given up after 30 seconds and tried again at the end, and if the drive
# itself stops answering for 5 minutes the scan ends with a message. If the scan process fails, for example because
# Windows runs out of memory, the terminal continues the scan by itself, up to 5 times.
#
# The scan runs in a hidden administrator process, so closing or clicking this terminal does not interrupt it.
# Run the script again to see its progress. S stops it, -Resume continues a stopped scan.
# -Quick reads only the start and end of each file, and leaves the dirty flag alone.
# Exit code: 0 no damage left, 1 damage or the dirty flag left, 2 stopped or failed.
[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z]$')][string]$Drive = 'E',
    [switch]$Quick,
    [switch]$Resume,
    [switch]$Fast,
    [switch]$Repair,
    [ValidateRange(2, 64)][int]$Threads = 24,
    [string]$ReportDirectory,
    [switch]$Worker,
    [ValidateSet('', 'f', 'r')][string]$Offline = ''
)
$ErrorActionPreference = 'Stop'
$Drive = $Drive.ToUpper()
if (-not $ReportDirectory) { $ReportDirectory = $PSScriptRoot }
$ReportDirectory = (Resolve-Path -LiteralPath $ReportDirectory).ProviderPath.TrimEnd('\')
if ($ReportDirectory -like "${Drive}:*") { Write-Host "Reports cannot be kept on the drive that is scanned. Use -ReportDirectory with a folder on another drive." -ForegroundColor Red; exit 2 }
$base = Join-Path $ReportDirectory "$Drive-check"
$logFile = "$base.log"; $statusFile = "$base.status"; $positionFile = "$base.position"; $stopFile = "$base.stop"; $lockFile = "$base.lock"; $offerFile = "$base.offer"

function Read-Shared([string]$Path, [long]$From = 0) {
    # Returns the bytes from an offset on, without blocking the process that writes the file.
    try { $file = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete') }
    catch { return , (New-Object byte[] 0) }
    try {
        $size = [Math]::Max([long]0, $file.Length - $From)
        $data = New-Object byte[] $size
        $file.Position = $From; $got = 0
        while ($got -lt $size) { $n = $file.Read($data, $got, $size - $got); if ($n -eq 0) { break }; $got += $n }
        if ($got -lt $size) { [Array]::Resize([ref]$data, $got) }
        return , $data
    }
    finally { $file.Dispose() }
}

#region Terminal: starts the scan and shows it
function Test-Running {
    # The scan holds its lock file open for as long as it runs.
    if (-not (Test-Path -LiteralPath $lockFile)) { return $false }
    try { (New-Object IO.FileStream($lockFile, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]'ReadWrite')).Dispose(); return $false }
    catch {
        $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
        if (($e.HResult -band 0xFFFF) -in 32, 33) { return $true }
        throw
    }
}
function Show-Scan {
    # Goes on at $script:from, so that it can be called again after an error.
    $redirected = [Console]::IsOutputRedirected
    $utf8 = New-Object Text.UTF8Encoding $false
    $begun = [Diagnostics.Stopwatch]::StartNew(); $changed = [Diagnostics.Stopwatch]::StartNew()
    $last = ''; $width = 0; $nextPrint = 0.0; $started = $false; $stopping = $false
    while ($true) {
        # Order matters: look at the lock first, then the status, then the log, so that nothing is missed at the end.
        $running = Test-Running
        $status = $utf8.GetString((Read-Shared $statusFile))
        $data = Read-Shared $logFile $script:from
        $end = [Array]::LastIndexOf($data, [byte]10)
        if ($end -ge 0) {
            if ($width) { Write-Host ("`r" + ' ' * $width + "`r") -NoNewline; $width = 0 }
            foreach ($line in $utf8.GetString($data, 0, $end).TrimStart([char]0xFEFF) -split "`r?`n") {
                $color = switch -Regex -CaseSensitive ($line) {
                    '^\[' { 'Cyan'; break }
                    'UNREADABLE|DAMAGE|FAILED' { 'Red'; break }
                    'STALL|NOTE|STOPPED|NOT FINISHED' { 'Yellow'; break }
                    'FIXED|RESULT' { 'Green'; break }
                    default { 'Gray' }
                }
                Write-Host $line -ForegroundColor $color
            }
            $script:from += $end + 1
        }
        if ($status -match '^FINISHED code=(\d)') { return [int]$Matches[1] }
        if ($running) { $started = $true }
        elseif (($started -or $begun.Elapsed.TotalSeconds -gt 180) -and $width) { Write-Host ''; $width = 0 }
        if ($running) { }
        elseif ($started) { Write-Host 'The scan process ended unexpectedly.' -ForegroundColor Red; return 3 }
        elseif ($begun.Elapsed.TotalSeconds -gt 180) { Write-Host 'The scan process did not start.' -ForegroundColor Red; return 3 }

        if ($status -ne $last) { $last = $status; $changed.Restart() }
        $text = if ($status) { $status } else { '  starting' }
        if ($changed.Elapsed.TotalSeconds -ge 5) { $text += ' | waiting {0:N0}s' -f $changed.Elapsed.TotalSeconds }
        if ($stopping) { $text += ' | stopping' }
        $text = '{0} | {1:hh\:mm\:ss}' -f $text, $clock.Elapsed
        if ($redirected) {
            if ($clock.Elapsed.TotalSeconds -ge $nextPrint) { Write-Host $text; $nextPrint = $clock.Elapsed.TotalSeconds + 15 }
        }
        else {
            $room = 118; try { $room = [Math]::Max(20, [Console]::WindowWidth - 1) } catch { }
            if ($text.Length -gt $room) { $text = $text.Substring(0, $room) }
            Write-Host ("`r" + $text.PadRight([Math]::Min($width, $room))) -NoNewline
            $width = $text.Length
        }
        if (-not [Console]::IsInputRedirected) {
            while ([Console]::KeyAvailable) { if ([Console]::ReadKey($true).Key -eq 'S') { [IO.File]::WriteAllText($stopFile, 'stop'); $stopping = $true } }
        }
        Start-Sleep -Milliseconds 200
    }
}
if (-not $Worker) {
    try { $probe = "$base.probe"; [IO.File]::WriteAllText($probe, ''); Remove-Item -LiteralPath $probe; [void](Test-Running) }
    catch { Write-Host "The report folder cannot be used: $($_.Exception.Message) Use -ReportDirectory with another folder." -ForegroundColor Red; exit 2 }
    if (-not (Test-Running) -and -not (Test-Path -LiteralPath "${Drive}:\")) { Write-Host "Drive ${Drive}: was not found." -ForegroundColor Red; exit 2 }
    $me = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    $elevated = $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $clock = [Diagnostics.Stopwatch]::StartNew(); $from = 0; $repaired = $false
    for ($restart = 0; ; $restart++) {
        if (Test-Running) { if (-not $restart) { Write-Host "A scan of ${Drive}: is already running. Showing its progress. S stops it." -ForegroundColor Yellow } }
        else {
            $continue = -not $Offline -and ($Resume -or $restart) -and (Test-Path -LiteralPath $positionFile) -and (Test-Path -LiteralPath $logFile)
            if ($Resume -and -not $restart -and -not $continue) { Write-Host 'There is no stopped scan to continue. Starting a new one.' -ForegroundColor Yellow }
            Remove-Item -LiteralPath $statusFile, $stopFile, $offerFile -ErrorAction SilentlyContinue
            $from = 0
            if ($continue -or $Offline) { $from = (Get-Item -LiteralPath $logFile).Length }
            elseif (Test-Path -LiteralPath $logFile) { Move-Item -LiteralPath $logFile -Destination "$base.previous.log" -Force }
            if (-not $restart) { Write-Host "Scanning ${Drive}: while it stays in use. S stops the scan. Closing this terminal does not." -ForegroundColor Cyan }
            $start = @{
                FilePath     = 'powershell.exe'
                WindowStyle  = 'Hidden'
                ArgumentList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Worker -Drive $Drive -Threads $Threads -ReportDirectory `"$ReportDirectory`"" +
                    $(if ($Quick) { ' -Quick' }) + $(if ($Fast) { ' -Fast' }) + $(if ($continue) { ' -Resume' }) + $(if ($Offline) { " -Offline $Offline" })
            }
            if (-not $elevated) { $start.Verb = 'RunAs' }
            try { Start-Process @start }
            catch {
                if (-not $continue -and -not $Offline -and (Test-Path -LiteralPath "$base.previous.log")) { Move-Item -LiteralPath "$base.previous.log" -Destination $logFile -Force }
                Write-Host "Administrator rights are needed: $($_.Exception.Message)" -ForegroundColor Red
                exit 2
            }
        }
        $code = $null
        for ($errors = 0; $null -eq $code; $errors++) {
            # The display must not end because of a passing problem, such as Windows running out of memory.
            try { $code = Show-Scan } catch { if ($errors -ge 100) { throw }; Start-Sleep -Seconds 2 }
        }
        $Offline = ''
        if ($code -ne 3) {
            if ($repaired -or -not (Test-Path -LiteralPath $offerFile)) { exit $code }
            $mode, $reason = [IO.File]::ReadAllText($offerFile) -split ' '
            Remove-Item -LiteralPath $offerFile
            $agreed = [bool]$Repair
            if (-not $agreed -and $reason -eq 'damage' -and -not [Console]::IsInputRedirected) {
                Write-Host ''
                Write-Host "The damage can be repaired now, but that takes ${Drive}: offline $(if ($mode -eq 'r') { 'for hours, because bad sectors are searched' } else { 'for some minutes' })." -ForegroundColor Yellow
                Write-Host "Programs that have files open on ${Drive}: are cut off and can lose unsaved data. Damaged files can be shortened or removed by the repair." -ForegroundColor Yellow
                $agreed = (Read-Host "Type YES to repair ${Drive}: now, anything else to leave it") -ceq 'YES'
            }
            if (-not $agreed) { exit $code }
            $Offline = $mode; $repaired = $true
            continue
        }
        if ($restart -ge 5) { Write-Host 'Giving up after 5 restarts. Run again with -Resume to continue.' -ForegroundColor Red; exit 2 }
        Write-Host "Continuing by itself in 5 seconds (restart $($restart + 1) of 5)." -ForegroundColor Yellow
        Start-Sleep -Seconds 5
    }
}
#endregion

#region Scan process
$lock = $null
for ($try = 0; -not $lock -and $try -lt 20; $try++) {
    # A terminal that looks whether a scan is running opens the file for a moment, so one failure means nothing.
    try { $lock = New-Object IO.FileStream($lockFile, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::Read) } catch { Start-Sleep -Milliseconds 100 }
}
if (-not $lock) { exit 2 }   # another scan of this drive is running, and the terminal shows that one
$log = $null; $changed = $false; $reader = $null; $check = $null; $checkFailed = $false
function Say([string]$Text) { $log.WriteLine($Text) }
function Say-Once([string]$Text) { if ($known.Add($Text)) { Say $Text; return $true }; return $false }
function Set-Status([string]$Text) {
    for ($try = 0; $try -lt 5; $try++) { try { [IO.File]::WriteAllText($statusFile, $Text); return } catch { Start-Sleep -Milliseconds 20 } }
}
function Complete-Scan([int]$Code) {
    if ($script:reader) { $script:reader.Stop() }
    if ($script:check -and -not $script:check.Process.HasExited) { try { $script:check.Process.Kill() } catch { } }
    if ($log) { $log.Dispose() }
    for ($try = 0; $try -lt 100; $try++) { try { [IO.File]::WriteAllText($statusFile, "FINISHED code=$Code $(Get-Date -Format s)"); break } catch { Start-Sleep -Milliseconds 50 } }
    $lock.Dispose()
    [Environment]::Exit($Code)
}
function Test-Stop {
    if (Test-Path -LiteralPath $stopFile) {
        Say $(if ($script:changed) { 'STOPPED after the repairs listed above. Run the script again to finish.' } else { "STOPPED. Nothing was repaired. Run again$(if (Test-Path -LiteralPath $positionFile) { ' with -Resume to continue' })." })
        Complete-Scan 2
    }
}
trap {
    if (-not $Worker) { Write-Host "The progress cannot be shown: $_" -ForegroundColor Red; exit 2 }
    if ($log) { Say "SCAN FAILED: $_ (line $($_.InvocationInfo.ScriptLineNumber))" } else { try { [IO.File]::AppendAllText($logFile, "SCAN FAILED: $_`r`n") } catch { } }
    if ($log -and $changed) { Say '  NOTE: a repair was started and not confirmed. Run the script again.' }
    Complete-Scan $(if ("$_" -like '*disconnected*') { 2 } else { 3 })   # 3: the terminal continues the scan by itself
}

$resumeAt = ''; $denied = 0; $unreadable = 0; $stalls = 0
$again = New-Object 'Collections.Generic.List[string]'
$known = New-Object 'Collections.Generic.HashSet[string]'
if ($Resume -and (Test-Path -LiteralPath $positionFile)) {
    $saved = [IO.File]::ReadAllText($positionFile) -split "`n"   # mode, then the first file that was not finished
    $Quick = $saved[0] -eq 'quick'; $resumeAt = $saved[1]
    # What the stopped scan could not read is in its log.
    foreach ($line in [IO.File]::ReadAllLines($logFile)) {
        if ($line -clike '  NOTE: the file where the scan was stopped is gone*') { $known.Clear() }
        elseif ($line -clike '  STALL [0-9]*') { $stalls++ }
        elseif ($line -cmatch '^  (UNREADABLE|LATER|NOTE: access denied)') { [void]$known.Add($line) }
    }
    $unreadable = @($known -clike '  UNREADABLE*').Count
    $denied = @($known -clike '  NOTE: access denied*').Count
    foreach ($line in ($known -clike '  LATER *')) { $again.Add($line.Substring(8)) }
}
else { Remove-Item -LiteralPath $positionFile -ErrorAction SilentlyContinue }
$log = New-Object IO.StreamWriter((New-Object IO.FileStream($logFile, $(if ($resumeAt -or $Offline) { [IO.FileMode]::Append } else { [IO.FileMode]::Create }), [IO.FileAccess]::Write, [IO.FileShare]'ReadWrite, Delete')), (New-Object Text.UTF8Encoding $false))
$log.AutoFlush = $true
if ($resumeAt -and $log.BaseStream.Position -gt 0 -and (Read-Shared $logFile ($log.BaseStream.Position - 1))[0] -ne 10) { $log.WriteLine() }
if ($Offline) { Say "Offline repair, $(Get-Date -Format s)" } elseif ($resumeAt) { Say "Continued at $resumeAt, $(Get-Date -Format s)" } else { Say "Scan of ${Drive}: started $(Get-Date -Format s)" }

Set-Status '  preparing'
$env:LIB = ''   # a wrong path in LIB makes the compiler fail
Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Collections.Concurrent; using System.ComponentModel;
using System.Diagnostics; using System.Runtime.InteropServices; using System.Text; using System.Threading; using Microsoft.Win32.SafeHandles;
namespace EDriveCheck {
static class Native {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode, Pack = 4)]
    public struct FindData {
        public uint Attributes; public long Created, Accessed, Written; public uint SizeHigh, SizeLow, R0, R1;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string ShortName;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sec, uint mode, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool ReadFile(SafeFileHandle h, IntPtr buffer, int count, out int read, IntPtr o);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool ReadFile(SafeFileHandle h, byte[] buffer, int count, out int read, IntPtr o);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool WriteFile(SafeFileHandle h, byte[] buffer, int count, out int written, IntPtr o);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetFilePointerEx(SafeFileHandle h, long distance, IntPtr position, uint method);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool GetFileSizeEx(SafeFileHandle h, out long size);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool DeviceIoControl(SafeFileHandle h, uint code, IntPtr i, int il, byte[] o, int ol, out int r, IntPtr v);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern IntPtr FindFirstFileEx(string name, int level, out FindData data, int search, IntPtr filter, int flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool FindNextFile(IntPtr h, out FindData data);
    [DllImport("kernel32.dll")] public static extern bool FindClose(IntPtr h);
    [DllImport("kernel32.dll")] public static extern IntPtr VirtualAlloc(IntPtr a, IntPtr size, uint type, uint protect);
    [DllImport("kernel32.dll")] public static extern bool VirtualFree(IntPtr a, IntPtr size, uint type);
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll")] public static extern IntPtr OpenThread(uint access, bool inherit, uint id);
    [DllImport("kernel32.dll")] public static extern bool CancelSynchronousIo(IntPtr thread);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint state);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool GetVolumeInformation(string root, StringBuilder label, int ll, IntPtr serial, IntPtr max, IntPtr flags, StringBuilder fs, int fl);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool GetDiskFreeSpaceEx(string root, IntPtr available, out long total, out long free);
    [DllImport("kernel32.dll")] public static extern bool GetProcessIoCounters(IntPtr process, [Out] ulong[] counters);
    public const uint Read = 0x80000000, Write = 0x40000000, ShareAll = 7, NoBuffering = 0x20000000, WriteThrough = 0x80000000;
}

// Access to the volume itself. Every call has a time limit, so a drive that stops answering cannot block the scan.
public static class Volume {
    public static int Seconds = 60;
    static T Within<T>(Func<T> action) {
        T result = default(T); Exception error = null;
        var thread = new Thread(delegate() { try { result = action(); } catch (Exception e) { error = e; } });
        thread.IsBackground = true; thread.Start();
        if (!thread.Join(Seconds * 1000)) throw new TimeoutException("The drive did not answer within " + Seconds + " seconds.");
        if (error != null) throw error;
        return result;
    }
    static SafeFileHandle Open(string device, uint access, uint flags) {
        var h = Native.CreateFile(device, access, 3, IntPtr.Zero, 3, flags, IntPtr.Zero);
        if (h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
        return h;
    }
    public static byte[] Read(string device, long offset, int count) {
        return Within(delegate() {
            using (var h = Open(device, Native.Read, 0)) {
                var data = new byte[count]; int read;
                if (!Native.SetFilePointerEx(h, offset, IntPtr.Zero, 0) || !Native.ReadFile(h, data, count, out read, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error());
                if (read != count) throw new Exception("Short read from " + device);
                return data;
            }
        });
    }
    // Windows accepts writes to the boot area of a mounted volume. Everything behind it is refused.
    public static void WriteBootArea(string drive, long offset, byte[] data) {
        Within(delegate() {
            using (var h = Open(@"\\.\" + drive + ":", Native.Read | Native.Write, Native.WriteThrough)) {
                int written;
                if (!Native.SetFilePointerEx(h, offset, IntPtr.Zero, 0) || !Native.WriteFile(h, data, data.Length, out written, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error());
                if (written != data.Length) throw new Exception("Short write to the boot area.");
                return true;
            }
        });
    }
    static byte[] Ask(string drive, uint code, int size) {
        return Within(delegate() {
            using (var h = Open(@"\\.\" + drive + ":", Native.Read, 0)) {
                var data = new byte[size]; int got;
                if (!Native.DeviceIoControl(h, code, IntPtr.Zero, 0, data, size, out got, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error());
                return data;
            }
        });
    }
    // What the file system driver says, which is what "fsutil dirty query" shows.
    public static bool IsDirty(string drive) { return (BitConverter.ToInt32(Ask(drive, 0x90078, 4), 0) & 1) != 0; }
    // Number of extents, disk number, offset of the volume on that disk.
    public static long[] Location(string drive) {
        var d = Ask(drive, 0x560000, 1024);
        return new long[] { BitConverter.ToInt32(d, 0), BitConverter.ToInt32(d, 8), BitConverter.ToInt64(d, 16) };
    }
    public static string FileSystem(string drive) {
        return Within(delegate() {
            var name = new StringBuilder(64);
            if (!Native.GetVolumeInformation(drive + @":\", null, 0, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, name, 64)) throw new Win32Exception(Marshal.GetLastWin32Error());
            return name.ToString();
        });
    }
    // Total and used bytes.
    public static long[] Size(string drive) {
        return Within(delegate() {
            long total, free; if (!Native.GetDiskFreeSpaceEx(drive + @":\", IntPtr.Zero, out total, out free)) throw new Win32Exception(Marshal.GetLastWin32Error());
            return new long[] { total, total - free };
        });
    }
    // Bytes a process has read so far. Shows whether chkdsk is still working.
    public static ulong ReadBy(IntPtr process) { var c = new ulong[6]; return Native.GetProcessIoCounters(process, c) ? c[3] + c[5] : 0; }
    // Bytes read from and written to the drive by all programs together.
    public static long Traffic(SafeFileHandle volume) {
        var d = new byte[128]; int got;
        return Native.DeviceIoControl(volume, 0x70020, IntPtr.Zero, 0, d, d.Length, out got, IntPtr.Zero) ? BitConverter.ToInt64(d, 0) + BitConverter.ToInt64(d, 8) : -1;
    }
    public static ulong FileReads(IntPtr process) { var c = new ulong[6]; return Native.GetProcessIoCounters(process, c) ? c[3] : 0; }
    // Keeps the computer awake for as long as the calling thread lives.
    public static void StayAwake() { Native.SetThreadExecutionState(0x80000001); }
}

public sealed class Event { public string Kind, Path, Detail; }   // stall, locked, denied, unreadable, stuck, restart

// Reads files with several threads, straight from the disk and not from the Windows file cache.
// A read that hangs is given up when the drive still answers other reads, and its thread is replaced.
public sealed class Reader {
    const int Chunk = 1 << 20; const long Segment = 256L << 20;
    sealed class Item { public long Index, Offset, Length; public string Path; public bool Last; }
    sealed class Slot { public IntPtr OsThread; public volatile bool Abandoned; public long Started; public string Path; public Item Item; public long Done; public bool Walker, Large; }

    readonly string drive; readonly bool quick; readonly List<string> list; string resumeAt;
    // Large files wait for the disk, small files wait for Windows to open them. Half of the threads prefer each kind,
    // so both go on at the same time.
    readonly ConcurrentQueue<Item> large = new ConcurrentQueue<Item>(), small = new ConcurrentQueue<Item>();
    readonly SortedDictionary<long, string> pending = new SortedDictionary<long, string>();
    readonly List<Slot> slots = new List<Slot>();
    readonly Stack<string> folders = new Stack<string>();
    long index, outstanding, doneBytes, readBytes, doneFiles; volatile bool walked, stopping;
    public readonly ConcurrentQueue<Event> Events = new ConcurrentQueue<Event>();
    public long TotalFiles, TotalBytes, SkippedFiles, SkippedBytes; public double Slowest;
    public volatile string Fatal;
    public long ShortOfMemory;                                                   // time stamp of the last such error
    public int StuckSeconds = 30, SilentLimit = 300;

    public Reader(string drive, bool quick, string resumeAt, string[] files) {
        this.drive = drive; this.quick = quick; this.resumeAt = string.IsNullOrEmpty(resumeAt) ? null : resumeAt;
        if (files != null) list = new List<string>(files);
    }
    public bool Finished { get { return walked && Interlocked.Read(ref outstanding) == 0; } }
    public bool Counted { get { return walked; } }
    public long DoneBytes { get { return Interlocked.Read(ref doneBytes); } }
    public long ReadBytes { get { return Interlocked.Read(ref readBytes); } }
    public long DoneFiles { get { return Interlocked.Read(ref doneFiles); } }
    public double Silent { get { return silentSince == 0 ? 0 : Since(silentSince); } }
    // The first file in walk order that is not finished. A continued scan starts there.
    public string Position { get { lock (pending) { foreach (var p in pending) return p.Value; return null; } } }
    public void Stop() { stopping = true; }
    public void Start(int threads, bool share) {
        folders.Push(drive + @":\"); StartSlot(true, false); for (int i = 0; i < threads; i++) StartSlot(false, i % 2 == 0);
        if (!share) return;
        var t = new Thread(delegate() { try { Share(); } catch (Exception) { } finally { pause = false; } }, 262144); t.IsBackground = true; t.Start();
    }

    static double Since(long stamp) { return (Stopwatch.GetTimestamp() - stamp) / (double)Stopwatch.Frequency; }
    void Report(string kind, string path, string detail) { Events.Enqueue(new Event { Kind = kind, Path = path, Detail = detail }); }
    void StartSlot(bool walker, bool prefersLarge) {
        var slot = new Slot { Walker = walker, Large = prefersLarge };
        lock (slots) slots.Add(slot);
        var t = new Thread(delegate() {
            slot.OsThread = Native.OpenThread(1, false, Native.GetCurrentThreadId());
            try { if (walker) Walk(slot); else Work(slot); }
            catch (Exception e) { Fatal = "fault in the scan: " + e; }
            finally { lock (slots) { slots.Remove(slot); Native.CloseHandle(slot.OsThread); slot.OsThread = IntPtr.Zero; } }
        }, 262144);
        t.IsBackground = true; t.Start();
    }
    void Begin(Slot s, string path) { s.Path = path; Volatile.Write(ref s.Started, Stopwatch.GetTimestamp()); }
    void End(Slot s) {
        double seconds = Since(s.Started); Volatile.Write(ref s.Started, 0);
        if (seconds > Slowest) Slowest = seconds;
        if (seconds >= 5 && !s.Abandoned) Report("stall", s.Path, seconds.ToString("N1"));
    }

    // Sharing the drive. In every pause it is measured whether other programs use the drive.
    volatile bool pause; long pauseStarted, sharedUntil;
    public IntPtr Check;                                                         // chkdsk belongs to the scan and does not count
    public bool Sharing { get { return Stopwatch.GetTimestamp() < Volatile.Read(ref sharedUntil); } }
    void Share() {
        using (var volume = Native.CreateFile(@"\\.\" + drive + ":", 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero)) {
            if (volume.IsInvalid || Volume.Traffic(volume) < 0) return;
            while (!stopping && !Finished) {
                Thread.Sleep(Sharing ? 200 : 2000);
                Volatile.Write(ref pauseStarted, Stopwatch.GetTimestamp()); pause = true;
                while (Busy() && Since(pauseStarted) < 0.3) Thread.Sleep(2);     // reads that are under way finish
                bool quiet = !Busy();                                            // if not, nothing can be learned this time
                IntPtr check = Check; ulong own = check == IntPtr.Zero ? 0 : Volume.FileReads(check);
                long before = Volume.Traffic(volume), mine = ReadBytes, from = Stopwatch.GetTimestamp();
                Thread.Sleep(Sharing ? 200 : 60);
                double seconds = Since(from);
                long others = Volume.Traffic(volume) - before - (ReadBytes - mine) - (check == IntPtr.Zero ? 0 : (long)(Volume.FileReads(check) - own));
                pause = false;
                if (quiet && others / seconds > 5 << 20) Volatile.Write(ref sharedUntil, Stopwatch.GetTimestamp() + 10 * Stopwatch.Frequency);
            }
        }
    }
    bool Busy() { lock (slots) foreach (var s in slots) if (Volatile.Read(ref s.Started) != 0 && !s.Abandoned) return true; return false; }
    void Gate(Slot s) { while (pause && !stopping && !s.Abandoned && Since(Volatile.Read(ref pauseStarted)) < 1) Thread.Sleep(5); }

    // Walking: folders and files in name order, so that a continued scan finds its place again.
    void Walk(Slot s) {
        if (list != null) {
            foreach (var path in list) Add(path, 0, long.MaxValue, true);
            walked = true; return;
        }
        while (!stopping) {
            string folder;
            if (folders.Count == 0) {
                if (resumeAt == null) break;
                Report("restart", resumeAt, ""); resumeAt = null; SkippedFiles = SkippedBytes = TotalFiles = TotalBytes = doneBytes = doneFiles = 0;
                folders.Push(drive + @":\"); continue;
            }
            folder = folders.Peek();
            var names = new List<string>(); var data = new Dictionary<string, Native.FindData>(StringComparer.Ordinal); int error = 0;
            for (int attempt = 0; attempt < 3; attempt++) {
                names.Clear(); data.Clear(); error = List(s, folder, names, data);
                if (error == 0 || error == 2 || error == 3 || error == 5 || s.Abandoned || stopping) break;
                if (LacksMemory(error)) { attempt--; continue; }
                Thread.Sleep(300);
            }
            lock (s) { if (s.Abandoned) return; folders.Pop(); s.Path = null; }
            if (error == 5) { if (resumeAt == null) Report("denied", folder, ""); }
            else if (error != 0 && error != 2 && error != 3) Failed(folder, error);
            names.Sort(StringComparer.Ordinal);
            foreach (var name in names) {
                var d = data[name]; string path = folder + name;
                if ((d.Attributes & 0x400) != 0) continue;                       // link
                if ((d.Attributes & 0x10) != 0) { folders.Push(path + @"\"); continue; }
                long size = ((long)d.SizeHigh << 32) | d.SizeLow;
                TotalFiles++; TotalBytes += size;
                if (resumeAt != null) {
                    if (path != resumeAt) { SkippedFiles++; SkippedBytes += size; Interlocked.Increment(ref doneFiles); Interlocked.Add(ref doneBytes, size); continue; }
                    resumeAt = null;
                }
                if (quick || size <= Segment) Add(path, 0, size, true);
                else for (long at = 0; at < size; at += Segment) Add(path, at, Math.Min(Segment, size - at), at + Segment >= size);
            }
            while (large.Count + small.Count > 1000000 && !stopping) Thread.Sleep(20);
        }
        walked = true;
    }
    int List(Slot s, string folder, List<string> names, Dictionary<string, Native.FindData> data) {
        Native.FindData d; Gate(s); Begin(s, folder);
        IntPtr h = Native.FindFirstFileEx(@"\\?\" + folder + "*", 1, out d, 0, IntPtr.Zero, 2);
        int error = h == new IntPtr(-1) ? Marshal.GetLastWin32Error() : 0; End(s);
        if (error != 0) return error;
        try {
            while (!s.Abandoned) {
                if (d.Name != "." && d.Name != "..") { names.Add(d.Name); data[d.Name] = d; }
                Gate(s); Begin(s, folder); bool more = Native.FindNextFile(h, out d); error = more ? 0 : Marshal.GetLastWin32Error(); End(s);
                if (!more) return error == 18 ? 0 : error;
            }
            return 0;
        }
        finally { Native.FindClose(h); }
    }
    void Add(string path, long offset, long length, bool last) {
        var item = new Item { Index = index++, Path = path, Offset = offset, Length = length, Last = last };
        Interlocked.Increment(ref outstanding);
        lock (pending) pending.Add(item.Index, path);
        (!quick && length > (4 << 20) && length != long.MaxValue ? large : small).Enqueue(item);
    }

    // Windows itself lacks memory. That says nothing about the file, so the caller waits and tries again.
    bool LacksMemory(int error) {
        if (error != 8 && error != 14 && error != 1450 && error != 1453 && error != 1455) return false;
        Volatile.Write(ref ShortOfMemory, Stopwatch.GetTimestamp()); Thread.Sleep(1000); return true;
    }
    public bool Waiting { get { long t = Volatile.Read(ref ShortOfMemory); return t != 0 && Since(t) < 3; } }
    IntPtr Allocate(int size) {
        while (true) {
            IntPtr p = Native.VirtualAlloc(IntPtr.Zero, new IntPtr(size), 0x3000, 4);
            if (p != IntPtr.Zero || stopping) return p;
            LacksMemory(8);
        }
    }
    void Work(Slot s) {
        IntPtr buffer = Allocate(Chunk);
        try {
            while (!stopping && !s.Abandoned) {
                Item item;
                if (!(s.Large ? large : small).TryDequeue(out item) && !(s.Large ? small : large).TryDequeue(out item)) { if (Finished) return; Thread.Sleep(5); continue; }
                lock (s) { s.Item = item; s.Done = 0; }
                string kind = null; int error = 0;
                for (int attempt = 0; attempt < 3; attempt++) {
                    error = Read(s, item, buffer);
                    if (s.Abandoned || stopping) return;
                    if (error == 0) break;
                    if (LacksMemory(error)) { attempt--; continue; }
                    if (error == 32 || error == 33) { kind = "locked"; break; }
                    if (error == 5) { kind = "denied"; break; }
                    if (error == 2 || error == 3) { error = 0; break; }          // removed meanwhile
                    kind = "unreadable"; Thread.Sleep(300);
                }
                lock (s) {
                    if (s.Abandoned) return;
                    if (error != 0) { if (kind == "unreadable") Failed(item.Path, error); else Report(kind, item.Path, ""); }
                    Finish(item, s.Done); s.Item = null;
                }
            }
        }
        finally { Native.VirtualFree(buffer, IntPtr.Zero, 0x8000); }
    }
    void Finish(Item item, long done) {
        if (item.Length != long.MaxValue && item.Length > done) Interlocked.Add(ref doneBytes, item.Length - done);
        if (item.Last) Interlocked.Increment(ref doneFiles);
        lock (pending) pending.Remove(item.Index);
        Interlocked.Decrement(ref outstanding);
    }
    void Failed(string path, int error) {
        // Not ready, no such device, volume or media changed, device not connected.
        if (error == 21 || error == 433 || error == 1006 || error == 1110 || error == 1167) Fatal = "the drive was disconnected: " + new Win32Exception(error).Message;
        else Report("unreadable", path, new Win32Exception(error).Message);
    }
    int Read(Slot s, Item item, IntPtr buffer) {
        Gate(s); Begin(s, item.Path);
        var h = Native.CreateFile(@"\\?\" + item.Path, Native.Read, Native.ShareAll, IntPtr.Zero, 3, Native.NoBuffering, IntPtr.Zero);
        int error = h.IsInvalid ? Marshal.GetLastWin32Error() : 0; long size = 0;
        if (error == 0 && !Native.GetFileSizeEx(h, out size)) error = Marshal.GetLastWin32Error();
        End(s);
        using (h) {
            if (error != 0) return error;
            if (quick) {
                error = ReadAt(s, item, h, buffer, 0, 65536);
                if (error == 0 && size > 65536 && !s.Abandoned) error = ReadAt(s, item, h, buffer, (size - 65536) & ~65535L, 131072);
                return error;
            }
            long end = item.Length == long.MaxValue ? size : Math.Min(size, item.Offset + item.Length);
            for (long at = item.Offset + s.Done; at < end && error == 0 && !s.Abandoned && !stopping; at += Chunk) error = ReadAt(s, item, h, buffer, at, Chunk);
            return error;
        }
    }
    int ReadAt(Slot s, Item item, SafeFileHandle h, IntPtr buffer, long at, int count) {
        int read = 0; Gate(s); Begin(s, item.Path);
        bool ok = Native.SetFilePointerEx(h, at, IntPtr.Zero, 0) && Native.ReadFile(h, buffer, count, out read, IntPtr.Zero);
        int error = ok ? 0 : Marshal.GetLastWin32Error(); End(s);
        if (error == 38) return 0;                                               // end of file
        if (error != 0) return error;
        if (s.Abandoned) return 0;
        Interlocked.Add(ref readBytes, read);
        if (!quick) { s.Done += read; Interlocked.Add(ref doneBytes, read); }
        return 0;
    }

    // Watchdog. Called several times a second; never waits.
    long probeStarted, probeAnswered, silentSince; Thread probe;
    public void Poll() {
        Slot[] all; lock (slots) all = slots.ToArray();
        bool stuck = false;
        foreach (var s in all) { long t = Volatile.Read(ref s.Started); if (t != 0 && !s.Abandoned && Since(t) >= StuckSeconds) stuck = true; }
        if (!stuck) { silentSince = 0; probeAnswered = 0; if (probe != null && !probe.IsAlive) probe = null; return; }
        if (probe == null || (!probe.IsAlive && probeAnswered == 0)) {
            if (probe != null && silentSince == 0) silentSince = probeStarted;    // the last probe failed
            if (silentSince != 0 && Since(silentSince) > SilentLimit) Fatal = "the drive has not answered for " + SilentLimit + " seconds";
            probeAnswered = 0; probeStarted = Stopwatch.GetTimestamp();
            probe = new Thread(Probe, 262144); probe.IsBackground = true; probe.Start(); return;
        }
        if (probeAnswered == 0) {
            if (Since(probeStarted) > 5) { if (silentSince == 0) silentSince = probeStarted; if (Since(silentSince) > SilentLimit) Fatal = "the drive has not answered for " + SilentLimit + " seconds"; }
            return;
        }
        silentSince = 0;
        if (Since(probeAnswered) < 3) return;                                    // time for the reads to finish by themselves
        foreach (var s in all) {
            long t = Volatile.Read(ref s.Started);
            if (t == 0 || s.Abandoned || t > probeStarted || Since(t) < StuckSeconds) continue;
            Item item; string folder = null;
            lock (s) {
                if (s.Walker && s.Path == null || !s.Walker && s.Item == null || Volatile.Read(ref s.Started) != t) continue;
                s.Abandoned = true; item = s.Item;
                if (s.Walker) folder = folders.Pop();
            }
            lock (slots) if (s.OsThread != IntPtr.Zero) Native.CancelSynchronousIo(s.OsThread);
            if (s.Walker) Report("unreadable", folder, "no answer within " + StuckSeconds + " seconds");
            else { Report(list == null ? "stuck" : "unreadable", item.Path, "no answer within " + StuckSeconds + " seconds"); Finish(item, s.Done); }
            StartSlot(s.Walker, s.Large);
        }
        probeAnswered = 0;
    }
    void Probe() {
        IntPtr buffer = Allocate(65536);
        try {
            using (var h = Native.CreateFile(@"\\.\" + drive + ":", Native.Read, 3, IntPtr.Zero, 3, Native.NoBuffering, IntPtr.Zero)) {
                int read; if (!h.IsInvalid && Native.ReadFile(h, buffer, 65536, out read, IntPtr.Zero)) probeAnswered = Stopwatch.GetTimestamp();
            }
        }
        finally { Native.VirtualFree(buffer, IntPtr.Zero, 0x8000); }
    }
}
}
'@
[EDriveCheck.Volume]::StayAwake()
[Diagnostics.Process]::GetCurrentProcess().PriorityClass = 'BelowNormal'

function Start-Check {
    # chkdsk without a repair switch only reads. Its exit code is 0 when the file system is clean.
    $info = New-Object Diagnostics.ProcessStartInfo("$env:SystemRoot\System32\chkdsk.exe", "${Drive}:")
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true; $info.RedirectStandardInput = $true
    $process = [Diagnostics.Process]::Start($info)
    $process.StandardInput.Close()
    $script:check = @{
        Process = $process; Next = $process.StandardOutput.ReadLineAsync(); Percent = ''; Code = $null; Lines = New-Object 'Collections.Generic.List[string]'
        Clock = [Diagnostics.Stopwatch]::StartNew(); Work = ''; Active = [Diagnostics.Stopwatch]::StartNew()
    }
}
function Step-Check {
    # Takes the output that is there, without waiting. Code is set when chkdsk is done.
    while ($null -eq $check.Code -and $check.Next.IsCompleted) {
        $line = $check.Next.Result
        if ($null -eq $line) { $check.Process.WaitForExit(); $check.Code = $check.Process.ExitCode; $check.Clock.Stop(); $check.Age = [Diagnostics.Stopwatch]::StartNew(); return }
        if ($line -match '(\d+) percent complete') { $check.Percent = " $($Matches[1])%"; $line = $line -replace '^.*percent completed?[. ]*' }
        if ($line.Trim()) { $check.Lines.Add($line.Trim()) }
        $check.Next = $check.Process.StandardOutput.ReadLineAsync()
    }
    if ($null -ne $check.Code) { return }
    # It counts as hanging when it neither reads nor calculates for 5 minutes.
    $check.Process.Refresh(); $work = $check.Work
    try { $work = '{0} {1}' -f $check.Process.TotalProcessorTime.Ticks, [EDriveCheck.Volume]::ReadBy($check.Process.Handle) } catch { }
    if ($work -ne $check.Work) { $check.Work = $work; $check.Active.Restart() }
    elseif ($check.Active.Elapsed.TotalSeconds -gt 300) {
        try { $check.Process.Kill() } catch { }
        $check.Lines.Add('chkdsk did not move for 5 minutes and was ended.'); $check.Code = -1; $check.Clock.Stop(); $check.Age = [Diagnostics.Stopwatch]::StartNew()
    }
}
function Test-FileSystem([string]$Label) {
    # A drive that is being written to can look damaged for a moment, so only damage seen three times in a row counts.
    for ($round = 1; $round -le 3; $round++) {
        if ($check -and $check.Age -and $check.Age.Elapsed.TotalSeconds -gt 120) { $script:check = $null }   # too old to decide on
        if (-not $check) { Start-Check }
        while ($true) {
            Step-Check
            if ($null -ne $check.Code) { break }
            Set-Status ('  {0}: chkdsk{1}, {2:N0}s{3}' -f $Label, $check.Percent, $check.Clock.Elapsed.TotalSeconds, $(if ($round -gt 1) { ", pass $round of 3" }))
            Test-Stop; Start-Sleep -Milliseconds 200
        }
        $done = $check; $script:check = $null
        if ($done.Code -eq 0) { Say ('  chkdsk: no problems found (exit code 0, {0:N0}s)' -f $done.Clock.Elapsed.TotalSeconds); return $true }
        Say "  chkdsk pass ${round} of 3: exit code $($done.Code)"
        for ($i = 10; $i -gt 0 -and $round -lt 3; $i--) { Set-Status "  ${Label}: next pass in ${i}s"; Test-Stop; Start-Sleep -Seconds 1 }
    }
    foreach ($line in ($done.Lines | Select-Object -First 60)) { Say "    $line" }
    $script:checkFailed = -not ($done.Lines -match 'found (problems|errors)|corrupt|cross-linked|media error')
    if ($checkFailed) { Say '  NOTE: chkdsk could not check the drive.' }
    return $false
}
function Test-BootRegion([byte[]]$Area, [int]$First, [int]$Sector) {
    # exFAT: sector 11 of a boot region repeats the checksum of sectors 0-10. Flags and percent in use do not count.
    $start = $First * $Sector
    if ([Text.Encoding]::ASCII.GetString($Area, $start + 3, 8) -ne 'EXFAT   ' -or $Area[$start + 510] -ne 0x55 -or $Area[$start + 511] -ne 0xAA) { return $false }
    [long]$sum = 0
    for ($i = 0; $i -lt 11 * $Sector; $i++) {
        if ($i -eq 106 -or $i -eq 107 -or $i -eq 112) { continue }
        $sum = ((($sum -band 1) -shl 31) + ($sum -shr 1) + $Area[$start + $i]) -band 4294967295L
    }
    for ($i = 11 * $Sector; $i -lt 12 * $Sector; $i += 4) { if ([BitConverter]::ToUInt32($Area, $start + $i) -ne $sum) { return $false } }
    return $true
}
$copy = ''
function Save-BootArea {
    if ($script:copy) { return }
    $script:copy = "$base-bootarea-$(Get-Date -Format yyyyMMdd-HHmmss).bin"
    [IO.File]::WriteAllBytes($script:copy, [EDriveCheck.Volume]::Read("\\.\${Drive}:", 0, 24 * $sector))
    Say "  Copy of the boot area saved: $script:copy"
}

Say '[1/4] Drive'
$location = [EDriveCheck.Volume]::Location($Drive)   # extents, disk, offset
$fileSystem = [EDriveCheck.Volume]::FileSystem($Drive)
$exfat = $fileSystem -eq 'exFAT'
# Asking for the health of the disk can take a while, so it is done in the background.
$health = [PowerShell]::Create().AddScript('param($n) $d = Get-Disk -Number $n; "$($d.FriendlyName), health: $($d.HealthStatus)"').AddArgument($location[1])
$healthResult = $health.BeginInvoke()
function Show-Health([int]$Wait) {
    if (-not $script:health -or -not $healthResult.AsyncWaitHandle.WaitOne($Wait)) { return }
    try { Say "  Disk $($location[1]): $($health.EndInvoke($healthResult) -join '')" } catch { Say "  NOTE: the health of the disk could not be read." }
    $script:health = $null
}
$size = [EDriveCheck.Volume]::Size($Drive)
Say ('  {0}: {1}, {2:N1} GB, {3:N1} GB used. Dirty: {4}' -f $Drive, $fileSystem, ($size[0] / 1GB), ($size[1] / 1GB), $(if ([EDriveCheck.Volume]::IsDirty($Drive)) { 'yes' } else { 'no' }))
$bootOk = $true; $backupOk = $true; $sector = 512
if ($exfat) {
    $sector = 1 -shl [EDriveCheck.Volume]::Read("\\.\${Drive}:", 0, 4096)[108]
    $area = [EDriveCheck.Volume]::Read("\\.\${Drive}:", 0, 24 * $sector)
    $bootOk = Test-BootRegion $area 0 $sector
    $backupOk = Test-BootRegion $area 12 $sector
    Say "  Boot area: $(if ($bootOk) { 'good' } else { 'DAMAGED' }), backup boot area: $(if ($backupOk) { 'good' } else { 'DAMAGED' })"
    if ($bootOk -and -not $backupOk) {
        # The backup is a plain copy of the main boot area, whose checksum is good. chkdsk fails until it is repaired.
        Save-BootArea
        $main = [EDriveCheck.Volume]::Read("\\.\${Drive}:", 0, 12 * $sector)
        $main[106] = $main[106] -band 0xFD
        $changed = $true; [EDriveCheck.Volume]::WriteBootArea($Drive, 12 * $sector, $main)
        $backupOk = Test-BootRegion ([EDriveCheck.Volume]::Read("\\.\${Drive}:", 0, 24 * $sector)) 12 $sector
        Say $(if ($backupOk) { '  FIXED: backup boot area rewritten from the good one.' } else { '  DAMAGE: the backup boot area could not be rewritten.' })
    }
}

if ($Offline) {
    Say "[2/4] Repairing ${Drive}: offline (chkdsk /$Offline)"
    $changed = $true
    $info = New-Object Diagnostics.ProcessStartInfo("$env:SystemRoot\System32\chkdsk.exe", "${Drive}: /$Offline /x")
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true; $info.RedirectStandardOutput = $true; $info.RedirectStandardInput = $true
    $fix = [Diagnostics.Process]::Start($info); $fixClock = [Diagnostics.Stopwatch]::StartNew(); $percent = ''
    try { 1..20 | ForEach-Object { $fix.StandardInput.WriteLine('Y') }; $fix.StandardInput.Close() } catch { }   # keep what can be recovered
    $next = $fix.StandardOutput.ReadLineAsync()
    while ($true) {
        # A repair that has begun is never interrupted, not even by S.
        if ($next.Wait(200)) {
            $line = $next.Result
            if ($null -eq $line) { break }
            if ($line -match '(\d+) percent complete') { $percent = " $($Matches[1])%"; $line = $line -replace '^.*percent completed?[. ]*' }
            if ($line.Trim()) { Say "    $($line.Trim())" }
            $next = $fix.StandardOutput.ReadLineAsync()
        }
        Set-Status ('  repairing offline: chkdsk{0}, {1:N0}s, do not switch off the computer' -f $percent, $fixClock.Elapsed.TotalSeconds)
    }
    $fix.WaitForExit()
    Remove-Item -LiteralPath $stopFile -ErrorAction SilentlyContinue
    Say "  chkdsk /$Offline ended with exit code $($fix.ExitCode)$(if ($fix.ExitCode -eq 1) { ': errors were found and fixed' })"
    $area = [EDriveCheck.Volume]::Read("\\.\${Drive}:", 0, 24 * $sector)
    if ($exfat) { $bootOk = Test-BootRegion $area 0 $sector; $backupOk = Test-BootRegion $area 12 $sector }
    # The files that could not be read get another try.
    foreach ($line in [Text.Encoding]::UTF8.GetString((Read-Shared $logFile)) -split "`r?`n") { if ($line -cmatch '^  UNREADABLE (.*[^\\]) : ' -and -not $again.Contains($Matches[1])) { $again.Add($Matches[1]) } }
}
else { Say "[2/4] Reading every file ($(if ($Quick) { 'start and end only' } else { 'all data' })) and checking the file system (read-only)" }
function Receive-Events {
    $e = $null
    while ($reader.Events.TryDequeue([ref]$e)) {
        switch ($e.Kind) {
            'stall' {
                $script:stalls++
                if ($stalls -le 20) { Say "  STALL $($e.Detail)s $($e.Path)" } elseif ($stalls -eq 21) { Say '  STALL: more of them, only counted from here on. Often another program keeps the drive busy.' }
            }
            'locked' { if ($retrying) { $script:unchecked++; Say "  NOTE: locked by another program, not checked: $($e.Path)" } elseif (Say-Once "  LATER $($e.Path)") { $again.Add($e.Path) } }
            'stuck' { if (Say-Once "  LATER $($e.Path)") { $again.Add($e.Path) } }
            'denied' { if (Say-Once "  NOTE: access denied, not checked: $($e.Path)") { $script:denied++ } }
            'unreadable' { if (Say-Once "  UNREADABLE $($e.Path) : $($e.Detail)") { $script:unreadable++ } }
            'restart' {
                Say '  NOTE: the file where the scan was stopped is gone. Reading everything from the start.'
                $script:denied = 0; $script:unreadable = 0; $known.Clear(); $again.Clear()
            }
        }
    }
}
function Wait-Reader {
    $samples = New-Object 'Collections.Generic.Queue[object]'; $saved = [Diagnostics.Stopwatch]::StartNew(); $told = $false
    while ($true) {
        $finished = $reader.Finished
        $reader.Poll(); Receive-Events; Show-Health 0
        if ($reader.Fatal) { throw $reader.Fatal }
        if ($finished) { break }
        # Time left: every file costs as much as reading 256 KB more. Measured over the last 10 seconds.
        $files = $reader.DoneFiles; $bytes = $reader.DoneBytes; $now = $clock.Elapsed.TotalSeconds
        $work = [double]$files * 256KB + $(if ($Quick) { 0 } else { $bytes })
        $samples.Enqueue(@($now, $work, $reader.ReadBytes))
        while ($samples.Count -gt 2 -and $now - $samples.Peek()[0] -gt 10) { [void]$samples.Dequeue() }
        $first = $samples.Peek(); $span = [Math]::Max([double]0.001, $now - $first[0])
        $speed = ($reader.ReadBytes - $first[2]) / 1MB / $span
        # Until all files are counted, the used space of the drive stands in for the total.
        $counted = $reader.Counted; $target = if ($counted) { $reader.TotalBytes } else { [Math]::Max($size[1], $reader.TotalBytes) }
        $all = [double]$reader.TotalFiles * 256KB + $(if ($Quick) { 0 } else { $target })
        $rate = ($work - $first[1]) / $span; $left = -1
        if (($counted -or -not $Quick) -and $rate -gt 0) { $left = [Math]::Min([double]359999, ($all - $work) / $rate) }
        if (-not $retrying -and -not $check -and $counted -and $left -ge 0 -and $left -lt 150) { Start-Check }
        if ($check) { Step-Check; $reader.Check = $(if ($null -eq $check.Code) { try { $check.Process.Handle } catch { [IntPtr]::Zero } } else { [IntPtr]::Zero }) }
        $percent = [Math]::Min([double]100, 100 * $work / [Math]::Max([double]1, $all)); $time = if ($left -ge 0) { [TimeSpan]::FromSeconds($left).ToString('hh\:mm\:ss') } else { '--:--:--' }
        $text = if ($retrying) { '  trying {0} skipped files again: {1} done' -f $again.Count, $files }
        elseif ($Quick -and -not $counted) { '  counting | {0:N0} of {1:N0} files so far | unreadable {2}' -f $files, $reader.TotalFiles, $unreadable }
        elseif ($Quick) { '  {0,5:N1}% | {1:N0} of {2:N0} files | left {3} | unreadable {4}' -f $percent, $files, $reader.TotalFiles, $time, $unreadable }
        else { '  {0,5:N1}% | {1:N0} of {2:N0} GB | {3:N0} MB/s | left {4} | {5:N0} files | unreadable {6}' -f $percent, ($bytes / 1GB), ($target / 1GB), $speed, $time, $files, $unreadable }
        if ($check -and $null -eq $check.Code) { $text += ' | chkdsk {0:N0}s' -f $check.Clock.Elapsed.TotalSeconds }
        if ($reader.Sharing) { $text += ' | sharing the drive' }
        if ($reader.Waiting) { $text += ' | waiting: Windows is short of memory' }
        if ($reader.Silent -gt 0) { $text = '  the drive has not answered for {0:N0}s, waiting for it' -f ($reader.Silent + $reader.StuckSeconds) }
        Set-Status $text
        if (-not $retrying -and $saved.Elapsed.TotalSeconds -ge 1) {
            $place = $reader.Position
            if ($place) { try { [IO.File]::WriteAllText($positionFile, "$(if ($Quick) { 'quick' } else { 'full' })`n$place") } catch { } }
            if ($reader.SkippedFiles -and -not $told -and $reader.Counted) { $told = $true; Say ('  {0:N0} files ({1:N0} GB) were read before the scan was stopped.' -f $reader.SkippedFiles, ($reader.SkippedBytes / 1GB)) }
            $saved.Restart()
        }
        Test-Stop
        Start-Sleep -Milliseconds 200
    }
}
$clock = [Diagnostics.Stopwatch]::StartNew(); $retrying = $false; $unchecked = 0
$reader = New-Object EDriveCheck.Reader($Drive, [bool]$Quick, $resumeAt, $null)
$total = 0; $bytes = 0L; $slowest = 0.0
if (-not $Offline) {
    $reader.Start($Threads, -not $Fast)
    Wait-Reader
    $total = $reader.DoneFiles - $reader.SkippedFiles; $bytes = $reader.ReadBytes; $slowest = $reader.Slowest
}
if ($again.Count) {
    # Files that were locked or did not answer get a second chance.
    $retrying = $true
    $reader = New-Object EDriveCheck.Reader($Drive, [bool]$Quick, $null, $again.ToArray())
    $reader.Start([Math]::Min($Threads, $again.Count), -not $Fast)
    Wait-Reader
    $bytes += $reader.ReadBytes; $slowest = [Math]::Max($slowest, $reader.Slowest)
}
$unchecked += $denied
if (-not $Offline) { Say ('  Read {0:N0} files, {1:N1} GB in {2:hh\:mm\:ss}, {3:N0} MB/s. Slowest read {4:N1}s.' -f $total, ($bytes / 1GB), $clock.Elapsed, ($bytes / 1MB / $clock.Elapsed.TotalSeconds), $slowest) }
Say "  Unreadable: $unreadable | not checked: $unchecked | stalls of 5s or more: $stalls"
$clean = Test-FileSystem 'checking the file system'
Show-Health 5000

Say '[3/4] Repair'
Set-Status '  repairing'
Test-Stop
$cleared = $false; $flagsLeft = ''
if (-not $exfat) { Say "  NOTE: this script repairs exFAT only. Nothing was changed on this $fileSystem drive." }
elseif (-not $clean -or -not $bootOk -or -not $backupOk -or $unreadable) { Say "  The dirty flag stays as it is, because $(if ($checkFailed -and $bootOk -and $backupOk -and -not $unreadable) { 'the file system could not be checked' } else { 'damage was found' })." }
else {
    # If Windows says the drive is not dirty, a flag on the disk only means that it is being written to right now.
    # Windows sets and clears that one by itself.
    $isSet = [EDriveCheck.Volume]::IsDirty($Drive) -and ([EDriveCheck.Volume]::Read("\\.\${Drive}:", 0, $sector)[106] -band 2)
    if ($isSet -and $Quick) { $flagsLeft = 'the dirty flag is set. Run without -Quick to clear it.' }
    elseif ($isSet) {
        Save-BootArea
        # Only the flag bit of this one sector changes, and it is read again right before the write.
        $boot = [EDriveCheck.Volume]::Read("\\.\${Drive}:", 0, $sector)
        $boot[106] = $boot[106] -band 0xFD
        $changed = $true; [EDriveCheck.Volume]::WriteBootArea($Drive, 0, $boot)
        $cleared = $true
        Say '  Dirty flag cleared on the disk.'
    }
    elseif (-not $changed) { Say '  Nothing to repair.' }
}

Say '[4/4] Verification'
Set-Status '  verifying'
$afterOk = $true; $unfinished = $false
# Read from the disk itself where possible, not through the file system.
$from = if ($location[0] -eq 1) { @("\\.\PhysicalDrive$($location[1])", $location[2]) } else { @("\\.\${Drive}:", 0) }
if ($cleared) {
    for ($i = 5; $i -gt 0; $i--) { Set-Status "  waiting to see whether the flag stays cleared: ${i}s"; Start-Sleep -Seconds 1 }
    $now = [EDriveCheck.Volume]::Read($from[0], $from[1], $sector)
    $same = $true
    for ($i = 0; $i -lt $sector; $i++) { if ($i -notin 106, 107, 112 -and $now[$i] -ne $boot[$i]) { $same = $false } }
    if (-not $same) { $afterOk = $false; Say "  DAMAGE: the boot sector is not as expected. The saved copy: $copy" }
    elseif ($now[106] -band 2) { $flagsLeft = 'the flag was set again after it was cleared. Run the script again.' }
    else { Say '  FIXED: the dirty flag on the disk is cleared.' }
}
if ($exfat) {
    $onDisk = [EDriveCheck.Volume]::Read($from[0], $from[1], $sector)[106]
    $dirty = [EDriveCheck.Volume]::IsDirty($Drive)
    Say "  Dirty flag on the disk: $(if ($onDisk -band 2) { 'set' } else { 'not set' }). Windows says dirty: $(if ($dirty) { 'yes' } else { 'no' })."
    if ($onDisk -band 4) { Say "  NOTE: the media failure flag is set, so bad sectors were seen at some time. It is cleared by the offline repair, which takes hours in this case." }
    if ($dirty -and -not ($onDisk -band 2)) {
        Say "  NOTE: Windows keeps showing ${Drive}: as dirty until the next restart or reconnect, because it reads the flag only"
        Say '        when it mounts the drive. Until then a crash would not mark the drive for a check, so restart when it suits you, or use -Repair.'
    }
    elseif (-not $dirty -and ($onDisk -band 2)) { Say '  NOTE: the flag is set only because the drive is being written to right now. Windows clears it by itself.' }
}
if ($flagsLeft) { Say "  NOTE: $flagsLeft" }
$healthy = $clean -and $bootOk -and $backupOk -and $afterOk -and -not $unreadable
$good = $healthy -and -not $flagsLeft
$scope = $(if ($Quick) { ' in the parts that were read' }) + $(if ($unchecked) { ", $unchecked files or folders could not be checked" })
if ($good) { Say "RESULT: no damage left$scope." }
elseif ($healthy) { Say "RESULT: no damage left$scope, but a flag is still set (see NOTE)." }
elseif ($checkFailed -and $bootOk -and $backupOk -and $afterOk -and -not $unreadable) { $unfinished = $true; Say 'RESULT: NOT FINISHED. chkdsk could not check the drive. Run the script again.' }
else {
    Say $(if ($Offline) { 'RESULT: DAMAGE LEFT after the offline repair.' } else { 'RESULT: DAMAGE LEFT that cannot be repaired while the drive is in use.' })
    if (-not ($clean -and $bootOk -and $backupOk -and $afterOk)) { Say "  It needs the offline repair: answer YES to the question after the scan, or run the script with -Repair."
        Say "  Until then, write as little as possible to ${Drive}:, because new files can overwrite existing ones." }
    if ($unreadable) { Say '  Lost file content cannot be recreated. Restore the UNREADABLE files from a backup or download them again.' }
}
Remove-Item -LiteralPath $positionFile -ErrorAction SilentlyContinue
if (-not $Offline -and "${Drive}:" -ne $env:SystemDrive) {
    # Tells the terminal that an offline repair would help. /r also searches bad sectors.
    $mode = if ($unreadable -or ($exfat -and ($onDisk -band 4))) { 'r' } else { 'f' }
    if (-not $healthy -and -not $unfinished) { [IO.File]::WriteAllText($offerFile, "$mode damage") }
    elseif ($exfat -and $dirty) { [IO.File]::WriteAllText($offerFile, 'f dirty') }
}
Complete-Scan $(if ($good) { 0 } elseif ($unfinished) { 2 } else { 1 })
#endregion
