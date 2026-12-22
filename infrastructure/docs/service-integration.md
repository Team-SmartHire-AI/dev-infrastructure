# Microservice Integration Guide

This guide explains how SmartHire AI microservices provision their own databases and connect to the shared local **PostgreSQL**, **MongoDB**, and **RabbitMQ** infrastructure managed by `infrastructure/`.

---

## 1. Suggested Local Workspace Structure

Keep `infrastructure` and microservice repositories as sibling directories under a shared workspace folder:

```text
SmartHire/
├── infrastructure/          # Shared PostgreSQL + MongoDB + RabbitMQ Compose project
├── <service-a>/             # Independent microservice repo (e.g., PostgreSQL-backed)
├── <service-b>/             # Independent microservice repo (e.g., MongoDB-backed)
├── <service-c>/             # Independent stateless microservice / gateway repo
└── frontend/                # React frontend repo
```

---

## 2. Provision Your Service Database First

No microservice databases are hardcoded in `infrastructure/`. After starting the stack (`docker compose up -d --wait`), provision your service's isolated database and dedicated credentials:

**PostgreSQL:**

```powershell
# Windows (PowerShell)
.\scripts\provision-postgres-db.ps1 -Database <service_db> -Username <service_user>
```

```bash
# Linux / macOS
./scripts/provision-postgres-db.sh <service_db> <service_user>
```

**MongoDB:**

```powershell
# Windows (PowerShell)
.\scripts\provision-mongo-db.ps1 -Database <service_db> -Username <service_user>
```

```bash
# Linux / macOS
./scripts/provision-mongo-db.sh <service_db> <service_user>
```

*(Each microservice must use its own separate `<service_db>` and `<service_user>` credentials, never the shared admin/root user.)*

**RabbitMQ (Non-Admin Application Credentials):**

```powershell
# Windows (PowerShell)
.\scripts\provision-rabbitmq-user.ps1 -Username <service_mq_user>
```

```bash
# Linux / macOS
./scripts/provision-rabbitmq-user.sh <service_mq_user>
```

*(Never use `RABBITMQ_ADMIN_USER` from `infrastructure/.env` inside a microservice; provision dedicated non-admin AMQP credentials instead.)*

---

## 3. Host-Based Connection Examples (`npm run dev`)

Use `localhost` and the published host ports configured in `infrastructure/.env` (defaults: PostgreSQL `5432`, MongoDB `27017`, RabbitMQ `5672`):

```env
# PostgreSQL-backed microservice running on host
DATABASE_URL=postgresql://<SERVICE_DB_USER>:<URL_ENCODED_PASSWORD>@localhost:5432/<SERVICE_DB_NAME>

# MongoDB-backed microservice running on host
MONGODB_URI=mongodb://<SERVICE_DB_USER>:<URL_ENCODED_PASSWORD>@localhost:27017/<SERVICE_DB_NAME>?authSource=<SERVICE_DB_NAME>

# RabbitMQ (event-driven services - use non-admin credentials from provision-rabbitmq-user)
RABBITMQ_URL=amqp://<SERVICE_MQ_USER>:<URL_ENCODED_PASSWORD>@localhost:5672
```

---

## 4. Container-Based Connection Examples (Docker Compose)

When running a microservice inside its own Docker container, use Docker DNS service names (`postgres`, `mongo`, `rabbitmq`) and internal container ports (`5432`, `27017`, `5672`):

```env
# PostgreSQL-backed microservice running inside Docker
DATABASE_URL=postgresql://<SERVICE_DB_USER>:<URL_ENCODED_PASSWORD>@postgres:5432/<SERVICE_DB_NAME>

# MongoDB-backed microservice running inside Docker
MONGODB_URI=mongodb://<SERVICE_DB_USER>:<URL_ENCODED_PASSWORD>@mongo:27017/<SERVICE_DB_NAME>?authSource=<SERVICE_DB_NAME>

# RabbitMQ (use non-admin credentials from provision-rabbitmq-user)
RABBITMQ_URL=amqp://<SERVICE_MQ_USER>:<URL_ENCODED_PASSWORD>@rabbitmq:5672
```

*(If a password contains special characters such as `@`, `:`, `/`, `?`, `#`, `&`, `%`, `=`, or `+`, URL-encode them first. Never use `localhost` inside a Docker container to reach infrastructure services.)*

---

## 5. Example External Docker Network Configuration (`docker-compose.yml` in a Microservice Repo)

Add this snippet to a microservice repository's `docker-compose.yml` (without modifying `infrastructure/docker-compose.yml`):

```yaml
services:
  app:
    build: .
    container_name: smarthire-<service-name>
    env_file:
      - .env
    ports:
      - '127.0.0.1:3001:3000'
    networks:
      - smarthire-network
    restart: unless-stopped

networks:
  smarthire-network:
    external: true
    name: smarthire-network
```

---

## 6. Startup, Resilience, and Shutdown Order

1. **Startup:** Start `infrastructure` first (`docker compose up -d --wait`) so `smarthire-network`, PostgreSQL, MongoDB, and RabbitMQ are healthy before starting microservices.
2. **Cross-Repo Dependency Limitation:** Docker Compose `depends_on` only works within a single Compose project. Microservices in separate repositories **must**:
   - Retry database connections on startup with bounded exponential backoff.
   - Handle RabbitMQ connection drops and reconnect automatically.
3. **Shutdown:** Stop containerized microservices first (`docker compose down` in each service repo), then stop `infrastructure` (`docker compose down` in `infrastructure/`).

---

### 7. Ownership Responsibilities

### Database Schemas & Migrations
- `infrastructure/` provides only the database engines and on-demand database/role provisioning scripts.
- Each microservice repository owns its own schema definitions, Prisma/TypeORM/Mongoose/SQL migrations, indexes, and seed scripts, executing migrations against its assigned database using its dedicated service credentials.

### Event Exchanges and Queues
- Each publishing or consuming microservice declares its own RabbitMQ exchanges, queues, bindings, and dead-letter queues idempotently on startup (`assertExchange`, `assertQueue`, `bindQueue`).
- Use **durable** exchanges/queues (`durable: true`) and **persistent** messages (`persistent: true`) so events survive broker restarts.
