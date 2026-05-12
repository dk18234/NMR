#requires -version 5.1
<#
.SYNOPSIS
    Lab Instrument Data Backup Script (Windows)

.DESCRIPTION
    Incremental backup of instrument data to OSCER OURdisk.
    Uses robocopy (mirror-safe: copies new/changed only, never deletes).
    Designed to run as SYSTEM or a service account from Task Scheduler.
    Pings Healthchecks.io on start / success / failure.

.NOTES
    Author : Lab IT
    Run as : SYSTEM via Task Scheduler ("Run whether user is logged on or not")
    Schedule: Daily at 17:30
#>

[CmdletBinding()]
param()

# ============================================================================
#  CONFIGURATION  --  EDIT THESE VALUES PER MACHINE
# ============================================================================

# Source folder on this machine (instrument data location).
# EDIT this for each Windows machine (1, 2, 3).
$SourceDir = 'C:\InstrumentData'

# Destination using UNC path (no drive letter needed - works under SYSTEM).
# Each machine has its own subfolder. EDIT the trailing number per machine.
$DestDir = '\\ourdisk-smb.oscer.ou.edu\ounmr\lab-backups\machine-1'

# Credentials stored via cmdkey (see DEPLOYMENT.md). Username for verification.
$ShareUser = 'novruz'

# Healthchecks.io unique URL for THIS machine.
# Get from https://healthchecks.io after creating the check.
$HealthcheckUrl = 'https://hc-ping.com/REPLACE-WITH-YOUR-UUID'

# Local log directory.
$LogDir = 'C:\ProgramData\LabBackup\logs'

# Lock file to prevent concurrent runs.
$LockFile = 'C:\ProgramData\LabBackup\backup.lock'

# Number of days of logs to keep.
$LogRetentionDays = 90

# Robocopy: number of retries per file and wait seconds between them.
$RobocopyRetries = 3
$RobocopyWait    = 10

# Robocopy: multithread copy count (1-128; default 8 is fine for most).
$RobocopyThreads = 8

# ============================================================================
#  DERIVED VALUES  --  do not edit
# ============================================================================

$HostnameShort = [System.Environment]::MachineName
$Timestamp     = Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'
$LogFile       = Join-Path $LogDir "backup_$Timestamp.log"
$ScriptName    = $MyInvocation.MyCommand.Name

# Ensure ProgramData paths exist before we try to write to them.
$null = New-Item -ItemType Directory -Force -Path $LogDir
$null = New-Item -ItemType Directory -Force -Path (Split-Path $LockFile -Parent)

# ============================================================================
#  LOGGING
# ============================================================================

function Write-Log {
    param(
        [Parameter(Mandatory)][ValidateSet('INFO','WARN','ERROR')] [string]$Level,
        [Parameter(Mandatory)][string]$Message
    )
    $ts   = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$ts] [$Level] $Message"
    # Append to log file (UTF-8, no BOM)
    try {
        Add-Content -Path $LogFile -Value $line -Encoding utf8 -ErrorAction Stop
    } catch {
        # If we can't even log, write to stderr so Task Scheduler captures it.
        [Console]::Error.WriteLine("LOG WRITE FAILED: $line")
    }
    # Mirror to console for interactive debugging.
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        default { Write-Host $line }
    }
}

# ============================================================================
#  HEALTHCHECKS.IO NOTIFICATIONS
# ============================================================================
# Pings are best-effort. A failed ping must NEVER break the backup.

