#!/bin/bash
#
# Setup Cloud Scheduler for automated PostgreSQL backups
# Creates Cloud Function and Cloud Scheduler job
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

# Default values
SCHEDULER_JOB_NAME=${SCHEDULER_JOB_NAME:-"postgres-backup-daily"}
BACKUP_SCHEDULE=${BACKUP_SCHEDULE:-"0 2 * * *"}
SCHEDULER_REGION=${SCHEDULER_REGION:-"europe-west1"}
FUNCTION_NAME="postgres-backup-function"

# Enable required APIs
enable_apis() {
    log_info "Enabling required GCP APIs..."

    gcloud services enable cloudfunctions.googleapis.com --project="${GCP_PROJECT_ID}"
    gcloud services enable cloudscheduler.googleapis.com --project="${GCP_PROJECT_ID}"
    gcloud services enable sqladmin.googleapis.com --project="${GCP_PROJECT_ID}"
    gcloud services enable cloudbuild.googleapis.com --project="${GCP_PROJECT_ID}"
    gcloud services enable secretmanager.googleapis.com --project="${GCP_PROJECT_ID}"
    gcloud services enable run.googleapis.com --project="${GCP_PROJECT_ID}"

    log_info "APIs enabled successfully"
}

# Verify Cloud Function source exists
verify_function_source() {
    log_info "Verifying Cloud Function source..."

    local func_dir="${SCRIPT_DIR}/cloud-function"

    if [[ ! -f "${func_dir}/main.py" ]]; then
        log_error "Cloud Function source not found at ${func_dir}/main.py"
        log_error "Please ensure cloud-function/main.py exists"
        exit 1
    fi

    if [[ ! -f "${func_dir}/requirements.txt" ]]; then
        log_error "Cloud Function requirements not found at ${func_dir}/requirements.txt"
        exit 1
    fi

    log_info "Cloud Function source verified at ${func_dir}"
}

# Deploy Cloud Function
deploy_function() {
    log_info "Deploying Cloud Function..."

    local func_dir="${SCRIPT_DIR}/cloud-function"

    # Build environment variables string
    local env_vars="GCP_PROJECT_ID=${GCP_PROJECT_ID}"
    env_vars="${env_vars},SQL_INSTANCE_NAME=${SQL_INSTANCE_NAME}"
    env_vars="${env_vars},DATABASE_NAME=${DATABASE_NAME}"
    env_vars="${env_vars},GCS_BUCKET_NAME=${GCS_BUCKET_NAME}"
    env_vars="${env_vars},BACKUP_PREFIX=${BACKUP_PREFIX:-postgres-backups}"
    env_vars="${env_vars},DAILY_RETENTION_DAYS=${DAILY_RETENTION_DAYS:-3}"
    env_vars="${env_vars},MONTHLY_RETENTION_COUNT=${MONTHLY_RETENTION_COUNT:-1}"
    env_vars="${env_vars},YEARLY_RETENTION_COUNT=${YEARLY_RETENTION_COUNT:-1}"
    env_vars="${env_vars},NOTIFY_ON_SUCCESS=${NOTIFY_ON_SUCCESS:-true}"
    env_vars="${env_vars},NOTIFY_ON_FAILURE=${NOTIFY_ON_FAILURE:-true}"

    # Check if Secret Manager secret exists for webhook
    local secrets_flag=""
    if gcloud secrets describe "postgres-backup-webhook-url" --project="${GCP_PROJECT_ID}" &>/dev/null; then
        log_info "Using Secret Manager for webhook URL"
        secrets_flag="--set-secrets=GOOGLE_CHAT_WEBHOOK_URL=postgres-backup-webhook-url:latest"
    elif [[ -n "${GOOGLE_CHAT_WEBHOOK_URL}" ]]; then
        # Add webhook URL if provided (not using Secret Manager)
        env_vars="${env_vars},GOOGLE_CHAT_WEBHOOK_URL=${GOOGLE_CHAT_WEBHOOK_URL}"
    fi

    gcloud functions deploy "${FUNCTION_NAME}" \
        --gen2 \
        --runtime=python311 \
        --region="${SCHEDULER_REGION}" \
        --source="${func_dir}" \
        --entry-point=create_backup \
        --trigger-http \
        --no-allow-unauthenticated \
        --set-env-vars="${env_vars}" \
        ${secrets_flag} \
        --project="${GCP_PROJECT_ID}" \
        --memory=512MB \
        --timeout=540s \
        --max-instances=1

    log_info "Cloud Function deployed successfully"
}

