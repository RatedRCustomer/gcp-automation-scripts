#!/bin/bash
#
# Setup Cloud Monitoring for PostgreSQL Backups
# Creates alerting policies and notification channels
#

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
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

# Monitoring configuration
FUNCTION_NAME=${FUNCTION_NAME:-"postgres-backup-function"}
SCHEDULER_REGION=${SCHEDULER_REGION:-"europe-west1"}
ALERT_EMAIL=${ALERT_EMAIL:-""}

# Enable required APIs
enable_apis() {
    log_info "Enabling monitoring APIs..."
    gcloud services enable monitoring.googleapis.com --project="${GCP_PROJECT_ID}"
    gcloud services enable logging.googleapis.com --project="${GCP_PROJECT_ID}"
    log_info "APIs enabled"
}

# Create email notification channel
create_email_notification_channel() {
    local email=$1
    
    if [[ -z "${email}" ]]; then
        log_warn "No email provided, skipping email notification channel"
        return
    fi
    
    log_info "Creating email notification channel for ${email}..."
    
    # Check if channel already exists
    local existing=$(gcloud alpha monitoring channels list \
        --project="${GCP_PROJECT_ID}" \
        --filter="type=email AND labels.email_address=${email}" \
        --format="value(name)" 2>/dev/null | head -1)
    
    if [[ -n "${existing}" ]]; then
        log_info "Email notification channel already exists: ${existing}"
        echo "${existing}"
        return
    fi
    
    # Create new channel
    local channel_config=$(cat <<EOF
{
  "type": "email",
  "displayName": "PostgreSQL Backup Alerts - ${email}",
  "labels": {
    "email_address": "${email}"
  }
}
EOF
)
    
    local channel_name=$(echo "${channel_config}" | gcloud alpha monitoring channels create \
        --project="${GCP_PROJECT_ID}" \
        --channel-content-from-file=- \
        --format="value(name)" 2>/dev/null)
    
    log_info "Created notification channel: ${channel_name}"
    echo "${channel_name}"
}

# Create Google Chat webhook notification channel
create_webhook_notification_channel() {
    local webhook_url=$1
    
    if [[ -z "${webhook_url}" ]]; then
        log_warn "No webhook URL provided, skipping webhook notification channel"
        return
    fi
    
    log_info "Creating Google Chat webhook notification channel..."
    
    # Check if channel already exists
    local existing=$(gcloud alpha monitoring channels list \
        --project="${GCP_PROJECT_ID}" \
        --filter="type=webhook_tokenauth AND displayName~'PostgreSQL Backup'" \
        --format="value(name)" 2>/dev/null | head -1)
    
    if [[ -n "${existing}" ]]; then
        log_info "Webhook notification channel already exists: ${existing}"
        echo "${existing}"
        return
    fi
    
    # Create new webhook channel
    local channel_config=$(cat <<EOF
{
  "type": "webhook_tokenauth",
  "displayName": "PostgreSQL Backup Alerts - Google Chat",
  "labels": {
    "url": "${webhook_url}"
  }
}
EOF
)
    
    local channel_name=$(echo "${channel_config}" | gcloud alpha monitoring channels create \
        --project="${GCP_PROJECT_ID}" \
        --channel-content-from-file=- \
        --format="value(name)" 2>/dev/null)
    
    if [[ -n "${channel_name}" ]]; then
        log_info "Created webhook notification channel: ${channel_name}"
        echo "${channel_name}"
    else
        log_warn "Could not create webhook channel (may require manual setup)"
    fi
}