function Send-Healthcheck {
    # PRIVACY: ping-only mode. We send NO data to healthchecks.io.
    # Only the URL is contacted (GET request, no body) so the service knows
    # the machine is alive / backup succeeded / backup failed. No log
    # contents, filenames, hostnames, or paths are transmitted.
    param(
        [string]$Endpoint = ''   # '' = success, '/start' = start, '/fail' = fail
    )

    if ($HealthcheckUrl -like '*REPLACE-WITH-YOUR-UUID*') {
        Write-Log -Level WARN -Message 'Healthchecks URL not configured; skipping ping.'
        return
    }

    $url = "$HealthcheckUrl$Endpoint"
    try {
        Invoke-WebRequest -Uri $url -Method GET -TimeoutSec 10 `
                          -UseBasicParsing -ErrorAction Stop | Out-Null
    } catch {
        Write-Log -Level WARN -Message "Healthcheck ping to '$Endpoint' failed (non-fatal): $_"
    }
}

# ============================================================================
#  LOCK FILE
# ============================================================================

function Acquire-Lock {
    if (Test-Path $LockFile) {
        $existingPid = Get-Content $LockFile -ErrorAction SilentlyContinue
        if ($existingPid -and (Get-Process -Id $existingPid -ErrorAction SilentlyContinue)) {
            Write-Log -Level ERROR -Message "Another backup is already running (PID $existingPid). Aborting."
            # The other run owns the healthcheck; don't fire /fail.
            exit 1
        } else {
            Write-Log -Level WARN -Message "Stale lock file found (PID $existingPid not running). Removing."
            Remove-Item $LockFile -Force -ErrorAction SilentlyContinue
        }
    }
    Set-Content -Path $LockFile -Value $PID -Encoding ascii
}

function Release-Lock {
    if (Test-Path $LockFile) {
        Remove-Item $LockFile -Force -ErrorAction SilentlyContinue
    }
}

# ============================================================================
#  PREREQUISITE CHECKS
# ============================================================================

function Test-Source {
    if (-not (Test-Path -LiteralPath $SourceDir -PathType Container)) {
        Write-Log -Level ERROR -Message "Source directory does not exist: $SourceDir"
        exit 3
    }
}

function Test-ShareAccess {
    # The UNC path needs cached credentials (set via cmdkey). Test read access
    # by listing the parent directory.
    $shareRoot = '\\ourdisk-smb.oscer.ou.edu\ounmr'
    Write-Log -Level INFO -Message "Testing access to share: $shareRoot"

    if (-not (Test-Path -LiteralPath $shareRoot)) {
        Write-Log -Level ERROR -Message "Cannot reach share $shareRoot. Check network and cmdkey credentials for user '$ShareUser'."
        exit 4
    }

    # Ensure destination subfolder exists; create if missing.
    if (-not (Test-Path -LiteralPath $DestDir -PathType Container)) {
        Write-Log -Level INFO -Message "Destination does not exist; creating: $DestDir"
        try {
            $null = New-Item -ItemType Directory -Force -Path $DestDir -ErrorAction Stop
        } catch {
            Write-Log -Level ERROR -Message "Failed to create destination: $_"
            exit 5
        }
    }

    # Write test - confirm we can actually write, not just see the directory.
    $testFile = Join-Path $DestDir ".write_test_$PID"
    try {
        Set-Content -Path $testFile -Value 'test' -ErrorAction Stop
        Remove-Item -Path $testFile -Force -ErrorAction Stop
    } catch {
        Write-Log -Level ERROR -Message "Destination is not writable: $_"
        exit 5
    }
}

# ============================================================================
#  BACKUP
# ============================================================================

function Invoke-Backup {
    Write-Log -Level INFO -Message '===================================================='
    Write-Log -Level INFO -Message "Lab backup starting on $HostnameShort"
    Write-Log -Level INFO -Message "Source     : $SourceDir"
    Write-Log -Level INFO -Message "Destination: $DestDir"
    Write-Log -Level INFO -Message '===================================================='

    # Robocopy flags explained:
    #   /E         copy all subdirectories, including empty ones
    #   /COPY:DAT  copy Data + Attributes + Timestamps (no ACLs - share doesn't support)
    #   /DCOPY:DAT same for directories
    #   /R:n       retries per file
    #   /W:n       wait seconds between retries
    #   /MT:n      multithread (n threads)
    #   /XJ        exclude junction points (avoid infinite loops)
    #   /NP        no per-file progress (keeps log clean)
    #   /NDL       no directory listing in log
    #   /TEE       output to console AND log file
    #   /LOG+      APPEND to log file (not overwrite)
    #   /FFT       use FAT-style file timestamps (2-sec granularity) - REQUIRED
    #              for SMB/CIFS shares or robocopy thinks all files changed
    #   /Z         restartable mode (resume interrupted transfers)
    #
    # We intentionally do NOT use /MIR or /PURGE. This is an additive
    # incremental backup - files removed from source are KEPT on destination.

    $robocopyLog = Join-Path $LogDir "robocopy_$Timestamp.log"

    $robocopyArgs = @(
        $SourceDir
        $DestDir
        '/E'
        '/COPY:DAT'
        '/DCOPY:DAT'
        "/R:$RobocopyRetries"
        "/W:$RobocopyWait"
        "/MT:$RobocopyThreads"
        '/XJ'
        '/NP'
        '/NDL'
        '/FFT'
        '/Z'
        "/LOG+:$robocopyLog"
    )

    Write-Log -Level INFO -Message 'Starting robocopy...'
    $start = Get-Date

    # Use Start-Process so we can capture the real exit code reliably.
    $proc = Start-Process -FilePath 'robocopy.exe' `
                          -ArgumentList $robocopyArgs `
                          -NoNewWindow -Wait -PassThru
    $rc = $proc.ExitCode

    $duration = [int]((Get-Date) - $start).TotalSeconds
    Write-Log -Level INFO -Message "Robocopy finished in $duration seconds with exit code $rc."

    # Append robocopy's own log into our main log for a single audit trail.
    if (Test-Path $robocopyLog) {
        Add-Content -Path $LogFile -Value (Get-Content $robocopyLog -Raw) -Encoding utf8
        Remove-Item $robocopyLog -Force -ErrorAction SilentlyContinue
    }

    # Robocopy exit codes are a BITMASK:
    #   0  = nothing copied, no failures (nothing to do)
    #   1  = files copied successfully
    #   2  = extra files/dirs detected (informational)
    #   4  = mismatched files/dirs (warning)
    #   8  = some files/dirs could not be copied (failures)
    #  16  = serious error - robocopy did not copy any files
    # Anything < 8 is success. >= 8 is failure.
    if ($rc -ge 8) {
        Write-Log -Level ERROR -Message "Robocopy failed (exit code $rc). See log for details."
        exit $rc
    } else {
        Write-Log -Level INFO -Message "Robocopy succeeded (exit code $rc)."
    }
}

# ============================================================================
#  LOG ROTATION
# ============================================================================

function Remove-OldLogs {
    Write-Log -Level INFO -Message "Rotating logs older than $LogRetentionDays days..."
    $cutoff = (Get-Date).AddDays(-$LogRetentionDays)
    Get-ChildItem -Path $LogDir -Filter 'backup_*.log' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $cutoff } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

# ============================================================================
#  MAIN
# ============================================================================

$exitCode = 0
try {
    Acquire-Lock

    Write-Log -Level INFO -Message "Backup script $ScriptName starting (PID $PID)."
    Send-Healthcheck -Endpoint '/start'

    Test-Source
    Test-ShareAccess
    Invoke-Backup
    Remove-OldLogs

    Write-Log -Level INFO -Message '===================================================='
    Write-Log -Level INFO -Message 'Backup completed successfully.'
    Write-Log -Level INFO -Message '===================================================='
    Write-Log -Level INFO -Message "Full log available locally at: $LogFile"

    Send-Healthcheck -Endpoint ''
}
catch {
    Write-Log -Level ERROR -Message "Unhandled exception: $_"
    Write-Log -Level ERROR -Message $_.ScriptStackTrace
    $exitCode = 99
}
finally {
    if ($exitCode -ne 0 -or $LASTEXITCODE -ne 0) {
        Send-Healthcheck -Endpoint '/fail'
    }
    Release-Lock
}

exit $exitCode
