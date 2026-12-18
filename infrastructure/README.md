# SmartHire AI – Local Development Infrastructure

Centralized, reusable Docker Compose local development infrastructure for **SmartHire AI** microservices, providing **PostgreSQL**, **MongoDB**, and **RabbitMQ** over a shared Docker bridge network—with **zero hardcoded microservice databases** and on-demand least-privilege database provisioning.

---

## 1. Project Overview

SmartHire AI is an AI-powered recruitment platform built on an event-driven microservices architecture (Node.js, Express, TypeScript, React, PostgreSQL, MongoDB, RabbitMQ). Each microservice lives in its own repository, owns its own schemas and migrations, and connects to shared local backing services managed from this repository.

## 2. Purpose of the Infrastructure Repository

- Give every team member a consistent, one-command local PostgreSQL, MongoDB, and RabbitMQ setup.
- Enforce **database-per-service** isolation without hardcoding microservice names or credentials into the shared infrastructure repository.
- Provide reusable, on-demand provisioning scripts so any developer can create isolated databases and dedicated service credentials for their own microservice.

## 3. Infrastructure Architecture

```text
+-----------------------------------------------------------------------------+
| Host Machine (127.0.0.1)                                                    |
|  - Microservices via `npm run dev` (localhost:5432, 27017, 5672)            |
|  - React Frontend (`http://localhost:5173`)                                 |
+----------------------+--------------------------+---------------------------+
                       |                          |
     127.0.0.1:5432    |   127.0.0.1:27017        |   127.0.0.1:5672 / 15672
                       v                          v
+----------------------+--------------------------+---------------------------+
| Docker Bridge Network: `smarthire-network`                                  |
|                                                                             |
|  +-------------------------+ +---------------------+ +-------------------+  |
|  | smarthire-postgres      | | smarthire-mongo     | | smarthire-rabbitmq|  |
|  | postgres:16.6-alpine    | | mongo:7.0.15        | | rabbitmq:3.13.7   |  |
|  | Host: `postgres:5432`   | | Host: `mongo:27017` | | Host: `rabbitmq`  |  |
|  | Vol: smarthire-         | | Vol: smarthire-     | | Vol: smarthire-   |  |
|  |      postgres-data      | |      mongo-data     | |      rabbitmq-data|  |
|  +-------------------------+ +---------------------+ +-------------------+  |
|                                                                             |
|  +-----------------------------------------------------------------------+  |
|  | Optional Containerized Microservices (join external network)          |  |
|  | Connect via `postgres:5432`, `mongo:27017`, `rabbitmq:5672`           |  |
|  +-----------------------------------------------------------------------+  |
+-----------------------------------------------------------------------------+
```

## 4. Folder Structure

```text
dev-infrastructure/
├── .gitignore                        # Excludes .env, logs, and OS/IDE files
├── .gitattributes                    # Enforces LF line endings on shell scripts & configs
└── infrastructure/
    ├── docker-compose.yml            # PostgreSQL, MongoDB, RabbitMQ, volumes, shared network
    ├── .env                          # Local environment config (gitignored, not committed)
    ├── .env.example                  # Shared infrastructure admin & port placeholders (tracked)
    ├── README.md                     # Infrastructure setup and operations guide
    ├── init/
    │   └── 01-init-databases.sh      # Base cluster hardening (no hardcoded service DBs)
    ├── config/
    │   └── rabbitmq.conf             # Minimal broker and management configuration
    ├── scripts/
    │   ├── provision-postgres-db.sh    # On-demand PostgreSQL DB + role provisioning (Bash)
    │   ├── provision-postgres-db.ps1   # On-demand PostgreSQL DB + role provisioning (PowerShell)
    │   ├── provision-mongo-db.sh       # On-demand MongoDB DB + scoped user provisioning (Bash)
    │   ├── provision-mongo-db.ps1      # On-demand MongoDB DB + scoped user provisioning (PowerShell)
    │   ├── provision-rabbitmq-user.sh  # On-demand RabbitMQ non-admin app user provisioning (Bash)
    │   ├── provision-rabbitmq-user.ps1 # On-demand RabbitMQ non-admin app user provisioning (PowerShell)
    │   ├── smoke-test.sh               # Cross-platform verification (Linux / macOS)
    │   └── smoke-test.ps1              # Cross-platform verification (Windows PowerShell)
    └── docs/
        └── service-integration.md    # Microservice connection & network integration guide
