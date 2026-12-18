#!/usr/bin/env bash
# =============================================================================
# SmartHire AI - Local Infrastructure Smoke Test (Linux / macOS)
# =============================================================================
# Non-destructive verification of Docker, Compose, PostgreSQL, MongoDB,
# RabbitMQ, on-demand provisioning, least-privilege isolation, messaging,
# networking, and volumes. Cleans up all temporary test resources and never
# prints credentials.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${INFRA_DIR}/.env"

PASS_COUNT=0
FAIL_COUNT=0
TEMP_QUEUE=""
SMOKE_PG_DB_A=""
SMOKE_PG_DB_B=""
SMOKE_PG_USER_A=""
SMOKE_PG_USER_B=""
SMOKE_MONGO_DB=""
SMOKE_MONGO_USER=""
SMOKE_RMQ_APP_USER=""

pass() {
  echo "[PASS] $1"
  PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
  echo "[FAIL] $1" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

cleanup() {
  if [[ -n "$TEMP_QUEUE" && -n "${RABBITMQ_ADMIN_USER:-}" && -n "${RABBITMQ_ADMIN_PASSWORD:-}" ]]; then
    local encoded_vhost="${RABBITMQ_VHOST:-/}"
    encoded_vhost="${encoded_vhost//\//%2F}"
    local mgmt_url="http://127.0.0.1:${RABBITMQ_MGMT_PORT:-15672}/api/queues/${encoded_vhost}/${TEMP_QUEUE}"
    printf 'user = "%s:%s"\n' "$RABBITMQ_ADMIN_USER" "$RABBITMQ_ADMIN_PASSWORD" | \
      curl -fsS -K - -X DELETE "$mgmt_url" >/dev/null 2>&1 || true
  fi

  if [[ -n "$SMOKE_RMQ_APP_USER" ]]; then
    docker compose -f "${INFRA_DIR}/docker-compose.yml" exec -T rabbitmq \
      rabbitmqctl delete_user "$SMOKE_RMQ_APP_USER" >/dev/null 2>&1 || true
  fi

  if [[ -n "${POSTGRES_USER:-}" && -n "${POSTGRES_PASSWORD:-}" ]]; then
    for db in "$SMOKE_PG_DB_A" "$SMOKE_PG_DB_B"; do
      [[ -n "$db" ]] && docker compose -f "${INFRA_DIR}/docker-compose.yml" exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" postgres \
        psql -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v db_name="$db" >/dev/null 2>&1 <<'EOSQL' || true
SELECT format('DROP DATABASE IF EXISTS %I', :'db_name') \gexec
EOSQL
    done
    for role in "$SMOKE_PG_USER_A" "$SMOKE_PG_USER_B"; do
      [[ -n "$role" ]] && docker compose -f "${INFRA_DIR}/docker-compose.yml" exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" postgres \
        psql -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v role_name="$role" >/dev/null 2>&1 <<'EOSQL' || true
SELECT format('DROP ROLE IF EXISTS %I', :'role_name') \gexec
EOSQL
    done
  fi

  if [[ -n "$SMOKE_MONGO_DB" && -n "${MONGO_INITDB_ROOT_USERNAME:-}" && -n "${MONGO_INITDB_ROOT_PASSWORD:-}" ]]; then
    docker compose -f "${INFRA_DIR}/docker-compose.yml" exec -T \
      -e TARGET_DB="$SMOKE_MONGO_DB" \
      -e TARGET_USER="$SMOKE_MONGO_USER" \
      mongo mongosh --quiet \
      --username "$MONGO_INITDB_ROOT_USERNAME" \
      --password "$MONGO_INITDB_ROOT_PASSWORD" \
      --authenticationDatabase admin >/dev/null 2>&1 <<'EOJS' || true
const targetDb = db.getSiblingDB(process.env.TARGET_DB);
if (process.env.TARGET_USER && targetDb.getUser(process.env.TARGET_USER)) {
  targetDb.dropUser(process.env.TARGET_USER);
}
targetDb.dropDatabase();
EOJS
  fi
}

trap cleanup EXIT

load_env_file() {
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "[FAIL] Missing .env file at ${ENV_FILE}. Copy .env.example to .env first." >&2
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
      export "${key}=${val}"
    fi
  done < "$ENV_FILE"
}

check_container_state() {
  local container="$1"
  local running
  local health

  running="$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null || echo "false")"
  if [[ "$running" == "true" ]]; then
    pass "Container '${container}' is running"
  else
    fail "Container '${container}' is not running"
    return
  fi

  health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container" 2>/dev/null || echo "unknown")"
  if [[ "$health" == "healthy" ]]; then
    pass "Container '${container}' is healthy"
  else
    fail "Container '${container}' health status is '${health}' (expected 'healthy')"
  fi
}

run_psql_in_container() {
  local user="$1"
  local password="$2"
  local db="$3"
  local sql="$4"
  docker compose -f "${INFRA_DIR}/docker-compose.yml" exec -T -e PGPASSWORD="$password" postgres \
    psql -h 127.0.0.1 -U "$user" -d "$db" -v ON_ERROR_STOP=1 -tAc "$sql" >/dev/null 2>&1
}

main() {
  cd "$INFRA_DIR"

  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    pass "Docker CLI and daemon are available"
  else
    fail "Docker CLI or daemon is unavailable"
    exit 1
  fi

  if docker compose version >/dev/null 2>&1; then
    pass "Docker Compose is available"
  else
    fail "Docker Compose is unavailable"
    exit 1
  fi

  load_env_file
  pass "Loaded environment configuration from .env"

  check_container_state "smarthire-postgres"
  check_container_state "smarthire-mongo"
  check_container_state "smarthire-rabbitmq"

  if docker compose exec -T postgres pg_isready -h 127.0.0.1 -U "$POSTGRES_USER" >/dev/null 2>&1; then
    pass "PostgreSQL is accepting connections"
  else
    fail "PostgreSQL is not accepting connections"
  fi

  local suffix="$$_$(date +%s)"
  SMOKE_PG_DB_A="smoke_pg_a_${suffix}"
  SMOKE_PG_DB_B="smoke_pg_b_${suffix}"
  SMOKE_PG_USER_A="smoke_pg_user_a_${suffix}"
  SMOKE_PG_USER_B="smoke_pg_user_b_${suffix}"
  local smoke_pg_pass="smoke_pg_pass_${suffix}"

  if "${SCRIPT_DIR}/provision-postgres-db.sh" "$SMOKE_PG_DB_A" "$SMOKE_PG_USER_A" "$smoke_pg_pass" >/dev/null && \
     "${SCRIPT_DIR}/provision-postgres-db.sh" "$SMOKE_PG_DB_B" "$SMOKE_PG_USER_B" "$smoke_pg_pass" >/dev/null; then
    pass "On-demand PostgreSQL provisioning script created temporary test databases and roles"
  else
    fail "On-demand PostgreSQL provisioning script failed"
  fi

  if run_psql_in_container "$SMOKE_PG_USER_A" "$smoke_pg_pass" "$SMOKE_PG_DB_A" \
    "CREATE TABLE _smoke_tbl (id INT PRIMARY KEY); INSERT INTO _smoke_tbl VALUES (1); DROP TABLE _smoke_tbl;"; then
    pass "Provisioned PostgreSQL role can authenticate and execute migrations on its own database"
  else
    fail "Provisioned PostgreSQL role failed authentication or DDL migration check"
  fi

  local pg_is_super
  pg_is_super="$(docker compose exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" postgres \
    psql -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc \
    "SELECT rolsuper FROM pg_roles WHERE rolname = '${SMOKE_PG_USER_A}'" 2>/dev/null || echo "")"
  if [[ "$pg_is_super" == "f" ]]; then
    pass "Provisioned PostgreSQL role does not have superuser privileges"
  else
    fail "Provisioned PostgreSQL role superuser check failed (rolsuper='${pg_is_super}')"
  fi

  if ! run_psql_in_container "$SMOKE_PG_USER_A" "$smoke_pg_pass" "$SMOKE_PG_DB_B" "SELECT 1"; then
    pass "PostgreSQL cross-database isolation verified"
  else
    fail "PostgreSQL cross-database isolation failed"
  fi

  if ! "${SCRIPT_DIR}/provision-postgres-db.sh" "$SMOKE_PG_DB_A" "$SMOKE_PG_USER_B" "$smoke_pg_pass" >/dev/null 2>&1; then
    local db_owner schema_owner
    db_owner="$(docker compose exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" postgres \
      psql -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -qAtc \
      "SELECT pg_catalog.pg_get_userbyid(datdba) FROM pg_database WHERE datname = '${SMOKE_PG_DB_A}'" 2>/dev/null || echo "")"
    schema_owner="$(docker compose exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" postgres \
      psql -h 127.0.0.1 -U "$POSTGRES_USER" -d "$SMOKE_PG_DB_A" -qAtc \
      "SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'public'" 2>/dev/null || echo "")"
    if [[ "$db_owner" == "$SMOKE_PG_USER_A" && "$schema_owner" == "$SMOKE_PG_USER_A" ]]; then
      pass "PostgreSQL owner-mismatch guard rejected conflicting role and preserved existing ownership"
    else
      fail "PostgreSQL ownership state mutated after rejected mismatch (db='${db_owner}', schema='${schema_owner}')"
    fi
  else
    fail "PostgreSQL provisioning script allowed conflicting database owner"
  fi

  if docker compose exec -T mongo mongosh --quiet \
    --username "$MONGO_INITDB_ROOT_USERNAME" \
    --password "$MONGO_INITDB_ROOT_PASSWORD" \
    --authenticationDatabase admin \
    --eval "db.adminCommand('ping').ok" | grep -q "1"; then
    pass "MongoDB is accepting authenticated connections"
  else
    fail "MongoDB readiness or root authentication check failed"
  fi

  SMOKE_MONGO_DB="smoke_mongo_${suffix}"
  SMOKE_MONGO_USER="smoke_mongo_user_${suffix}"
  local smoke_mongo_pass="smoke_mongo_pass_${suffix}"

  if "${SCRIPT_DIR}/provision-mongo-db.sh" "$SMOKE_MONGO_DB" "$SMOKE_MONGO_USER" "$smoke_mongo_pass" >/dev/null; then
    pass "On-demand MongoDB provisioning script created temporary database and scoped user"
  else
    fail "On-demand MongoDB provisioning script failed"
  fi

  if docker compose exec -T -e TARGET_DB="$SMOKE_MONGO_DB" mongo mongosh --quiet \
    --username "$SMOKE_MONGO_USER" \
    --password "$smoke_mongo_pass" \
    --authenticationDatabase "$SMOKE_MONGO_DB" \
    --eval "const d = db.getSiblingDB(process.env.TARGET_DB); d.smoke_col.insertOne({ ok: true }); d.smoke_col.createIndex({ ok: 1 }); d.smoke_col.drop();" >/dev/null 2>&1; then
    pass "Provisioned MongoDB user can authenticate, write, index, and manage its own database"
  else
    fail "Provisioned MongoDB user failed database operations"
  fi

  if ! docker compose exec -T mongo mongosh --quiet \
    --username "$SMOKE_MONGO_USER" \
    --password "$smoke_mongo_pass" \
    --authenticationDatabase "$SMOKE_MONGO_DB" \
    --eval "db.getSiblingDB('admin').getCollectionNames()" >/dev/null 2>&1; then
    pass "MongoDB cross-database isolation verified"
  else
    fail "MongoDB cross-database isolation failed (scoped user accessed 'admin')"
  fi

  if docker compose exec -T rabbitmq rabbitmq-diagnostics -q check_running >/dev/null 2>&1; then
    pass "RabbitMQ broker is operational"
  else
    fail "RabbitMQ broker check failed"
  fi

  if command -v curl >/dev/null 2>&1; then
    local encoded_vhost="${RABBITMQ_VHOST:-/}"
    encoded_vhost="${encoded_vhost//\//%2F}"
    local base_mgmt="http://127.0.0.1:${RABBITMQ_MGMT_PORT:-15672}/api"

    if printf 'user = "%s:%s"\n' "$RABBITMQ_ADMIN_USER" "$RABBITMQ_ADMIN_PASSWORD" | \
      curl -fsS -K - "${base_mgmt}/overview" >/dev/null 2>&1; then
      pass "RabbitMQ management API is reachable by administrator"
    else
      fail "RabbitMQ management API is unreachable or administrator authentication failed"
    fi

    SMOKE_RMQ_APP_USER="smoke_rmq_app_${suffix}"
    local smoke_rmq_app_pass="smoke_rmq_pass_${suffix}"
    if "${SCRIPT_DIR}/provision-rabbitmq-user.sh" "$SMOKE_RMQ_APP_USER" "$smoke_rmq_app_pass" >/dev/null && \
       docker compose exec -T rabbitmq rabbitmqctl authenticate_user "$SMOKE_RMQ_APP_USER" "$smoke_rmq_app_pass" >/dev/null 2>&1; then
      pass "On-demand RabbitMQ provisioning script created non-admin application user"
    else
      fail "On-demand RabbitMQ provisioning script or authentication failed"
    fi

    local rmq_tags
    rmq_tags="$(docker compose exec -T rabbitmq rabbitmqctl list_users -q --no-table-headers 2>/dev/null | awk -v u="$SMOKE_RMQ_APP_USER" '$1==u {print $2}')"
    if [[ "$rmq_tags" == "[]" ]]; then
      pass "Provisioned RabbitMQ application user has no administrator or management tags"
    else
      fail "Provisioned RabbitMQ application user has unexpected tags '${rmq_tags}'"
    fi

    if ! printf 'user = "%s:%s"\n' "$SMOKE_RMQ_APP_USER" "$smoke_rmq_app_pass" | \
      curl -fsS -K - "${base_mgmt}/overview" >/dev/null 2>&1; then
      pass "Provisioned RabbitMQ application user cannot access admin management API"
    else
      fail "Provisioned RabbitMQ application user unexpectedly accessed admin management API"
    fi

    TEMP_QUEUE="smarthire-smoke-test-${suffix}"
    local marker="smarthire-smoke-ok"
    if printf 'user = "%s:%s"\n' "$RABBITMQ_ADMIN_USER" "$RABBITMQ_ADMIN_PASSWORD" | \
      curl -fsS -K - -X PUT -H "Content-Type: application/json" \
      -d '{"auto_delete":false,"durable":false}' \
      "${base_mgmt}/queues/${encoded_vhost}/${TEMP_QUEUE}" >/dev/null 2>&1 && \
      printf 'user = "%s:%s"\n' "$RABBITMQ_ADMIN_USER" "$RABBITMQ_ADMIN_PASSWORD" | \
      curl -fsS -K - -X POST -H "Content-Type: application/json" \
      -d "{\"properties\":{},\"routing_key\":\"${TEMP_QUEUE}\",\"payload\":\"${marker}\",\"payload_encoding\":\"string\"}" \
      "${base_mgmt}/exchanges/${encoded_vhost}/amq.default/publish" | grep -q '"routed":true' && \
      printf 'user = "%s:%s"\n' "$RABBITMQ_ADMIN_USER" "$RABBITMQ_ADMIN_PASSWORD" | \
      curl -fsS -K - -X POST -H "Content-Type: application/json" \
      -d '{"count":1,"ackmode":"ack_requeue_false","encoding":"auto"}' \
      "${base_mgmt}/queues/${encoded_vhost}/${TEMP_QUEUE}/get" | grep -q "$marker"; then
      pass "RabbitMQ temporary queue publish and consume succeeded"
    else
      fail "RabbitMQ publish and consume test failed"
    fi
  else
    fail "curl is required for RabbitMQ management and publish/consume checks"
  fi

  if docker network inspect smarthire-network >/dev/null 2>&1; then
    pass "Shared Docker network 'smarthire-network' exists"
  else
    fail "Shared Docker network 'smarthire-network' does not exist"
  fi

  for vol in "smarthire-postgres-data" "smarthire-mongo-data" "smarthire-rabbitmq-data"; do
    if docker volume inspect "$vol" >/dev/null 2>&1; then
      pass "Persistent volume '${vol}' exists"
    else
      fail "Persistent volume '${vol}' does not exist"
    fi
  done

  echo ""
  echo "Smoke test summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
  if [[ "$FAIL_COUNT" -gt 0 ]]; then
    exit 1
  fi
}

main "$@"
