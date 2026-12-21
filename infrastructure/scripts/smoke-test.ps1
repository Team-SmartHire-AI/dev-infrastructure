# =============================================================================
# SmartHire AI - Local Infrastructure Smoke Test (Windows PowerShell)
# =============================================================================
# Non-destructive verification of Docker, Compose, PostgreSQL, MongoDB,
# RabbitMQ, on-demand provisioning, least-privilege isolation, AMQP messaging,
# host port configurability, networking, and volumes. Cleans up all temporary
# test resources and never prints credentials.
# =============================================================================

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$InfraDir = Split-Path -Parent $ScriptDir
$EnvFile = Join-Path $InfraDir '.env'

$script:PassCount = 0
$script:FailCount = 0
$script:SkipCount = 0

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

function Add-Skip {
  param([string]$Message)
  Write-Host "[SKIP] $Message" -ForegroundColor Yellow
  $script:SkipCount++
}

function New-EphemeralSecret {
  $bytes = New-Object byte[] 8
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  try {
    $rng.GetBytes($bytes)
  }
  finally {
    $rng.Dispose()
  }
  $hex = [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
  return "Smk:${hex}@!"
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

  # Preserve explicit process environment overrides over .env defaults
  foreach ($entry in [Environment]::GetEnvironmentVariables('Process').GetEnumerator()) {
    if (-not [string]::IsNullOrEmpty([string]$entry.Value)) {
      $map[[string]$entry.Key] = [string]$entry.Value
    }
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
      $cStatus = (& docker inspect -f '{{.State.Status}}' $ContainerName 2>$null)
      $cError = (& docker inspect -f '{{.State.Error}}' $ContainerName 2>$null)
      $details = @()
      if ($cStatus) { $details += "status='$cStatus'" }
      if ($cError) { $details += "error='$cError'" }
      $detailSuffix = if ($details.Count -gt 0) { " ($($details -join ', '))" } else { '' }
      $hint = if ($cStatus -eq 'created') { ". Container failed to start (often a host port conflict); check 'docker compose up -d --wait' and .env port settings." } else { '' }
      Add-Fail "Container '$ContainerName' is not running${detailSuffix}${hint}"
      return $false
    }

    $health = (& docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' $ContainerName 2>$null)
    if ($LASTEXITCODE -eq 0 -and $health -eq 'healthy') {
      Add-Pass "Container '$ContainerName' is healthy"
      return $true
    }
    else {
      Add-Fail "Container '$ContainerName' health status is '$health' (expected 'healthy')"
      return $false
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }
}

function Test-HostTcpPort {
  param([int]$Port)

  $client = New-Object System.Net.Sockets.TcpClient
  try {
    $async = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
    if (-not $async.AsyncWaitHandle.WaitOne(2000, $false)) {
      return $false
    }
    $client.EndConnect($async)
    return $true
  }
  catch {
    return $false
  }
  finally {
    $client.Close()
  }
}

function Invoke-PsqlCheck {
  param(
    [string]$User,
    [string]$Password,
    [string]$Database,
    [string]$Sql,
    [string]$PgHost = '127.0.0.1',
    [switch]$VerboseError
  )

  $prevErrorAction = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $psqlArgs = @('-h', $PgHost, '-U', $User, '-d', $Database, '-v', 'ON_ERROR_STOP=1')
    if ($VerboseError) {
      $psqlArgs += @('-v', 'VERBOSITY=verbose')
    }
    $psqlArgs += @('-tAc', $Sql)

    $output = & docker compose -f (Join-Path $InfraDir 'docker-compose.yml') exec -T `
      -e "PGPASSWORD=$Password" -e 'PGCONNECT_TIMEOUT=5' -e 'LC_ALL=C' postgres `
      psql @psqlArgs 2>&1
    $exitCode = $LASTEXITCODE
    $textLines = foreach ($item in $output) {
      if ($item -is [System.Management.Automation.ErrorRecord]) {
        $item.Exception.Message
      }
      else {
        [string]$item
      }
    }
    return @{
      ExitCode = $exitCode
      Output   = (($textLines -join "`n").Trim())
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }
}

$suffix = "${PID}_$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
$smokePgDbA = ''
$smokePgDbB = ''
$smokePgUserA = ''
$smokePgUserB = ''

$smokeMongoDb = ''
$smokeMongoUser = ''

$smokeRmqAppUser = ''
$smokeRmqRoUser = ''
$smokeRmqWoUser = ''
$permTestQueue = ''
$provisionedTempRmqUser = $false
$permQueueCreated = $false

$pgHealthy = $false
$pgReady = $false
$mongoHealthy = $false
$mongoReady = $false
$rmqHealthy = $false
$rmqReady = $false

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

  $pgPort = if ($envMap['POSTGRES_PORT']) { [int]$envMap['POSTGRES_PORT'] } else { 5432 }
  $mongoPort = if ($envMap['MONGO_PORT']) { [int]$envMap['MONGO_PORT'] } else { 27017 }
  $amqpPort = if ($envMap['RABBITMQ_AMQP_PORT']) { [int]$envMap['RABBITMQ_AMQP_PORT'] } else { 5672 }
  $mgmtPort = if ($envMap['RABBITMQ_MGMT_PORT']) { [int]$envMap['RABBITMQ_MGMT_PORT'] } else { 15672 }
  $vhost = if ($envMap['RABBITMQ_VHOST']) { $envMap['RABBITMQ_VHOST'] } else { '/' }

  $pgHealthy = Test-ContainerState -ContainerName 'smarthire-postgres'
  $mongoHealthy = Test-ContainerState -ContainerName 'smarthire-mongo'
  $rmqHealthy = Test-ContainerState -ContainerName 'smarthire-rabbitmq'

  # ---------------------------------------------------------------------------
  # PostgreSQL Checks
  # ---------------------------------------------------------------------------
  if ($pgHealthy) {
    $pgProvisioned = $false
    $pgAuthOk = $false
    $smokePgDbA = "smoke_pg_a_$suffix"
    $smokePgDbB = "smoke_pg_b_$suffix"
    $smokePgUserA = "smoke_pg_user_a_$suffix"
    $smokePgUserB = "smoke_pg_user_b_$suffix"
    $smokePgPass = New-EphemeralSecret

    $prevErrorAction = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      & docker compose exec -T postgres pg_isready -t 5 -h 127.0.0.1 -U $envMap['POSTGRES_USER'] *> $null
      if ($LASTEXITCODE -eq 0 -and (Test-HostTcpPort -Port $pgPort)) {
        $pgReady = $true
        Add-Pass "PostgreSQL is accepting connections (host port $pgPort)"
      }
      else {
        Add-Fail "PostgreSQL is not accepting connections on host port $pgPort"
      }
    }
    finally {
      $ErrorActionPreference = $prevErrorAction
    }

    if ($pgReady) {
      try {
        & (Join-Path $ScriptDir 'provision-postgres-db.ps1') -Database $smokePgDbA -Username $smokePgUserA -Password $smokePgPass *> $null
        & (Join-Path $ScriptDir 'provision-postgres-db.ps1') -Database $smokePgDbB -Username $smokePgUserB -Password $smokePgPass *> $null
        $pgMaintDb = if ($envMap['POSTGRES_DB']) { $envMap['POSTGRES_DB'] } else { 'postgres' }
        $verifyRes = Invoke-PsqlCheck -User $envMap['POSTGRES_USER'] -Password $envMap['POSTGRES_PASSWORD'] -Database $pgMaintDb `
          -Sql "SELECT (SELECT count(*) FROM pg_database WHERE datname IN ('$smokePgDbA','$smokePgDbB')), (SELECT count(*) FROM pg_roles WHERE rolname IN ('$smokePgUserA','$smokePgUserB')), pg_catalog.has_database_privilege('$smokePgUserA','$smokePgDbA','CONNECT'), pg_catalog.has_database_privilege('$smokePgUserA','$smokePgDbB','CONNECT');"
        if ($verifyRes.ExitCode -eq 0 -and $verifyRes.Output -eq '2|2|t|f') {
          $pgProvisioned = $true
          Add-Pass 'On-demand PostgreSQL provisioning script created temporary test databases and roles'
        }
        else {
          Add-Fail "On-demand PostgreSQL provisioning verification failed (state='$($verifyRes.Output)')"
        }
      }
      catch {
        Add-Fail "On-demand PostgreSQL provisioning script failed: $($_.Exception.Message)"
      }
    }
    else {
      Add-Skip 'On-demand PostgreSQL provisioning check (PostgreSQL not ready)'
    }

    if ($pgProvisioned) {
      $ddlRes = Invoke-PsqlCheck -User $smokePgUserA -Password $smokePgPass -Database $smokePgDbA -PgHost 'postgres' `
        -Sql 'CREATE TABLE _smoke_tbl (id INT PRIMARY KEY); INSERT INTO _smoke_tbl VALUES (1); DROP TABLE _smoke_tbl;'
      if ($ddlRes.ExitCode -eq 0) {
        $pgAuthOk = $true
        Add-Pass 'Provisioned PostgreSQL role can authenticate and execute migrations on its own database'
      }
      else {
        Add-Fail "Provisioned PostgreSQL role failed authentication or DDL migration check: $($ddlRes.Output -replace '\s+', ' ')"
      }

      $superRes = Invoke-PsqlCheck -User $envMap['POSTGRES_USER'] -Password $envMap['POSTGRES_PASSWORD'] `
        -Database $(if ($envMap['POSTGRES_DB']) { $envMap['POSTGRES_DB'] } else { 'postgres' }) `
        -Sql "SELECT rolsuper FROM pg_roles WHERE rolname = '$smokePgUserA'"
      if ($superRes.ExitCode -eq 0 -and $superRes.Output -eq 'f') {
        Add-Pass 'Provisioned PostgreSQL role does not have superuser privileges'
      }
      else {
        Add-Fail "Provisioned PostgreSQL role superuser check failed (rolsuper='$($superRes.Output)')"
      }
    }
    else {
      Add-Skip 'Provisioned PostgreSQL DDL and superuser checks (provisioning failed)'
    }

    if ($pgProvisioned -and $pgAuthOk) {
      $isoRes = Invoke-PsqlCheck -User $smokePgUserA -Password $smokePgPass -Database $smokePgDbB -PgHost 'postgres' -Sql 'SELECT 1'
      $isoNorm = ($isoRes.Output -replace '\s+', ' ').Trim()
      $sqlStateRes = Invoke-PsqlCheck -User $smokePgUserA -Password $smokePgPass -Database $smokePgDbA -PgHost 'postgres' -VerboseError `
        -Sql "SET ROLE $smokePgUserB;"
      $sqlStateNorm = ($sqlStateRes.Output -replace '\s+', ' ').Trim()

      $dbDenied = ($isoRes.ExitCode -ne 0) -and `
                  ($isoNorm -match 'permission denied for database') -and `
                  ($isoNorm -match 'does not have CONNECT privilege') -and `
                  ($isoNorm -notmatch 'password authentication failed|does not exist|could not connect|Connection refused|timed out|not running')
      $sqlStateVerified = ($sqlStateRes.ExitCode -ne 0) -and `
                          ($sqlStateNorm -match 'ERROR:\s+42501:\s+permission denied')

      if ($dbDenied -and $sqlStateVerified) {
        Add-Pass 'PostgreSQL cross-database isolation verified (CONNECT denied, SQLSTATE 42501 enforced)'
      }
      elseif ($isoRes.ExitCode -eq 0) {
        Add-Fail 'PostgreSQL cross-database isolation failed (unrelated role accessed database)'
      }
      else {
        Add-Fail "PostgreSQL cross-database isolation failed with unexpected error instead of permission denial (db_rc=$($isoRes.ExitCode): '$isoNorm'; sqlstate_rc=$($sqlStateRes.ExitCode): '$sqlStateNorm')"
      }
    }
    else {
      Add-Skip 'PostgreSQL cross-database isolation check (prerequisite failed)'
    }

    if ($pgProvisioned) {
      $mismatchRejected = $false
      $mismatchMsg = ''
      try {
        & (Join-Path $ScriptDir 'provision-postgres-db.ps1') -Database $smokePgDbA -Username $smokePgUserB -Password $smokePgPass *> $null
      }
      catch {
        $mismatchRejected = $true
        $mismatchMsg = $_.Exception.Message
      }

      if ($mismatchRejected -and $mismatchMsg -match 'already exists and is owned by') {
        $dbOwnerRes = Invoke-PsqlCheck -User $envMap['POSTGRES_USER'] -Password $envMap['POSTGRES_PASSWORD'] `
          -Database $(if ($envMap['POSTGRES_DB']) { $envMap['POSTGRES_DB'] } else { 'postgres' }) `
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
        Add-Fail 'PostgreSQL owner-mismatch guard did not reject conflicting role as expected'
      }
    }
    else {
      Add-Skip 'PostgreSQL owner-mismatch guard check (provisioning failed)'
    }
  }
  else {
    Add-Skip 'PostgreSQL readiness check (container is not healthy)'
    Add-Skip 'On-demand PostgreSQL provisioning check (container is not healthy)'
    Add-Skip 'Provisioned PostgreSQL DDL and superuser checks (container is not healthy)'
    Add-Skip 'PostgreSQL cross-database isolation check (container is not healthy)'
    Add-Skip 'PostgreSQL owner-mismatch guard check (container is not healthy)'
  }

  # ---------------------------------------------------------------------------
  # MongoDB Checks
  # ---------------------------------------------------------------------------
  if ($mongoHealthy) {
    $mongoProvisioned = $false
    $mongoAuthOk = $false
    $smokeMongoDb = "smoke_mongo_$suffix"
    $smokeMongoUser = "smoke_mongo_user_$suffix"
    $smokeMongoPass = New-EphemeralSecret

    $prevErrorAction = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      $pingOut = & docker compose exec -T mongo mongosh --quiet `
        --username $envMap['MONGO_INITDB_ROOT_USERNAME'] `
        --password $envMap['MONGO_INITDB_ROOT_PASSWORD'] `
        --authenticationDatabase admin `
        --eval "db.adminCommand('ping').ok" 2>$null
      if ($LASTEXITCODE -eq 0 -and ($pingOut | Out-String).Trim() -eq '1' -and (Test-HostTcpPort -Port $mongoPort)) {
        $mongoReady = $true
        Add-Pass "MongoDB is accepting authenticated connections (host port $mongoPort)"
      }
      else {
        Add-Fail "MongoDB readiness, root authentication, or host port $mongoPort check failed"
      }
    }
    finally {
      $ErrorActionPreference = $prevErrorAction
    }

    if ($mongoReady) {
      try {
        & (Join-Path $ScriptDir 'provision-mongo-db.ps1') -Database $smokeMongoDb -Username $smokeMongoUser -Password $smokeMongoPass *> $null
        $mongoProvisioned = $true
        Add-Pass 'On-demand MongoDB provisioning script created temporary database and scoped user'
      }
      catch {
        Add-Fail "On-demand MongoDB provisioning script failed: $($_.Exception.Message)"
      }
    }
    else {
      Add-Skip 'On-demand MongoDB provisioning check (MongoDB not ready)'
    }

    if ($mongoProvisioned) {
      $prevErrorAction = $ErrorActionPreference
      $ErrorActionPreference = 'Continue'
      try {
        & docker compose exec -T -e "TARGET_DB=$smokeMongoDb" mongo mongosh --quiet `
          --username $smokeMongoUser `
          --password $smokeMongoPass `
          --authenticationDatabase $smokeMongoDb `
          --eval "const d = db.getSiblingDB(process.env.TARGET_DB); d.smoke_col.insertOne({ ok: true }); d.smoke_col.createIndex({ ok: 1 }); d.smoke_col.drop();" *> $null
        if ($LASTEXITCODE -eq 0) {
          $mongoAuthOk = $true
          Add-Pass 'Provisioned MongoDB user can authenticate, write, index, and manage its own database'
        }
        else {
          Add-Fail 'Provisioned MongoDB user failed database operations'
        }
      }
      finally {
        $ErrorActionPreference = $prevErrorAction
      }
    }
    else {
      Add-Skip 'Provisioned MongoDB authorized database operation check (provisioning failed)'
    }

    if ($mongoReady -and $mongoProvisioned -and $mongoAuthOk) {
      $prevErrorAction = $ErrorActionPreference
      $ErrorActionPreference = 'Continue'
      try {
        $mongoIsoOut = & docker compose exec -T mongo mongosh --quiet `
          --username $smokeMongoUser `
          --password $smokeMongoPass `
          --authenticationDatabase $smokeMongoDb `
          --eval "db.getSiblingDB('admin').getCollectionNames()" 2>&1
        $mongoIsoExit = $LASTEXITCODE
        $mongoIsoText = ($mongoIsoOut | Out-String).Trim()
      }
      finally {
        $ErrorActionPreference = $prevErrorAction
      }

      if ($mongoIsoExit -eq 0) {
        Add-Fail "MongoDB cross-database isolation failed (scoped user accessed 'admin')"
      }
      elseif (($mongoIsoText -match 'not authorized|Unauthorized') -and `
              ($mongoIsoText -notmatch 'AuthenticationFailed|MongoNetworkError|ECONNREFUSED|Timed out|not running')) {
        Add-Pass 'MongoDB cross-database isolation verified'
      }
      else {
        Add-Fail 'MongoDB cross-database isolation failed with unexpected error instead of authorization denial'
      }
    }
    else {
      Add-Skip 'MongoDB cross-database isolation check (prerequisite failed)'
    }
  }
  else {
    Add-Skip 'MongoDB readiness check (container is not healthy)'
    Add-Skip 'On-demand MongoDB provisioning check (container is not healthy)'
    Add-Skip 'Provisioned MongoDB authorized database operation check (container is not healthy)'
    Add-Skip 'MongoDB cross-database isolation check (container is not healthy)'
  }

  # ---------------------------------------------------------------------------
  # RabbitMQ & AMQP 0-9-1 Checks
  # ---------------------------------------------------------------------------
  if ($rmqHealthy) {
    $rmqAdminApiOk = $false
    $rmqAppReady = $false
    $targetRmqUser = ''
    $targetRmqPass = ''

    $prevErrorAction = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      & docker compose exec -T rabbitmq rabbitmq-diagnostics -t 10 -q check_running *> $null
      if ($LASTEXITCODE -eq 0 -and (Test-HostTcpPort -Port $amqpPort)) {
        $rmqReady = $true
        Add-Pass "RabbitMQ broker is operational (host AMQP port $amqpPort)"
      }
      else {
        Add-Fail "RabbitMQ broker or host AMQP port $amqpPort check failed"
      }
    }
    finally {
      $ErrorActionPreference = $prevErrorAction
    }

    if ($rmqReady) {
      $encodedVhost = [System.Uri]::EscapeDataString($vhost)
      $baseMgmt = "http://127.0.0.1:$mgmtPort/api"
      $basicToken = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($envMap['RABBITMQ_ADMIN_USER']):$($envMap['RABBITMQ_ADMIN_PASSWORD'])"))
      $authHeaders = @{ Authorization = "Basic $basicToken" }

      try {
        $null = Invoke-RestMethod -Uri "$baseMgmt/overview" -Headers $authHeaders -Method Get -TimeoutSec 10
        $rmqAdminApiOk = $true
        Add-Pass "RabbitMQ management API is reachable by administrator (host port $mgmtPort)"
      }
      catch {
        Add-Fail 'RabbitMQ management API is unreachable or administrator authentication failed'
      }

      $hasAppUser = -not [string]::IsNullOrEmpty($envMap['RABBITMQ_APP_USER'])
      $hasAppPass = -not [string]::IsNullOrEmpty($envMap['RABBITMQ_APP_PASSWORD'])
      if ($hasAppUser -xor $hasAppPass) {
        Add-Fail 'Both RABBITMQ_APP_USER and RABBITMQ_APP_PASSWORD must be provided together'
      }
      elseif ($hasAppUser -and $hasAppPass) {
        if ($envMap['RABBITMQ_APP_USER'] -eq $envMap['RABBITMQ_ADMIN_USER']) {
          Add-Fail 'RABBITMQ_APP_USER must not reuse RABBITMQ_ADMIN_USER'
        }
        else {
          $targetRmqUser = $envMap['RABBITMQ_APP_USER']
          $targetRmqPass = $envMap['RABBITMQ_APP_PASSWORD']
          $prevErrorAction = $ErrorActionPreference
          $ErrorActionPreference = 'Continue'
          try {
            & docker compose exec -T rabbitmq rabbitmqctl authenticate_user $targetRmqUser $targetRmqPass *> $null
            $preAuthExit = $LASTEXITCODE
          }
          finally {
            $ErrorActionPreference = $prevErrorAction
          }
          if ($preAuthExit -eq 0) {
            $rmqAppReady = $true
            Add-Pass "Using pre-provisioned RabbitMQ application user '$targetRmqUser'"
          }
          else {
            Add-Fail "Pre-provisioned RabbitMQ application user '$targetRmqUser' failed authentication"
          }
        }
      }
      else {
        $smokeRmqAppUser = "smoke_rmq_app_$suffix"
        $targetRmqUser = $smokeRmqAppUser
        $targetRmqPass = New-EphemeralSecret
        try {
          & (Join-Path $ScriptDir 'provision-rabbitmq-user.ps1') -Username $targetRmqUser -Password $targetRmqPass -Vhost $vhost *> $null
          $provisionedTempRmqUser = $true
          $prevErrorAction = $ErrorActionPreference
          $ErrorActionPreference = 'Continue'
          try {
            & docker compose exec -T rabbitmq rabbitmqctl authenticate_user $targetRmqUser $targetRmqPass *> $null
            $authExit = $LASTEXITCODE
          }
          finally {
            $ErrorActionPreference = $prevErrorAction
          }
          if ($authExit -eq 0) {
            $rmqAppReady = $true
            Add-Pass 'On-demand RabbitMQ provisioning script created non-admin application user'
          }
          else {
            Add-Fail 'Provisioned RabbitMQ application user failed authentication'
          }
        }
        catch {
          Add-Fail "On-demand RabbitMQ provisioning script failed: $($_.Exception.Message)"
        }
      }

      if ($rmqAppReady) {
        $prevErrorAction = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
          $usersRaw = & docker compose exec -T rabbitmq rabbitmqctl list_users -q --no-table-headers 2>$null
          $tagLine = ($usersRaw | Where-Object { $_ -match "^$([regex]::Escape($targetRmqUser))\s+" }) | Select-Object -First 1
          if ($tagLine -and ($tagLine.Trim() -match '\[\]$')) {
            Add-Pass 'RabbitMQ application user has no administrator or management tags'
          }
          else {
            Add-Fail "RabbitMQ application user tag verification failed (entry='$tagLine')"
          }
        }
        finally {
          $ErrorActionPreference = $prevErrorAction
        }

        if ($rmqAdminApiOk) {
          $appBasicToken = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${targetRmqUser}:${targetRmqPass}"))
          $appHeaders = @{ Authorization = "Basic $appBasicToken" }
          $appStatusCode = 0
          try {
            $null = Invoke-RestMethod -Uri "$baseMgmt/overview" -Headers $appHeaders -Method Get -TimeoutSec 10
            $appStatusCode = 200
          }
          catch {
            if ($_.Exception.Response) {
              $appStatusCode = [int]$_.Exception.Response.StatusCode
            }
          }
          if ($appStatusCode -eq 401 -or $appStatusCode -eq 403) {
            Add-Pass "RabbitMQ application user cannot access admin management API (HTTP $appStatusCode)"
          }
          elseif ($appStatusCode -eq 200) {
            Add-Fail 'RabbitMQ application user unexpectedly accessed admin management API'
          }
          else {
            Add-Fail "RabbitMQ application user management API check failed unexpectedly (HTTP $appStatusCode)"
          }
        }
        else {
          Add-Skip 'RabbitMQ non-admin management API rejection check (admin API unavailable)'
        }
      }
      else {
        Add-Skip 'RabbitMQ application user tag and management rejection checks (application user unavailable)'
      }

      if (Get-Command node -ErrorAction SilentlyContinue) {
        $amqpDir = Join-Path $ScriptDir 'amqp'
        $amqpScript = Join-Path $amqpDir 'amqp-smoke-test.mjs'
        $amqplibDir = Join-Path $amqpDir 'node_modules\amqplib'
        $amqpDepsOk = $true

        $prevErrorAction = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
          if (-not (Test-Path $amqplibDir)) {
            & npm --prefix $amqpDir ci --no-audit --no-fund *> $null
            if ($LASTEXITCODE -ne 0) {
              & npm --prefix $amqpDir install --no-audit --no-fund *> $null
              if ($LASTEXITCODE -ne 0) {
                $amqpDepsOk = $false
                Add-Fail 'Failed to install AMQP smoke-test dependencies in scripts/amqp'
              }
            }
          }

          function Invoke-AmqpSmoke {
            param([hashtable]$EnvOverrides)
            $saved = @{}
            foreach ($k in $EnvOverrides.Keys) {
              $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process')
              [Environment]::SetEnvironmentVariable($k, $EnvOverrides[$k], 'Process')
            }
            try {
              $out = & node $amqpScript 2>&1
              $exitCode = $LASTEXITCODE
              $textLines = foreach ($item in $out) {
                if ($item -is [System.Management.Automation.ErrorRecord]) {
                  $item.Exception.Message
                }
                else {
                  [string]$item
                }
              }
              return @{
                ExitCode = $exitCode
                Output   = (($textLines -join [Environment]::NewLine).Trim())
              }
            }
            finally {
              foreach ($k in $EnvOverrides.Keys) {
                [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process')
              }
            }
          }

          if ($amqpDepsOk) {
            if ($rmqAppReady) {
              $fullRes = Invoke-AmqpSmoke -EnvOverrides @{
                AMQP_HOST       = '127.0.0.1'
                AMQP_PORT       = [string]$amqpPort
                AMQP_VHOST      = $vhost
                AMQP_USER       = $targetRmqUser
                AMQP_PASS       = $targetRmqPass
                AMQP_MODE       = 'full'
                AMQP_TIMEOUT_MS = '5000'
              }
              if ($fullRes.ExitCode -eq 0) {
                Add-Pass 'AMQP publish with publisher confirms, consume, and ack succeeded using non-admin application credentials'
              }
              else {
                Add-Fail "AMQP publish-and-consume smoke test failed for non-admin application user: $($fullRes.Output)"
              }

              $badRes = Invoke-AmqpSmoke -EnvOverrides @{
                AMQP_HOST       = '127.0.0.1'
                AMQP_PORT       = [string]$amqpPort
                AMQP_VHOST      = $vhost
                AMQP_USER       = $targetRmqUser
                AMQP_PASS       = "invalid_$suffix"
                AMQP_MODE       = 'full'
                AMQP_TIMEOUT_MS = '5000'
              }
              if ($badRes.ExitCode -ne 0 -and `
                  ($badRes.Output -match 'ACCESS[-_]REFUSED|403|opening handshake|authentication') -and `
                  ($badRes.Output -notmatch 'ECONNREFUSED|Timed out')) {
                Add-Pass 'AMQP negative test: invalid application credentials rejected'
              }
              elseif ($badRes.ExitCode -eq 0) {
                Add-Fail 'AMQP negative test failed: invalid credentials were accepted'
              }
              else {
                Add-Fail "AMQP invalid-credentials test failed with unexpected error instead of auth rejection: $($badRes.Output)"
              }
            }
            else {
              Add-Skip 'AMQP publish-and-consume and invalid-credentials tests (application user unavailable)'
            }

            if ($rmqAdminApiOk) {
              $permTestQueue = "smarthire.smoke.perm.$suffix"
              $smokeRmqRoUser = "smoke_rmq_ro_$suffix"
              $smokeRmqWoUser = "smoke_rmq_wo_$suffix"
              $permPass = New-EphemeralSecret
              $permSetupOk = $false

              try {
                $null = Invoke-RestMethod -Uri "$baseMgmt/queues/$encodedVhost/$permTestQueue" -Headers $authHeaders -Method Put `
                  -ContentType 'application/json' -Body '{"auto_delete":false,"durable":false}' -TimeoutSec 10
                $permQueueCreated = $true

                $permSetupSh = @'
rabbitmqctl add_user "$RO_USER" "$PERM_PASS" >/dev/null
rabbitmqctl set_user_tags "$RO_USER" >/dev/null
rabbitmqctl set_permissions -p "$TARGET_VHOST" "$RO_USER" "^$" "^$" ".*" >/dev/null

rabbitmqctl add_user "$WO_USER" "$PERM_PASS" >/dev/null
rabbitmqctl set_user_tags "$WO_USER" >/dev/null
rabbitmqctl set_permissions -p "$TARGET_VHOST" "$WO_USER" "^$" ".*" "^$" >/dev/null
'@
                ($permSetupSh -replace "`r`n", "`n") | & docker compose exec -T `
                  -e "RO_USER=$smokeRmqRoUser" -e "WO_USER=$smokeRmqWoUser" `
                  -e "PERM_PASS=$permPass" -e "TARGET_VHOST=$vhost" `
                  rabbitmq sh -eu *> $null
                if ($LASTEXITCODE -eq 0) {
                  $permSetupOk = $true
                }
              }
              catch {
                $permSetupOk = $false
              }

              if ($permSetupOk) {
                $roRes = Invoke-AmqpSmoke -EnvOverrides @{
                  AMQP_HOST        = '127.0.0.1'
                  AMQP_PORT        = [string]$amqpPort
                  AMQP_VHOST       = $vhost
                  AMQP_USER        = $smokeRmqRoUser
                  AMQP_PASS        = $permPass
                  AMQP_MODE        = 'publish-existing'
                  AMQP_EXCHANGE    = ''
                  AMQP_ROUTING_KEY = $permTestQueue
                  AMQP_TIMEOUT_MS  = '5000'
                }
                if ($roRes.ExitCode -ne 0 -and `
                    ($roRes.Output -match 'ACCESS[-_]REFUSED|403') -and `
                    ($roRes.Output -notmatch 'ECONNREFUSED|Timed out')) {
                  Add-Pass 'AMQP negative test: user missing write permission rejected on publish'
                }
                elseif ($roRes.ExitCode -eq 0) {
                  Add-Fail 'AMQP negative test failed: user without write permission published message'
                }
                else {
                  Add-Fail "AMQP missing-write-permission test failed unexpectedly: $($roRes.Output)"
                }

                $woRes = Invoke-AmqpSmoke -EnvOverrides @{
                  AMQP_HOST       = '127.0.0.1'
                  AMQP_PORT       = [string]$amqpPort
                  AMQP_VHOST      = $vhost
                  AMQP_USER       = $smokeRmqWoUser
                  AMQP_PASS       = $permPass
                  AMQP_MODE       = 'consume-existing'
                  AMQP_QUEUE      = $permTestQueue
                  AMQP_TIMEOUT_MS = '5000'
                }
                if ($woRes.ExitCode -ne 0 -and `
                    ($woRes.Output -match 'ACCESS[-_]REFUSED|403') -and `
                    ($woRes.Output -notmatch 'ECONNREFUSED|Timed out')) {
                  Add-Pass 'AMQP negative test: user missing read permission rejected on consume'
                }
                elseif ($woRes.ExitCode -eq 0) {
                  Add-Fail 'AMQP negative test failed: user without read permission consumed queue'
                }
                else {
                  Add-Fail "AMQP missing-read-permission test failed unexpectedly: $($woRes.Output)"
                }
              }
              else {
                Add-Fail 'Failed to prepare isolated queue and test users for AMQP permission checks'
              }
            }
            else {
              Add-Skip 'AMQP permission-denial negative tests (admin management API unavailable)'
            }
          }
          else {
            Add-Skip 'AMQP functional and negative tests (amqplib dependencies unavailable)'
          }
        }
        finally {
          $ErrorActionPreference = $prevErrorAction
        }
      }
      else {
        Add-Fail 'Node.js is required to execute scripts/amqp/amqp-smoke-test.mjs'
      }
    }
    else {
      Add-Skip 'RabbitMQ app user provisioning and management API checks (broker not ready)'
      Add-Skip 'AMQP functional and negative tests (broker not ready)'
    }
  }
  else {
    Add-Skip 'RabbitMQ broker and management checks (container is not healthy)'
    Add-Skip 'RabbitMQ app user provisioning check (container is not healthy)'
    Add-Skip 'AMQP functional and negative tests (container is not healthy)'
  }

  # ---------------------------------------------------------------------------
  # Shared Network & Persistent Volumes
  # ---------------------------------------------------------------------------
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
  Write-Host "Smoke test summary: $script:PassCount passed, $script:FailCount failed, $script:SkipCount skipped."
  if ($script:FailCount -gt 0 -or $script:PassCount -eq 0) {
    exit 1
  }
}
finally {
  $prevErrorAction = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    if ($rmqReady) {
      if ($permQueueCreated -and $authHeaders -and $baseMgmt -and $permTestQueue) {
        try {
          $null = Invoke-RestMethod -Uri "$baseMgmt/queues/$encodedVhost/$permTestQueue" -Headers $authHeaders -Method Delete -TimeoutSec 10 -ErrorAction SilentlyContinue
        }
        catch {
          Write-Warning "Failed to delete temporary RabbitMQ queue '$permTestQueue'"
        }
      }

      if ($provisionedTempRmqUser -and $smokeRmqAppUser) {
        & docker compose -f (Join-Path $InfraDir 'docker-compose.yml') exec -T rabbitmq `
          rabbitmqctl delete_user $smokeRmqAppUser *> $null
        if ($LASTEXITCODE -ne 0) {
          Write-Warning "Failed to delete temporary RabbitMQ user '$smokeRmqAppUser'"
        }
      }
      foreach ($rmqTmp in @($smokeRmqRoUser, $smokeRmqWoUser)) {
        if (-not [string]::IsNullOrEmpty($rmqTmp)) {
          & docker compose -f (Join-Path $InfraDir 'docker-compose.yml') exec -T rabbitmq `
            rabbitmqctl delete_user $rmqTmp *> $null
          if ($LASTEXITCODE -ne 0) {
            Write-Warning "Failed to delete temporary RabbitMQ user '$rmqTmp'"
          }
        }
      }
    }

    if ($pgReady -and $envMap) {
      $pgMaintDb = if ($envMap['POSTGRES_DB']) { $envMap['POSTGRES_DB'] } else { 'postgres' }
      foreach ($db in @($smokePgDbA, $smokePgDbB)) {
        if (-not [string]::IsNullOrEmpty($db)) {
          $dropDbRes = Invoke-PsqlCheck -User $envMap['POSTGRES_USER'] -Password $envMap['POSTGRES_PASSWORD'] -Database $pgMaintDb `
            -Sql "DROP DATABASE IF EXISTS $db"
          if ($dropDbRes.ExitCode -ne 0) {
            Write-Warning "Failed to drop temporary PostgreSQL database '$db'"
          }
        }
      }
      foreach ($role in @($smokePgUserA, $smokePgUserB)) {
        if (-not [string]::IsNullOrEmpty($role)) {
          $dropRoleRes = Invoke-PsqlCheck -User $envMap['POSTGRES_USER'] -Password $envMap['POSTGRES_PASSWORD'] -Database $pgMaintDb `
            -Sql "DROP ROLE IF EXISTS $role"
          if ($dropRoleRes.ExitCode -ne 0) {
            Write-Warning "Failed to drop temporary PostgreSQL role '$role'"
          }
        }
      }
    }

    if ($mongoReady -and $envMap -and -not [string]::IsNullOrEmpty($smokeMongoDb)) {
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
      if ($LASTEXITCODE -ne 0) {
        Write-Warning "Failed to drop temporary MongoDB database '$smokeMongoDb' or user '$smokeMongoUser'"
      }
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }

  Pop-Location
}
