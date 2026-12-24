# Starts the FRM live-alert test UI on http://localhost:5199 (see README.md, "Setup on a new PC").
$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
$settingsFile = Join-Path $root 'local-settings.json'
$frmCopy = Join-Path $root '.frm-src\Frm'

function Test-Backend($dir) { $dir -and (Test-Path -LiteralPath (Join-Path $dir 'Microservices\FRM\Frm\Frm.csproj')) }

if (-not $env:CONFIG_KEY) {
    Write-Host 'CONFIG_KEY is not set. Run this once in PowerShell with the same key FRM uses, then start again:' -ForegroundColor Red
    Write-Host '  [Environment]::SetEnvironmentVariable("CONFIG_KEY", "<key>", "User")'
    exit 1
}

$saved = $null
if (Test-Path -LiteralPath $settingsFile) {
    $saved = (Get-Content -LiteralPath $settingsFile -Raw | ConvertFrom-Json).backendFolder
}
$backend = @($env:FRM_BACKEND_DIR, $saved, 'D:\CBS\cbs_2.0_backend', (Join-Path (Split-Path $root) 'cbs_2.0_backend')) |
    Where-Object { Test-Backend $_ } | Select-Object -First 1
if (-not $backend) {
    Write-Host 'The cbs_2.0_backend folder was not found on this PC.' -ForegroundColor Yellow
    $backend = "$(Read-Host 'Paste its full path (asked only once)')".Trim().Trim('"')
    if (-not (Test-Backend $backend)) {
        Write-Host "No Microservices\FRM\Frm\Frm.csproj under '$backend'." -ForegroundColor Red
        exit 1
    }
    @{ backendFolder = $backend } | ConvertTo-Json | Set-Content -LiteralPath $settingsFile -Encoding UTF8
}
Write-Host "Backend: $backend"

if (-not $env:FRM_CONFIG_FILE) {
    $env:FRM_CONFIG_FILE = @((Join-Path (Split-Path $backend) 'bankconfigOracle.enc'), (Join-Path $backend 'bankconfigOracle.enc')) |
        Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
}
if (-not $env:FRM_CONFIG_FILE) {
    Write-Host "bankconfigOracle.enc not found. It is not in git: copy it from the old PC into $backend" -ForegroundColor Red
    exit 1
}

# Read-only copy of the FRM project, so building it never writes bin/obj into the backend repo.
Write-Host 'Copying FRM source (read-only) ...'
New-Item -ItemType Directory -Force (Split-Path $frmCopy) | Out-Null
robocopy (Join-Path $backend 'Microservices\FRM\Frm') $frmCopy /MIR /NFL /NDL /NJH /NJS /NP `
    /XD bin obj Logs DataProtectionKeys .vs testrun_bin bin_scratch `
    /XF appsettings*.json *.log *.enc *.user *.lscache | Out-Null
if ($LASTEXITCODE -ge 8) {
    Write-Host "robocopy failed with exit code $LASTEXITCODE" -ForegroundColor Red
    exit 1
}

Set-Location (Join-Path $root 'app')
dotnet run -c Release
