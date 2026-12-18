# =============================================================================
# SmartHire AI - Local Infrastructure Smoke Test (Windows PowerShell)
# =============================================================================
# Non-destructive verification of Docker, Compose, PostgreSQL, MongoDB,
# RabbitMQ, on-demand provisioning, least-privilege isolation, messaging,
# networking, and volumes. Cleans up all temporary test resources and never
# prints credentials.
# =============================================================================

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$InfraDir = Split-Path -Parent $ScriptDir
$EnvFile = Join-Path $InfraDir '.env'

$script:PassCount = 0
$script:FailCount = 0

function Add-Pass {
  param([string]$Message)
  Write-Host "[PASS] $Message" -ForegroundColor Green
  $script:PassCount++
}

function Add-Fail {
  param([string]$Message)
  Write-Host "[FAIL] $Message" -ForegroundColor Red
  $script:FailCount++
}

function Load-EnvMap {
  param([string]$Path)

  if (-not (Test-Path $Path)) {
    throw "Missing .env file at $Path. Copy .env.example to .env first."
  }

  $map = @{}
  foreach ($rawLine in Get-Content -Path $Path) {
    $line = $rawLine.Trim()
    if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith('#')) { continue }
    $eqIndex = $line.IndexOf('=')
    if ($eqIndex -lt 1) { continue }
    $key = $line.Substring(0, $eqIndex).Trim()
    $val = $line.Substring($eqIndex + 1).Trim()
    if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
      $val = $val.Substring(1, $val.Length - 2)
    }
    $map[$key] = $val
  }
  return $map
}

