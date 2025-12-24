#!/bin/bash
#
# GCP Cloud SQL PostgreSQL Backup Script
# Exports database to Cloud Storage bucket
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

# Validate required variables
validate_config() {
    local missing=0

    if [[ -z "${GCP_PROJECT_ID}" ]]; then
        log_error "GCP_PROJECT_ID is not set"
        missing=1
    fi

    if [[ -z "${SQL_INSTANCE_NAME}" ]]; then
        log_error "SQL_INSTANCE_NAME is not set"
        missing=1
    fi

    if [[ -z "${DATABASE_NAME}" ]]; then
        log_error "DATABASE_NAME is not set"
        missing=1
    fi

    if [[ -z "${GCS_BUCKET_NAME}" ]]; then
        log_error "GCS_BUCKET_NAME is not set"
        missing=1
    fi

    if [[ ${missing} -eq 1 ]]; then
        log_error "Missing required configuration. Please check config.env"
        exit 1
    fi
}

# Get backup type based on date
get_backup_type() {
    local day_of_month=$(date +%d)
    local month=$(date +%m)
    local day_of_year=$(date +%j)
    local last_day_of_month=$(date -d "$(date +%Y-%m-01) +1 month -1 day" +%d)
    local last_day_of_year=$(date -d "$(date +%Y)-12-31" +%j)

    # Check if it's the last day of the year (yearly backup)
    if [[ "${day_of_year}" == "${last_day_of_year}" ]] || [[ "${month}" == "12" && "${day_of_month}" == "31" ]]; then
        echo "yearly"
    # Check if it's the last day of the month (monthly backup)
    elif [[ "${day_of_month}" == "${last_day_of_month}" ]]; then
        echo "monthly"
    else
        echo "daily"
    fi
}

# Create backup
create_backup() {
    local backup_type=$(get_backup_type)
    local timestamp=$(date +%Y%m%d_%H%M%S)
    local date_folder=$(date +%Y/%m)
    local backup_filename="${DATABASE_NAME}_${backup_type}_${timestamp}.sql.gz"
    local gcs_path="gs://${GCS_BUCKET_NAME}/${BACKUP_PREFIX}/${backup_type}/${date_folder}/${backup_filename}"

    log_info "Starting ${backup_type} backup for database: ${DATABASE_NAME}"
    log_info "Instance: ${SQL_INSTANCE_NAME}"
    log_info "Destination: ${gcs_path}"

    # Grant Cloud SQL service account access to the bucket
    local sql_service_account=$(gcloud sql instances describe "${SQL_INSTANCE_NAME}" \
        --project="${GCP_PROJECT_ID}" \
        --format="value(serviceAccountEmailAddress)")

    log_info "SQL Service Account: ${sql_service_account}"

    # Ensure bucket exists and has proper permissions
    if ! gsutil ls "gs://${GCS_BUCKET_NAME}" &>/dev/null; then
        log_error "Bucket gs://${GCS_BUCKET_NAME} does not exist or is not accessible"
        exit 1
    fi

    # Grant objectAdmin role to SQL service account on the bucket
    gsutil iam ch "serviceAccount:${sql_service_account}:objectAdmin" "gs://${GCS_BUCKET_NAME}" 2>/dev/null || true

    # Export database to GCS
    log_info "Exporting database..."

    gcloud sql export sql "${SQL_INSTANCE_NAME}" "${gcs_path}" \
        --database="${DATABASE_NAME}" \
        --project="${GCP_PROJECT_ID}" \
        --offload \
        --async=false

    if [[ $? -eq 0 ]]; then
        log_info "Backup completed successfully: ${gcs_path}"

        # Add metadata labels
        gsutil setmeta \
            -h "x-goog-meta-backup-type:${backup_type}" \
            -h "x-goog-meta-database:${DATABASE_NAME}" \
            -h "x-goog-meta-instance:${SQL_INSTANCE_NAME}" \
            -h "x-goog-meta-created:${timestamp}" \
            "${gcs_path}" 2>/dev/null || true

        echo "${gcs_path}"
    else
        log_error "Backup failed"
        exit 1
    fi
}

# Main execution
main() {
    log_info "=== GCP PostgreSQL Backup Script ==="

    validate_config

    # Set GCP project
    gcloud config set project "${GCP_PROJECT_ID}" --quiet

    # Create backup
    local backup_path=$(create_backup)

    # Run cleanup after backup
    if [[ -f "${SCRIPT_DIR}/cleanup.sh" ]]; then
        log_info "Running backup retention cleanup..."
        bash "${SCRIPT_DIR}/cleanup.sh"
    fi

    log_info "=== Backup process completed ==="
}

main "$@"
