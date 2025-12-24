"""
GCP Cloud SQL PostgreSQL Backup Cloud Function

This module handles automated PostgreSQL backups to Cloud Storage with:
- Daily/Monthly/Yearly backup rotation
- Retention policy management
- Backup validation
- Google Chat notifications
- Secret Manager integration
"""

import os
import json
import time
import requests
from datetime import datetime, timedelta
from typing import Optional, Tuple

from google.cloud import storage
from google.cloud import secretmanager
from googleapiclient import discovery
from googleapiclient.errors import HttpError


# ============================================
# Configuration
# ============================================

def get_config() -> dict:
    """Get configuration from environment variables or Secret Manager."""
    config = {
        'project_id': os.environ.get('GCP_PROJECT_ID'),
        'instance_name': os.environ.get('SQL_INSTANCE_NAME'),
        'database_name': os.environ.get('DATABASE_NAME'),
        'bucket_name': os.environ.get('GCS_BUCKET_NAME'),
        'backup_prefix': os.environ.get('BACKUP_PREFIX', 'postgres-backups'),
        'daily_retention_days': int(os.environ.get('DAILY_RETENTION_DAYS', 3)),
        'monthly_retention_count': int(os.environ.get('MONTHLY_RETENTION_COUNT', 1)),
        'yearly_retention_count': int(os.environ.get('YEARLY_RETENTION_COUNT', 1)),
        'webhook_url': os.environ.get('GOOGLE_CHAT_WEBHOOK_URL', ''),
        'notify_on_success': os.environ.get('NOTIFY_ON_SUCCESS', 'true').lower() == 'true',
        'notify_on_failure': os.environ.get('NOTIFY_ON_FAILURE', 'true').lower() == 'true',
    }
    
    # Try to get webhook URL from Secret Manager if not in env
    if not config['webhook_url']:
        config['webhook_url'] = get_secret('postgres-backup-webhook-url')
    
    return config


def get_secret(secret_id: str) -> str:
    """Retrieve secret from Secret Manager."""
    try:
        project_id = os.environ.get('GCP_PROJECT_ID')
        if not project_id:
            return ''
        
        client = secretmanager.SecretManagerServiceClient()
        name = f"projects/{project_id}/secrets/{secret_id}/versions/latest"
        response = client.access_secret_version(request={"name": name})
        return response.payload.data.decode("UTF-8")
    except Exception as e:
        print(f"Could not retrieve secret {secret_id}: {e}")
        return ''


# ============================================
# Backup Type Determination
# ============================================

def get_backup_type() -> str:
    """Determine backup type based on current date."""
    today = datetime.now()
    
    # Check if last day of year (December 31)
    if today.month == 12 and today.day == 31:
        return 'yearly'
    
    # Check if last day of month
    next_day = today + timedelta(days=1)
    if next_day.month != today.month:
        return 'monthly'
    
    return 'daily'


# ============================================
# Backup Creation
# ============================================

def create_backup(request) -> Tuple[str, int]:
    """
    Cloud Function entry point for creating backups.
    
    Args:
        request: HTTP request object
        
    Returns:
        Tuple of (response_json, status_code)
    """
    config = get_config()
    start_time = time.time()
    
    try:
        backup_type = get_backup_type()
        timestamp = datetime.now().strftime('%Y%m%d_%H%M%S')
        date_folder = datetime.now().strftime('%Y/%m')
        
        filename = f"{config['database_name']}_{backup_type}_{timestamp}.sql.gz"
        gcs_uri = f"gs://{config['bucket_name']}/{config['backup_prefix']}/{backup_type}/{date_folder}/{filename}"
        
        print(f"Starting {backup_type} backup: {gcs_uri}")
        
        # Create SQL Admin API client
        service = discovery.build('sqladmin', 'v1')
        
        # Export request body
        export_body = {
            'exportContext': {
                'kind': 'sql#exportContext',
                'fileType': 'SQL',
                'uri': gcs_uri,
                'databases': [config['database_name']],
                'offload': True
            }
        }
        
        # Execute export
        export_request = service.instances().export(
            project=config['project_id'],
            instance=config['instance_name'],
            body=export_body
        )
        response = export_request.execute()
        operation_name = response.get('name')
        
        print(f"Export operation started: {operation_name}")
        
        # Wait for operation to complete
        operation_result = wait_for_operation(
            service, 
            config['project_id'], 
            operation_name
        )
        
        duration = time.time() - start_time
        
        # Validate backup
        validation_result = validate_backup_file(
            config['bucket_name'],
            f"{config['backup_prefix']}/{backup_type}/{date_folder}/{filename}"
        )
        
        if not validation_result['valid']:
            raise Exception(f"Backup validation failed: {validation_result['error']}")
        
        # Run cleanup after backup
        cleanup_result = cleanup_backups(config)
        
        # Send success notification
        result = {
            'status': 'success',
            'backup_type': backup_type,
            'uri': gcs_uri,
            'operation': operation_name,
            'duration_seconds': round(duration, 2),
            'size_bytes': validation_result.get('size', 0),
            'cleanup': cleanup_result
        }
        
        if config['notify_on_success']:
            send_notification(config, result, success=True)
        
        # Log metrics for Cloud Monitoring
        log_backup_metrics(result)
        
        return json.dumps(result), 200
        
    except HttpError as e:
        error_msg = str(e)
        print(f"HTTP Error: {error_msg}")
        
        if config['notify_on_failure']:
            send_notification(config, {'error': error_msg}, success=False)
        
        return json.dumps({'status': 'error', 'message': error_msg}), 500
        
    except Exception as e:
        error_msg = str(e)
        print(f"Error: {error_msg}")
        
        if config['notify_on_failure']:
            send_notification(config, {'error': error_msg}, success=False)
        
        return json.dumps({'status': 'error', 'message': error_msg}), 500


