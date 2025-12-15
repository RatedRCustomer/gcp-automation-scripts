# GCP Automation Scripts

Collection of automation scripts for Google Cloud Platform operations.

## PostgreSQL Backup Automation

Automated backup solution for GCP Cloud SQL PostgreSQL instances with configurable retention policy.

### Features

- **Automated backups** to Cloud Storage bucket
- **Retention policy**:
  - Daily backups: last 3 days
  - Monthly backups: 1 (end of month)
  - Yearly backups: 1 (end of year)
- **Cloud Scheduler integration** for fully automated backups
- **Cleanup automation** removes old backups based on retention policy

### Directory Structure

```
postgres-backup/
├── backup.sh              # Main backup script
├── cleanup.sh             # Retention cleanup script
├── setup-scheduler.sh     # Cloud Scheduler setup
├── config.env.example     # Configuration template
└── cloud-function/        # Generated Cloud Function source
    ├── main.py
    └── requirements.txt
```

### Quick Start

#### 1. Prerequisites

- Google Cloud SDK (`gcloud`) installed and configured
- GCP Project with Cloud SQL PostgreSQL instance
- Cloud Storage bucket for backups
- Required permissions:
  - `cloudsql.admin`
  - `storage.objectAdmin` on the backup bucket

#### 2. Configuration

```bash
cd postgres-backup

# Copy and edit configuration
cp config.env.example config.env
nano config.env
```

Required settings in `config.env`:

```bash
GCP_PROJECT_ID="your-gcp-project-id"
SQL_INSTANCE_NAME="your-postgres-instance"
DATABASE_NAME="your-database-name"
GCS_BUCKET_NAME="your-backup-bucket"
```

#### 3. Manual Backup

Run a manual backup:

```bash
./backup.sh
```

#### 4. Automated Backups with Cloud Scheduler

Set up automated daily backups:

```bash
./setup-scheduler.sh
```

This creates:
- Cloud Function for backup execution
- Cloud Scheduler job (default: daily at 2:00 AM UTC)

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
│       ├── mydb_daily_20241213_020000.sql.gz
│       ├── mydb_daily_20241214_020000.sql.gz
│       └── mydb_daily_20241215_020000.sql.gz
├── monthly/
│   └── 2024/11/
│       └── mydb_monthly_20241130_020000.sql.gz
└── yearly/
    └── 2023/12/
        └── mydb_yearly_20231231_020000.sql.gz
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
gcloud scheduler jobs run postgres-backup-daily --location=us-central1

# View job status
gcloud scheduler jobs describe postgres-backup-daily --location=us-central1

# Pause scheduled backups
gcloud scheduler jobs pause postgres-backup-daily --location=us-central1

# Resume scheduled backups
gcloud scheduler jobs resume postgres-backup-daily --location=us-central1
```

### Restore from Backup

To restore a backup:

```bash
# Download backup
gsutil cp gs://your-bucket/postgres-backups/daily/2024/12/mydb_daily_20241215_020000.sql.gz ./

# Decompress
gunzip mydb_daily_20241215_020000.sql.gz

# Import to Cloud SQL
gcloud sql import sql your-instance gs://your-bucket/path/to/backup.sql \
    --database=your-database \
    --project=your-project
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

### License

MIT
