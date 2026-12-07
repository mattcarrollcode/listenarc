#!/bin/zsh
# Review/export/validate by default. No resets or user-record deletion.
set -euo pipefail
sync_repo="$(cd "$(dirname "$0")/.." && pwd)"
sync_action="${1:-validate}"
sync_environment="${2:-development}"
eval "$("$sync_repo/scripts/app-identity.sh")"
sync_team="${LISTENARC_CLOUDKIT_TEAM:-$DEVELOPMENT_TEAM}"
sync_container="${LISTENARC_CLOUDKIT_CONTAINER:-$LISTENARC_ICLOUD_CONTAINER}"
if [[ "$sync_environment" != development && "$sync_environment" != production ]]; then
    print -u2 'Environment must be development or production.'
    exit 2
fi
case "$sync_action" in
    validate)
        xcrun cktool validate-schema --team-id "$sync_team" --container-id "$sync_container" \
            --environment "$sync_environment" --file "$sync_repo/app/CloudKit/Library.ckdb"
        ;;
    export)
        xcrun cktool export-schema --team-id "$sync_team" --container-id "$sync_container" \
            --environment "$sync_environment"
        ;;
    import-development)
        if [[ "$sync_environment" != development ]]; then
            print -u2 'Use CloudKit Console to review and deploy the production schema.'
            exit 2
        fi
        xcrun cktool validate-schema --team-id "$sync_team" --container-id "$sync_container" \
            --environment development --file "$sync_repo/app/CloudKit/Library.ckdb"
        xcrun cktool import-schema --team-id "$sync_team" --container-id "$sync_container" \
            --environment development --file "$sync_repo/app/CloudKit/Library.ckdb"
        ;;
    *) print -u2 'Usage: scripts/cloudkit-schema.sh [validate|export|import-development] [development|production]'; exit 2 ;;
esac