def wait_for_operation(service, project_id: str, operation_name: str, timeout: int = 600) -> dict:
    """Wait for a Cloud SQL operation to complete."""
    start_time = time.time()
    
    while True:
        result = service.operations().get(
            project=project_id,
            operation=operation_name
        ).execute()
        
        if result['status'] == 'DONE':
            if 'error' in result:
                raise Exception(f"Operation failed: {result['error']}")
            return result
        
        if time.time() - start_time > timeout:
            raise Exception(f"Operation timed out after {timeout} seconds")
        
        time.sleep(10)


# ============================================
# Backup Validation
# ============================================

def validate_backup_file(bucket_name: str, blob_path: str) -> dict:
    """
    Validate that backup file exists and has content.
    
    Returns:
        dict with 'valid', 'size', and optionally 'error'
    """
    try:
        storage_client = storage.Client()
        bucket = storage_client.bucket(bucket_name)
        blob = bucket.blob(blob_path)
        
        # Check if blob exists
        if not blob.exists():
            return {'valid': False, 'error': 'Backup file does not exist'}
        
        # Reload to get metadata
        blob.reload()
        
        # Check file size
        if blob.size == 0:
            return {'valid': False, 'error': 'Backup file is empty (0 bytes)'}
        
        # Minimum expected size for a valid SQL dump (header at least)
        if blob.size < 100:
            return {'valid': False, 'error': f'Backup file suspiciously small ({blob.size} bytes)'}
        
        print(f"Backup validated: {blob_path} ({blob.size} bytes)")
        
        return {
            'valid': True,
            'size': blob.size,
            'md5_hash': blob.md5_hash,
            'created': blob.time_created.isoformat() if blob.time_created else None
        }
        
    except Exception as e:
        return {'valid': False, 'error': str(e)}


# ============================================
# Cleanup / Retention
# ============================================

def cleanup_backups(config: dict) -> dict:
    """Clean up old backups based on retention policy."""
    storage_client = storage.Client()
    bucket = storage_client.bucket(config['bucket_name'])
    
    results = {
        'daily': cleanup_daily(bucket, config),
        'monthly': cleanup_by_count(bucket, config, 'monthly', config['monthly_retention_count']),
        'yearly': cleanup_by_count(bucket, config, 'yearly', config['yearly_retention_count'])
    }
    
    return results


def cleanup_daily(bucket, config: dict) -> dict:
    """Remove daily backups older than retention period."""
    cutoff_date = datetime.now() - timedelta(days=config['daily_retention_days'])
    prefix = f"{config['backup_prefix']}/daily/"
    
    blobs = bucket.list_blobs(prefix=prefix)
    deleted = 0
    
    for blob in blobs:
        if blob.time_created.replace(tzinfo=None) < cutoff_date:
            print(f"Deleting old daily backup: {blob.name}")
            blob.delete()
            deleted += 1
    
    print(f"Daily cleanup: deleted {deleted} backup(s)")
    return {'deleted': deleted, 'retention_days': config['daily_retention_days']}


