#!/bin/bash
#
# Setup Secret Manager for PostgreSQL Backup Configuration
# Stores sensitive configuration in GCP Secret Manager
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

# Enable Secret Manager API
enable_api() {
    log_info "Enabling Secret Manager API..."
    gcloud services enable secretmanager.googleapis.com --project="${GCP_PROJECT_ID}"
    log_info "Secret Manager API enabled"
}

# Create or update a secret
create_or_update_secret() {
    local secret_id=$1
    local secret_value=$2
    local description=$3

    if [[ -z "${secret_value}" ]]; then
        log_warn "Skipping ${secret_id} - no value provided"
        return
    fi

    # Check if secret exists
    if gcloud secrets describe "${secret_id}" --project="${GCP_PROJECT_ID}" &>/dev/null; then
        log_info "Updating existing secret: ${secret_id}"
        echo -n "${secret_value}" | gcloud secrets versions add "${secret_id}" \
            --project="${GCP_PROJECT_ID}" \
            --data-file=-
    else
        log_info "Creating new secret: ${secret_id}"
        echo -n "${secret_value}" | gcloud secrets create "${secret_id}" \
            --project="${GCP_PROJECT_ID}" \
            --replication-policy="automatic" \
            --data-file=- \
            --labels="app=postgres-backup,managed-by=automation"
    fi

    log_info "Secret ${secret_id} configured successfully"
}

# Grant Cloud Function service account access to secrets
grant_access() {
    log_info "Granting Cloud Function access to secrets..."

    # Get project number for service account
    local project_number=$(gcloud projects describe "${GCP_PROJECT_ID}" --format="value(projectNumber)")
    local functions_sa="${project_number}-compute@developer.gserviceaccount.com"

    # List of secrets to grant access to
    local secrets=("postgres-backup-webhook-url" "postgres-backup-config")

    for secret_id in "${secrets[@]}"; do
        if gcloud secrets describe "${secret_id}" --project="${GCP_PROJECT_ID}" &>/dev/null; then
            gcloud secrets add-iam-policy-binding "${secret_id}" \
                --project="${GCP_PROJECT_ID}" \
                --member="serviceAccount:${functions_sa}" \
                --role="roles/secretmanager.secretAccessor" \
                --quiet 2>/dev/null || true
            log_info "Granted access to ${secret_id} for ${functions_sa}"
        fi
    done
}

# Interactive setup
interactive_setup() {
    echo ""
    log_info "=== Secret Manager Interactive Setup ==="
    echo ""

    # Google Chat Webhook URL
    if [[ -n "${GOOGLE_CHAT_WEBHOOK_URL}" ]]; then
        read -p "Use webhook URL from config.env? [Y/n]: " use_config
        if [[ "${use_config}" != "n" && "${use_config}" != "N" ]]; then
            create_or_update_secret "postgres-backup-webhook-url" "${GOOGLE_CHAT_WEBHOOK_URL}" "Google Chat webhook for backup notifications"
        fi
    else
        echo ""
        echo "Enter Google Chat Webhook URL (or press Enter to skip):"
        read -r webhook_url
        if [[ -n "${webhook_url}" ]]; then
            create_or_update_secret "postgres-backup-webhook-url" "${webhook_url}" "Google Chat webhook for backup notifications"
        fi
    fi
}

# Show summary
show_summary() {
    echo ""
    log_info "=== Secret Manager Setup Complete ==="
    echo ""
    echo "Created secrets:"
    gcloud secrets list --project="${GCP_PROJECT_ID}" --filter="labels.app=postgres-backup" --format="table(name,createTime)"
    echo ""
    echo "To view a secret value:"
    echo "  gcloud secrets versions access latest --secret=SECRET_NAME --project=${GCP_PROJECT_ID}"
    echo ""
    echo "To update a secret:"
    echo "  echo -n 'new_value' | gcloud secrets versions add SECRET_NAME --project=${GCP_PROJECT_ID} --data-file=-"
    echo ""
}

# Main execution
main() {
    log_info "=== PostgreSQL Backup Secret Manager Setup ==="

    # Validate configuration
    if [[ -z "${GCP_PROJECT_ID}" ]]; then
        log_error "GCP_PROJECT_ID is not set. Please configure config.env"
        exit 1
    fi

    # Set GCP project
    gcloud config set project "${GCP_PROJECT_ID}" --quiet

    # Run setup steps
    enable_api

    # Check for --non-interactive flag
    if [[ "$1" == "--non-interactive" ]]; then
        # Use values from config.env
        if [[ -n "${GOOGLE_CHAT_WEBHOOK_URL}" ]]; then
            create_or_update_secret "postgres-backup-webhook-url" "${GOOGLE_CHAT_WEBHOOK_URL}" "Google Chat webhook"
        fi
    else
        interactive_setup
    fi

    grant_access
    show_summary
}

main "$@"
