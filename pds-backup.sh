#!/bin/bash
# PDS Backup — modular backup script for AT Protocol PDS
# Orchestrates backup using sourced library modules from lib/
# Support: Ko-fi https://ko-fi.com/ewancroft · GitHub Sponsors https://github.com/sponsors/ewanc26 · Liberapay https://liberapay.com/ewanc26/

# Fail fast on any error, unset variable, or pipe failure
set -euo pipefail

SOURCE_DIR="/pds"
DEST_USER=""
DEST_IP=""
DEST_BASE_DIR=""
MAX_RETRIES=3
RETRY_INTERVAL=60
RETENTION_DAYS=30

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
LIB_DIR="$SCRIPT_DIR/lib"

source "$LIB_DIR/network.sh"
source "$LIB_DIR/service.sh"
source "$LIB_DIR/archive.sh"
source "$LIB_DIR/transfer.sh"
source "$LIB_DIR/cleanup.sh"
source "$LIB_DIR/cron.sh"

LOG_DIR="$SCRIPT_DIR/logs/pds-backup"
DATE_LABEL=$(date +"%Y%m%d-%H%M")
LOG_FILE="$LOG_DIR/$DATE_LABEL.log"
DEST_DIR="${DEST_BASE_DIR}/${DATE_LABEL}"
ARCHIVE_FILE="$SCRIPT_DIR/${DATE_LABEL}.tar.gz"
CRON_JOBS=(
    "0 12 * * * /bin/bash $(realpath "$0")"
    "0 0 * * * /bin/bash $(realpath "$0")"
)

# Log the error, attempt to restore service before bailing, then exit
fail() {
    echo "$(date): ERROR: $1" | tee -a "$LOG_FILE"
    # Always try to restart PDS even on failure -- downtime is worse than a failed backup
    start_pds >> "$LOG_FILE" 2>&1 || true
    exit 1
}

main() {
    mkdir -p "$LOG_DIR"

    echo "$(date): Checking if machine at $DEST_IP is online..." >> "$LOG_FILE"
    if ! check_connectivity "$DEST_IP"; then
        fail "Machine at $DEST_IP is unreachable."
    fi
    echo "$(date): Machine at $DEST_IP is online." >> "$LOG_FILE"

    echo "$(date): Checking PDS service status..." >> "$LOG_FILE"
    if ! pds_service_exists; then
        fail "PDS service not found."
    fi

    echo "$(date): Stopping the PDS service..." >> "$LOG_FILE"
    if ! stop_pds >> "$LOG_FILE" 2>&1; then
        fail "Failed to stop PDS; refusing to back up a potentially inconsistent data directory."
    fi

    echo "$(date): Creating compressed backup archive of $SOURCE_DIR..." >> "$LOG_FILE"
    if ! create_archive "$SOURCE_DIR" "$ARCHIVE_FILE" "$LOG_FILE"; then
        fail "Failed to create the backup archive."
    fi
    echo "$(date): Archive created successfully at $ARCHIVE_FILE." >> "$LOG_FILE"

    echo "$(date): Checking for differences with the latest backup..." >> "$LOG_FILE"
    if check_for_changes "$ARCHIVE_FILE" "$DEST_USER" "$DEST_IP" "$DEST_BASE_DIR" "$LOG_FILE"; then
        echo "No changes detected since the last backup. Backup not performed." | tee -a "$LOG_FILE"
        rm -f "$ARCHIVE_FILE"
        if ! start_pds >> "$LOG_FILE" 2>&1; then
            fail "Failed to restart PDS after an unchanged backup."
        fi
        echo "$(date): Successfully restarted the PDS service." >> "$LOG_FILE"
        exit 0
    fi

    echo "$(date): Ensuring destination directory $DEST_DIR exists..." >> "$LOG_FILE"
    if ! ensure_remote_dir "$DEST_USER" "$DEST_IP" "$DEST_DIR" "$LOG_FILE"; then
        fail "Failed to create destination directory $DEST_DIR."
    fi
    echo "$(date): Destination directory $DEST_DIR is ready." >> "$LOG_FILE"

    if ! transfer_with_retry "$ARCHIVE_FILE" "$DEST_USER" "$DEST_IP" "$DEST_DIR" "$LOG_FILE" "$MAX_RETRIES" "$RETRY_INTERVAL"; then
        fail "Backup transfer failed after $MAX_RETRIES attempts."
    fi

    echo "$(date): Deleting local archive $ARCHIVE_FILE..." >> "$LOG_FILE"
    rm -f "$ARCHIVE_FILE"
    echo "$(date): Local archive deleted successfully." >> "$LOG_FILE"

    echo "$(date): Restarting the PDS service..." >> "$LOG_FILE"
    if ! start_pds >> "$LOG_FILE" 2>&1; then
        fail "Failed to start the PDS service."
    fi

    echo "$(date): Deleting backup directories older than $RETENTION_DAYS days..." >> "$LOG_FILE"
    if delete_old_backups "$DEST_USER" "$DEST_IP" "$DEST_BASE_DIR" "$RETENTION_DAYS" "$LOG_FILE"; then
        echo "$(date): Deleted old backup directories successfully." >> "$LOG_FILE"
    else
        echo "$(date): ERROR: Failed to delete old backup directories." >> "$LOG_FILE"
    fi

    rotate_old_logs "$LOG_DIR" "$LOG_FILE"

    ensure_cron_jobs "$(realpath "${BASH_SOURCE[0]}")" "$LOG_FILE" "${CRON_JOBS[@]}"

    echo "$(date): Backup and service restart completed successfully." >> "$LOG_FILE"
    exit 0
}

# Run only when executed directly, so tests can source this file for its functions
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main
fi