```

## 5. Required Prerequisites

- **Git**
- **Docker Engine** / **Docker Desktop** (with **Docker Compose v2**)
- **curl** *(for Linux/macOS smoke tests)* or **PowerShell 5.1+** *(Windows)*

## 6. Docker Installation and Verification

1. Install Docker Desktop (Windows/macOS) or Docker Engine + Docker Compose plugin (Linux).
2. Ensure the Docker daemon is running, then verify:

```bash
docker --version
docker compose version
docker info
```

## 7. Repository Cloning Instructions

```bash
git clone https://github.com/Team-SmartHire-AI/dev-infrastructure.git
cd dev-infrastructure/infrastructure
```

## 8. Environment Variable Setup

Copy `.env.example` to `.env` and update all `change_me_*` placeholders with local admin passwords:

**Windows (PowerShell):**

```powershell
Copy-Item .env.example .env
```

**Linux / macOS:**

```bash
cp .env.example .env
```

> **Special Characters in Passwords:** If a password contains characters such as `@`, `:`, `/`, `?`, `#`, `&`, `%`, `=`, or `+`, URL-encode them when constructing `DATABASE_URL`, `MONGODB_URI`, or `RABBITMQ_URL` in your microservice (for example, `P@ss:1` → `P%40ss%3A1`).

## 9. Quick-Start Instructions

1. Configure `.env` (see Section 8).
2. Validate the Compose file and start the stack:

```bash
docker compose config --quiet
docker compose up -d --wait
```

3. Provision an isolated database and credentials for your microservice on demand (see Section 11).
4. Run the smoke test to verify containers, on-demand provisioning, isolation, RabbitMQ messaging, network, and volumes:

**Windows (PowerShell):**

```powershell
.\scripts\smoke-test.ps1
```

**Linux / macOS:**

```bash
chmod +x scripts/*.sh
./scripts/smoke-test.sh
```

## 10. Infrastructure Services and Port Mappings

All host ports are bound to `127.0.0.1` only so infrastructure services are not exposed to external networks.

| Service | Container Name | Pinned Image | Internal Port | Default Host Binding |
| --- | --- | --- | --- | --- |
| PostgreSQL | `smarthire-postgres` | `postgres:16.6-alpine` | `5432` | `127.0.0.1:5432` (`POSTGRES_PORT`) |
| MongoDB | `smarthire-mongo` | `mongo:7.0.15` | `27017` | `127.0.0.1:27017` (`MONGO_PORT`) |
| RabbitMQ (AMQP) | `smarthire-rabbitmq` | `rabbitmq:3.13.7-management-alpine` | `5672` | `127.0.0.1:5672` (`RABBITMQ_AMQP_PORT`) |
| RabbitMQ (UI/API) | `smarthire-rabbitmq` | `rabbitmq:3.13.7-management-alpine` | `15672` | `127.0.0.1:15672` (`RABBITMQ_MGMT_PORT`) |

## 11. On-Demand Database & Messaging Credential Provisioning

No microservice databases or application messaging users are hardcoded in this repository. Each microservice provisions its own isolated database and separate least-privilege credentials using the reusable scripts below.

### Provision a PostgreSQL Database & Least-Privilege Role

Creates `<db_name>`, creates/updates a non-superuser role (`NOSUPERUSER NOCREATEDB NOCREATEROLE`), revokes `PUBLIC` access on the database and `public` schema, and grants ownership/migration privileges within `<db_name>` only.

**Windows (PowerShell):**

```powershell
.\scripts\provision-postgres-db.ps1 -Database <service_db> -Username <service_user>
```

**Linux / macOS:**

```bash
./scripts/provision-postgres-db.sh <service_db> <service_user>
```

*(You will be prompted securely for the password without echoing it, or you may pass a 3rd argument / `SERVICE_DB_PASSWORD` env var for automation.)*

### Provision a MongoDB Database & Scoped User

Creates/updates a user inside `<db_name>` with `readWrite` and `dbAdmin` roles scoped **exclusively** to `<db_name>` (allowing CRUD, indexes, and schema migrations within that DB with no access to `admin` or other service DBs).

**Windows (PowerShell):**

```powershell
.\scripts\provision-mongo-db.ps1 -Database <service_db> -Username <service_user>
```

**Linux / macOS:**

```bash
./scripts/provision-mongo-db.sh <service_db> <service_user>
```

- **Initialization note:** `init/01-init-databases.sh` runs only on an empty `smarthire-postgres-data` volume and only hardens the base `POSTGRES_DB`. On-demand provisioning scripts work against the running container at any time without deleting existing volumes.
- **Schema ownership:** Tables, collections, indexes, and migrations are owned strictly by each individual microservice repository—never by `infrastructure/`.

### Provision a Non-Admin RabbitMQ Application User

Creates/updates a RabbitMQ application user with **no `administrator` or Management UI tags** and configures AMQP permissions on the target vhost (`/` by default), keeping microservice credentials strictly separated from `RABBITMQ_ADMIN_USER`.

**Windows (PowerShell):**

```powershell
.\scripts\provision-rabbitmq-user.ps1 -Username <service_mq_user>
```

