#!/bin/bash
# SOC-CyberDeck - Auto-configure Fleet Enrollment Secret
# Runs during installation - saves the existing Fleet secret for the portal
# Works for any user on any machine

set -eo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SECRET_FILE="$SCRIPT_DIR/agents/.enrollment-secret"

echo "=========================================="
echo "Extracting Fleet Enrollment Secret"
echo "=========================================="
echo ""

# Wait for Fleet database to be ready
echo "[*] Waiting for Fleet database to be ready..."
MAX_DB_RETRIES=60
DB_RETRY_COUNT=0

while [ $DB_RETRY_COUNT -lt $MAX_DB_RETRIES ]; do
    if sudo docker exec fleet-mysql mysqladmin -ufleet -pfleetpass ping > /dev/null 2>&1; then
        echo "[*] Fleet database is ready!"
        break
    fi
    DB_RETRY_COUNT=$((DB_RETRY_COUNT + 1))
    sleep 2
done

if [ $DB_RETRY_COUNT -eq $MAX_DB_RETRIES ]; then
    echo "Fleet database unavailable. Retry this script after Fleet setup." >&2
    exit 1
fi

# Extract Fleet's auto-generated enrollment secret from database
echo "[*] Extracting enrollment secret from Fleet database..."
ENROLLMENT_SECRET=$(sudo docker exec fleet-mysql mysql -ufleet -pfleetpass fleet -se "SELECT secret FROM enroll_secrets LIMIT 1;" 2>/dev/null | tr -d '\n')

if [ -z "$ENROLLMENT_SECRET" ]; then
    echo "Complete Fleet enrollment setup and retry this script." >&2
    exit 1
fi

tmp=$(mktemp "$SECRET_FILE.XXXXXX")
trap 'rm -f -- "$tmp"' EXIT
printf '%s\n' "$ENROLLMENT_SECRET" > "$tmp"
mv -f -- "$tmp" "$SECRET_FILE"
echo "Saved Fleet enrollment settings to $SECRET_FILE"
