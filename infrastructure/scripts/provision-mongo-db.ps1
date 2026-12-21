# =============================================================================
# SmartHire AI - On-Demand MongoDB Database & User Provisioning (PowerShell)
# =============================================================================
# Usage:
#   .\scripts\provision-mongo-db.ps1 -Database <db_name> -Username <user_name> [-Password <password>]
#   .\scripts\provision-mongo-db.ps1 <db_name> <user_name> [user_password]
#
# Creates a dedicated least-privilege MongoDB user scoped exclusively to
# <db_name> (readWrite + dbAdmin) so the microservice manages its own
# collections, indexes, and migrations. Never prints secrets.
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

if ($Database -cnotmatch '^[a-zA-Z][a-zA-Z0-9_-]{0,62}$') {
  throw "Invalid MongoDB database name '$Database'. Must match ^[a-zA-Z][a-zA-Z0-9_-]{0,62}$."
}
if ($Database -in @('admin', 'local', 'config')) {
  throw "Reserved MongoDB system database '$Database' cannot be used for a microservice."
}
if ($Username -cnotmatch '^[a-zA-Z][a-zA-Z0-9_.-]{0,62}$') {
  throw "Invalid MongoDB username '$Username'. Must match ^[a-zA-Z][a-zA-Z0-9_.-]{0,62}$."
}

$envMap = Load-EnvMap -Path $EnvFile

if ($Username -eq $envMap['MONGO_INITDB_ROOT_USERNAME']) {
  throw 'Service user must not reuse the MongoDB root administrator username.'
}

if ([string]::IsNullOrEmpty($Password)) {
  if (-not [string]::IsNullOrEmpty($env:SERVICE_DB_PASSWORD)) {
    $Password = $env:SERVICE_DB_PASSWORD
  }
  else {
    $secure = Read-Host "Enter password for MongoDB user '$Username'" -AsSecureString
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
  throw 'User password must not be empty.'
}

Push-Location $InfraDir
try {
  $prevErrorAction = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    & docker compose exec -T mongo mongosh --quiet `
      --username $envMap['MONGO_INITDB_ROOT_USERNAME'] `
      --password $envMap['MONGO_INITDB_ROOT_PASSWORD'] `
      --authenticationDatabase admin `
      --eval "db.adminCommand('ping').ok" *> $null
    if ($LASTEXITCODE -ne 0) {
      throw "MongoDB container 'smarthire-mongo' is not running or not ready. Run 'docker compose up -d --wait' first."
    }

    $mongoScript = @'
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
'@

    $mongoScript | & docker compose exec -T `
      -e "TARGET_DB=$Database" `
      -e "TARGET_USER=$Username" `
      -e "TARGET_PASS=$Password" `
      mongo mongosh --quiet `
      --username $envMap['MONGO_INITDB_ROOT_USERNAME'] `
      --password $envMap['MONGO_INITDB_ROOT_PASSWORD'] `
      --authenticationDatabase admin *> $null
    if ($LASTEXITCODE -ne 0) {
      throw "Failed to provision MongoDB database '$Database' and user '$Username'."
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }

  $mongoPort = if ($envMap['MONGO_PORT']) { $envMap['MONGO_PORT'] } else { '27017' }
  Write-Host "[OK] Provisioned MongoDB database '$Database' and scoped user '$Username'." -ForegroundColor Green
  Write-Host "     Host URI:      mongodb://${Username}:<URL_ENCODED_PASSWORD>@localhost:${mongoPort}/${Database}?authSource=${Database}"
  Write-Host "     Container URI: mongodb://${Username}:<URL_ENCODED_PASSWORD>@mongo:27017/${Database}?authSource=${Database}"
}
finally {
  Pop-Location
}