**Linux / macOS:**

```bash
./scripts/provision-rabbitmq-user.sh <service_mq_user>
```

## 12. RabbitMQ Management Dashboard Access

- **URL:** `http://localhost:15672` (or `http://127.0.0.1:<RABBITMQ_MGMT_PORT>`)
- **Credentials:** `RABBITMQ_ADMIN_USER` and `RABBITMQ_ADMIN_PASSWORD` from `.env` (administrator account only—never use these credentials inside microservice `.env` files)
- A fixed `hostname: rabbitmq` and `RABBITMQ_NODENAME=rabbit@rabbitmq` ensure persisted queues, exchanges, and messages remain accessible across container recreations.

## 13. Host-Based Microservice Integration

When running a microservice directly on the host (`npm run dev`):
- **PostgreSQL:** `localhost:${POSTGRES_PORT:-5432}`
- **MongoDB:** `localhost:${MONGO_PORT:-27017}`
- **RabbitMQ:** `localhost:${RABBITMQ_AMQP_PORT:-5672}`

## 14. Container-Based Microservice Integration

When running a microservice inside Docker (from its own repository), attach its Compose service to the external `smarthire-network`:
- **PostgreSQL:** `postgres:5432`
- **MongoDB:** `mongo:27017`
- **RabbitMQ:** `rabbitmq:5672`

See [docs/service-integration.md](./docs/service-integration.md) for full `docker-compose.yml` and `.env` examples.

## 15. Docker Networking Explanation

- `docker-compose.yml` defines a shared bridge network named `smarthire-network`.
- Containers attached to `smarthire-network` resolve each other by service name (`postgres`, `mongo`, `rabbitmq`).
- **Network lifecycle:** If external microservice containers are attached to `smarthire-network`, `docker compose down` in `infrastructure/` cannot remove the network until those application containers are stopped/disconnected first. Stop application containers before bringing down the infrastructure network.

## 16. Available Docker Compose Commands

Run inside `infrastructure/`:

```bash
docker compose config --quiet   # Validate docker-compose.yml and required .env variables
docker compose pull             # Pull pinned official images
docker compose up -d --wait     # Start services and wait until health checks pass
docker compose ps               # View container status and health
docker compose logs -f          # Stream logs from PostgreSQL, MongoDB, and RabbitMQ
docker compose stop             # Stop running containers (keep containers & volumes)
docker compose start            # Start previously stopped containers
docker compose restart          # Restart containers
docker compose down             # Stop and remove containers & network (keeps volumes)
```

## 17. Health Checks and Smoke-Test Execution

### Running vs. Healthy Containers
- **Running:** The container process has started, but database or broker startup may still be completing.
- **Healthy:** The container's health check has succeeded:
  - **PostgreSQL:** Confirms TCP readiness and authenticated `SELECT 1` on `POSTGRES_DB`.
  - **MongoDB:** Confirms authenticated `db.adminCommand('ping').ok` returns `1`.
  - **RabbitMQ:** Confirms `rabbitmq-diagnostics -q check_running` succeeds.

### Startup Dependencies & Resilience
- PostgreSQL, MongoDB, and RabbitMQ have **no `depends_on` links between them** because they are independent services.
- Within the *same* `docker-compose.yml`, you can use `depends_on` with `condition: service_healthy`.
- Across *independent* Compose repositories, Docker Compose `depends_on` **cannot** reference containers in another Compose file. Every microservice **must** implement startup connection retries/backoff for its database and automatic reconnection handling for RabbitMQ.
- **Recommended order:** Start `infrastructure` (`docker compose up -d --wait`) → start microservices. On shutdown: stop microservices → stop `infrastructure`.

### Smoke Tests
Run `./scripts/smoke-test.sh` (Linux/macOS) or `.\scripts\smoke-test.ps1` (Windows) to verify container health, on-demand PostgreSQL & MongoDB provisioning, least-privilege isolation, RabbitMQ publish/consume on a temporary queue, network, and volumes. All temporary smoke-test databases, roles, users, and queues are automatically deleted on exit.

## 18. Persistent Volume Management

Named volumes: `smarthire-postgres-data`, `smarthire-mongo-data`, and `smarthire-rabbitmq-data`.

| Command | Containers & Network | Named Volumes (Data) |
| --- | --- | --- |
| `docker compose stop` | Kept (stopped) | Preserved |
| `docker compose down` | Removed | Preserved |
| `docker compose down -v` | Removed | **PERMANENTLY DELETED** |

> **Warning:** `docker compose down -v` permanently destroys all local PostgreSQL databases, MongoDB databases, and RabbitMQ broker state.
>
> **RabbitMQ Persistence Note:** A Docker volume preserves durable broker metadata and persisted messages on disk, but application code must still declare **durable queues/exchanges** and publish messages with **persistent delivery mode (`deliveryMode: 2` / `persistent: true`)** for messages to survive broker restarts.

