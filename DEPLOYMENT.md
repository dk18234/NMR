# Lab Instrument Backup — Deployment Runbook

**Audience**: Lab admin (root/Administrator access required)
**Goal**: Deploy automated daily backups from 6 lab machines to OSCER OURdisk
**Schedule**: 17:30 daily on every machine
**Notification**: Healthchecks.io **ping-only** (no data transmitted) → email to novruz.akhmedov@ou.edu

> ### Privacy Note
> The scripts are configured in **ping-only** mode. Healthchecks.io receives only
> an HTTP request to a unique URL (e.g. "this machine pinged at 17:32"). It
> receives **no log contents, no filenames, no hostnames, no paths, and no
> research data**. All logs are stored locally on each machine under
> `/var/log/lab-backup/` (Linux) or `C:\ProgramData\LabBackup\logs\` (Windows),
> never transmitted off-machine.

---

## 0. Prerequisites (one-time, do this first)

### 0.1 Create Healthchecks.io account and 6 checks

1. Sign up at https://healthchecks.io with novruz.akhmedov@ou.edu (free tier).
2. Create **6 checks**, named:
   - `lab-windows-1-backup`
   - `lab-windows-2-backup`
   - `lab-windows-3-backup`
   - `lab-linux-4-backup`
   - `lab-linux-5-backup`
   - `lab-linux-6-backup`
3. For each check, configure:
   - **Schedule** → Simple → `1 day`
   - **Grace Time** → `2 hours`
4. Copy each check's unique ping URL (looks like `https://hc-ping.com/abc-123-def-...`).
   You'll paste one into each machine's script.
5. Account → **Integrations** → confirm Email is on and pointing to your address.

### 0.2 Create destination folders on OURdisk

From any machine where OURdisk is already mounted, create the per-machine folder layout:

```
/mnt/oscer/lab-backups/machine-1/
/mnt/oscer/lab-backups/machine-2/
/mnt/oscer/lab-backups/machine-3/
/mnt/oscer/lab-backups/machine-4/
/mnt/oscer/lab-backups/machine-5/
/mnt/oscer/lab-backups/machine-6/
```

On Linux: `sudo mkdir -p /mnt/oscer/lab-backups/machine-{1,2,3,4,5,6}`

---

## 1. Linux deployment (machines 4, 5, 6)

Do these steps on each Linux machine. You need root.

### 1.1 Install dependencies

```bash
sudo apt-get update
sudo apt-get install -y rsync curl cifs-utils util-linux
```

### 1.2 Set up persistent OURdisk mount

This makes the share auto-mount at boot and survive reboots.

**Create the credentials file (root-only readable):**

```bash
sudo mkdir -p /etc/cifs
sudo tee /etc/cifs/oscer.cred > /dev/null <<'EOF'
username=novruz
password=YOUR_OSCER_PASSWORD_HERE
domain=OSCER
EOF
sudo chmod 600 /etc/cifs/oscer.cred
sudo chown root:root /etc/cifs/oscer.cred
```

Replace `YOUR_OSCER_PASSWORD_HERE` with the actual OSCER password for `novruz`.
The `chmod 600` is critical — only root can read this file.

**Create the mount point:**

```bash
sudo mkdir -p /mnt/oscer
```

**Add to /etc/fstab for persistent mounting:**

```bash
sudo tee -a /etc/fstab > /dev/null <<'EOF'

# OSCER OURdisk - lab backup destination
//ourdisk-smb.oscer.ou.edu/ounmr  /mnt/oscer  cifs  credentials=/etc/cifs/oscer.cred,uid=0,gid=0,file_mode=0660,dir_mode=0770,_netdev,nofail,x-systemd.automount,x-systemd.device-timeout=30,iocharset=utf8,vers=3.0  0  0
EOF
```

Key options explained:
- `_netdev` — don't try to mount before network is up
- `nofail` — boot will not hang if the share is temporarily unavailable
- `x-systemd.automount` — mount on first access rather than at boot (more reliable)
- `vers=3.0` — use SMB 3.0 (required by most modern servers; lower if your server is old)

**Test the mount:**

```bash
sudo systemctl daemon-reload
sudo mount -a
ls /mnt/oscer/
```

You should see `lab-backups/` listed. If you get errors, see the Troubleshooting section.

### 1.3 Install the backup script

```bash
sudo mkdir -p /opt/lab-backup
sudo cp lab-backup.sh /opt/lab-backup/
sudo chmod 750 /opt/lab-backup/lab-backup.sh
sudo chown root:root /opt/lab-backup/lab-backup.sh
```

### 1.4 Configure per-machine values

Edit `/opt/lab-backup/lab-backup.sh` and update these four values near the top:

