# =============================================================================
# SmartHire AI - On-Demand RabbitMQ Application User Provisioning (PowerShell)
# =============================================================================
# Usage:
#   .\scripts\provision-rabbitmq-user.ps1 -Username <username> [-Password <password>] [-Vhost <vhost>]
#   .\scripts\provision-rabbitmq-user.ps1 <username> [password] [vhost]
#
# Creates a dedicated RabbitMQ application user with NO administrator or
# management UI tags and configures vhost permissions for AMQP messaging.
# Never prints secrets.
# =============================================================================

[CmdletBinding()]
param(
  [Parameter(Mandatory = $true, Position = 0)]
  [string]$Username,

  [Parameter(Mandatory = $false, Position = 1)]
  [string]$Password = '',

  [Parameter(Mandatory = $false, Position = 2)]
  [string]$Vhost = ''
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

if ($Username -cnotmatch '^[a-zA-Z][a-zA-Z0-9_.-]{0,62}$') {
  throw "Invalid RabbitMQ username '$Username'. Must match ^[a-zA-Z][a-zA-Z0-9_.-]{0,62}$."
}
if ($Username -eq 'guest') {
  throw "Built-in 'guest' account cannot be used as a microservice application user."
}

$envMap = Load-EnvMap -Path $EnvFile

if ($Username -eq $envMap['RABBITMQ_ADMIN_USER']) {
  throw "Application user must not reuse the RabbitMQ infrastructure administrator account '$($envMap['RABBITMQ_ADMIN_USER'])'."
}

if ([string]::IsNullOrEmpty($Vhost)) {
  $Vhost = if ($envMap['RABBITMQ_VHOST']) { $envMap['RABBITMQ_VHOST'] } else { '/' }
}

if ([string]::IsNullOrEmpty($Password)) {
  if (-not [string]::IsNullOrEmpty($env:SERVICE_MQ_PASSWORD)) {
    $Password = $env:SERVICE_MQ_PASSWORD
  }
  else {
    $secure = Read-Host "Enter password for RabbitMQ application user '$Username'" -AsSecureString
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
  throw 'RabbitMQ application password must not be empty.'
}

Push-Location $InfraDir
try {
  $composeFile = Join-Path $InfraDir 'docker-compose.yml'
  $prevErrorAction = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    & docker compose -f $composeFile exec -T rabbitmq rabbitmq-diagnostics -q check_running *> $null
    if ($LASTEXITCODE -ne 0) {
      throw "RabbitMQ container 'smarthire-rabbitmq' is not running or not ready. Run 'docker compose up -d --wait' first."
    }

    $shScript = @'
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
'@
    $shScriptLf = $shScript -replace "`r`n", "`n"

    $shScriptLf | & docker compose -f $composeFile exec -T `
      -e "TARGET_USER=$Username" `
      -e "TARGET_PASS=$Password" `
      -e "TARGET_VHOST=$Vhost" `
      rabbitmq sh -eu *> $null
    if ($LASTEXITCODE -ne 0) {
      throw "Failed to provision RabbitMQ application user '$Username' on vhost '$Vhost'."
    }
  }
  finally {
    $ErrorActionPreference = $prevErrorAction
  }

  $amqpPort = if ($envMap['RABBITMQ_AMQP_PORT']) { $envMap['RABBITMQ_AMQP_PORT'] } else { '5672' }
  $vhostSuffix = ''
  if ($Vhost -ne '/') {
    $vhostSuffix = '/' + [System.Uri]::EscapeDataString($Vhost.TrimStart('/'))
  }

  Write-Host "[OK] Provisioned non-admin RabbitMQ application user '$Username' on vhost '$Vhost'." -ForegroundColor Green
  Write-Host "     Host URL:      amqp://${Username}:<URL_ENCODED_PASSWORD>@localhost:${amqpPort}${vhostSuffix}"
  Write-Host "     Container URL: amqp://${Username}:<URL_ENCODED_PASSWORD>@rabbitmq:5672${vhostSuffix}"
}
finally {
  Pop-Location
}
