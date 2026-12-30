# Check-EDrive

Checks a Windows drive for damage while it stays mounted and in use. Shows live progress.

It runs a read-only `chkdsk`, then reads every file and lists unreadable files and reads that take 5 seconds or more. It never locks or dismounts the drive, and never changes, moves or deletes a file. It reports damage; it does not repair it.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Check-EDrive.ps1
```

| Option | Effect |
|---|---|
| `-Drive D` | Check another drive (default `E`) |
| `-Quick` | Read only the start and end of each file |
| `-SkipChkdsk` | Skip the file system check |
| `-Resume` | Continue an interrupted scan |
| `-ReportDirectory` | Where reports go (default: next to the script) |

The scan runs in the background. Press **S** in the window to stop it; closing the window does not. The report is `E-check.log`.
