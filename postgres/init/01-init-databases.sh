#!/usr/bin/env bash
# =============================================================================
# SmartHire AI - PostgreSQL Base Cluster Initialization
# =============================================================================
# Runs automatically only when PostgreSQL initializes an empty data volume.
# Microservice databases are NOT hardcoded here; provision each service
# database and least-privilege role on demand via:
#   ./scripts/provision-postgres-db.sh   (Linux / macOS)
#   .\scripts\provision-postgres-db.ps1  (Windows PowerShell)
# =============================================================================

set -euo pipefail

# Restrict access to the default maintenance database from non-admin roles
psql -v ON_ERROR_STOP=1 \
  --username "$POSTGRES_USER" \
  --dbname "$POSTGRES_DB" \
  -v maint_db="$POSTGRES_DB" <<'EOSQL'
SELECT format('REVOKE ALL ON DATABASE %I FROM PUBLIC', :'maint_db')
\gexec
EOSQL

echo "PostgreSQL base initialization completed. Use scripts/provision-postgres-db.* to provision service databases."
