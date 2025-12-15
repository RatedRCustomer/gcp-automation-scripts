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
    echo -e "${GREEN}[INFO]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1"
}

# Default values
SCHEDULER_JOB_NAME=${SCHEDULER_JOB_NAME:-"postgres-backup-daily"}
BACKUP_SCHEDULE=${BACKUP_SCHEDULE:-"0 2 * * *"}
SCHEDULER_REGION=${SCHEDULER_REGION:-"us-central1"}
FUNCTION_NAME="postgres-backup-function"

# Enable required APIs
enable_apis() {
    log_info "Enabling required GCP APIs..."

    gcloud services enable cloudfunctions.googleapis.com --project="${GCP_PROJECT_ID}"
    gcloud services enable cloudscheduler.googleapis.com --project="${GCP_PROJECT_ID}"
    gcloud services enable sqladmin.googleapis.com --project="${GCP_PROJECT_ID}"
    gcloud services enable cloudbuild.googleapis.com --project="${GCP_PROJECT_ID}"

    log_info "APIs enabled successfully"
}

# Create Cloud Function source
create_function_source() {
    log_info "Creating Cloud Function source..."

    local func_dir="${SCRIPT_DIR}/cloud-function"
    mkdir -p "${func_dir}"

    # Create main.py
    cat > "${func_dir}/main.py" << 'PYTHON_EOF'
import os
import json
from datetime import datetime, timedelta
from google.cloud import storage
from googleapiclient import discovery
from googleapiclient.errors import HttpError

# Configuration from environment variables
PROJECT_ID = os.environ.get('GCP_PROJECT_ID')
INSTANCE_NAME = os.environ.get('SQL_INSTANCE_NAME')
DATABASE_NAME = os.environ.get('DATABASE_NAME')
BUCKET_NAME = os.environ.get('GCS_BUCKET_NAME')
BACKUP_PREFIX = os.environ.get('BACKUP_PREFIX', 'postgres-backups')

# Retention settings
DAILY_RETENTION_DAYS = int(os.environ.get('DAILY_RETENTION_DAYS', 3))
MONTHLY_RETENTION_COUNT = int(os.environ.get('MONTHLY_RETENTION_COUNT', 1))
YEARLY_RETENTION_COUNT = int(os.environ.get('YEARLY_RETENTION_COUNT', 1))


def get_backup_type():
    """Determine backup type based on current date."""
    today = datetime.now()

    # Check if last day of year
    if today.month == 12 and today.day == 31:
        return 'yearly'

    # Check if last day of month
    next_day = today + timedelta(days=1)
    if next_day.month != today.month:
        return 'monthly'

    return 'daily'


def create_backup(request):
    """Cloud Function entry point for creating backups."""
    try:
        backup_type = get_backup_type()
        timestamp = datetime.now().strftime('%Y%m%d_%H%M%S')
        date_folder = datetime.now().strftime('%Y/%m')

        filename = f"{DATABASE_NAME}_{backup_type}_{timestamp}.sql.gz"
        gcs_uri = f"gs://{BUCKET_NAME}/{BACKUP_PREFIX}/{backup_type}/{date_folder}/{filename}"

        print(f"Starting {backup_type} backup: {gcs_uri}")

        # Create SQL Admin API client
        service = discovery.build('sqladmin', 'v1')

        # Export request body
        export_body = {
            'exportContext': {
                'kind': 'sql#exportContext',
                'fileType': 'SQL',
                'uri': gcs_uri,
                'databases': [DATABASE_NAME],
                'offload': True
            }
        }

        # Execute export
        request = service.instances().export(
            project=PROJECT_ID,
            instance=INSTANCE_NAME,
            body=export_body
        )
        response = request.execute()

        print(f"Export operation started: {response.get('name')}")

        # Run cleanup after backup
        cleanup_backups()

        return json.dumps({
            'status': 'success',
            'backup_type': backup_type,
            'uri': gcs_uri,
            'operation': response.get('name')
        }), 200

    except HttpError as e:
        print(f"HTTP Error: {e}")
        return json.dumps({'status': 'error', 'message': str(e)}), 500
    except Exception as e:
        print(f"Error: {e}")
        return json.dumps({'status': 'error', 'message': str(e)}), 500


def cleanup_backups():
    """Clean up old backups based on retention policy."""
    storage_client = storage.Client()
    bucket = storage_client.bucket(BUCKET_NAME)

    # Cleanup daily backups
    cleanup_daily(bucket)

    # Cleanup monthly backups
    cleanup_by_count(bucket, 'monthly', MONTHLY_RETENTION_COUNT)

    # Cleanup yearly backups
    cleanup_by_count(bucket, 'yearly', YEARLY_RETENTION_COUNT)


def cleanup_daily(bucket):
    """Remove daily backups older than retention period."""
    cutoff_date = datetime.now() - timedelta(days=DAILY_RETENTION_DAYS)
    prefix = f"{BACKUP_PREFIX}/daily/"

    blobs = bucket.list_blobs(prefix=prefix)
    deleted = 0

    for blob in blobs:
        if blob.time_created.replace(tzinfo=None) < cutoff_date:
            print(f"Deleting old daily backup: {blob.name}")
            blob.delete()
            deleted += 1

    print(f"Daily cleanup: deleted {deleted} backup(s)")


def cleanup_by_count(bucket, backup_type, keep_count):
    """Keep only the most recent N backups of a type."""
    prefix = f"{BACKUP_PREFIX}/{backup_type}/"

    blobs = list(bucket.list_blobs(prefix=prefix))
    blobs.sort(key=lambda x: x.time_created, reverse=True)

    deleted = 0
    for blob in blobs[keep_count:]:
        print(f"Deleting old {backup_type} backup: {blob.name}")
        blob.delete()
        deleted += 1

    print(f"{backup_type.capitalize()} cleanup: deleted {deleted} backup(s), kept {keep_count}")


def health_check(request):
    """Health check endpoint."""
    return json.dumps({'status': 'healthy'}), 200
PYTHON_EOF

    # Create requirements.txt
    cat > "${func_dir}/requirements.txt" << 'EOF'
google-cloud-storage>=2.0.0
google-api-python-client>=2.0.0
EOF

    log_info "Cloud Function source created at ${func_dir}"
}

