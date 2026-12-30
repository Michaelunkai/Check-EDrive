# Check-EDrive

Scans a Windows drive for damage while it stays mounted and in use, and repairs what Windows allows on a mounted drive. Progress is live, from start to end, in the terminal it was started from.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Check-EDrive.ps1
```

It asks for administrator rights if it needs them.

## What it does

1. Shows the state of the drive and checks the boot area. On exFAT it repairs a damaged backup boot area.
2. Reads every file in full, straight from the disk, with many threads. Large and small files are read at the same time. A read-only `chkdsk` runs alongside towards the end.
3. Clears the dirty flag on exFAT, only if `chkdsk` is clean and no file was unreadable. The boot area is copied to a file first.
4. Reads the disk again to verify.

It never locks or dismounts the drive, and never changes, moves or deletes a file on it.

## Other programs keep working

While another program uses the drive, the scan pauses half of the time, in slices of a fifth of a second, and the progress line shows "sharing the drive". With nobody else on the drive it runs at full speed. `-Fast` switches the pauses off.

## It does not get stuck

- The display is updated several times a second, from start to end.
- A read that hangs for 30 seconds is given up, tried again at the end, and listed if it still fails.
- If the drive itself does not answer for 5 minutes, or the scan process fails (for example because Windows runs out of memory), the terminal says so and continues the scan by itself, up to 5 times.

## What it cannot do

- **Damage in the file tables, folders or space map of an exFAT drive.** Windows refuses those writes while the drive is mounted. The script reports the damage, keeps the dirty flag, and names the offline command: `chkdsk E: /f`. Until that is done, write as little as possible to the drive, because new files can overwrite existing ones.
- **The media failure flag.** Clearing it takes a scan of the whole disk surface: `chkdsk E: /r`, offline.
- **Lost file content.** Unreadable files are listed. They have to come from a backup or a new download.
- **Windows' own "dirty" display.** Windows reads the flag only when it mounts a drive. After the flag is cleared on the disk, `fsutil dirty query` still says "Dirty" until the next restart or reconnect.
- **Files that change during the scan.** A file that is written or added after it was read is not checked again. Files locked by other programs are listed as not checked.
- **A fixed speed.** Other programs that use the drive slow the scan down.
- **Drives that are not exFAT.** They are scanned, not repaired.

## Options

| Option | Effect |
|---|---|
| `-Drive D` | Another drive (default `E`) |
| `-Quick` | Read only the start and end of each file. Leaves the dirty flag alone |
| `-Resume` | Continue a stopped scan |
| `-Fast` | Do not pause for other programs. Quicker, but it can bring them almost to a stop |
| `-Threads 24` | Number of reading threads (2 to 64, default 24) |
| `-ReportDirectory` | Where reports go (default: next to the script). Not on the scanned drive |

**S** stops the scan. Closing the terminal does not; run the script again to see the progress. The report is `E-check.log`.

Exit code: `0` no damage left, `1` damage or the dirty flag left, `2` stopped or failed.