# Create Cloud Scheduler job
create_scheduler_job() {
    log_info "Creating Cloud Scheduler job..."

    # Get function URL
    local function_url=$(gcloud functions describe "${FUNCTION_NAME}" \
        --region="${SCHEDULER_REGION}" \
        --project="${GCP_PROJECT_ID}" \
        --format="value(serviceConfig.uri)")

    # Delete existing job if exists
    gcloud scheduler jobs delete "${SCHEDULER_JOB_NAME}" \
        --location="${SCHEDULER_REGION}" \
        --project="${GCP_PROJECT_ID}" \
        --quiet 2>/dev/null || true

    # Get service account for authentication
    local service_account="${SCHEDULER_SERVICE_ACCOUNT}"
    if [[ -z "${service_account}" ]]; then
        service_account=$(gcloud iam service-accounts list \
            --project="${GCP_PROJECT_ID}" \
            --filter="email:compute@developer.gserviceaccount.com" \
            --format="value(email)" | head -1)
    fi

    # Create new scheduler job
    gcloud scheduler jobs create http "${SCHEDULER_JOB_NAME}" \
        --location="${SCHEDULER_REGION}" \
        --schedule="${BACKUP_SCHEDULE}" \
        --uri="${function_url}" \
        --http-method=POST \
        --oidc-service-account-email="${service_account}" \
        --project="${GCP_PROJECT_ID}" \
        --time-zone="UTC" \
        --description="Automated PostgreSQL backup job"

    log_info "Cloud Scheduler job created successfully"
    log_info "Schedule: ${BACKUP_SCHEDULE} (UTC)"
    log_info "Function URL: ${function_url}"
}

# Grant required IAM permissions
setup_iam_permissions() {
    log_info "Setting up IAM permissions..."

    # Get Cloud Functions service account
    local project_number=$(gcloud projects describe "${GCP_PROJECT_ID}" --format="value(projectNumber)")
    local functions_sa="${project_number}-compute@developer.gserviceaccount.com"

    # Grant Cloud SQL Admin role
    gcloud projects add-iam-policy-binding "${GCP_PROJECT_ID}" \
        --member="serviceAccount:${functions_sa}" \
        --role="roles/cloudsql.admin" \
        --quiet

    # Grant Storage Admin role for the bucket to the functions service account
    gsutil iam ch "serviceAccount:${functions_sa}:objectAdmin" "gs://${GCS_BUCKET_NAME}" 2>/dev/null || true

    # Grant Storage Admin role to the Cloud SQL service account (required for export)
    log_info "Fetching Cloud SQL service account..."
    local sql_sa=$(gcloud sql instances describe "${SQL_INSTANCE_NAME}" --project="${GCP_PROJECT_ID}" --format="value(serviceAccountEmailAddress)" 2>/dev/null)
    if [[ -n "${sql_sa}" ]]; then
        log_info "Granting bucket permissions to Cloud SQL service account: ${sql_sa}"
        gsutil iam ch "serviceAccount:${sql_sa}:objectAdmin" "gs://${GCS_BUCKET_NAME}" 2>/dev/null || true
    else
        log_warn "Could not fetch Cloud SQL service account. Export might fail due to permissions."
    fi

    log_info "IAM permissions configured"
}

# Show setup summary
show_summary() {
    echo ""
    log_info "=== Setup Complete ==="
    echo ""
    echo "Configuration:"
    echo "  Project:        ${GCP_PROJECT_ID}"
    echo "  Instance:       ${SQL_INSTANCE_NAME}"
    echo "  Database:       ${DATABASE_NAME}"
    echo "  Bucket:         gs://${GCS_BUCKET_NAME}"
    echo "  Schedule:       ${BACKUP_SCHEDULE} (UTC)"
    echo ""
    echo "Retention Policy:"
    echo "  Daily:          ${DAILY_RETENTION_DAYS:-3} days"
    echo "  Monthly:        ${MONTHLY_RETENTION_COUNT:-1} backup(s)"
    echo "  Yearly:         ${YEARLY_RETENTION_COUNT:-1} backup(s)"
    echo ""
    echo "To manually trigger a backup:"
    echo "  gcloud scheduler jobs run ${SCHEDULER_JOB_NAME} --location=${SCHEDULER_REGION}"
    echo ""
    echo "To view scheduler job:"
    echo "  gcloud scheduler jobs describe ${SCHEDULER_JOB_NAME} --location=${SCHEDULER_REGION}"
    echo ""
}

# Main execution
main() {
    log_info "=== GCP PostgreSQL Backup Scheduler Setup ==="

    # Validate configuration
    if [[ -z "${GCP_PROJECT_ID}" || -z "${SQL_INSTANCE_NAME}" || -z "${DATABASE_NAME}" || -z "${GCS_BUCKET_NAME}" ]]; then
        log_error "Missing required configuration. Please check config.env"
        exit 1
    fi

    # Set GCP project
    gcloud config set project "${GCP_PROJECT_ID}" --quiet

    # Run setup steps
    enable_apis
    verify_function_source
    setup_iam_permissions
    deploy_function
    create_scheduler_job

    show_summary
}

main "$@"