| Variable | Example | Notes |
|---|---|---|
| `SOURCE_DIR` | `/data/instrument` | The folder on this machine with instrument data |
| `DEST_DIR` | `/mnt/oscer/lab-backups/machine-4` | Use `machine-4`, `-5`, or `-6` to match the host |
| `HEALTHCHECK_URL` | `https://hc-ping.com/abc-...` | The URL from the matching HC.io check |
| `BWLIMIT_KBPS` | `0` | Set to e.g. `10000` if you want to cap at ~10 MB/s |

```bash
sudo nano /opt/lab-backup/lab-backup.sh
```

### 1.5 Run a manual test

```bash
sudo /opt/lab-backup/lab-backup.sh
```

Expected outcome:
- Logs written to `/var/log/lab-backup/backup_YYYY-MM-DD_HH-MM-SS.log`
- Files appear under `/mnt/oscer/lab-backups/machine-N/`
- Healthchecks.io dashboard shows a green "up" status within a minute

If anything fails, check the log file — every error is timestamped.

### 1.6 Schedule via root's crontab

```bash
sudo crontab -e
```

Add this line:

```
30 17 * * * /opt/lab-backup/lab-backup.sh >/dev/null 2>&1
```

This runs at 17:30 every day. Output goes to `/dev/null` because the script handles its own logging — cron output emails are noisy.

**Verify it's installed:**

```bash
sudo crontab -l
```

---

## 2. Windows deployment (machines 1, 2, 3)

Do these steps on each Windows machine. You need Administrator. Open **PowerShell as Administrator**.

### 2.1 Store SMB credentials system-wide

This is the key step that makes the UNC path work under SYSTEM (so the backup runs even when nobody is logged in). Stored credentials are encrypted with the machine key and accessible by SYSTEM.

```powershell
cmdkey /add:ourdisk-smb.oscer.ou.edu /user:novruz /pass:YOUR_OSCER_PASSWORD_HERE
```

**Verify:**

```powershell
cmdkey /list:ourdisk-smb.oscer.ou.edu
```

You should see an entry for the target.

**Optional sanity check** — confirm you can browse the share from this elevated shell:

```powershell
dir \\ourdisk-smb.oscer.ou.edu\ounmr\lab-backups\
```

### 2.2 Install the backup script

```powershell
New-Item -ItemType Directory -Force -Path 'C:\ProgramData\LabBackup'
Copy-Item .\lab-backup.ps1 -Destination 'C:\ProgramData\LabBackup\lab-backup.ps1'
```

Lock down permissions so only admins can edit it:

```powershell
icacls 'C:\ProgramData\LabBackup\lab-backup.ps1' /inheritance:r `
    /grant:r 'SYSTEM:(R,X)' `
    /grant:r 'BUILTIN\Administrators:(F)'
```

### 2.3 Allow the script to execute

```powershell
Get-ExecutionPolicy -List
```

If the LocalMachine scope is `Restricted` or `Undefined`:

```powershell
Set-ExecutionPolicy -Scope LocalMachine -ExecutionPolicy RemoteSigned -Force
```

(We launch the script with `-ExecutionPolicy Bypass` in the scheduled task anyway, so this is belt-and-suspenders.)

### 2.4 Configure per-machine values

Open `C:\ProgramData\LabBackup\lab-backup.ps1` in Notepad (as Administrator) and edit:

| Variable | Example | Notes |
|---|---|---|
| `$SourceDir` | `'C:\InstrumentData'` | The folder on this machine with instrument data |
| `$DestDir` | `'\\ourdisk-smb.oscer.ou.edu\ounmr\lab-backups\machine-1'` | Use `machine-1`, `-2`, or `-3` to match the host |
| `$HealthcheckUrl` | `'https://hc-ping.com/abc-...'` | The URL from the matching HC.io check |

### 2.5 Run a manual test (as Administrator)

```powershell
powershell -ExecutionPolicy Bypass -File 'C:\ProgramData\LabBackup\lab-backup.ps1'
```

Expected outcome:
- Log file under `C:\ProgramData\LabBackup\logs\backup_YYYY-MM-DD_HH-MM-SS.log`
- Files appearing under `\\ourdisk-smb.oscer.ou.edu\ounmr\lab-backups\machine-N\`
- Healthchecks.io dashboard goes green within a minute

### 2.6 Create the scheduled task

The cleanest way is via PowerShell. Run this as Administrator:

```powershell
$action = New-ScheduledTaskAction `
    -Execute 'powershell.exe' `
    -Argument '-NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\LabBackup\lab-backup.ps1"'

$trigger = New-ScheduledTaskTrigger -Daily -At 5:30PM

