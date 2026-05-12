#!/usr/bin/env bash
#
# ============================================================================
#  Lab Instrument Data Backup Script (Linux)
# ============================================================================
#  Purpose : Incremental backup of instrument data to OSCER OURdisk
#  Method  : rsync (additive incremental - never deletes from destination)
#  Schedule: Daily at 17:30 via root crontab
#  Notify  : Healthchecks.io ping on start / success / failure
#  Author  : Lab IT
# ============================================================================

set -o errexit   # exit on any error
set -o nounset   # error on unset variables
set -o pipefail  # propagate errors through pipes

# ----------------------------------------------------------------------------
#  CONFIGURATION  --  EDIT THESE VALUES PER MACHINE
# ----------------------------------------------------------------------------

# Source folder on this machine (instrument data location).
# EDIT this for each Linux machine (4, 5, 6).
readonly SOURCE_DIR="/data/instrument"

# Destination folder on the mounted OURdisk share.
# Each machine has its own subfolder. EDIT the trailing number per machine.
readonly DEST_DIR="/mnt/oscer/lab-backups/machine-4"

# Mount point of OURdisk (must match /etc/fstab entry).
readonly MOUNT_POINT="/mnt/oscer"

# Healthchecks.io unique URL for THIS machine.
# Get from https://healthchecks.io after creating the check.
readonly HEALTHCHECK_URL="https://hc-ping.com/REPLACE-WITH-YOUR-UUID"

# Local log directory.
readonly LOG_DIR="/var/log/lab-backup"

# Lock file to prevent concurrent runs.
readonly LOCK_FILE="/var/run/lab-backup.lock"

# Number of days of logs to keep.
readonly LOG_RETENTION_DAYS=90

# Rsync bandwidth limit in KB/s (0 = unlimited). Useful if you don't want
# the backup to saturate the lab network. 10000 = ~10 MB/s.
readonly BWLIMIT_KBPS=0

# ----------------------------------------------------------------------------
#  DERIVED VALUES  --  do not edit
# ----------------------------------------------------------------------------

HOSTNAME_SHORT="$(hostname -s)"
TIMESTAMP="$(date '+%Y-%m-%d_%H-%M-%S')"
SCRIPT_NAME="$(basename "$0")"
readonly HOSTNAME_SHORT
readonly TIMESTAMP
readonly LOG_FILE="${LOG_DIR}/backup_${TIMESTAMP}.log"
readonly SCRIPT_NAME

# ----------------------------------------------------------------------------
#  LOGGING
# ----------------------------------------------------------------------------

log() {
    local level="$1"; shift
    local message="$*"
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [%s] %s\n' "$ts" "$level" "$message" | tee -a "$LOG_FILE"
}

log_info()  { log "INFO"  "$@"; }
log_warn()  { log "WARN"  "$@"; }
log_error() { log "ERROR" "$@" >&2; }

# ----------------------------------------------------------------------------
#  HEALTHCHECKS.IO NOTIFICATIONS
# ----------------------------------------------------------------------------
# Pings are best-effort: a failure to ping must never break the backup.
# Curl options:
#   --fail        : non-2xx returns error
#   --silent      : no progress
#   --show-error  : but show errors
#   --max-time 10 : don't hang forever
#   --retry 3     : retry on transient failures
#   --data-binary : send log tail as POST body so it shows in HC dashboard

ping_healthcheck() {
    # PRIVACY: ping-only mode. We send NO data to healthchecks.io.
    # Only the URL is contacted (with empty body) so the service knows
    # the machine is alive / backup succeeded / backup failed. No log
    # contents, filenames, hostnames, or paths are transmitted.
    local endpoint="$1"   # "" for success, "/start" for start, "/fail" for fail

    if [[ "$HEALTHCHECK_URL" == *"REPLACE-WITH-YOUR-UUID"* ]]; then
        log_warn "Healthchecks URL not configured; skipping ping."
        return 0
    fi

    local url="${HEALTHCHECK_URL}${endpoint}"
    curl --fail --silent --show-error --max-time 10 --retry 3 \
         "$url" >/dev/null 2>&1 || \
         log_warn "Healthcheck ping to ${endpoint:-/} failed (non-fatal)."
}

# ----------------------------------------------------------------------------
#  CLEANUP / TRAP HANDLERS
# ----------------------------------------------------------------------------

cleanup() {
    local exit_code=$?
    # Always remove lock file on exit.
    if [[ -f "$LOCK_FILE" ]]; then
        rm -f "$LOCK_FILE"
    fi

    if [[ $exit_code -ne 0 ]]; then
        log_error "Backup FAILED with exit code ${exit_code}."
        log_error "See ${LOG_FILE} for full details (logs are stored locally only)."
        ping_healthcheck "/fail"
    fi

    exit "$exit_code"
}

trap cleanup EXIT
trap 'log_error "Caught signal; aborting."; exit 130' INT TERM

# ----------------------------------------------------------------------------
#  PREREQUISITE CHECKS
# ----------------------------------------------------------------------------

setup_logging() {
    mkdir -p "$LOG_DIR"
    chmod 750 "$LOG_DIR"
    touch "$LOG_FILE"
    chmod 640 "$LOG_FILE"
}

acquire_lock() {
    if [[ -f "$LOCK_FILE" ]]; then
        local pid
        pid="$(cat "$LOCK_FILE" 2>/dev/null || echo "")"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            log_error "Another backup is already running (PID $pid). Aborting."
            # Do not fire /fail here - the other run owns the healthcheck.
            trap - EXIT
            exit 1
        else
            log_warn "Stale lock file found (PID $pid not running). Removing."
            rm -f "$LOCK_FILE"
        fi
    fi
    echo $$ > "$LOCK_FILE"
    chmod 600 "$LOCK_FILE"
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "This script must be run as root (needed for mount checks and full read access)."
        exit 1
    fi
}