function Test-ContainerState {
  param([string]$ContainerName)

  $prevErrorAction = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $running = (& docker inspect -f '{{.State.Running}}' $ContainerName 2>$null)
    if ($LASTEXITCODE -eq 0 -and $running -eq 'true') {
      Add-Pass "Container '$ContainerName' is running"
    }
    else {
      Add-Fail "Container '$ContainerName' is not running"
      return
    }

    $health = (& docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' $ContainerName 2>$null)
    if ($LASTEXITCODE -eq 0 -and $health -eq 'healthy') {
      Add-Pass "Container '$ContainerName' is healthy"
    }
    else {
      Add-Fail "Container '$ContainerName' health status is '$health' (expected 'healthy')"
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }
}

function Invoke-PsqlCheck {
  param(
    [string]$User,
    [string]$Password,
    [string]$Database,
    [string]$Sql
  )

  $prevErrorAction = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $output = & docker compose -f (Join-Path $InfraDir 'docker-compose.yml') exec -T -e "PGPASSWORD=$Password" postgres `
      psql -h 127.0.0.1 -U $User -d $Database -v ON_ERROR_STOP=1 -tAc $Sql 2>&1
    return @{
      ExitCode = $LASTEXITCODE
      Output   = ($output | Out-String).Trim()
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }
}

$suffix = "${PID}_$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
$smokePgDbA = "smoke_pg_a_$suffix"
$smokePgDbB = "smoke_pg_b_$suffix"
$smokePgUserA = "smoke_pg_user_a_$suffix"
$smokePgUserB = "smoke_pg_user_b_$suffix"
$smokePgPass = "smoke_pg_pass_$suffix"

$smokeMongoDb = "smoke_mongo_$suffix"
$smokeMongoUser = "smoke_mongo_user_$suffix"
$smokeMongoPass = "smoke_mongo_pass_$suffix"

$smokeRmqAppUser = "smoke_rmq_app_$suffix"
$smokeRmqAppPass = "smoke_rmq_pass_$suffix"

$tempQueue = "smarthire-smoke-test-$suffix"

$envMap = $null
$authHeaders = $null
$baseMgmt = ''
$encodedVhost = ''

Push-Location $InfraDir
try {
  $prevErrorAction = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    & docker info *> $null
    if ($LASTEXITCODE -eq 0) {
      Add-Pass 'Docker CLI and daemon are available'
    }
    else {
      Add-Fail 'Docker CLI or daemon is unavailable'
      exit 1
    }

    & docker compose version *> $null
    if ($LASTEXITCODE -eq 0) {
      Add-Pass 'Docker Compose is available'
    }
    else {
      Add-Fail 'Docker Compose is unavailable'
      exit 1
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }

  $envMap = Load-EnvMap -Path $EnvFile
  Add-Pass 'Loaded environment configuration from .env'

  Test-ContainerState -ContainerName 'smarthire-postgres'
  Test-ContainerState -ContainerName 'smarthire-mongo'
  Test-ContainerState -ContainerName 'smarthire-rabbitmq'

  $prevErrorAction = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    & docker compose exec -T postgres pg_isready -h 127.0.0.1 -U $envMap['POSTGRES_USER'] *> $null
    if ($LASTEXITCODE -eq 0) {
      Add-Pass 'PostgreSQL is accepting connections'
    }
    else {
      Add-Fail 'PostgreSQL is not accepting connections'
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }

  try {
    & (Join-Path $ScriptDir 'provision-postgres-db.ps1') -Database $smokePgDbA -Username $smokePgUserA -Password $smokePgPass *> $null
    & (Join-Path $ScriptDir 'provision-postgres-db.ps1') -Database $smokePgDbB -Username $smokePgUserB -Password $smokePgPass *> $null
    Add-Pass 'On-demand PostgreSQL provisioning script created temporary test databases and roles'
  }
  catch {
    Add-Fail "On-demand PostgreSQL provisioning script failed: $($_.Exception.Message)"
  }

  $ddlRes = Invoke-PsqlCheck -User $smokePgUserA -Password $smokePgPass -Database $smokePgDbA `
    -Sql 'CREATE TABLE _smoke_tbl (id INT PRIMARY KEY); INSERT INTO _smoke_tbl VALUES (1); DROP TABLE _smoke_tbl;'
  if ($ddlRes.ExitCode -eq 0) {
    Add-Pass 'Provisioned PostgreSQL role can authenticate and execute migrations on its own database'
  }
  else {
    Add-Fail 'Provisioned PostgreSQL role failed authentication or DDL migration check'
  }

  $superRes = Invoke-PsqlCheck -User $envMap['POSTGRES_USER'] -Password $envMap['POSTGRES_PASSWORD'] -Database $envMap['POSTGRES_DB'] `
    -Sql "SELECT rolsuper FROM pg_roles WHERE rolname = '$smokePgUserA'"
  if ($superRes.ExitCode -eq 0 -and $superRes.Output -eq 'f') {
    Add-Pass 'Provisioned PostgreSQL role does not have superuser privileges'
  }
  else {
    Add-Fail "Provisioned PostgreSQL role superuser check failed (rolsuper='$($superRes.Output)')"
  }

  $isoRes = Invoke-PsqlCheck -User $smokePgUserA -Password $smokePgPass -Database $smokePgDbB -Sql 'SELECT 1'
  if ($isoRes.ExitCode -ne 0) {
    Add-Pass 'PostgreSQL cross-database isolation verified'
  }
  else {
    Add-Fail 'PostgreSQL cross-database isolation failed'
  }

  $mismatchRejected = $false
  try {
    & (Join-Path $ScriptDir 'provision-postgres-db.ps1') -Database $smokePgDbA -Username $smokePgUserB -Password $smokePgPass *> $null
  }
  catch {
    $mismatchRejected = $true
  }

  if ($mismatchRejected) {
    $dbOwnerRes = Invoke-PsqlCheck -User $envMap['POSTGRES_USER'] -Password $envMap['POSTGRES_PASSWORD'] -Database $envMap['POSTGRES_DB'] `
      -Sql "SELECT pg_catalog.pg_get_userbyid(datdba) FROM pg_database WHERE datname = '$smokePgDbA'"
    $schemaOwnerRes = Invoke-PsqlCheck -User $envMap['POSTGRES_USER'] -Password $envMap['POSTGRES_PASSWORD'] -Database $smokePgDbA `
      -Sql "SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'public'"
    if ($dbOwnerRes.Output -eq $smokePgUserA -and $schemaOwnerRes.Output -eq $smokePgUserA) {
      Add-Pass 'PostgreSQL owner-mismatch guard rejected conflicting role and preserved existing ownership'
    }
    else {
      Add-Fail "PostgreSQL ownership state mutated after rejected mismatch (db='$($dbOwnerRes.Output)', schema='$($schemaOwnerRes.Output)')"
    }
  }
  else {
    Add-Fail 'PostgreSQL provisioning script allowed conflicting database owner'
  }

  $prevErrorAction = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $pingOut = & docker compose exec -T mongo mongosh --quiet `
      --username $envMap['MONGO_INITDB_ROOT_USERNAME'] `
      --password $envMap['MONGO_INITDB_ROOT_PASSWORD'] `
      --authenticationDatabase admin `
      --eval "db.adminCommand('ping').ok" 2>$null
    if ($LASTEXITCODE -eq 0 -and ($pingOut | Out-String).Trim() -eq '1') {
      Add-Pass 'MongoDB is accepting authenticated connections'
    }
    else {
      Add-Fail 'MongoDB readiness or root authentication check failed'
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }

  try {
    & (Join-Path $ScriptDir 'provision-mongo-db.ps1') -Database $smokeMongoDb -Username $smokeMongoUser -Password $smokeMongoPass *> $null
    Add-Pass 'On-demand MongoDB provisioning script created temporary database and scoped user'
  }
  catch {
    Add-Fail "On-demand MongoDB provisioning script failed: $($_.Exception.Message)"
  }

  $prevErrorAction = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    & docker compose exec -T -e "TARGET_DB=$smokeMongoDb" mongo mongosh --quiet `
      --username $smokeMongoUser `
      --password $smokeMongoPass `
      --authenticationDatabase $smokeMongoDb `
      --eval "const d = db.getSiblingDB(process.env.TARGET_DB); d.smoke_col.insertOne({ ok: true }); d.smoke_col.createIndex({ ok: 1 }); d.smoke_col.drop();" *> $null
    if ($LASTEXITCODE -eq 0) {
      Add-Pass 'Provisioned MongoDB user can authenticate, write, index, and manage its own database'
    }
    else {
      Add-Fail 'Provisioned MongoDB user failed database operations'
    }

    & docker compose exec -T mongo mongosh --quiet `
      --username $smokeMongoUser `
      --password $smokeMongoPass `
      --authenticationDatabase $smokeMongoDb `
      --eval "db.getSiblingDB('admin').getCollectionNames()" *> $null
    if ($LASTEXITCODE -ne 0) {
      Add-Pass 'MongoDB cross-database isolation verified'
    }
    else {
      Add-Fail "MongoDB cross-database isolation failed (scoped user accessed 'admin')"
    }

    & docker compose exec -T rabbitmq rabbitmq-diagnostics -q check_running *> $null
    if ($LASTEXITCODE -eq 0) {
      Add-Pass 'RabbitMQ broker is operational'
    }
    else {
      Add-Fail 'RabbitMQ broker check failed'
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }

  $mgmtPort = if ($envMap['RABBITMQ_MGMT_PORT']) { $envMap['RABBITMQ_MGMT_PORT'] } else { '15672' }
  $vhost = if ($envMap['RABBITMQ_VHOST']) { $envMap['RABBITMQ_VHOST'] } else { '/' }
  $encodedVhost = [System.Uri]::EscapeDataString($vhost)
  $baseMgmt = "http://127.0.0.1:$mgmtPort/api"
  $basicToken = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($envMap['RABBITMQ_ADMIN_USER']):$($envMap['RABBITMQ_ADMIN_PASSWORD'])"))
  $authHeaders = @{ Authorization = "Basic $basicToken" }

  try {
    $null = Invoke-RestMethod -Uri "$baseMgmt/overview" -Headers $authHeaders -Method Get
    Add-Pass 'RabbitMQ management API is reachable by administrator'
  }
  catch {
    Add-Fail 'RabbitMQ management API is unreachable or administrator authentication failed'
  }

  try {
    & (Join-Path $ScriptDir 'provision-rabbitmq-user.ps1') -Username $smokeRmqAppUser -Password $smokeRmqAppPass *> $null
    $prevErrorAction = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      & docker compose exec -T rabbitmq rabbitmqctl authenticate_user $smokeRmqAppUser $smokeRmqAppPass *> $null
      $authExit = $LASTEXITCODE
    }
    finally {
      $ErrorActionPreference = $prevErrorAction
    }
    if ($authExit -eq 0) {
      Add-Pass 'On-demand RabbitMQ provisioning script created non-admin application user'
    }
    else {
      Add-Fail 'Provisioned RabbitMQ application user failed authentication'
    }
  }
  catch {
    Add-Fail "On-demand RabbitMQ provisioning script failed: $($_.Exception.Message)"
  }

  try {
    $userInfo = Invoke-RestMethod -Uri "$baseMgmt/users/$smokeRmqAppUser" -Headers $authHeaders -Method Get
    if ($null -eq $userInfo.tags -or $userInfo.tags.Count -eq 0) {
      Add-Pass 'Provisioned RabbitMQ application user has no administrator or management tags'
    }
    else {
      Add-Fail "Provisioned RabbitMQ application user has unexpected tags: $($userInfo.tags -join ',')"
    }
  }
  catch {
    Add-Fail 'Failed to inspect provisioned RabbitMQ application user tags'
  }

  $appBasicToken = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${smokeRmqAppUser}:${smokeRmqAppPass}"))
  $appHeaders = @{ Authorization = "Basic $appBasicToken" }
  $mgmtDenied = $false
  try {
    $null = Invoke-RestMethod -Uri "$baseMgmt/overview" -Headers $appHeaders -Method Get
  }
  catch {
    $mgmtDenied = $true
  }
  if ($mgmtDenied) {
    Add-Pass 'Provisioned RabbitMQ application user cannot access admin management API'
  }
  else {
    Add-Fail 'Provisioned RabbitMQ application user unexpectedly accessed admin management API'
  }

  $marker = 'smarthire-smoke-ok'
  try {
    $null = Invoke-RestMethod -Uri "$baseMgmt/queues/$encodedVhost/$tempQueue" -Headers $authHeaders -Method Put `
      -ContentType 'application/json' -Body '{"auto_delete":false,"durable":false}'

    $publishBody = @{
      properties       = @{}
      routing_key      = $tempQueue
      payload          = $marker
      payload_encoding = 'string'
    } | ConvertTo-Json -Compress

    $pubRes = Invoke-RestMethod -Uri "$baseMgmt/exchanges/$encodedVhost/amq.default/publish" -Headers $authHeaders -Method Post `
      -ContentType 'application/json' -Body $publishBody

    $getRes = Invoke-RestMethod -Uri "$baseMgmt/queues/$encodedVhost/$tempQueue/get" -Headers $authHeaders -Method Post `
      -ContentType 'application/json' -Body '{"count":1,"ackmode":"ack_requeue_false","encoding":"auto"}'

    if ($pubRes.routed -eq $true -and $getRes.Count -ge 1 -and $getRes[0].payload -eq $marker) {
      Add-Pass 'RabbitMQ temporary queue publish and consume succeeded'
    }
    else {
      Add-Fail 'RabbitMQ publish and consume test returned unexpected result'
    }
  }
  catch {
    Add-Fail "RabbitMQ publish and consume test failed: $($_.Exception.Message)"
  }

  $prevErrorAction = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    & docker network inspect smarthire-network *> $null
    if ($LASTEXITCODE -eq 0) {
      Add-Pass "Shared Docker network 'smarthire-network' exists"
    }
    else {
      Add-Fail "Shared Docker network 'smarthire-network' does not exist"
    }

    foreach ($vol in @('smarthire-postgres-data', 'smarthire-mongo-data', 'smarthire-rabbitmq-data')) {
      & docker volume inspect $vol *> $null
      if ($LASTEXITCODE -eq 0) {
        Add-Pass "Persistent volume '$vol' exists"
      }
      else {
        Add-Fail "Persistent volume '$vol' does not exist"
      }
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }

  Write-Host ''
  Write-Host "Smoke test summary: $script:PassCount passed, $script:FailCount failed."
  if ($script:FailCount -gt 0) {
    exit 1
  }
}
finally {
  $prevErrorAction = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    if ($authHeaders -and $baseMgmt) {
      try {
        $null = Invoke-RestMethod -Uri "$baseMgmt/queues/$encodedVhost/$tempQueue" -Headers $authHeaders -Method Delete -ErrorAction SilentlyContinue
      }
      catch {
        # Best-effort cleanup
      }
    }

    if ($envMap) {
      foreach ($db in @($smokePgDbA, $smokePgDbB)) {
        $null = Invoke-PsqlCheck -User $envMap['POSTGRES_USER'] -Password $envMap['POSTGRES_PASSWORD'] -Database $envMap['POSTGRES_DB'] `
          -Sql "DROP DATABASE IF EXISTS $db"
      }
      foreach ($role in @($smokePgUserA, $smokePgUserB)) {
        $null = Invoke-PsqlCheck -User $envMap['POSTGRES_USER'] -Password $envMap['POSTGRES_PASSWORD'] -Database $envMap['POSTGRES_DB'] `
          -Sql "DROP ROLE IF EXISTS $role"
      }

      $mongoCleanup = @'
const targetDb = db.getSiblingDB(process.env.TARGET_DB);
if (process.env.TARGET_USER && targetDb.getUser(process.env.TARGET_USER)) {
  targetDb.dropUser(process.env.TARGET_USER);
}
targetDb.dropDatabase();
'@
      $mongoCleanup | & docker compose -f (Join-Path $InfraDir 'docker-compose.yml') exec -T `
        -e "TARGET_DB=$smokeMongoDb" -e "TARGET_USER=$smokeMongoUser" `
        mongo mongosh --quiet `
        --username $envMap['MONGO_INITDB_ROOT_USERNAME'] `
        --password $envMap['MONGO_INITDB_ROOT_PASSWORD'] `
        --authenticationDatabase admin *> $null

      & docker compose -f (Join-Path $InfraDir 'docker-compose.yml') exec -T rabbitmq `
        rabbitmqctl delete_user $smokeRmqAppUser *> $null
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }

  Pop-Location
}
