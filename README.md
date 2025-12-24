# GCP Automation Scripts

Collection of automation scripts for Google Cloud Platform operations.

## PostgreSQL Backup Automation

Automated backup solution for GCP Cloud SQL PostgreSQL instances with configurable retention policy, notifications, monitoring, and validation.

### Features

- **Automated backups** to Cloud Storage bucket
- **Retention policy**:
  - Daily backups: last 3 days
  - Monthly backups: 1 (end of month)
  - Yearly backups: 1 (end of year)
- **Cloud Scheduler integration** for fully automated backups
- **Cleanup automation** removes old backups based on retention policy
- **Google Chat notifications** for backup success/failure
- **Backup validation** with integrity checks
- **Cloud Monitoring** dashboard and alerting
- **Secret Manager** integration for secure configuration

### Architecture

```
┌─────────────────┐    HTTP Trigger    ┌──────────────────┐
│ Cloud Scheduler │ ──────────────────►│  Cloud Function  │
│ (2:00 AM UTC)   │                    │ (postgres-backup)│
└─────────────────┘                    └────────┬─────────┘
                                                │
                    ┌───────────────────────────┼───────────────────────────┐
                    │                           │                           │
                    ▼                           ▼                           ▼
           ┌────────────────┐         ┌─────────────────┐         ┌─────────────────┐
           │   Cloud SQL    │         │  Cloud Storage  │         │  Google Chat    │
           │   (Export)     │         │  (Backup Files) │         │  (Notifications)│
           └────────────────┘         └─────────────────┘         └─────────────────┘
```

### Directory Structure

```
postgres-backup/
├── backup.sh              # Manual backup script
├── cleanup.sh             # Retention cleanup script
├── setup-scheduler.sh     # Cloud Scheduler & Function deployment
├── setup-secrets.sh       # Secret Manager configuration
├── validate-backup.sh     # Backup validation script
├── config.env.example     # Configuration template
├── cloud-function/        # Cloud Function source
│   ├── main.py
│   └── requirements.txt
└── monitoring/            # Cloud Monitoring setup
    ├── setup-monitoring.sh
    └── dashboard.json
```

### Quick Start

#### 1. Prerequisites

- Google Cloud SDK (`gcloud`) installed and configured
- GCP Project with Cloud SQL PostgreSQL instance
- Cloud Storage bucket for backups
- Required permissions:
  - `cloudsql.admin`
  - `storage.objectAdmin` on the backup bucket
  - `secretmanager.admin` (for Secret Manager setup)

#### 2. Configuration

```bash
cd postgres-backup

# Copy and edit configuration
cp config.env.example config.env
nano config.env
```

Required settings in `config.env`:

```bash
GCP_PROJECT_ID="picasso-376013"
SQL_INSTANCE_NAME="storeis"
DATABASE_NAME="storeis"
GCS_BUCKET_NAME="picasso-postgres-backups"
SCHEDULER_REGION="europe-west1"
```

Optional notification settings:

```bash
# Google Chat webhook (or use Secret Manager)
GOOGLE_CHAT_WEBHOOK_URL="https://chat.googleapis.com/v1/spaces/..."

# Email for Cloud Monitoring alerts
ALERT_EMAIL="your-email@example.com"
```

#### 3. Setup Secret Manager (Recommended)

Store sensitive configuration securely:

```bash
./setup-secrets.sh
```

This will prompt you for the Google Chat webhook URL and store it in Secret Manager.

#### 4. Deploy Automated Backups

```bash
./setup-scheduler.sh
```

This creates:
- Cloud Function for backup execution
- Cloud Scheduler job (default: daily at 2:00 AM UTC)

#### 5. Setup Monitoring (Optional)

```bash
./monitoring/setup-monitoring.sh your-email@example.com
```

This creates:
- Cloud Monitoring dashboard
- Alert policies for failures and missing backups
- Log-based metrics

#### 6. Manual Backup

Run a manual backup:

```bash
./backup.sh
```

### Google Chat Notifications

Notifications are sent to Google Chat when backups complete or fail.

#### Creating a Webhook

1. Open Google Chat
2. Go to the desired Space
3. Click Space name → **Apps & integrations** → **Webhooks**
4. Click **Create webhook**
5. Name it "PostgreSQL Backup" and copy the URL

#### Success Notification

```
✅ PostgreSQL Backup Successful
━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Database:     storeis
Instance:     storeis
Backup Type:  DAILY
Size:         125.50 MB
Duration:     45.2 seconds
Location:     gs://bucket/postgres-backups/daily/2024/12/...
```

#### Failure Notification

```
❌ PostgreSQL Backup Failed
━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Database:     storeis
Instance:     storeis
Error:        Export operation failed: Permission denied
Timestamp:    2024-12-24 02:00:15 UTC
```

### Backup Validation

Validate backup integrity:

