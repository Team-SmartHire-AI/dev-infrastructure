#!/usr/bin/env bash
# =============================================================================
# SmartHire AI - Local Infrastructure Smoke Test (Linux / macOS)
# =============================================================================
# Non-destructive verification of Docker, Compose, PostgreSQL, MongoDB,
# RabbitMQ, on-demand provisioning, least-privilege isolation, AMQP messaging,
# host port configurability, networking, and volumes. Cleans up all temporary
# test resources and never prints credentials.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${INFRA_DIR}/.env"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

SMOKE_PG_DB_A=""
SMOKE_PG_DB_B=""
SMOKE_PG_USER_A=""
SMOKE_PG_USER_B=""
SMOKE_MONGO_DB=""
SMOKE_MONGO_USER=""
SMOKE_RMQ_APP_USER=""
SMOKE_RMQ_RO_USER=""
SMOKE_RMQ_WO_USER=""
PERM_TEST_QUEUE=""

PG_HEALTHY=false
PG_READY=false
MONGO_HEALTHY=false
MONGO_READY=false
RMQ_HEALTHY=false
RMQ_READY=false

pass() {
  echo "[PASS] $1"
  PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
  echo "[FAIL] $1" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

skip() {
  echo "[SKIP] $1"
  SKIP_COUNT=$((SKIP_COUNT + 1))
}

warn() {
  echo "[WARN] $1" >&2
}

generate_ephemeral_secret() {
  local suffix="$1"
  local rand_hex=""
  if command -v openssl >/dev/null 2>&1; then
    rand_hex="$(openssl rand -hex 8 2>/dev/null || true)"
  fi
  if [[ -z "$rand_hex" ]] && command -v node >/dev/null 2>&1; then
    rand_hex="$(node -e "console.log(require('node:crypto').randomBytes(8).toString('hex'))" 2>/dev/null || true)"
  fi
  if [[ -z "$rand_hex" ]]; then
    rand_hex="${suffix}_$$_${RANDOM}"
  fi
  echo "Smk:${rand_hex}@!"
}

cleanup() {
  cd "$INFRA_DIR" >/dev/null 2>&1 || true
  if [[ "$RMQ_READY" == "true" ]]; then
    if [[ -n "$PERM_TEST_QUEUE" && -n "${RABBITMQ_ADMIN_USER:-}" && -n "${RABBITMQ_ADMIN_PASSWORD:-}" ]] && command -v curl >/dev/null 2>&1; then
      local encoded_vhost="${RABBITMQ_VHOST:-/}"
      encoded_vhost="${encoded_vhost//\//%2F}"
      local mgmt_url="http://127.0.0.1:${RABBITMQ_MGMT_PORT:-15672}/api/queues/${encoded_vhost}/${PERM_TEST_QUEUE}"
      if ! printf 'user = "%s:%s"\n' "$RABBITMQ_ADMIN_USER" "$RABBITMQ_ADMIN_PASSWORD" | \
        curl -fsS --connect-timeout 5 --max-time 10 -K - -X DELETE "$mgmt_url" >/dev/null 2>&1; then
        warn "Failed to delete temporary RabbitMQ queue '${PERM_TEST_QUEUE}'"
      fi
    fi

    for rmq_user in "$SMOKE_RMQ_APP_USER" "$SMOKE_RMQ_RO_USER" "$SMOKE_RMQ_WO_USER"; do
      if [[ -n "$rmq_user" ]]; then
        if ! docker compose -f "docker-compose.yml" exec -T rabbitmq \
          rabbitmqctl delete_user "$rmq_user" >/dev/null 2>&1; then
          warn "Failed to delete temporary RabbitMQ user '${rmq_user}'"
        fi
      fi
    done
  fi

  if [[ "$PG_READY" == "true" && -n "${POSTGRES_USER:-}" && -n "${POSTGRES_PASSWORD:-}" ]]; then
    for db in "$SMOKE_PG_DB_A" "$SMOKE_PG_DB_B"; do
      if [[ -n "$db" ]]; then
        if ! docker compose -f "docker-compose.yml" exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" -e PGCONNECT_TIMEOUT=5 postgres \
          psql -h 127.0.0.1 -U "$POSTGRES_USER" -d "${POSTGRES_DB:-postgres}" -v db_name="$db" >/dev/null 2>&1 <<'EOSQL'
SELECT format('DROP DATABASE IF EXISTS %I', :'db_name') \gexec
EOSQL
        then
          warn "Failed to drop temporary PostgreSQL database '${db}'"
        fi
      fi
    done
    for role in "$SMOKE_PG_USER_A" "$SMOKE_PG_USER_B"; do
      if [[ -n "$role" ]]; then
        if ! docker compose -f "docker-compose.yml" exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" -e PGCONNECT_TIMEOUT=5 postgres \
          psql -h 127.0.0.1 -U "$POSTGRES_USER" -d "${POSTGRES_DB:-postgres}" -v role_name="$role" >/dev/null 2>&1 <<'EOSQL'
SELECT format('DROP ROLE IF EXISTS %I', :'role_name') \gexec
EOSQL
        then
          warn "Failed to drop temporary PostgreSQL role '${role}'"
        fi
      fi
    done
  fi

  if [[ "$MONGO_READY" == "true" && -n "$SMOKE_MONGO_DB" && -n "${MONGO_INITDB_ROOT_USERNAME:-}" && -n "${MONGO_INITDB_ROOT_PASSWORD:-}" ]]; then
    if ! docker compose -f "docker-compose.yml" exec -T \
      -e TARGET_DB="$SMOKE_MONGO_DB" \
      -e TARGET_USER="$SMOKE_MONGO_USER" \
      mongo mongosh --quiet \
      --username "$MONGO_INITDB_ROOT_USERNAME" \
      --password "$MONGO_INITDB_ROOT_PASSWORD" \
      --authenticationDatabase admin >/dev/null 2>&1 <<'EOJS'
const targetDb = db.getSiblingDB(process.env.TARGET_DB);
if (process.env.TARGET_USER && targetDb.getUser(process.env.TARGET_USER)) {
  targetDb.dropUser(process.env.TARGET_USER);
}
targetDb.dropDatabase();
EOJS
    then
      warn "Failed to drop temporary MongoDB database '${SMOKE_MONGO_DB}' or user '${SMOKE_MONGO_USER}'"
    fi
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
      # Preserve explicit shell environment overrides over .env defaults
      if [[ -z "${!key:-}" ]]; then
        export "${key}=${val}"
      fi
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
    local c_status c_error details="" hint=""
    c_status="$(docker inspect -f '{{.State.Status}}' "$container" 2>/dev/null || true)"
    c_error="$(docker inspect -f '{{.State.Error}}' "$container" 2>/dev/null || true)"
    if [[ -n "$c_status" ]]; then
      details="status='${c_status}'"
    fi
    if [[ -n "$c_error" ]]; then
      details="${details:+${details}, }error='${c_error}'"
    fi
    if [[ "$c_status" == "created" ]]; then
      hint=". Container failed to start (often a host port conflict); check 'docker compose up -d --wait' and .env port settings."
    fi
    fail "Container '${container}' is not running${details:+ (${details})}${hint}"
    return 1
  fi

  health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container" 2>/dev/null || echo "unknown")"
  if [[ "$health" == "healthy" ]]; then
    pass "Container '${container}' is healthy"
    return 0
  else
    fail "Container '${container}' health status is '${health}' (expected 'healthy')"
    return 1
  fi
}

check_host_tcp_port() {
  local port="$1"
  if command -v node >/dev/null 2>&1; then
    node -e "
      const net = require('node:net');
      const socket = net.createConnection({ host: '127.0.0.1', port: Number(process.argv[1]) });
      socket.setTimeout(2000);
      socket.on('connect', () => { socket.destroy(); process.exit(0); });
      socket.on('timeout', () => { socket.destroy(); process.exit(1); });
      socket.on('error', () => { socket.destroy(); process.exit(1); });
    " "$port" >/dev/null 2>&1
    return $?
  fi

  if command -v timeout >/dev/null 2>&1; then
    timeout 2 bash -c "</dev/tcp/127.0.0.1/${port}" >/dev/null 2>&1
    return $?
  fi

  return 0
}

run_psql_capture() {
  local user="$1"
  local password="$2"
  local db="$3"
  local sql="$4"
  local pg_host="${5:-127.0.0.1}"
  local verbosity="${6:-default}"
  if [[ "$verbosity" == "verbose" ]]; then
    docker compose -f "docker-compose.yml" exec -T -e PGPASSWORD="$password" -e PGCONNECT_TIMEOUT=5 -e LC_ALL=C postgres \
      psql -h "$pg_host" -U "$user" -d "$db" -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -tAc "$sql" 2>&1
  else
    docker compose -f "docker-compose.yml" exec -T -e PGPASSWORD="$password" -e PGCONNECT_TIMEOUT=5 -e LC_ALL=C postgres \
      psql -h "$pg_host" -U "$user" -d "$db" -v ON_ERROR_STOP=1 -tAc "$sql" 2>&1
  fi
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

  if check_container_state "smarthire-postgres"; then
    PG_HEALTHY=true
  fi
  if check_container_state "smarthire-mongo"; then
    MONGO_HEALTHY=true
  fi
  if check_container_state "smarthire-rabbitmq"; then
    RMQ_HEALTHY=true
  fi

  local suffix="$$_$(date +%s)"
  local pg_port="${POSTGRES_PORT:-5432}"
  local mongo_port="${MONGO_PORT:-27017}"
  local rmq_amqp_port="${RABBITMQ_AMQP_PORT:-5672}"
  local rmq_mgmt_port="${RABBITMQ_MGMT_PORT:-15672}"
  local amqp_vhost="${RABBITMQ_VHOST:-/}"

  # ---------------------------------------------------------------------------
  # PostgreSQL Checks
  # ---------------------------------------------------------------------------
  if [[ "$PG_HEALTHY" == "true" ]]; then
    local pg_provisioned=false
    local pg_auth_ok=false
    SMOKE_PG_DB_A="smoke_pg_a_${suffix}"
    SMOKE_PG_DB_B="smoke_pg_b_${suffix}"
    SMOKE_PG_USER_A="smoke_pg_user_a_${suffix}"
    SMOKE_PG_USER_B="smoke_pg_user_b_${suffix}"
    local smoke_pg_pass
    smoke_pg_pass="$(generate_ephemeral_secret "$suffix")"

    if docker compose exec -T postgres pg_isready -t 5 -h 127.0.0.1 -U "$POSTGRES_USER" >/dev/null 2>&1 && \
       check_host_tcp_port "$pg_port"; then
      PG_READY=true
      pass "PostgreSQL is accepting connections (host port ${pg_port})"
    else
      fail "PostgreSQL is not accepting connections on host port ${pg_port}"
    fi

    if [[ "$PG_READY" == "true" ]]; then
      if "${SCRIPT_DIR}/provision-postgres-db.sh" "$SMOKE_PG_DB_A" "$SMOKE_PG_USER_A" "$smoke_pg_pass" >/dev/null 2>&1 && \
         "${SCRIPT_DIR}/provision-postgres-db.sh" "$SMOKE_PG_DB_B" "$SMOKE_PG_USER_B" "$smoke_pg_pass" >/dev/null 2>&1; then
        local pg_verify_out=""
        pg_verify_out="$(run_psql_capture "$POSTGRES_USER" "$POSTGRES_PASSWORD" "${POSTGRES_DB:-postgres}" \
          "SELECT (SELECT count(*) FROM pg_database WHERE datname IN ('${SMOKE_PG_DB_A}','${SMOKE_PG_DB_B}')), (SELECT count(*) FROM pg_roles WHERE rolname IN ('${SMOKE_PG_USER_A}','${SMOKE_PG_USER_B}')), pg_catalog.has_database_privilege('${SMOKE_PG_USER_A}','${SMOKE_PG_DB_A}','CONNECT'), pg_catalog.has_database_privilege('${SMOKE_PG_USER_A}','${SMOKE_PG_DB_B}','CONNECT');" 2>/dev/null || true)"
        if [[ "$pg_verify_out" == "2|2|t|f" ]]; then
          pg_provisioned=true
          pass "On-demand PostgreSQL provisioning script created temporary test databases and roles"
        else
          fail "On-demand PostgreSQL provisioning verification failed (state='${pg_verify_out}')"
        fi
      else
        fail "On-demand PostgreSQL provisioning script failed"
      fi
    else
      skip "On-demand PostgreSQL provisioning check (PostgreSQL not ready)"
    fi

    if [[ "$pg_provisioned" == "true" ]]; then
      local ddl_out=""
      local ddl_rc=0
      ddl_out="$(run_psql_capture "$SMOKE_PG_USER_A" "$smoke_pg_pass" "$SMOKE_PG_DB_A" \
        "CREATE TABLE _smoke_tbl (id INT PRIMARY KEY); INSERT INTO _smoke_tbl VALUES (1); DROP TABLE _smoke_tbl;" "postgres")" || ddl_rc=$?
      if [[ "$ddl_rc" -eq 0 ]]; then
        pg_auth_ok=true
        pass "Provisioned PostgreSQL role can authenticate and execute migrations on its own database"
      else
        ddl_out="${ddl_out//$'\n'/ }"
        fail "Provisioned PostgreSQL role failed authentication or DDL migration check: ${ddl_out}"
      fi

      local pg_is_super
      pg_is_super="$(docker compose exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" -e PGCONNECT_TIMEOUT=5 postgres \
        psql -h 127.0.0.1 -U "$POSTGRES_USER" -d "${POSTGRES_DB:-postgres}" -tAc \
        "SELECT rolsuper FROM pg_roles WHERE rolname = '${SMOKE_PG_USER_A}'" 2>/dev/null || echo "")"
      if [[ "$pg_is_super" == "f" ]]; then
        pass "Provisioned PostgreSQL role does not have superuser privileges"
      else
        fail "Provisioned PostgreSQL role superuser check failed (rolsuper='${pg_is_super}')"
      fi
    else
      skip "Provisioned PostgreSQL DDL and superuser checks (provisioning failed)"
    fi

    if [[ "$pg_provisioned" == "true" && "$pg_auth_ok" == "true" ]]; then
      local pg_iso_out=""
      local pg_iso_rc=0
      pg_iso_out="$(run_psql_capture "$SMOKE_PG_USER_A" "$smoke_pg_pass" "$SMOKE_PG_DB_B" "SELECT 1" "postgres")" || pg_iso_rc=$?
      local pg_iso_norm
      pg_iso_norm="$(printf '%s' "$pg_iso_out" | tr '\r\n' '  ' | tr -s ' ')"

      local pg_sqlstate_out=""
      local pg_sqlstate_rc=0
      pg_sqlstate_out="$(run_psql_capture "$SMOKE_PG_USER_A" "$smoke_pg_pass" "$SMOKE_PG_DB_A" "SET ROLE ${SMOKE_PG_USER_B};" "postgres" "verbose")" || pg_sqlstate_rc=$?
      local pg_sqlstate_norm
      pg_sqlstate_norm="$(printf '%s' "$pg_sqlstate_out" | tr '\r\n' '  ' | tr -s ' ')"

      if [[ "$pg_iso_rc" -ne 0 ]] && \
         [[ "$pg_iso_norm" == *"permission denied for database"* ]] && \
         [[ "$pg_iso_norm" == *"does not have CONNECT privilege"* ]] && \
         [[ ! "$pg_iso_norm" =~ password\ authentication\ failed|does\ not\ exist|could\ not\ connect|Connection\ refused|timed\ out|not\ running ]] && \
         [[ "$pg_sqlstate_rc" -ne 0 ]] && \
         [[ "$pg_sqlstate_norm" =~ ERROR:[[:space:]]+42501:[[:space:]]+permission\ denied ]]; then
        pass "PostgreSQL cross-database isolation verified (CONNECT denied, SQLSTATE 42501 enforced)"
      elif [[ "$pg_iso_rc" -eq 0 ]]; then
        fail "PostgreSQL cross-database isolation failed (unrelated role accessed database)"
      else
        fail "PostgreSQL cross-database isolation failed with unexpected error instead of permission denial (db_rc=${pg_iso_rc}: '${pg_iso_norm}'; sqlstate_rc=${pg_sqlstate_rc}: '${pg_sqlstate_norm}')"
      fi
    else
      skip "PostgreSQL cross-database isolation check (prerequisite failed)"
    fi

    if [[ "$pg_provisioned" == "true" ]]; then
      local mismatch_out=""
      local mismatch_rc=0
      mismatch_out="$("${SCRIPT_DIR}/provision-postgres-db.sh" "$SMOKE_PG_DB_A" "$SMOKE_PG_USER_B" "$smoke_pg_pass" 2>&1)" || mismatch_rc=$?
      if [[ "$mismatch_rc" -ne 0 ]] && [[ "$mismatch_out" == *"already exists and is owned by"* ]]; then
        local db_owner schema_owner
        db_owner="$(docker compose exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" -e PGCONNECT_TIMEOUT=5 postgres \
          psql -h 127.0.0.1 -U "$POSTGRES_USER" -d "${POSTGRES_DB:-postgres}" -qAtc \
          "SELECT pg_catalog.pg_get_userbyid(datdba) FROM pg_database WHERE datname = '${SMOKE_PG_DB_A}'" 2>/dev/null || echo "")"
        schema_owner="$(docker compose exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" -e PGCONNECT_TIMEOUT=5 postgres \
          psql -h 127.0.0.1 -U "$POSTGRES_USER" -d "$SMOKE_PG_DB_A" -qAtc \
          "SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'public'" 2>/dev/null || echo "")"
        if [[ "$db_owner" == "$SMOKE_PG_USER_A" && "$schema_owner" == "$SMOKE_PG_USER_A" ]]; then
          pass "PostgreSQL owner-mismatch guard rejected conflicting role and preserved existing ownership"
        else
          fail "PostgreSQL ownership state mutated after rejected mismatch (db='${db_owner}', schema='${schema_owner}')"
        fi
      else
        fail "PostgreSQL owner-mismatch guard did not reject conflicting role as expected"
      fi
    else
      skip "PostgreSQL owner-mismatch guard check (provisioning failed)"
    fi
  else
    skip "PostgreSQL readiness check (container is not healthy)"
    skip "On-demand PostgreSQL provisioning check (container is not healthy)"
    skip "Provisioned PostgreSQL DDL and superuser checks (container is not healthy)"
    skip "PostgreSQL cross-database isolation check (container is not healthy)"
    skip "PostgreSQL owner-mismatch guard check (container is not healthy)"
  fi

  # ---------------------------------------------------------------------------
  # MongoDB Checks
  # ---------------------------------------------------------------------------
  if [[ "$MONGO_HEALTHY" == "true" ]]; then
    local mongo_provisioned=false
    local mongo_auth_ok=false
    SMOKE_MONGO_DB="smoke_mongo_${suffix}"
    SMOKE_MONGO_USER="smoke_mongo_user_${suffix}"
    local smoke_mongo_pass
    smoke_mongo_pass="$(generate_ephemeral_secret "$suffix")"

    local ping_out=""
    ping_out="$(docker compose exec -T mongo mongosh --quiet \
      --username "$MONGO_INITDB_ROOT_USERNAME" \
      --password "$MONGO_INITDB_ROOT_PASSWORD" \
      --authenticationDatabase admin \
      --eval "db.adminCommand('ping').ok" 2>/dev/null || true)"
    if echo "$ping_out" | grep -q "1" && check_host_tcp_port "$mongo_port"; then
      MONGO_READY=true
      pass "MongoDB is accepting authenticated connections (host port ${mongo_port})"
    else
      fail "MongoDB readiness, root authentication, or host port ${mongo_port} check failed"
    fi

    if [[ "$MONGO_READY" == "true" ]]; then
      if "${SCRIPT_DIR}/provision-mongo-db.sh" "$SMOKE_MONGO_DB" "$SMOKE_MONGO_USER" "$smoke_mongo_pass" >/dev/null 2>&1; then
        mongo_provisioned=true
        pass "On-demand MongoDB provisioning script created temporary database and scoped user"
      else
        fail "On-demand MongoDB provisioning script failed"
      fi
    else
      skip "On-demand MongoDB provisioning check (MongoDB not ready)"
    fi

    if [[ "$mongo_provisioned" == "true" ]]; then
      if docker compose exec -T -e TARGET_DB="$SMOKE_MONGO_DB" mongo mongosh --quiet \
        --username "$SMOKE_MONGO_USER" \
        --password "$smoke_mongo_pass" \
        --authenticationDatabase "$SMOKE_MONGO_DB" \
        --eval "const d = db.getSiblingDB(process.env.TARGET_DB); d.smoke_col.insertOne({ ok: true }); d.smoke_col.createIndex({ ok: 1 }); d.smoke_col.drop();" >/dev/null 2>&1; then
        mongo_auth_ok=true
        pass "Provisioned MongoDB user can authenticate, write, index, and manage its own database"
      else
        fail "Provisioned MongoDB user failed database operations"
      fi
    else
      skip "Provisioned MongoDB authorized database operation check (provisioning failed)"
    fi

    if [[ "$MONGO_READY" == "true" && "$mongo_provisioned" == "true" && "$mongo_auth_ok" == "true" ]]; then
      local mongo_iso_out=""
      local mongo_iso_rc=0
      mongo_iso_out="$(docker compose exec -T mongo mongosh --quiet \
        --username "$SMOKE_MONGO_USER" \
        --password "$smoke_mongo_pass" \
        --authenticationDatabase "$SMOKE_MONGO_DB" \
        --eval "db.getSiblingDB('admin').getCollectionNames()" 2>&1)" || mongo_iso_rc=$?

      if [[ "$mongo_iso_rc" -eq 0 ]]; then
        fail "MongoDB cross-database isolation failed (scoped user accessed 'admin')"
      elif [[ "$mongo_iso_out" =~ [Nn]ot\ authorized|[Uu]nauthorized ]] && \
           [[ ! "$mongo_iso_out" =~ AuthenticationFailed|MongoNetworkError|ECONNREFUSED|Timed\ out|is\ not\ running ]]; then
        pass "MongoDB cross-database isolation verified"
      else
        fail "MongoDB cross-database isolation failed with unexpected error instead of authorization denial"
      fi
    else
      skip "MongoDB cross-database isolation check (prerequisite failed)"
    fi
  else
    skip "MongoDB readiness check (container is not healthy)"
    skip "On-demand MongoDB provisioning check (container is not healthy)"
    skip "Provisioned MongoDB authorized database operation check (container is not healthy)"
    skip "MongoDB cross-database isolation check (container is not healthy)"
  fi

  # ---------------------------------------------------------------------------
  # RabbitMQ & AMQP 0-9-1 Checks
  # ---------------------------------------------------------------------------
  if [[ "$RMQ_HEALTHY" == "true" ]]; then
    local rmq_admin_api_ok=false
    local rmq_app_ready=false
    local target_rmq_user=""
    local target_rmq_pass=""

    if docker compose exec -T rabbitmq rabbitmq-diagnostics -t 10 -q check_running >/dev/null 2>&1 && \
       check_host_tcp_port "$rmq_amqp_port"; then
      RMQ_READY=true
      pass "RabbitMQ broker is operational (host AMQP port ${rmq_amqp_port})"
    else
      fail "RabbitMQ broker or host AMQP port ${rmq_amqp_port} check failed"
    fi

    if [[ "$RMQ_READY" == "true" ]]; then
      if [[ (-n "${RABBITMQ_APP_USER:-}" && -z "${RABBITMQ_APP_PASSWORD:-}") || (-z "${RABBITMQ_APP_USER:-}" && -n "${RABBITMQ_APP_PASSWORD:-}") ]]; then
        fail "Both RABBITMQ_APP_USER and RABBITMQ_APP_PASSWORD must be provided together"
      elif [[ -n "${RABBITMQ_APP_USER:-}" && -n "${RABBITMQ_APP_PASSWORD:-}" ]]; then
        if [[ "$RABBITMQ_APP_USER" == "$RABBITMQ_ADMIN_USER" ]]; then
          fail "RABBITMQ_APP_USER must not reuse RABBITMQ_ADMIN_USER"
        elif docker compose exec -T rabbitmq rabbitmqctl authenticate_user "$RABBITMQ_APP_USER" "$RABBITMQ_APP_PASSWORD" >/dev/null 2>&1; then
          target_rmq_user="$RABBITMQ_APP_USER"
          target_rmq_pass="$RABBITMQ_APP_PASSWORD"
          rmq_app_ready=true
          pass "Using pre-provisioned RabbitMQ application user '${target_rmq_user}'"
        else
          fail "Pre-provisioned RabbitMQ application user '${RABBITMQ_APP_USER}' failed authentication"
        fi
      else
        SMOKE_RMQ_APP_USER="smoke_rmq_app_${suffix}"
        target_rmq_user="$SMOKE_RMQ_APP_USER"
        target_rmq_pass="$(generate_ephemeral_secret "$suffix")"
        if "${SCRIPT_DIR}/provision-rabbitmq-user.sh" "$target_rmq_user" "$target_rmq_pass" "$amqp_vhost" >/dev/null 2>&1 && \
           docker compose exec -T rabbitmq rabbitmqctl authenticate_user "$target_rmq_user" "$target_rmq_pass" >/dev/null 2>&1; then
          rmq_app_ready=true
          pass "On-demand RabbitMQ provisioning script created non-admin application user"
        else
          fail "On-demand RabbitMQ provisioning script or authentication failed"
        fi
      fi

      if [[ "$rmq_app_ready" == "true" ]]; then
        local rmq_tags=""
        rmq_tags="$(docker compose exec -T rabbitmq rabbitmqctl list_users -q --no-table-headers 2>/dev/null | awk -v u="$target_rmq_user" '$1==u {print $2}' || true)"
        if [[ "$rmq_tags" == "[]" ]]; then
          pass "RabbitMQ application user has no administrator or management tags"
        else
          fail "RabbitMQ application user has unexpected tags '${rmq_tags}'"
        fi
      else
        skip "RabbitMQ application user tag inspection (application user unavailable)"
      fi

      local encoded_vhost="${amqp_vhost//\//%2F}"
      local base_mgmt="http://127.0.0.1:${rmq_mgmt_port}/api"
      if command -v curl >/dev/null 2>&1; then
        if printf 'user = "%s:%s"\n' "$RABBITMQ_ADMIN_USER" "$RABBITMQ_ADMIN_PASSWORD" | \
          curl -fsS --connect-timeout 5 --max-time 10 -K - "${base_mgmt}/overview" >/dev/null 2>&1; then
          rmq_admin_api_ok=true
          pass "RabbitMQ management API is reachable by administrator (host port ${rmq_mgmt_port})"
        else
          fail "RabbitMQ management API is unreachable or administrator authentication failed"
        fi

        if [[ "$rmq_admin_api_ok" == "true" && "$rmq_app_ready" == "true" ]]; then
          local app_http_code=""
          app_http_code="$(printf 'user = "%s:%s"\n' "$target_rmq_user" "$target_rmq_pass" | \
            curl -sS -o /dev/null -w "%{http_code}" --connect-timeout 5 --max-time 10 -K - "${base_mgmt}/overview" 2>/dev/null || true)"
          app_http_code="${app_http_code:-000}"
          if [[ "$app_http_code" == "401" || "$app_http_code" == "403" ]]; then
            pass "RabbitMQ application user cannot access admin management API (HTTP ${app_http_code})"
          elif [[ "$app_http_code" == "200" ]]; then
            fail "RabbitMQ application user unexpectedly accessed admin management API"
          else
            fail "RabbitMQ application user management API check failed unexpectedly (HTTP ${app_http_code})"
          fi
        else
          skip "RabbitMQ non-admin management API rejection check (prerequisite failed)"
        fi
      else
        fail "curl is required for RabbitMQ management API verification"
      fi

      if command -v node >/dev/null 2>&1; then
        local amqp_dir="scripts/amqp"
        local amqp_deps_ok=true
        if [[ ! -d "${amqp_dir}/node_modules/amqplib" ]]; then
          if ! npm --prefix "$amqp_dir" ci --no-audit --no-fund >/dev/null 2>&1 && \
             ! npm --prefix "$amqp_dir" install --no-audit --no-fund >/dev/null 2>&1; then
            amqp_deps_ok=false
            fail "Failed to install AMQP smoke-test dependencies in scripts/amqp"
          fi
        fi

        if [[ "$amqp_deps_ok" == "true" ]]; then
          local amqp_host="127.0.0.1"

          if [[ "$rmq_app_ready" == "true" ]]; then
            local full_out=""
            local full_rc=0
            full_out="$(MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" AMQP_HOST="$amqp_host" AMQP_PORT="$rmq_amqp_port" AMQP_VHOST="$amqp_vhost" \
              AMQP_USER="$target_rmq_user" AMQP_PASS="$target_rmq_pass" AMQP_MODE="full" AMQP_TIMEOUT_MS="5000" \
              node "${amqp_dir}/amqp-smoke-test.mjs" 2>&1)" || full_rc=$?
            if [[ "$full_rc" -eq 0 ]]; then
              pass "AMQP publish with publisher confirms, consume, and ack succeeded using non-admin application credentials"
            else
              fail "AMQP publish-and-consume smoke test failed for non-admin application user: ${full_out}"
            fi

            local bad_out=""
            local bad_rc=0
            bad_out="$(MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" AMQP_HOST="$amqp_host" AMQP_PORT="$rmq_amqp_port" AMQP_VHOST="$amqp_vhost" \
              AMQP_USER="$target_rmq_user" AMQP_PASS="invalid_${suffix}" AMQP_MODE="full" AMQP_TIMEOUT_MS="5000" \
              node "${amqp_dir}/amqp-smoke-test.mjs" 2>&1)" || bad_rc=$?
            if [[ "$bad_rc" -ne 0 ]] && \
               [[ "$bad_out" =~ ACCESS[-_]REFUSED|403|opening\ handshake|authentication ]] && \
               [[ ! "$bad_out" =~ ECONNREFUSED|Timed\ out ]]; then
              pass "AMQP negative test: invalid application credentials rejected"
            elif [[ "$bad_rc" -eq 0 ]]; then
              fail "AMQP negative test failed: invalid credentials were accepted"
            else
              fail "AMQP invalid-credentials test failed with unexpected error instead of auth rejection: ${bad_out}"
            fi
          else
            skip "AMQP publish-and-consume and invalid-credentials tests (application user unavailable)"
          fi

          if [[ "$rmq_admin_api_ok" == "true" ]] && command -v curl >/dev/null 2>&1; then
            PERM_TEST_QUEUE="smarthire.smoke.perm.${suffix}"
            SMOKE_RMQ_RO_USER="smoke_rmq_ro_${suffix}"
            SMOKE_RMQ_WO_USER="smoke_rmq_wo_${suffix}"
            local perm_pass
            perm_pass="$(generate_ephemeral_secret "$suffix")"

            local perm_setup_ok=false
            if printf 'user = "%s:%s"\n' "$RABBITMQ_ADMIN_USER" "$RABBITMQ_ADMIN_PASSWORD" | \
              curl -fsS --connect-timeout 5 --max-time 10 -K - -X PUT -H "Content-Type: application/json" \
              -d '{"auto_delete":false,"durable":false}' \
              "${base_mgmt}/queues/${encoded_vhost}/${PERM_TEST_QUEUE}" >/dev/null 2>&1; then
              if MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" docker compose exec -T \
                -e RO_USER="$SMOKE_RMQ_RO_USER" -e WO_USER="$SMOKE_RMQ_WO_USER" \
                -e PERM_PASS="$perm_pass" -e TARGET_VHOST="$amqp_vhost" \
                rabbitmq sh -eu >/dev/null 2>&1 <<'EOSH'
