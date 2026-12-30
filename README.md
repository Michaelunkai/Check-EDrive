# Check-EDrive

![Windows](https://img.shields.io/badge/Windows-10%20%7C%2011-blue) ![PowerShell](https://img.shields.io/badge/PowerShell-5.1%20%7C%207-blue) ![License](https://img.shields.io/badge/license-MIT-green)

Scans a Windows drive for damage while it stays mounted and in use, and repairs exFAT drives. Progress is live, from start to end, in the terminal it was started from.

## Install

```powershell
irm https://github.com/Michaelunkai/Check-EDrive/releases/latest/download/install.ps1 | iex
```

Or download the zip from [Releases](https://github.com/Michaelunkai/Check-EDrive/releases/latest). Nothing needs to be built. It needs Windows 10 or 11.

## Run

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Check-EDrive.ps1
```

It asks for administrator rights if it needs them.

## What it does

1. Shows the state of the drive and checks the boot area. On exFAT it repairs a damaged backup boot area.
2. Reads every file in full, straight from the disk, with many threads. Large and small files are read at the same time. A read-only `chkdsk` runs alongside towards the end.
3. Clears the dirty flag on exFAT, only if `chkdsk` is clean and no file was unreadable. The boot area is copied to a file first.
4. Reads the disk again to verify.

The scan never locks or dismounts the drive, and never changes, moves or deletes a file on it.

## Offline repair

Windows refuses to repair damaged folders, file tables or the space map of a drive while it is mounted. If such damage is found, the script asks whether to repair it now. After a typed `YES` it runs `chkdsk /f` (or `/r` if there are bad sectors, which takes hours) and checks the drive again.

**This takes the drive offline.** Programs that have files open on it are cut off and can lose unsaved data, and `chkdsk` can shorten or remove damaged files. `-Repair` gives this consent in advance, and also resets the "dirty" display of Windows without a restart. The drive Windows runs from is never repaired this way.

## Other programs keep working

While another program uses the drive, the scan pauses half of the time, in slices of a fifth of a second, and the progress line shows "sharing the drive". With nobody else on the drive it runs at full speed. `-Fast` switches the pauses off.

## It does not get stuck

- The display is updated several times a second, from start to end.
- A read that hangs for 30 seconds is given up, tried again at the end, and listed if it still fails.
- If the drive itself does not answer for 5 minutes, or the scan process fails (for example because Windows runs out of memory), the terminal says so and continues the scan by itself, up to 5 times.

## What it cannot do

- **Lost file content.** Unreadable files are listed. They have to come from a backup or a new download.
- **Windows' own "dirty" display.** Windows reads the flag only when it mounts a drive. After the flag is cleared on the disk, `fsutil dirty query` still says "Dirty" until the next restart or reconnect, or until `-Repair` is used.
- **Files that change during the scan.** A file that is written or added after it was read is not checked again. Files locked by other programs are listed as not checked.
- **A fixed speed.** Other programs that use the drive slow the scan down.
- **Drives that are not exFAT.** They are scanned, and get the offline repair only.

## Options

| Option | Effect |
|---|---|
| `-Drive D` | Another drive (default `E`) |
| `-Quick` | Read only the start and end of each file. Leaves the dirty flag alone |
| `-Repair` | Repair offline without asking if it is needed. Cuts off programs that use the drive |
| `-Resume` | Continue a stopped scan |
| `-Fast` | Do not pause for other programs. Quicker, but it can bring them almost to a stop |
| `-Threads 24` | Number of reading threads (2 to 64, default 24) |
| `-ReportDirectory` | Where reports go (default: next to the script). Not on the scanned drive |

**S** stops the scan. Closing the terminal does not; run the script again to see the progress. The report is `E-check.log`.

Exit code: `0` no damage left, `1` damage or the dirty flag left, `2` stopped or failed.

## License

[MIT](LICENSE)