# Create alert policy for backup failures
create_failure_alert() {
    local notification_channel=$1
    local policy_name="postgres-backup-failure-alert"
    
    log_info "Creating backup failure alert policy..."
    
    # Check if policy exists
    local existing=$(gcloud alpha monitoring policies list \
        --project="${GCP_PROJECT_ID}" \
        --filter="displayName='${policy_name}'" \
        --format="value(name)" 2>/dev/null | head -1)
    
    if [[ -n "${existing}" ]]; then
        log_info "Alert policy already exists, updating..."
        gcloud alpha monitoring policies delete "${existing}" --project="${GCP_PROJECT_ID}" --quiet 2>/dev/null || true
    fi
    
    local channels_json="[]"
    if [[ -n "${notification_channel}" ]]; then
        # Format comma-separated string into JSON array
        channels_json="["
        local IFS=','
        for channel in ${notification_channel}; do
            channels_json="${channels_json}\"${channel}\","
        done
        # Remove trailing comma
        channels_json="${channels_json%,}"
        channels_json="${channels_json}]"
    fi
    
    # Create policy for Cloud Function errors
    local policy_config=$(cat <<EOF
{
  "displayName": "${policy_name}",
  "documentation": {
    "content": "PostgreSQL backup Cloud Function has failed. Check Cloud Function logs for details:\\n\\ngcloud functions logs read ${FUNCTION_NAME} --region=${SCHEDULER_REGION} --project=${GCP_PROJECT_ID}",
    "mimeType": "text/markdown"
  },
  "conditions": [
    {
      "displayName": "Cloud Function Execution Errors",
      "conditionThreshold": {
        "filter": "resource.type=\\"cloud_function\\" AND resource.labels.function_name=\\"${FUNCTION_NAME}\\" AND metric.type=\\"cloudfunctions.googleapis.com/function/execution_count\\" AND metric.labels.status!=\\"ok\\"",
        "comparison": "COMPARISON_GT",
        "thresholdValue": 0,
        "duration": "0s",
        "aggregations": [
          {
            "alignmentPeriod": "300s",
            "perSeriesAligner": "ALIGN_SUM"
          }
        ],
        "trigger": {
          "count": 1
        }
      }
    }
  ],
  "alertStrategy": {
    "autoClose": "604800s"
  },
  "combiner": "OR",
  "enabled": true,
  "notificationChannels": ${channels_json}
}
EOF
)
    
    echo "${policy_config}" | gcloud alpha monitoring policies create \
        --project="${GCP_PROJECT_ID}" \
        --policy-from-file=- \
        --quiet
    
    log_info "Created failure alert policy"
}

# Create alert for no backup in 25 hours
create_no_backup_alert() {
    local notification_channel=$1
    local policy_name="postgres-backup-missing-alert"
    
    log_info "Creating missing backup alert policy..."
    
    # Check if policy exists
    local existing=$(gcloud alpha monitoring policies list \
        --project="${GCP_PROJECT_ID}" \
        --filter="displayName='${policy_name}'" \
        --format="value(name)" 2>/dev/null | head -1)
    
    if [[ -n "${existing}" ]]; then
        log_info "Alert policy already exists, updating..."
        gcloud alpha monitoring policies delete "${existing}" --project="${GCP_PROJECT_ID}" --quiet 2>/dev/null || true
    fi
    
    local channels_json="[]"
    if [[ -n "${notification_channel}" ]]; then
        # Format comma-separated string into JSON array
        channels_json="["
        local IFS=','
        for channel in ${notification_channel}; do
            channels_json="${channels_json}\"${channel}\","
        done
        # Remove trailing comma
        channels_json="${channels_json%,}"
        channels_json="${channels_json}]"
    fi
    
    # Alert if no successful executions in 25 hours (allows for schedule drift)
    local policy_config=$(cat <<EOF
{
  "displayName": "${policy_name}",
  "documentation": {
    "content": "No PostgreSQL backup has run successfully in the last 25 hours.\\n\\nCheck Cloud Scheduler status:\\ngcloud scheduler jobs describe ${SCHEDULER_JOB_NAME:-postgres-backup-daily} --location=${SCHEDULER_REGION} --project=${GCP_PROJECT_ID}",
    "mimeType": "text/markdown"
  },
  "conditions": [
    {
      "displayName": "No successful backup executions (24h)",
      "conditionThreshold": {
        "filter": "resource.type=\"cloud_function\" AND resource.labels.function_name=\"${FUNCTION_NAME}\" AND metric.type=\"cloudfunctions.googleapis.com/function/execution_count\" AND metric.labels.status=\"ok\"",
        "comparison": "COMPARISON_LT",
        "thresholdValue": 1,
        "duration": "0s",
        "aggregations": [
          {
            "alignmentPeriod": "86400s",
            "perSeriesAligner": "ALIGN_SUM",
            "crossSeriesReducer": "REDUCE_SUM"
          }
        ],
        "trigger": {
          "count": 1
        }
      }
    }
  ],
  "alertStrategy": {
    "autoClose": "86400s"
  },
  "combiner": "OR",
  "enabled": true,
  "notificationChannels": ${channels_json}
}
EOF
)
    
    echo "${policy_config}" | gcloud alpha monitoring policies create \
        --project="${GCP_PROJECT_ID}" \
        --policy-from-file=- \
        --quiet
    
    log_info "Created missing backup alert policy"
}

# Create log-based metric for backup success
create_log_metrics() {
    log_info "Creating log-based metrics..."
    
    # Backup success metric
    gcloud logging metrics create "postgres_backup_success" \
        --project="${GCP_PROJECT_ID}" \
        --description="PostgreSQL backup successful completions" \
        --log-filter="resource.type=\"cloud_function\" AND resource.labels.function_name=\"${FUNCTION_NAME}\" AND jsonPayload.message=\"backup_completed\" AND jsonPayload.status=\"success\"" \
        2>/dev/null || log_info "Metric postgres_backup_success already exists"
    
    # Backup failure metric
    gcloud logging metrics create "postgres_backup_failure" \
        --project="${GCP_PROJECT_ID}" \
        --description="PostgreSQL backup failures" \
        --log-filter="resource.type=\"cloud_function\" AND resource.labels.function_name=\"${FUNCTION_NAME}\" AND severity>=ERROR" \
        2>/dev/null || log_info "Metric postgres_backup_failure already exists"
    
    log_info "Log-based metrics configured"
}

