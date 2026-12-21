# =============================================================================
# SmartHire AI - On-Demand PostgreSQL Database & Role Provisioning (PowerShell)
# =============================================================================
# Usage:
#   .\scripts\provision-postgres-db.ps1 -Database <db_name> -Username <role_name> [-Password <password>]
#   .\scripts\provision-postgres-db.ps1 <db_name> <role_name> [role_password]
#
# Creates an isolated PostgreSQL database and dedicated non-superuser role
# with permissions to manage its own schema and migrations. Never prints secrets.
# =============================================================================

[CmdletBinding()]
param(
  [Parameter(Mandatory = $true, Position = 0)]
  [string]$Database,

  [Parameter(Mandatory = $true, Position = 1)]
  [string]$Username,

  [Parameter(Mandatory = $false, Position = 2)]
  [string]$Password = ''
)

$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$InfraDir = Split-Path -Parent $ScriptDir
$EnvFile = Join-Path $InfraDir '.env'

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
  foreach ($entry in [Environment]::GetEnvironmentVariables('Process').GetEnumerator()) {
    if (-not [string]::IsNullOrEmpty([string]$entry.Value)) {
      $map[[string]$entry.Key] = [string]$entry.Value
    }
  }
  return $map
}

function Assert-ValidIdentifier {
  param([string]$Value, [string]$Label)
  if ($Value -cnotmatch '^[a-z][a-z0-9_]{0,62}$') {
    throw "Invalid $Label '$Value'. Must match ^[a-z][a-z0-9_]{0,62}$."
  }
}

function Assert-DatabaseOwnerMatches {
  param(
    [hashtable]$EnvMap,
    [string]$DatabaseName,
    [string]$ExpectedOwner
  )

  $ownerSql = @'
SELECT pg_catalog.pg_get_userbyid(datdba)
FROM pg_database
WHERE datname = :'db_name';
'@

  $ownerOutput = $ownerSql | & docker compose exec -T -e "PGPASSWORD=$($EnvMap['POSTGRES_PASSWORD'])" postgres `
    psql -v ON_ERROR_STOP=1 -qAt -h 127.0.0.1 --username $EnvMap['POSTGRES_USER'] --dbname $EnvMap['POSTGRES_DB'] `
    -v "db_name=$DatabaseName" 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw "Failed to inspect existing owner of database '$DatabaseName'."
  }

  $existingOwner = ($ownerOutput | Out-String).Trim()
  if (-not [string]::IsNullOrEmpty($existingOwner) -and $existingOwner -cne $ExpectedOwner) {
    throw "Database '$DatabaseName' already exists and is owned by '$existingOwner', not '$ExpectedOwner'. Refusing to modify database or schema ownership."
  }
}

Assert-ValidIdentifier -Value $Database -Label 'database name'
Assert-ValidIdentifier -Value $Username -Label 'role name'

$envMap = Load-EnvMap -Path $EnvFile

if ($Database -eq $envMap['POSTGRES_DB'] -or $Username -eq $envMap['POSTGRES_USER']) {
  throw 'Service database/role must not reuse infrastructure maintenance database or admin user.'
}

if ([string]::IsNullOrEmpty($Password)) {
  if (-not [string]::IsNullOrEmpty($env:SERVICE_DB_PASSWORD)) {
    $Password = $env:SERVICE_DB_PASSWORD
  }
  else {
    $secure = Read-Host "Enter password for PostgreSQL role '$Username'" -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
      $Password = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
    }
    finally {
      [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
  }
}

if ([string]::IsNullOrEmpty($Password)) {
  throw 'Role password must not be empty.'
}

Push-Location $InfraDir
try {
  $prevErrorAction = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    & docker compose exec -T postgres pg_isready -h 127.0.0.1 -U $envMap['POSTGRES_USER'] *> $null
    if ($LASTEXITCODE -ne 0) {
      throw "PostgreSQL container 'smarthire-postgres' is not running or not ready. Run 'docker compose up -d --wait' first."
    }

    Assert-DatabaseOwnerMatches -EnvMap $envMap -DatabaseName $Database -ExpectedOwner $Username

    $clusterSql = @'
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
'@

    $clusterSql | & docker compose exec -T -e "PGPASSWORD=$($envMap['POSTGRES_PASSWORD'])" postgres `
      psql -v ON_ERROR_STOP=1 -h 127.0.0.1 --username $envMap['POSTGRES_USER'] --dbname $envMap['POSTGRES_DB'] `
      -v "db_name=$Database" -v "role_name=$Username" -v "role_password=$Password" *> $null
    if ($LASTEXITCODE -ne 0) {
      throw "Failed to provision database '$Database' and role '$Username'."
    }

    Assert-DatabaseOwnerMatches -EnvMap $envMap -DatabaseName $Database -ExpectedOwner $Username

    $schemaSql = @'
SELECT format('ALTER SCHEMA public OWNER TO %I', :'role_name')
\gexec

REVOKE ALL ON SCHEMA public FROM PUBLIC;

SELECT format('GRANT ALL ON SCHEMA public TO %I', :'role_name')
\gexec
'@

    $schemaSql | & docker compose exec -T -e "PGPASSWORD=$($envMap['POSTGRES_PASSWORD'])" postgres `
      psql -v ON_ERROR_STOP=1 -h 127.0.0.1 --username $envMap['POSTGRES_USER'] --dbname $Database `
      -v "role_name=$Username" *> $null
    if ($LASTEXITCODE -ne 0) {
      throw "Failed to configure schema privileges on '$Database' for '$Username'."
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }

  $pgPort = if ($envMap['POSTGRES_PORT']) { $envMap['POSTGRES_PORT'] } else { '5432' }
  Write-Host "[OK] Provisioned PostgreSQL database '$Database' and least-privilege role '$Username'." -ForegroundColor Green
  Write-Host "     Host URL:      postgresql://${Username}:<URL_ENCODED_PASSWORD>@localhost:${pgPort}/${Database}"
  Write-Host "     Container URL: postgresql://${Username}:<URL_ENCODED_PASSWORD>@postgres:5432/${Database}"
}
finally {
  Pop-Location
}