```bash
# Validate latest backups of each type
./validate-backup.sh --latest

# Validate specific backup type
./validate-backup.sh --daily

# Deep validation (downloads and tests gzip)
./validate-backup.sh --daily --deep

# Validate specific file
./validate-backup.sh --path gs://bucket/postgres-backups/daily/2024/12/backup.sql.gz

# Show backup summary
./validate-backup.sh --summary
```

### Cloud Monitoring

After running `monitoring/setup-monitoring.sh`, you'll have:

| Alert | Trigger | Action |
|-------|---------|--------|
| Backup Failure | Cloud Function error | Immediate notification |
| Missing Backup | No backup in 25 hours | Notification |

View dashboard: [Cloud Monitoring Console](https://console.cloud.google.com/monitoring/dashboards)

### Retention Policy

| Type    | Retention           | Description                    |
|---------|---------------------|--------------------------------|
| Daily   | 3 days              | Rolling 3-day window           |
| Monthly | 1 backup            | Last day of each month         |
| Yearly  | 1 backup            | December 31st                  |

Customize retention in `config.env`:

```bash
DAILY_RETENTION_DAYS=3
MONTHLY_RETENTION_COUNT=1
YEARLY_RETENTION_COUNT=1
```

### Backup Storage Structure

Backups are organized in Cloud Storage:

```
gs://your-bucket/postgres-backups/
├── daily/
│   └── 2024/12/
│       ├── storeis_daily_20241222_020000.sql.gz
│       ├── storeis_daily_20241223_020000.sql.gz
│       └── storeis_daily_20241224_020000.sql.gz
├── monthly/
│   └── 2024/11/
│       └── storeis_monthly_20241130_020000.sql.gz
└── yearly/
    └── 2023/12/
        └── storeis_yearly_20231231_020000.sql.gz
```

### Scripts Reference

#### backup.sh

Main backup script that:
- Determines backup type (daily/monthly/yearly) based on date
- Exports database to Cloud Storage
- Triggers cleanup after backup

```bash
./backup.sh
```

#### cleanup.sh

Manages backup retention:

```bash
# Run cleanup
./cleanup.sh

# Show backup status only
./cleanup.sh --status
```

#### setup-scheduler.sh

Deploys automated backup infrastructure:

```bash
./setup-scheduler.sh
```

After setup, manage the scheduler:

```bash
# Manually trigger backup
gcloud scheduler jobs run postgres-backup-daily --location=europe-west1

# View job status
gcloud scheduler jobs describe postgres-backup-daily --location=europe-west1

# Pause scheduled backups
gcloud scheduler jobs pause postgres-backup-daily --location=europe-west1

# Resume scheduled backups
gcloud scheduler jobs resume postgres-backup-daily --location=europe-west1
```

#### setup-secrets.sh

Configure Secret Manager for sensitive data:

```bash
# Interactive mode
./setup-secrets.sh

# Non-interactive (uses config.env values)
./setup-secrets.sh --non-interactive
```

#### validate-backup.sh

Validate backup files:

```bash
./validate-backup.sh --latest
./validate-backup.sh --daily --deep
```

### Restore from Backup

To restore a backup:

```bash
# Download backup
gsutil cp gs://your-bucket/postgres-backups/daily/2024/12/storeis_daily_20241224_020000.sql.gz ./

# Decompress
gunzip storeis_daily_20241224_020000.sql.gz

# Import to Cloud SQL
gcloud sql import sql storeis gs://your-bucket/path/to/backup.sql \
    --database=storeis \
    --project=picasso-376013
```

### Troubleshooting

**Export fails with permission error:**
```bash
# Grant SQL service account access to bucket
SQL_SA=$(gcloud sql instances describe INSTANCE_NAME --format="value(serviceAccountEmailAddress)")
gsutil iam ch serviceAccount:${SQL_SA}:objectAdmin gs://BUCKET_NAME
```

**Cloud Scheduler job not running:**
```bash
# Check job status
gcloud scheduler jobs describe JOB_NAME --location=REGION

# View Cloud Function logs
gcloud functions logs read postgres-backup-function --region=REGION
```

**Secret Manager access denied:**
```bash
# Grant Cloud Function access to secrets
./setup-secrets.sh
```

**No notifications received:**
```bash
# Check webhook URL is set
gcloud functions describe postgres-backup-function --region=europe-west1 \
    --format="value(serviceConfig.environmentVariables)"

# Or check Secret Manager
gcloud secrets versions access latest --secret=postgres-backup-webhook-url
```

### Cost Estimation

| Resource | Price | Example (100 GB DB, daily) |
|----------|-------|---------------------------|
| Cloud SQL Export | Free (included) | $0 |
| Cloud Storage | ~$0.02/GB/month (Standard) | ~$6/month for 3 daily + 1 monthly |
| Cloud Function | 2M invocations free/month | ~$0 (30/month) |
| Cloud Scheduler | 3 jobs free/month | ~$0 |
| Secret Manager | 10K access free/month | ~$0 |

**Estimated total: $5-15/month** depending on database size and retention policy.

### License

MIT

