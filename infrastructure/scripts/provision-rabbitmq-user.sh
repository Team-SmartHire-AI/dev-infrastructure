#!/usr/bin/env bash
# =============================================================================
# SmartHire AI - On-Demand RabbitMQ Application User Provisioning (Linux/macOS)
# =============================================================================
# Usage:
#   ./scripts/provision-rabbitmq-user.sh <username> [password] [vhost]
#
# Creates a dedicated RabbitMQ application user with NO administrator or
# management UI tags and configures vhost permissions for AMQP messaging.
# Never prints secrets.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${INFRA_DIR}/.env"

usage() {
  echo "Usage: $0 <username> [password] [vhost]" >&2
  echo "Example: $0 orders_service_mq" >&2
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

validate_username() {
  local value="$1"
  if [[ ! "$value" =~ ^[a-zA-Z][a-zA-Z0-9_.-]{0,62}$ ]]; then
    echo "ERROR: Invalid RabbitMQ username '${value}'. Must match ^[a-zA-Z][a-zA-Z0-9_.-]{0,62}$." >&2
    exit 1
  fi
  if [[ "$value" == "guest" ]]; then
    echo "ERROR: Built-in 'guest' account cannot be used as a microservice application user." >&2
    exit 1
  fi
}

main() {
  if [[ $# -lt 1 || $# -gt 3 ]]; then
    usage
  fi

  local app_user="$1"
  local app_password="${2:-${SERVICE_MQ_PASSWORD:-}}"

  load_env_file

  local target_vhost="${3:-${RABBITMQ_VHOST:-/}}"

  validate_username "$app_user"

  if [[ "$app_user" == "$RABBITMQ_ADMIN_USER" ]]; then
    echo "ERROR: Application user must not reuse the RabbitMQ infrastructure administrator account '${RABBITMQ_ADMIN_USER}'." >&2
    exit 1
  fi

  if [[ -z "$app_password" ]]; then
    if [[ -t 0 ]]; then
      read -rsp "Enter password for RabbitMQ application user '${app_user}': " app_password
      echo ""
    else
      echo "ERROR: Password not provided. Pass as 2nd argument or set SERVICE_MQ_PASSWORD." >&2
      exit 1
    fi
  fi

  if [[ -z "$app_password" ]]; then
    echo "ERROR: RabbitMQ application password must not be empty." >&2
    exit 1
  fi

  cd "$INFRA_DIR"

  if ! docker compose -f "docker-compose.yml" exec -T rabbitmq rabbitmq-diagnostics -q check_running >/dev/null 2>&1; then
    echo "ERROR: RabbitMQ container 'smarthire-rabbitmq' is not running or not ready. Run 'docker compose up -d --wait' first." >&2
    exit 1
  fi

  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" docker compose -f "docker-compose.yml" exec -T \
    -e TARGET_USER="$app_user" \
    -e TARGET_PASS="$app_password" \
    -e TARGET_VHOST="$target_vhost" \
    rabbitmq sh -eu <<'EOSH' >/dev/null
if rabbitmqctl list_users -q --no-table-headers | awk '{print $1}' | grep -qxF "$TARGET_USER"; then
  rabbitmqctl change_password "$TARGET_USER" "$TARGET_PASS" >/dev/null
else
  rabbitmqctl add_user "$TARGET_USER" "$TARGET_PASS" >/dev/null
fi

rabbitmqctl set_user_tags "$TARGET_USER" >/dev/null

if ! rabbitmqctl list_vhosts -q --no-table-headers | awk '{print $1}' | grep -qxF "$TARGET_VHOST"; then
  rabbitmqctl add_vhost "$TARGET_VHOST" >/dev/null
fi

rabbitmqctl set_permissions -p "$TARGET_VHOST" "$TARGET_USER" ".*" ".*" ".*" >/dev/null
EOSH

  local vhost_suffix=""
  if [[ "$target_vhost" != "/" ]]; then
    local trimmed="${target_vhost#/}"
    vhost_suffix="/${trimmed}"
  fi

  echo "[OK] Provisioned non-admin RabbitMQ application user '${app_user}' on vhost '${target_vhost}'."
  echo "     Host URL:      amqp://${app_user}:<URL_ENCODED_PASSWORD>@localhost:${RABBITMQ_AMQP_PORT:-5672}${vhost_suffix}"
  echo "     Container URL: amqp://${app_user}:<URL_ENCODED_PASSWORD>@rabbitmq:5672${vhost_suffix}"
}

main "$@"