### Manual Persistence Verification (Non-Destructive)
1. Provision a service database using `scripts/provision-postgres-db.*` or `scripts/provision-mongo-db.*` and insert a test record (or create a durable queue in RabbitMQ).
2. Run `docker compose down && docker compose up -d --wait`.
3. Confirm the provisioned database/user/data and durable queue are still intact after container recreation.

## 19. Provisioning a New Microservice Database

Simply run the appropriate on-demand provisioning script for the new microservice (no edits to `docker-compose.yml`, `.env.example`, or init scripts required):
- PostgreSQL: `.\scripts\provision-postgres-db.ps1 <service_db> <service_user>` or `./scripts/provision-postgres-db.sh <service_db> <service_user>`
- MongoDB: `.\scripts\provision-mongo-db.ps1 <service_db> <service_user>` or `./scripts/provision-mongo-db.sh <service_db> <service_user>`

## 20. Security Considerations

- Ports bind strictly to `127.0.0.1`.
- Official pinned images (`postgres:16.6-alpine`, `mongo:7.0.15`, `rabbitmq:3.13.7-management-alpine`); no `latest` tags, no `privileged: true`, no Docker socket mounts.
- Each microservice receives its own separate, least-privilege credentials (`NOSUPERUSER` in PostgreSQL; `readWrite` + `dbAdmin` on its own DB in MongoDB; tagless AMQP-only user in RabbitMQ separated from `RABBITMQ_ADMIN_USER`).
- `.env` is excluded via `.gitignore`; provisioning and smoke-test scripts never print credentials.
- Intended strictly for local development—do not reuse `.env` placeholders or Compose settings in production.

## 21. Troubleshooting

| Issue | Likely Cause & Resolution |
| --- | --- |
| **Docker daemon not running** | Start Docker Desktop (Windows/macOS) or `sudo systemctl start docker` (Linux). |
| **Port already in use** | Another local PostgreSQL (`5432`), MongoDB (`27017`), or RabbitMQ (`5672`/`15672`) is running. Stop it or change the port in `.env`. |
| **Missing environment variables** | `.env` was not created or is missing keys. Copy `.env.example` to `.env` and fill in every required variable. |
| **PostgreSQL / MongoDB authentication failures** | Password mismatch with existing volume, unescaped special characters in URI, wrong `authSource=<db_name>` for MongoDB, or service DB/user not yet provisioned via `scripts/provision-*`. |
| **RabbitMQ authentication failures** | Credentials in `.env` do not match the already-initialized `smarthire-rabbitmq-data` volume, or special characters in `RABBITMQ_URL` need URL encoding. |
| **Unhealthy containers** | Inspect `docker compose logs postgres`, `docker compose logs mongo`, or `docker compose logs rabbitmq`. |
| **Database init scripts not executing** | `init/` only runs on a brand-new empty volume. Use `scripts/provision-postgres-db.*` to create databases at any time without touching volumes. |
| **Existing volumes contain older admin credentials** | Changing admin passwords in `.env` after initial startup does not alter existing root users stored in volumes. Update the password inside the DB/broker or intentionally reset local volumes (`docker compose down -v`). |
| **Microservices unable to connect** | Confirm `docker compose ps` shows `healthy`, verify host/port vs container hostname, and check provisioned credentials. |
| **Incorrect `localhost` inside containers** | Inside a Docker container, `localhost` refers to that container itself. Use `postgres`, `mongo`, and `rabbitmq` instead of `localhost`. |
| **Shared Docker network not found** | Start `infrastructure` (`docker compose up -d --wait`) before starting containerized microservices that reference `external: true` network `smarthire-network`. |
| **Windows shell script line-ending issues (`\r`)** | Ensure `.sh` files use LF (`\n`). `.gitattributes` enforces LF; if edited locally on Windows, convert CRLF to LF before running. |

## 22. Infrastructure Update Workflow

1. Pull latest changes in `infrastructure/`: `git pull`
2. Compare `.env.example` with your local `.env` and add any new variables.
3. Pull updated pinned images and recreate containers without deleting volumes:

```bash
docker compose pull
docker compose up -d --wait
```

4. Re-run `./scripts/smoke-test.sh` or `.\scripts\smoke-test.ps1`.

## 23. Scope and Limitations

- **Local development only:** Not hardened or structured for production deployment (no TLS, replica sets, clustering, or secret manager integration).
- **No hardcoded service databases:** Provisioned on demand via `scripts/provision-postgres-db.*` and `scripts/provision-mongo-db.*`.
- **No application schemas:** Services own their own tables, collections, indexes, migrations, queues, and exchanges.