rabbitmqctl add_user "$RO_USER" "$PERM_PASS" >/dev/null
rabbitmqctl set_user_tags "$RO_USER" >/dev/null
rabbitmqctl set_permissions -p "$TARGET_VHOST" "$RO_USER" "^$" "^$" ".*" >/dev/null

rabbitmqctl add_user "$WO_USER" "$PERM_PASS" >/dev/null
rabbitmqctl set_user_tags "$WO_USER" >/dev/null
rabbitmqctl set_permissions -p "$TARGET_VHOST" "$WO_USER" "^$" ".*" "^$" >/dev/null
EOSH
              then
                perm_setup_ok=true
              fi
            fi

            if [[ "$perm_setup_ok" == "true" ]]; then
              local ro_out=""
              local ro_rc=0
              ro_out="$(MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" AMQP_HOST="$amqp_host" AMQP_PORT="$rmq_amqp_port" AMQP_VHOST="$amqp_vhost" \
                AMQP_USER="$SMOKE_RMQ_RO_USER" AMQP_PASS="$perm_pass" AMQP_MODE="publish-existing" \
                AMQP_EXCHANGE="" AMQP_ROUTING_KEY="$PERM_TEST_QUEUE" AMQP_TIMEOUT_MS="5000" \
                node "${amqp_dir}/amqp-smoke-test.mjs" 2>&1)" || ro_rc=$?
              if [[ "$ro_rc" -ne 0 ]] && [[ "$ro_out" =~ ACCESS[-_]REFUSED|403 ]] && \
                 [[ ! "$ro_out" =~ ECONNREFUSED|Timed\ out ]]; then
                pass "AMQP negative test: user missing write permission rejected on publish"
              elif [[ "$ro_rc" -eq 0 ]]; then
                fail "AMQP negative test failed: user without write permission published message"
              else
                fail "AMQP missing-write-permission test failed unexpectedly: ${ro_out}"
              fi

              local wo_out=""
              local wo_rc=0
              wo_out="$(MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" AMQP_HOST="$amqp_host" AMQP_PORT="$rmq_amqp_port" AMQP_VHOST="$amqp_vhost" \
                AMQP_USER="$SMOKE_RMQ_WO_USER" AMQP_PASS="$perm_pass" AMQP_MODE="consume-existing" \
                AMQP_QUEUE="$PERM_TEST_QUEUE" AMQP_TIMEOUT_MS="5000" \
                node "${amqp_dir}/amqp-smoke-test.mjs" 2>&1)" || wo_rc=$?
              if [[ "$wo_rc" -ne 0 ]] && [[ "$wo_out" =~ ACCESS[-_]REFUSED|403 ]] && \
                 [[ ! "$wo_out" =~ ECONNREFUSED|Timed\ out ]]; then
                pass "AMQP negative test: user missing read permission rejected on consume"
              elif [[ "$wo_rc" -eq 0 ]]; then
                fail "AMQP negative test failed: user without read permission consumed queue"
              else
                fail "AMQP missing-read-permission test failed unexpectedly: ${wo_out}"
              fi
            else
              fail "Failed to prepare isolated queue and test users for AMQP permission checks"
            fi
          else
            skip "AMQP permission-denial negative tests (admin management API unavailable)"
          fi
        else
          skip "AMQP functional and negative tests (amqplib dependencies unavailable)"
        fi
      else
        fail "Node.js is required to execute scripts/amqp/amqp-smoke-test.mjs"
      fi
    else
      skip "RabbitMQ app user provisioning and management API checks (broker not ready)"
      skip "AMQP functional and negative tests (broker not ready)"
    fi
  else
    skip "RabbitMQ broker and management checks (container is not healthy)"
    skip "RabbitMQ app user provisioning check (container is not healthy)"
    skip "AMQP functional and negative tests (container is not healthy)"
  fi

  # ---------------------------------------------------------------------------
  # Shared Network & Persistent Volumes
  # ---------------------------------------------------------------------------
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
  echo "Smoke test summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed, ${SKIP_COUNT} skipped."
  if [[ "$FAIL_COUNT" -gt 0 || "$PASS_COUNT" -eq 0 ]]; then
    exit 1
  fi
}

main "$@"