# Deploy Cloud Function
deploy_function() {
    log_info "Deploying Cloud Function..."

    local func_dir="${SCRIPT_DIR}/cloud-function"

    gcloud functions deploy "${FUNCTION_NAME}" \
        --gen2 \
        --runtime=python311 \
        --region="${SCHEDULER_REGION}" \
        --source="${func_dir}" \
        --entry-point=create_backup \
        --trigger-http \
        --allow-unauthenticated=false \
        --set-env-vars="GCP_PROJECT_ID=${GCP_PROJECT_ID},SQL_INSTANCE_NAME=${SQL_INSTANCE_NAME},DATABASE_NAME=${DATABASE_NAME},GCS_BUCKET_NAME=${GCS_BUCKET_NAME},BACKUP_PREFIX=${BACKUP_PREFIX},DAILY_RETENTION_DAYS=${DAILY_RETENTION_DAYS:-3},MONTHLY_RETENTION_COUNT=${MONTHLY_RETENTION_COUNT:-1},YEARLY_RETENTION_COUNT=${YEARLY_RETENTION_COUNT:-1}" \
        --project="${GCP_PROJECT_ID}" \
        --memory=256MB \
        --timeout=540s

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

    # Grant Storage Admin role for the bucket
    gsutil iam ch "serviceAccount:${functions_sa}:objectAdmin" "gs://${GCS_BUCKET_NAME}" 2>/dev/null || true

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
    create_function_source
    setup_iam_permissions
    deploy_function
    create_scheduler_job

    show_summary
}

main "$@"