def cleanup_by_count(bucket, config: dict, backup_type: str, keep_count: int) -> dict:
    """Keep only the most recent N backups of a type."""
    prefix = f"{config['backup_prefix']}/{backup_type}/"
    
    blobs = list(bucket.list_blobs(prefix=prefix))
    blobs.sort(key=lambda x: x.time_created, reverse=True)
    
    deleted = 0
    for blob in blobs[keep_count:]:
        print(f"Deleting old {backup_type} backup: {blob.name}")
        blob.delete()
        deleted += 1
    
    print(f"{backup_type.capitalize()} cleanup: deleted {deleted} backup(s), kept {keep_count}")
    return {'deleted': deleted, 'kept': keep_count}


# ============================================
# Notifications
# ============================================

def send_notification(config: dict, result: dict, success: bool) -> None:
    """Send notification to Google Chat webhook."""
    webhook_url = config.get('webhook_url')
    
    if not webhook_url:
        print("No webhook URL configured, skipping notification")
        return
    
    try:
        if success:
            message = create_success_message(config, result)
        else:
            message = create_failure_message(config, result)
        
        response = requests.post(
            webhook_url,
            json=message,
            headers={'Content-Type': 'application/json'}
        )
        response.raise_for_status()
        print(f"Notification sent successfully")
        
    except Exception as e:
        print(f"Failed to send notification: {e}")


def create_success_message(config: dict, result: dict) -> dict:
    """Create Google Chat message for successful backup."""
    size_mb = result.get('size_bytes', 0) / (1024 * 1024)
    
    return {
        "cards": [{
            "header": {
                "title": "✅ PostgreSQL Backup Successful",
                "subtitle": f"{config['database_name']} ({result.get('backup_type', 'daily')})"
            },
            "sections": [{
                "widgets": [
                    {
                        "keyValue": {
                            "topLabel": "Database",
                            "content": config['database_name']
                        }
                    },
                    {
                        "keyValue": {
                            "topLabel": "Instance",
                            "content": config['instance_name']
                        }
                    },
                    {
                        "keyValue": {
                            "topLabel": "Backup Type",
                            "content": result.get('backup_type', 'daily').upper()
                        }
                    },
                    {
                        "keyValue": {
                            "topLabel": "Size",
                            "content": f"{size_mb:.2f} MB"
                        }
                    },
                    {
                        "keyValue": {
                            "topLabel": "Duration",
                            "content": f"{result.get('duration_seconds', 0):.1f} seconds"
                        }
                    },
                    {
                        "keyValue": {
                            "topLabel": "Location",
                            "content": result.get('uri', 'N/A'),
                            "contentMultiline": True
                        }
                    }
                ]
            }]
        }]
    }


def create_failure_message(config: dict, result: dict) -> dict:
    """Create Google Chat message for failed backup."""
    return {
        "cards": [{
            "header": {
                "title": "❌ PostgreSQL Backup Failed",
                "subtitle": f"{config['database_name']}"
            },
            "sections": [{
                "widgets": [
                    {
                        "keyValue": {
                            "topLabel": "Database",
                            "content": config['database_name']
                        }
                    },
                    {
                        "keyValue": {
                            "topLabel": "Instance",
                            "content": config['instance_name']
                        }
                    },
                    {
                        "keyValue": {
                            "topLabel": "Error",
                            "content": result.get('error', 'Unknown error'),
                            "contentMultiline": True
                        }
                    },
                    {
                        "keyValue": {
                            "topLabel": "Timestamp",
                            "content": datetime.now().strftime('%Y-%m-%d %H:%M:%S UTC')
                        }
                    }
                ]
            }]
        }]
    }


# ============================================
# Metrics Logging
# ============================================

def log_backup_metrics(result: dict) -> None:
    """Log backup metrics for Cloud Monitoring."""
    # These structured logs can be picked up by Cloud Monitoring
    print(json.dumps({
        "severity": "INFO",
        "message": "backup_completed",
        "backup_type": result.get('backup_type'),
        "duration_seconds": result.get('duration_seconds'),
        "size_bytes": result.get('size_bytes'),
        "status": "success"
    }))


# ============================================
# Health Check
# ============================================

def health_check(request) -> Tuple[str, int]:
    """Health check endpoint."""
    config = get_config()
    
    health = {
        'status': 'healthy',
        'timestamp': datetime.now().isoformat(),
        'config': {
            'project_id': config['project_id'],
            'database': config['database_name'],
            'instance': config['instance_name'],
            'bucket': config['bucket_name']
        }
    }
    
    return json.dumps(health), 200
