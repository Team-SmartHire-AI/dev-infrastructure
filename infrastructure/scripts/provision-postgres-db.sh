#!/usr/bin/env bash
# =============================================================================
# SmartHire AI - On-Demand PostgreSQL Database & Role Provisioning (Linux/macOS)
# =============================================================================
# Usage:
#   ./scripts/provision-postgres-db.sh <db_name> <role_name> [role_password]
#
# Creates an isolated PostgreSQL database and dedicated non-superuser role
# with permissions to manage its own schema and migrations. Never prints secrets.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${INFRA_DIR}/.env"

usage() {
  echo "Usage: $0 <db_name> <role_name> [role_password]" >&2
  echo "Example: $0 orders_db orders_user" >&2
  exit 1
}

load_env_file() {
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "ERROR: Missing .env file at ${ENV_FILE}. Copy .env.example to .env first." >&2
    exit 1
  fi

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      local key="${BASH_REMATCH[1]}"
      local val="${BASH_REMATCH[2]}"
      val="${val%\"}"
      val="${val#\"}"
      val="${val%\'}"
      val="${val#\'}"
      if [[ -z "${!key:-}" ]]; then
        export "${key}=${val}"
      fi
    fi
  done < "$ENV_FILE"
}

validate_identifier() {
  local value="$1"
  local label="$2"
  if [[ ! "$value" =~ ^[a-z][a-z0-9_]{0,62}$ ]]; then
    echo "ERROR: Invalid ${label} '${value}'. Must match ^[a-z][a-z0-9_]{0,62}$." >&2
    exit 1
  fi
}

assert_database_owner_matches() {
  local db_name="$1"
  local expected_owner="$2"
  local existing_owner

  existing_owner="$(docker compose exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" postgres \
    psql -v ON_ERROR_STOP=1 -qAt \
    -h 127.0.0.1 \
    --username "$POSTGRES_USER" \
    --dbname "$POSTGRES_DB" \
    -v db_name="$db_name" <<'EOSQL'
SELECT pg_catalog.pg_get_userbyid(datdba)
FROM pg_database
WHERE datname = :'db_name';
EOSQL
  )"

  if [[ -n "$existing_owner" && "$existing_owner" != "$expected_owner" ]]; then
    echo "ERROR: Database '${db_name}' already exists and is owned by '${existing_owner}', not '${expected_owner}'. Refusing to modify database or schema ownership." >&2
    exit 1
  fi
}

main() {
  if [[ $# -lt 2 || $# -gt 3 ]]; then
    usage
  fi

  local db_name="$1"
  local role_name="$2"
  local role_password="${3:-${SERVICE_DB_PASSWORD:-}}"

  validate_identifier "$db_name" "database name"
  validate_identifier "$role_name" "role name"

  load_env_file

  if [[ "$db_name" == "$POSTGRES_DB" || "$role_name" == "$POSTGRES_USER" ]]; then
    echo "ERROR: Service database/role must not reuse infrastructure maintenance database or admin user." >&2
    exit 1
  fi

  if [[ -z "$role_password" ]]; then
    if [[ -t 0 ]]; then
      read -rsp "Enter password for PostgreSQL role '${role_name}': " role_password
      echo ""
    else
      echo "ERROR: Password not provided. Pass as 3rd argument or set SERVICE_DB_PASSWORD." >&2
      exit 1
    fi
  fi

  if [[ -z "$role_password" ]]; then
    echo "ERROR: Role password must not be empty." >&2
    exit 1
  fi

  cd "$INFRA_DIR"

  if ! docker compose exec -T postgres pg_isready -h 127.0.0.1 -U "$POSTGRES_USER" >/dev/null 2>&1; then
    echo "ERROR: PostgreSQL container 'smarthire-postgres' is not running or not ready. Run 'docker compose up -d --wait' first." >&2
    exit 1
  fi

  assert_database_owner_matches "$db_name" "$role_name"

  docker compose exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" postgres \
    psql -v ON_ERROR_STOP=1 \
    -h 127.0.0.1 \
    --username "$POSTGRES_USER" \
    --dbname "$POSTGRES_DB" \
    -v db_name="$db_name" \
    -v role_name="$role_name" \
    -v role_password="$role_password" >/dev/null <<'EOSQL'
SELECT format(
  'CREATE ROLE %I WITH LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE',
  :'role_name',
  :'role_password'
)
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'role_name')
\gexec

SELECT format(
  'ALTER ROLE %I WITH LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE',
  :'role_name',
  :'role_password'
)
\gexec

SELECT format(
  'CREATE DATABASE %I OWNER %I',
  :'db_name',
  :'role_name'
)
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'db_name')
\gexec

SELECT format('REVOKE ALL ON DATABASE %I FROM PUBLIC', :'db_name')
\gexec

SELECT format('GRANT ALL PRIVILEGES ON DATABASE %I TO %I', :'db_name', :'role_name')
\gexec
EOSQL

  assert_database_owner_matches "$db_name" "$role_name"

  docker compose exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" postgres \
    psql -v ON_ERROR_STOP=1 \
    -h 127.0.0.1 \
    --username "$POSTGRES_USER" \
    --dbname "$db_name" \
    -v role_name="$role_name" >/dev/null <<'EOSQL'
SELECT format('ALTER SCHEMA public OWNER TO %I', :'role_name')
\gexec

REVOKE ALL ON SCHEMA public FROM PUBLIC;

SELECT format('GRANT ALL ON SCHEMA public TO %I', :'role_name')
\gexec
EOSQL

  echo "[OK] Provisioned PostgreSQL database '${db_name}' and least-privilege role '${role_name}'."
  echo "     Host URL:      postgresql://${role_name}:<URL_ENCODED_PASSWORD>@localhost:${POSTGRES_PORT:-5432}/${db_name}"
  echo "     Container URL: postgresql://${role_name}:<URL_ENCODED_PASSWORD>@postgres:5432/${db_name}"
}

main "$@"