check_dependencies() {
    local missing=()
    for cmd in rsync curl mountpoint flock; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing required commands: ${missing[*]}"
        log_error "Install with: apt-get install rsync curl util-linux"
        exit 2
    fi
}

check_source() {
    if [[ ! -d "$SOURCE_DIR" ]]; then
        log_error "Source directory does not exist: $SOURCE_DIR"
        exit 3
    fi
    if [[ ! -r "$SOURCE_DIR" ]]; then
        log_error "Source directory is not readable: $SOURCE_DIR"
        exit 3
    fi
}

check_mount() {
    if ! mountpoint -q "$MOUNT_POINT"; then
        log_warn "OURdisk is not mounted at $MOUNT_POINT. Attempting to mount..."
        if mount "$MOUNT_POINT" 2>>"$LOG_FILE"; then
            log_info "Mount succeeded."
        else
            log_error "Failed to mount $MOUNT_POINT. Check /etc/fstab and credentials."
            exit 4
        fi
    fi

    # Verify we can actually write to the mount (not just that it's mounted).
    local test_file="${MOUNT_POINT}/.write_test_$$"
    if ! touch "$test_file" 2>/dev/null; then
        log_error "OURdisk is mounted but not writable. Check permissions."
        exit 5
    fi
    rm -f "$test_file"

    # Ensure destination subdirectory exists.
    if [[ ! -d "$DEST_DIR" ]]; then
        log_info "Destination directory does not exist; creating: $DEST_DIR"
        mkdir -p "$DEST_DIR"
    fi
}

# ----------------------------------------------------------------------------
#  BACKUP
# ----------------------------------------------------------------------------

run_backup() {
    log_info "===================================================="
    log_info "Lab backup starting on ${HOSTNAME_SHORT}"
    log_info "Source     : $SOURCE_DIR"
    log_info "Destination: $DEST_DIR"
    log_info "===================================================="

    # Compute source size for the log (informational, non-fatal).
    local src_size
    src_size="$(du -sh "$SOURCE_DIR" 2>/dev/null | awk '{print $1}' || echo "unknown")"
    log_info "Source size: $src_size"

    # Rsync options explained:
    #   -a            archive mode (recursive, preserve perms/times/symlinks)
    #   -h            human-readable numbers
    #   --info=stats2 print summary stats at the end
    #   --partial     keep partially-transferred files for resume
    #   --append-verify  resume interrupted files safely
    #   --no-perms --no-owner --no-group
    #                 destination is CIFS, which doesn't support unix perms
    #   --times       still preserve modification times (CIFS supports this)
    #   --omit-dir-times  avoid spurious dir-time errors on CIFS
    #
    # NOTE: We intentionally do NOT use --delete. This is an additive
    # incremental backup - files removed from the source are KEPT on the
    # destination. This protects against accidental deletion and ransomware.

    # shellcheck disable=SC2054  # commas inside --info=stats2,progress0 are rsync syntax, not array separators
    local rsync_opts=(
        -a
        -h
        --info=stats2,progress0
        --partial
        --append-verify
        --no-perms
        --no-owner
        --no-group
        --times
        --omit-dir-times
        --human-readable
    )

    if [[ "$BWLIMIT_KBPS" -gt 0 ]]; then
        rsync_opts+=( "--bwlimit=${BWLIMIT_KBPS}" )
    fi

    log_info "Starting rsync..."
    local rsync_start
    rsync_start=$(date +%s)

    # IMPORTANT: trailing slash on source means "contents of", not "the folder itself".
    # This puts files directly under DEST_DIR rather than DEST_DIR/instrument.
    if rsync "${rsync_opts[@]}" "${SOURCE_DIR}/" "${DEST_DIR}/" 2>&1 | tee -a "$LOG_FILE"; then
        local rsync_end
        rsync_end=$(date +%s)
        local duration=$(( rsync_end - rsync_start ))
        log_info "Rsync completed successfully in ${duration} seconds."
    else
        local rsync_exit=${PIPESTATUS[0]}
        log_error "Rsync failed with exit code ${rsync_exit}."
        # See rsync(1) for exit codes. 23/24 are "partial transfer" warnings.
        if [[ "$rsync_exit" == "23" || "$rsync_exit" == "24" ]]; then
            log_warn "Partial transfer - some files were skipped (likely in-use or permission errors)."
            log_warn "Treating as success but please review the log."
        else
            exit "$rsync_exit"
        fi
    fi
}

# ----------------------------------------------------------------------------
#  LOG ROTATION
# ----------------------------------------------------------------------------

rotate_logs() {
    log_info "Rotating logs older than ${LOG_RETENTION_DAYS} days..."
    find "$LOG_DIR" -name "backup_*.log" -type f -mtime "+${LOG_RETENTION_DAYS}" \
        -delete 2>/dev/null || true
}

# ----------------------------------------------------------------------------
#  MAIN
# ----------------------------------------------------------------------------

main() {
    setup_logging
    check_root
    check_dependencies
    acquire_lock

    log_info "Backup script ${SCRIPT_NAME} starting (PID $$)."
    ping_healthcheck "/start"

    check_source
    check_mount
    run_backup
    rotate_logs

    log_info "===================================================="
    log_info "Backup completed successfully."
    log_info "===================================================="
    log_info "Full log available locally at: ${LOG_FILE}"

    ping_healthcheck ""
}

main "$@"
