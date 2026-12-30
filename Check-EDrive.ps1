# Checks a drive with live progress while it stays mounted and usable.
# It never locks or dismounts the drive and never changes, moves or deletes a file.
# The scan runs hidden; the window only shows its progress. Closing or clicking the window does not stop the scan.
# To stop the scan, press S in the window. -Resume continues an interrupted scan where it stopped.
# Not started as administrator? It asks for that itself.
# -Quick reads only the start and end of each file instead of all of it.
[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z]$')][string]$Drive = 'E',
    [switch]$Quick,
    [switch]$SkipChkdsk,
    [switch]$Resume,
    [switch]$Worker,
    [string]$ReportDirectory
)
$ErrorActionPreference = 'Stop'
if (-not $ReportDirectory) { $ReportDirectory = $PSScriptRoot }
$ReportDirectory = (Resolve-Path -LiteralPath $ReportDirectory).ProviderPath.TrimEnd('\')
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    # Reopen this script in an administrator window with the same options.
    $again = "-NoExit -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Drive $Drive -ReportDirectory `"$($ReportDirectory.TrimEnd('\'))`""
    foreach ($name in 'Quick', 'SkipChkdsk', 'Resume') { if ($PSBoundParameters[$name]) { $again += " -$name" } }
    Start-Process powershell.exe -Verb RunAs -ArgumentList $again
    return
}
$log    = Join-Path $ReportDirectory "$Drive-check.log"
$status = Join-Path $ReportDirectory "$Drive-check.status"
$position = Join-Path $ReportDirectory "$Drive-check.position"
$stop = Join-Path $ReportDirectory "$Drive-check.stop"
if (-not $Worker) {
    $pass = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Worker -Drive $Drive -ReportDirectory `"$ReportDirectory`""
    if ($Quick) { $pass += ' -Quick' }; if ($SkipChkdsk) { $pass += ' -SkipChkdsk' }; if ($Resume) { $pass += ' -Resume' }
    # One scan per drive: if one is already running, show that one.
    $running = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -match " -Worker -Drive $Drive -ReportDirectory `"([^`"]+)`"" } | Select-Object -First 1
    if ($running) {
        $folder = [regex]::Match($running.CommandLine, '-ReportDirectory "([^"]+)"').Groups[1].Value
        $log = Join-Path $folder "$Drive-check.log"; $status = Join-Path $folder "$Drive-check.status"; $stop = Join-Path $folder "$Drive-check.stop"
        $job = Get-Process -Id $running.ProcessId
        Write-Host 'A scan is already running; showing its progress.' -ForegroundColor Yellow
    }
    else {
        Remove-Item -LiteralPath $stop, $status -ErrorAction SilentlyContinue
        $job = Start-Process powershell.exe -ArgumentList $pass -WindowStyle Hidden -PassThru
    }
    $Host.UI.RawUI.WindowTitle = "Checking ${Drive}: (S stops it, closing this window does not)"
    Write-Host "Checking ${Drive}: in the background. S stops it. Closing this window does not." -ForegroundColor Cyan
    $shown = ''
    while (-not $job.HasExited) {
        try { $text = [IO.File]::ReadAllText($status) } catch { $text = '' }
        if ($text -and $text -ne $shown) { Write-Host ("`r" + $text.PadRight(118).Substring(0, 118)) -NoNewline; $shown = $text }
        if ([Console]::KeyAvailable -and [Console]::ReadKey($true).Key -eq 'S') { [IO.File]::WriteAllText($stop, 'stop') }
        Start-Sleep -Milliseconds 500
    }
    Write-Host ''; Get-Content -LiteralPath $log -Encoding UTF8
    return
}
$startAt = 0
if ($Resume -and (Test-Path -LiteralPath $position)) { $startAt = [int](Get-Content -LiteralPath $position -TotalCount 1); $SkipChkdsk = $true }
trap { try { [IO.File]::WriteAllText($status, "FINISHED $(Get-Date) FAILED: $_"); Add-Content -LiteralPath $log -Value "SCRIPT FAILED: $_" -Encoding UTF8 } catch { }; break }
$earlier = 0
if ($startAt -and (Test-Path -LiteralPath $log)) { $earlier = @(Select-String -LiteralPath $log -Pattern '^\s+UNREADABLE ').Count }
if ($startAt) { Add-Content -LiteralPath $log -Value "Resumed at file $startAt, $(Get-Date)" -Encoding UTF8 }
else { Set-Content -LiteralPath $log -Value "Check of ${Drive}: started $(Get-Date)" -Encoding UTF8 }
function Say([string]$Text, [string]$Color = 'Gray') {
    Write-Host $Text -ForegroundColor $Color
    Add-Content -LiteralPath $log -Value $Text -Encoding UTF8
}
function Show-Progress([string]$Text) {
    Write-Host ("`r" + $Text.PadRight(118).Substring(0, 118)) -NoNewline
    try { [IO.File]::WriteAllText($status, $Text) } catch { }
}
# Other programs come first.
[Diagnostics.Process]::GetCurrentProcess().PriorityClass = 'BelowNormal'

Say '[1/3] Drive status' Cyan
$volume = Get-Volume -DriveLetter $Drive
$disk = Get-Partition -DriveLetter $Drive | Get-Disk
Say ("  {0}, {1}, disk health {2}, volume state {3}" -f $disk.FriendlyName, $volume.FileSystem, $disk.HealthStatus, ($volume.OperationalStatus -join ','))
$dirty = (cmd /c "fsutil dirty query ${Drive}: 2>&1") -join ' '
Say "  $dirty"

Say '[2/3] File system check (read-only, drive stays in use)' Cyan
$chkdsk = 'skipped'
if (-not $SkipChkdsk) {
    # No repair switch: /f, /r and /x would lock or dismount the drive.
    & "$env:SystemRoot\System32\chkdsk.exe" "${Drive}:" | ForEach-Object {
        $line = "$_".Trim()
        if ($line -match '(\d+) percent') { Show-Progress "  chkdsk $($Matches[1])%" }
        elseif ($line) { Write-Host "`r" -NoNewline; Say "  $line" }
    }
    $chkdsk = $LASTEXITCODE
    Say "  chkdsk exit code: $chkdsk"
}

Say "[3/3] Reading files ($(if ($Quick) { 'start and end' } else { 'all data' }))" Cyan
$total = [double]($volume.Size - $volume.SizeRemaining)
$clock = [Diagnostics.Stopwatch]::StartNew(); $call = New-Object Diagnostics.Stopwatch
$files = 0; $bytes = 0L; $covered = 0L; $busy = 0; $next = 0.0; $slowest = 0.0
$failed = New-Object 'Collections.Generic.List[string]'
$denied = New-Object 'Collections.Generic.List[string]'
$stalls = New-Object 'Collections.Generic.List[string]'
$buffer = New-Object byte[] (4MB)
$share = [IO.FileShare]'ReadWrite, Delete'
$pending = New-Object 'Collections.Generic.Stack[string]'
$pending.Push("${Drive}:\")
$stopped = $false; $resumedGB = 0
:scan while ($pending.Count) {
    $folder = $pending.Pop()
    try { $entries = (New-Object IO.DirectoryInfo $folder).GetFileSystemInfos() }
    catch [UnauthorizedAccessException] { $denied.Add($folder); continue }
    catch { $failed.Add("$folder : $($_.Exception.Message)"); Say "  UNREADABLE $($failed[-1])" Red; continue }
    foreach ($entry in $entries) {
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        if ($entry -is [IO.DirectoryInfo]) { $pending.Push($entry.FullName); continue }
        $files++
        if ($files -lt $startAt) { $covered += $entry.Length; $resumedGB = $covered / 1GB; continue }
        $stream = $null; $length = 0L
        try {
            $length = $entry.Length
            $call.Restart()
            $stream = New-Object IO.FileStream($entry.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share, 4096, [IO.FileOptions]::SequentialScan)
            while ($true) {
                $count = $stream.Read($buffer, 0, $(if ($Quick) { 65536 } else { $buffer.Length }))
                $seconds = $call.Elapsed.TotalSeconds
                if ($seconds -gt $slowest) { $slowest = $seconds }
                if ($seconds -ge 5) { $stalls.Add(('{0:HH:mm:ss} {1:N1}s {2}' -f (Get-Date), $seconds, $entry.FullName)); Say "  STALL $($stalls[-1])" Yellow }
                $bytes += $count
                if ($clock.Elapsed.TotalSeconds -ge $next) {
                    $done = $covered + $stream.Position
                    $eta = if ($done -gt 0 -and $done -lt $total) { [TimeSpan]::FromSeconds([Math]::Min([double]359999, $clock.Elapsed.TotalSeconds * ($total - $done) / [Math]::Max([double]1, $done - $resumedGB * 1GB))) } else { [TimeSpan]::Zero }
                    Show-Progress ('  {0,5:N1}% | {1:N0} files | {2:N0} of {3:N0} GB | {4:N0} MB/s | left {5:hh\:mm\:ss} | errors {6} | stalls {7}' -f [Math]::Min(100, 100 * $done / $total), $files, ($done / 1GB), ($total / 1GB), ($bytes / 1MB / $clock.Elapsed.TotalSeconds), $eta, $failed.Count, $stalls.Count)
                    try { [IO.File]::WriteAllText($position, "$files") } catch { }
                    if (Test-Path -LiteralPath $stop) { $stopped = $true; break scan }
                    $next = $clock.Elapsed.TotalSeconds + 1
                }
                if ($count -eq 0) { break }
                if ($Quick) {
                    if ($stream.Position -ge $length) { break }
                    $stream.Position = [Math]::Max($stream.Position, $length - 65536)
                }
                $call.Restart()
            }
        }
        catch {
            $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
            if (($e.HResult -band 0xFFFF) -in 32, 33) { $busy++ }                       # open in another program
            elseif ($e -is [IO.FileNotFoundException] -or $e -is [IO.DirectoryNotFoundException]) { } # removed meanwhile
            elseif ($e -is [UnauthorizedAccessException]) { $denied.Add($entry.FullName) }
            elseif ($e -isnot [IO.IOException]) { throw }                               # fault in this script, not the drive
            else { $failed.Add("$($entry.FullName) : $($e.Message)"); Say "  UNREADABLE $($failed[-1])" Red }
        }
        finally { if ($stream) { $stream.Dispose() }; $covered += $length }
    }
}
Write-Host ''
Say ('  Read {0:N0} GB from {1:N0} files in {2:hh\:mm\:ss}. Slowest single read: {3:N1}s' -f ($bytes / 1GB), $files, $clock.Elapsed, $slowest)
Say "  Unreadable: $($failed.Count) | in use, skipped: $busy | access denied: $($denied.Count) | stalls of 5s or more: $($stalls.Count)"
if ($startAt) { Say ("  Files before number {0:N0} ({1:N0} GB) were read in the earlier part." -f $startAt, $resumedGB) }
if ($stopped) { Say 'STOPPED by S. Run again with -Resume to continue.' Yellow; [IO.File]::WriteAllText($status, "FINISHED $(Get-Date) stopped"); return }
Remove-Item -LiteralPath $position -ErrorAction SilentlyContinue
foreach ($x in ($denied | Select-Object -First 50)) { Say "  DENIED $x" DarkGray }

if ($earlier) { Say "  Unreadable in the earlier part: $earlier" Red }
$bad = $failed.Count -gt 0 -or $earlier -gt 0 -or ($chkdsk -ne 'skipped' -and $chkdsk -ne 0)
Say $(if ($bad) { 'RESULT: problems found, listed above.' } else { 'RESULT: no damage found in what was checked.' }) $(if ($bad) { 'Red' } else { 'Green' })
if ($dirty -match 'is Dirty') { Say "NOTE: ${Drive}: still carries the dirty flag. On exFAT only 'chkdsk ${Drive}: /f' clears it, and that must lock the drive." Yellow }
[IO.File]::WriteAllText($status, "FINISHED $(Get-Date) bad=$bad")
