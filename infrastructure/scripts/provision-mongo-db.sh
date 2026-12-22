#!/usr/bin/env bash
# =============================================================================
# SmartHire AI - On-Demand MongoDB Database & User Provisioning (Linux / macOS)
# =============================================================================
# Usage:
#   ./scripts/provision-mongo-db.sh <db_name> <user_name> [user_password]
#
# Creates a dedicated least-privilege MongoDB user scoped exclusively to
# <db_name> (readWrite + dbAdmin) so the microservice manages its own
# collections, indexes, and migrations. Never prints secrets.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${INFRA_DIR}/.env"

usage() {
  echo "Usage: $0 <db_name> <user_name> [user_password]" >&2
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

validate_mongo_db() {
  local value="$1"
  if [[ ! "$value" =~ ^[a-zA-Z][a-zA-Z0-9_-]{0,62}$ ]]; then
    echo "ERROR: Invalid MongoDB database name '${value}'. Must match ^[a-zA-Z][a-zA-Z0-9_-]{0,62}$." >&2
    exit 1
  fi
  if [[ "$value" == "admin" || "$value" == "local" || "$value" == "config" ]]; then
    echo "ERROR: Reserved MongoDB system database '${value}' cannot be used for a microservice." >&2
    exit 1
  fi
}

validate_mongo_user() {
  local value="$1"
  if [[ ! "$value" =~ ^[a-zA-Z][a-zA-Z0-9_.-]{0,62}$ ]]; then
    echo "ERROR: Invalid MongoDB username '${value}'. Must match ^[a-zA-Z][a-zA-Z0-9_.-]{0,62}$." >&2
    exit 1
  fi
}

main() {
  if [[ $# -lt 2 || $# -gt 3 ]]; then
    usage
  fi

  local db_name="$1"
  local user_name="$2"
  local user_password="${3:-${SERVICE_DB_PASSWORD:-}}"

  validate_mongo_db "$db_name"
  validate_mongo_user "$user_name"

  load_env_file

  if [[ "$user_name" == "$MONGO_INITDB_ROOT_USERNAME" ]]; then
    echo "ERROR: Service user must not reuse the MongoDB root administrator username." >&2
    exit 1
  fi

  if [[ -z "$user_password" ]]; then
    if [[ -t 0 ]]; then
      read -rsp "Enter password for MongoDB user '${user_name}': " user_password
      echo ""
    else
      echo "ERROR: Password not provided. Pass as 3rd argument or set SERVICE_DB_PASSWORD." >&2
      exit 1
    fi
  fi

  if [[ -z "$user_password" ]]; then
    echo "ERROR: User password must not be empty." >&2
    exit 1
  fi

  cd "$INFRA_DIR"

  if ! docker compose exec -T \
    -e MONGO_ROOT_USER="$MONGO_INITDB_ROOT_USERNAME" \
    -e MONGO_ROOT_PASS="$MONGO_INITDB_ROOT_PASSWORD" \
    mongo mongosh --quiet --username "$MONGO_INITDB_ROOT_USERNAME" --password "$MONGO_INITDB_ROOT_PASSWORD" \
    --authenticationDatabase admin --eval "db.adminCommand('ping').ok" >/dev/null 2>&1; then
    echo "ERROR: MongoDB container 'smarthire-mongo' is not running or not ready. Run 'docker compose up -d --wait' first." >&2
    exit 1
  fi

  docker compose exec -T \
    -e TARGET_DB="$db_name" \
    -e TARGET_USER="$user_name" \
    -e TARGET_PASS="$user_password" \
    mongo mongosh --quiet \
    --username "$MONGO_INITDB_ROOT_USERNAME" \
    --password "$MONGO_INITDB_ROOT_PASSWORD" \
    --authenticationDatabase admin >/dev/null <<'EOJS'
const targetDbName = process.env.TARGET_DB;
const targetUser = process.env.TARGET_USER;
const targetPass = process.env.TARGET_PASS;

const targetDb = db.getSiblingDB(targetDbName);
const scopedRoles = [
  { role: 'readWrite', db: targetDbName },
  { role: 'dbAdmin', db: targetDbName },
];

if (targetDb.getUser(targetUser)) {
  targetDb.updateUser(targetUser, {
    pwd: targetPass,
    roles: scopedRoles,
  });
} else {
  targetDb.createUser({
    user: targetUser,
    pwd: targetPass,
    roles: scopedRoles,
  });
}
EOJS

  echo "[OK] Provisioned MongoDB database '${db_name}' and scoped user '${user_name}'."
  echo "     Host URI:      mongodb://${user_name}:<URL_ENCODED_PASSWORD>@localhost:${MONGO_PORT:-27017}/${db_name}?authSource=${db_name}"
  echo "     Container URI: mongodb://${user_name}:<URL_ENCODED_PASSWORD>@mongo:27017/${db_name}?authSource=${db_name}"
}

main "$@"
