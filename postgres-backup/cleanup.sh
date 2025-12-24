#!/bin/bash
#
# GCP Cloud SQL PostgreSQL Backup Cleanup Script
# Manages backup retention policy:
# - Daily backups: keep last 3 days
# - Monthly backups: keep last 1 (end of month)
# - Yearly backups: keep last 1
#

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config.env"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log_info() {
    echo -e "${GREEN}[INFO]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1" >&2
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1" >&2
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1" >&2
}

# Retention settings (can be overridden in config.env)
DAILY_RETENTION_DAYS=${DAILY_RETENTION_DAYS:-3}
MONTHLY_RETENTION_COUNT=${MONTHLY_RETENTION_COUNT:-1}
YEARLY_RETENTION_COUNT=${YEARLY_RETENTION_COUNT:-1}

# Calculate cutoff dates
get_daily_cutoff_date() {
    date -d "${DAILY_RETENTION_DAYS} days ago" +%Y%m%d
}

# List backups of specific type
list_backups() {
    local backup_type=$1
    local base_path="gs://${GCS_BUCKET_NAME}/${BACKUP_PREFIX}/${backup_type}/"

    gsutil ls -r "${base_path}**" 2>/dev/null | grep -E "\.sql\.gz$" | sort -r
}

# Extract date from backup filename
extract_date_from_filename() {
    local filename=$1
    # Format: database_type_YYYYMMDD_HHMMSS.sql.gz
    echo "${filename}" | grep -oE '[0-9]{8}_[0-9]{6}' | head -1 | cut -d'_' -f1
}

# Cleanup daily backups (keep last N days)
cleanup_daily_backups() {
    log_info "Cleaning up daily backups (keeping last ${DAILY_RETENTION_DAYS} days)..."

    local cutoff_date=$(get_daily_cutoff_date)
    local deleted_count=0

    while IFS= read -r backup_file; do
        [[ -z "${backup_file}" ]] && continue

        local backup_date=$(extract_date_from_filename "${backup_file}")

        if [[ -n "${backup_date}" && "${backup_date}" < "${cutoff_date}" ]]; then
            log_info "Deleting old daily backup: ${backup_file}"
            if gsutil rm "${backup_file}" 2>/dev/null; then
                ((deleted_count++))
            else
                log_warn "Failed to delete: ${backup_file}"
            fi
        fi
    done < <(list_backups "daily")

    log_info "Daily cleanup completed. Deleted ${deleted_count} backup(s)."
}

# Cleanup monthly backups (keep last N)
cleanup_monthly_backups() {
    log_info "Cleaning up monthly backups (keeping last ${MONTHLY_RETENTION_COUNT})..."

    local backups=()
    while IFS= read -r backup_file; do
        [[ -n "${backup_file}" ]] && backups+=("${backup_file}")
    done < <(list_backups "monthly")

    local total_count=${#backups[@]}
    local deleted_count=0

    if [[ ${total_count} -gt ${MONTHLY_RETENTION_COUNT} ]]; then
        local to_delete=$((total_count - MONTHLY_RETENTION_COUNT))

        for ((i = MONTHLY_RETENTION_COUNT; i < total_count; i++)); do
            local backup_file="${backups[$i]}"
            log_info "Deleting old monthly backup: ${backup_file}"
            if gsutil rm "${backup_file}" 2>/dev/null; then
                ((deleted_count++))
            else
                log_warn "Failed to delete: ${backup_file}"
            fi
        done
    fi

    log_info "Monthly cleanup completed. Deleted ${deleted_count} backup(s). Kept ${MONTHLY_RETENTION_COUNT}."
}

# Cleanup yearly backups (keep last N)
cleanup_yearly_backups() {
    log_info "Cleaning up yearly backups (keeping last ${YEARLY_RETENTION_COUNT})..."

    local backups=()
    while IFS= read -r backup_file; do
        [[ -n "${backup_file}" ]] && backups+=("${backup_file}")
    done < <(list_backups "yearly")

    local total_count=${#backups[@]}
    local deleted_count=0

    if [[ ${total_count} -gt ${YEARLY_RETENTION_COUNT} ]]; then
        for ((i = YEARLY_RETENTION_COUNT; i < total_count; i++)); do
            local backup_file="${backups[$i]}"
            log_info "Deleting old yearly backup: ${backup_file}"
            if gsutil rm "${backup_file}" 2>/dev/null; then
                ((deleted_count++))
            else
                log_warn "Failed to delete: ${backup_file}"
            fi
        done
    fi

    log_info "Yearly cleanup completed. Deleted ${deleted_count} backup(s). Kept ${YEARLY_RETENTION_COUNT}."
}

# Show current backup status
show_backup_status() {
    log_info "=== Current Backup Status ==="

    echo ""
    echo "Daily backups:"
    list_backups "daily" | head -10 || echo "  No daily backups found"

    echo ""
    echo "Monthly backups:"
    list_backups "monthly" | head -5 || echo "  No monthly backups found"

    echo ""
    echo "Yearly backups:"
    list_backups "yearly" | head -3 || echo "  No yearly backups found"

    echo ""
}

# Calculate and display storage usage
show_storage_usage() {
    log_info "=== Storage Usage ==="

    local base_path="gs://${GCS_BUCKET_NAME}/${BACKUP_PREFIX}/"

    if gsutil ls "${base_path}" &>/dev/null; then
        gsutil du -s -h "${base_path}" 2>/dev/null || echo "Unable to calculate storage usage"
    else
        echo "Backup path does not exist yet"
    fi
}

# Main execution
main() {
    log_info "=== GCP PostgreSQL Backup Cleanup Script ==="
    log_info "Retention Policy:"
    log_info "  - Daily: ${DAILY_RETENTION_DAYS} days"
    log_info "  - Monthly: ${MONTHLY_RETENTION_COUNT} backup(s)"
    log_info "  - Yearly: ${YEARLY_RETENTION_COUNT} backup(s)"
    echo ""

    # Set GCP project
    gcloud config set project "${GCP_PROJECT_ID}" --quiet

    # Show status before cleanup
    if [[ "${1}" == "--status" ]]; then
        show_backup_status
        show_storage_usage
        exit 0
    fi

    # Perform cleanup
    cleanup_daily_backups
    cleanup_monthly_backups
    cleanup_yearly_backups

    echo ""
    show_storage_usage

    log_info "=== Cleanup process completed ==="
}

main "$@"
