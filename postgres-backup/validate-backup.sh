#!/bin/bash
#
# PostgreSQL Backup Validation Script
# Validates backup files in Cloud Storage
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

log_success() {
    echo -e "${GREEN}[✓]${NC} $1"
}

log_fail() {
    echo -e "${RED}[✗]${NC} $1"
}

# Get latest backup of a specific type
get_latest_backup() {
    local backup_type=$1
    local base_path="gs://${GCS_BUCKET_NAME}/${BACKUP_PREFIX}/${backup_type}/"
    
    gsutil ls -r "${base_path}**" 2>/dev/null | grep -E "\.sql\.gz$" | sort -r | head -1
}

# Validate a single backup file
validate_backup() {
    local backup_path=$1
    local validation_passed=true
    
    echo ""
    log_info "Validating: ${backup_path}"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    
    # Check 1: File exists
    if gsutil stat "${backup_path}" &>/dev/null; then
        log_success "File exists"
    else
        log_fail "File does not exist"
        return 1
    fi
    
    # Check 2: Get file size
    local size=$(gsutil stat "${backup_path}" 2>/dev/null | grep "Content-Length" | awk '{print $2}')
    local size_mb=$(echo "scale=2; ${size} / 1024 / 1024" | bc)
    
    if [[ "${size}" -gt 0 ]]; then
        log_success "File size: ${size_mb} MB (${size} bytes)"
    else
        log_fail "File is empty (0 bytes)"
        validation_passed=false
    fi
    
    # Check 3: Minimum size check (at least 100 bytes for valid header)
    if [[ "${size}" -lt 100 ]]; then
        log_warn "File suspiciously small (< 100 bytes)"
        validation_passed=false
    fi
    
    # Check 4: Get metadata
    local created=$(gsutil stat "${backup_path}" 2>/dev/null | grep "Creation time" | cut -d':' -f2- | xargs)
    local md5=$(gsutil stat "${backup_path}" 2>/dev/null | grep "Hash (md5)" | awk '{print $3}')
    
    log_success "Created: ${created}"
    log_success "MD5 Hash: ${md5}"
    
    # Check 5: Verify gzip integrity (optional download test)
    if [[ "$2" == "--deep" ]]; then
        log_info "Running deep validation (downloading and testing gzip)..."
        
        local temp_file=$(mktemp)
        trap "rm -f ${temp_file}" EXIT
        
        if gsutil cp "${backup_path}" "${temp_file}" &>/dev/null; then
            if gzip -t "${temp_file}" 2>/dev/null; then
                log_success "Gzip integrity: OK"
                
                # Count lines in SQL dump
                local line_count=$(zcat "${temp_file}" 2>/dev/null | wc -l)
                log_success "SQL dump lines: ${line_count}"
            else
                log_fail "Gzip integrity: FAILED"
                validation_passed=false
            fi
        else
            log_fail "Failed to download file for deep validation"
            validation_passed=false
        fi
        
        rm -f "${temp_file}"
    fi
    
    echo ""
    if [[ "${validation_passed}" == "true" ]]; then
        log_info "Validation result: ${GREEN}PASSED${NC}"
        return 0
    else
        log_info "Validation result: ${RED}FAILED${NC}"
        return 1
    fi
}

# Validate all recent backups
validate_all_recent() {
    local exit_code=0
    
    echo ""
    log_info "=== Validating Recent Backups ==="
    
    # Validate latest daily
    local daily=$(get_latest_backup "daily")
    if [[ -n "${daily}" ]]; then
        validate_backup "${daily}" || exit_code=1
    else
        log_warn "No daily backups found"
    fi
    
    # Validate latest monthly
    local monthly=$(get_latest_backup "monthly")
    if [[ -n "${monthly}" ]]; then
        validate_backup "${monthly}" || exit_code=1
    else
        log_info "No monthly backups found (expected if not end of month)"
    fi
    
    # Validate latest yearly
    local yearly=$(get_latest_backup "yearly")
    if [[ -n "${yearly}" ]]; then
        validate_backup "${yearly}" || exit_code=1
    else
        log_info "No yearly backups found (expected if not end of year)"
    fi
    
    return ${exit_code}
}

# Show backup summary
show_summary() {
    echo ""
    log_info "=== Backup Summary ==="
    echo ""
    
    local base_path="gs://${GCS_BUCKET_NAME}/${BACKUP_PREFIX}/"
    
    echo "Daily backups:"
    gsutil ls -lh "${base_path}daily/**" 2>/dev/null | grep -E "\.sql\.gz$" | tail -5 || echo "  None found"
    
    echo ""
    echo "Monthly backups:"
    gsutil ls -lh "${base_path}monthly/**" 2>/dev/null | grep -E "\.sql\.gz$" | tail -3 || echo "  None found"
    
    echo ""
    echo "Yearly backups:"
    gsutil ls -lh "${base_path}yearly/**" 2>/dev/null | grep -E "\.sql\.gz$" | tail -2 || echo "  None found"
    
    echo ""
    echo "Total storage usage:"
    gsutil du -sh "${base_path}" 2>/dev/null || echo "  Unable to calculate"
}

# Print usage
usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --latest          Validate the latest backup of each type"
    echo "  --daily           Validate the latest daily backup"
    echo "  --monthly         Validate the latest monthly backup"
    echo "  --yearly          Validate the latest yearly backup"
    echo "  --path <gs://...> Validate a specific backup path"
    echo "  --deep            Perform deep validation (download and test gzip)"
    echo "  --summary         Show backup summary"
    echo "  -h, --help        Show this help message"
    echo ""
    echo "Examples:"
    echo "  $0 --latest"
    echo "  $0 --daily --deep"
    echo "  $0 --path gs://bucket/postgres-backups/daily/2024/12/backup.sql.gz"
}

# Main execution
main() {
    if [[ -z "${GCP_PROJECT_ID}" || -z "${GCS_BUCKET_NAME}" ]]; then
        log_error "Missing configuration. Please check config.env"
        exit 1
    fi
    
    # Set GCP project
    gcloud config set project "${GCP_PROJECT_ID}" --quiet
    
    local deep_flag=""
    
    case "$1" in
        --latest)
            validate_all_recent
            ;;
        --daily)
            [[ "$2" == "--deep" ]] && deep_flag="--deep"
            local backup=$(get_latest_backup "daily")
            if [[ -n "${backup}" ]]; then
                validate_backup "${backup}" "${deep_flag}"
            else
                log_error "No daily backups found"
                exit 1
            fi
            ;;
        --monthly)
            [[ "$2" == "--deep" ]] && deep_flag="--deep"
            local backup=$(get_latest_backup "monthly")
            if [[ -n "${backup}" ]]; then
                validate_backup "${backup}" "${deep_flag}"
            else
                log_error "No monthly backups found"
                exit 1
            fi
            ;;
        --yearly)
            [[ "$2" == "--deep" ]] && deep_flag="--deep"
            local backup=$(get_latest_backup "yearly")
            if [[ -n "${backup}" ]]; then
                validate_backup "${backup}" "${deep_flag}"
            else
                log_error "No yearly backups found"
                exit 1
            fi
            ;;
        --path)
            [[ "$3" == "--deep" ]] && deep_flag="--deep"
            if [[ -n "$2" ]]; then
                validate_backup "$2" "${deep_flag}"
            else
                log_error "Please specify a backup path"
                exit 1
            fi
            ;;
        --summary)
            show_summary
            ;;
        -h|--help)
            usage
            ;;
        *)
            usage
            exit 1
            ;;
    esac
}

main "$@"