# Deploy monitoring dashboard
deploy_dashboard() {
    log_info "Deploying monitoring dashboard..."
    
    local dashboard_file="${SCRIPT_DIR}/monitoring/dashboard.json"
    
    if [[ ! -f "${dashboard_file}" ]]; then
        log_warn "Dashboard file not found: ${dashboard_file}"
        return
    fi
    
    # Check if dashboard exists
    local existing=$(gcloud monitoring dashboards list \
        --project="${GCP_PROJECT_ID}" \
        --filter="displayName='PostgreSQL Backup Monitoring'" \
        --format="value(name)" 2>/dev/null | head -1)
    
    if [[ -n "${existing}" ]]; then
        log_info "Dashboard already exists, updating..."
        gcloud monitoring dashboards update "${existing}" \
            --project="${GCP_PROJECT_ID}" \
            --config-from-file="${dashboard_file}" \
            --quiet 2>/dev/null || true
    else
        gcloud monitoring dashboards create \
            --project="${GCP_PROJECT_ID}" \
            --config-from-file="${dashboard_file}" \
            --quiet
    fi
    
    log_info "Dashboard deployed"
}

# Show summary
show_summary() {
    echo ""
    log_info "=== Monitoring Setup Complete ==="
    echo ""
    echo "Alert Policies:"
    gcloud alpha monitoring policies list \
        --project="${GCP_PROJECT_ID}" \
        --filter="displayName~'postgres-backup'" \
        --format="table(displayName,enabled,conditions.displayName:label='Condition')" 2>/dev/null || echo "  None found"
    
    echo ""
    echo "Notification Channels:"
    gcloud alpha monitoring channels list \
        --project="${GCP_PROJECT_ID}" \
        --filter="displayName~'PostgreSQL Backup'" \
        --format="table(displayName,type)" 2>/dev/null || echo "  None configured"
    
    echo ""
    echo "Log-based Metrics:"
    gcloud logging metrics list \
        --project="${GCP_PROJECT_ID}" \
        --filter="name~'postgres_backup'" \
        --format="table(name,description)" 2>/dev/null || echo "  None found"
    
    echo ""
    echo "Dashboards:"
    gcloud monitoring dashboards list \
        --project="${GCP_PROJECT_ID}" \
        --filter="displayName~'PostgreSQL'" \
        --format="table(displayName)" 2>/dev/null || echo "  None found"
    
    echo ""
    echo "To view dashboard:"
    echo "  https://console.cloud.google.com/monitoring/dashboards?project=${GCP_PROJECT_ID}"
    echo ""
}

# Main execution
main() {
    log_info "=== PostgreSQL Backup Monitoring Setup ==="

    # Validate configuration
    if [[ -z "${GCP_PROJECT_ID}" ]]; then
        log_error "GCP_PROJECT_ID is not set. Please configure config.env"
        exit 1
    fi

    # Set GCP project
    gcloud config set project "${GCP_PROJECT_ID}" --quiet

    # Enable APIs
    enable_apis

    # Collect notification channels
    local notification_channels=()

    # Create email notification channel if provided
    if [[ -n "${ALERT_EMAIL}" ]]; then
        local email_channel=$(create_email_notification_channel "${ALERT_EMAIL}")
        if [[ -n "${email_channel}" ]]; then
            notification_channels+=("${email_channel}")
        fi
    elif [[ -n "$1" && "$1" != "--"* ]]; then
        local email_channel=$(create_email_notification_channel "$1")
        if [[ -n "${email_channel}" ]]; then
            notification_channels+=("${email_channel}")
        fi
    fi

    # Create Google Chat webhook notification channel if provided
    if [[ -n "${GOOGLE_CHAT_WEBHOOK_URL}" ]]; then
        local webhook_channel=$(create_webhook_notification_channel "${GOOGLE_CHAT_WEBHOOK_URL}")
        if [[ -n "${webhook_channel}" ]]; then
            notification_channels+=("${webhook_channel}")
        fi
    fi

    # Build notification channels string for alert policies
    local channels_str=""
    for channel in "${notification_channels[@]}"; do
        if [[ -n "${channels_str}" ]]; then
            channels_str="${channels_str},${channel}"
        else
            channels_str="${channel}"
        fi
    done

    # Create log-based metrics
    create_log_metrics

    # Create alert policies with all notification channels
    create_failure_alert "${channels_str}"
    create_no_backup_alert "${channels_str}"

    # Deploy dashboard
    deploy_dashboard

    show_summary
}

main "$@"