$principal = New-ScheduledTaskPrincipal `
    -UserId 'SYSTEM' `
    -LogonType ServiceAccount `
    -RunLevel Highest

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Hours 4) `
    -RestartCount 2 `
    -RestartInterval (New-TimeSpan -Minutes 15)

Register-ScheduledTask `
    -TaskName 'LabBackup' `
    -Description 'Daily incremental backup of instrument data to OSCER OURdisk' `
    -Action $action `
    -Trigger $trigger `
    -Principal $principal `
    -Settings $settings `
    -Force
```

This creates a task that:
- Runs as SYSTEM (no login required, survives logouts of all 10-15 users)
- Runs with highest privileges
- Triggers daily at 17:30
- If the machine was off at 17:30, runs as soon as it's available
- Retries up to 2 times if it fails to start
- Has a 4-hour timeout safety net

**Verify the task is registered:**

```powershell
Get-ScheduledTask -TaskName 'LabBackup' | Format-List
```

**Run it manually right now to confirm it works under SYSTEM:**

```powershell
Start-ScheduledTask -TaskName 'LabBackup'
```

Wait ~30 seconds, then check that Healthchecks.io got the ping and the log file was created with new content.

---

## 3. Verification (do this for every machine after deployment)

1. **Healthchecks.io dashboard** — all 6 checks should be green within 24 hours.
2. **Test failure detection** — temporarily rename the source folder on one machine; the next day's run should fire `/fail` and you should get an email.
3. **Test "machine offline" detection** — power off one machine for 26+ hours; HC.io should email you that the check is overdue.
4. **Check disk usage on OURdisk** — `du -sh /mnt/oscer/lab-backups/*` from any Linux machine.

---

## 4. Troubleshooting

### Linux: mount fails with "permission denied"
- Check the credentials file: `sudo cat /etc/cifs/oscer.cred` — make sure the password is correct and there are no stray spaces.
- Try a manual mount with verbose output: `sudo mount -t cifs //ourdisk-smb.oscer.ou.edu/ounmr /mnt/oscer -o credentials=/etc/cifs/oscer.cred,vers=3.0 -v`

### Linux: mount fails with "host is down" or "no route to host"
- DNS or network problem. Try `ping ourdisk-smb.oscer.ou.edu`.
- Make sure you're on the OU network (or VPN if running off-campus).

### Linux: rsync exits with code 23 or 24
- This means "partial transfer" — usually some files were locked open by the instrument software at the time. The script logs this as a warning and treats it as success. Files will sync on the next run.

### Windows: "Logon failure" or "access denied" against the UNC path
- Re-run the `cmdkey` step. The credential might have been stored under a different user account.
- From an **elevated** PowerShell, run `cmdkey /list` and confirm the entry is there.
- If you stored credentials in a non-elevated shell earlier, they won't be visible to SYSTEM. Always store credentials from an Admin PowerShell.

### Windows: Scheduled task shows "0x41301" (currently running) forever
- A previous run hung. Check Task Scheduler → History tab. Kill `powershell.exe` and `robocopy.exe` if needed, delete `C:\ProgramData\LabBackup\backup.lock`, and re-run.

### Healthchecks.io doesn't receive pings
- Check the URL in the script for typos.
- From the machine, run `curl https://hc-ping.com/YOUR-UUID` (Linux) or `Invoke-WebRequest https://hc-ping.com/YOUR-UUID` (Windows). If that works manually but not from the script, it's a permissions issue with the user the script runs as.

### Robocopy says all files are different on every run
- The CIFS share has 2-second timestamp granularity. The `/FFT` flag in the script handles this; make sure it's present.

---

## 5. Maintenance

- **Logs** are auto-rotated after 90 days. To change: edit `LOG_RETENTION_DAYS` (Linux) or `$LogRetentionDays` (Windows).
- **Password change for `novruz`**: update `/etc/cifs/oscer.cred` on each Linux box and re-run `cmdkey /add:...` on each Windows box. Test mounts immediately after.
- **Quarterly restore test**: pick a random file from OURdisk and copy it back to a temp location to verify the backup is actually usable. This is the single most important thing to do — untested backups are not backups.

---

## 6. File layout summary

### Linux
| Path | Purpose |
|---|---|
| `/opt/lab-backup/lab-backup.sh` | The script |
| `/etc/cifs/oscer.cred` | SMB credentials (root-only) |
| `/etc/fstab` | Persistent mount config |
| `/mnt/oscer/` | Mount point |
| `/var/log/lab-backup/` | Log files |
| `/var/run/lab-backup.lock` | Runtime lock file |

### Windows
| Path | Purpose |
|---|---|
| `C:\ProgramData\LabBackup\lab-backup.ps1` | The script |
| `C:\ProgramData\LabBackup\logs\` | Log files |
| `C:\ProgramData\LabBackup\backup.lock` | Runtime lock file |
| Task Scheduler → `LabBackup` | The scheduled job |
| Credential Manager → `ourdisk-smb.oscer.ou.edu` | Stored SMB credentials |
