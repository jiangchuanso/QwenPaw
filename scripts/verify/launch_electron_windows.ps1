# Install the Electron NSIS package, launch the shell headless (to start the
# bundled backend), wait for the backend port, and export BASE_URL to
# $GITHUB_ENV for the verifier step.
#
# Mirrors launch_tauri_windows.ps1 but for the Electron NSIS build. We launch
# headless (no visible window) because the verification drives the SPA with an
# independent Playwright Chromium; the Electron window itself is not inspected.
$ErrorActionPreference = "Stop"

# 1. Silent NSIS install (matches a real user install: /S = silent).
$installer = Get-ChildItem dist/QwenPaw-*-win-*.exe | Select-Object -First 1
if (-not $installer) { throw "Electron NSIS installer not found in dist/" }
# NSIS can occasionally crash with 0xC0000005 on a busy runner before writing
# any files; retry a bounded number of times before giving up.
$installed = $false
$lastExitCode = $null
for ($attempt = 1; $attempt -le 3; $attempt++) {
  Write-Host "Installing $($installer.Name) silently (attempt $attempt/3)..."
  $proc = Start-Process -FilePath $installer.FullName -ArgumentList "/S" `
    -Wait -PassThru -NoNewWindow
  $lastExitCode = $proc.ExitCode
  Write-Host "Installer exited with code $lastExitCode"
  if ($lastExitCode -eq 0) { $installed = $true; break }
  Start-Sleep -Seconds 5
}
if (-not $installed) {
  throw "NSIS installer failed after 3 attempts (last exit $lastExitCode)"
}
# NSIS spawns an elevated child; the outer installer process can exit before
# all files have settled, so poll below instead of trusting a fixed sleep.

# 2. Locate the installed Electron exe. Do not hard-code the install
#    directory: NSIS can install per-user or per-machine and the directory
#    name is not guaranteed to match the exe. Discover roots from the NSIS
#    uninstall registry entries, then fall back to a bounded recursive
#    search over the usual program locations.
$uninstallKeys = @(
  "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*",
  "HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*",
  "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
)
function Get-NSISInstallRoots {
  $roots = @(
    (Join-Path $env:LOCALAPPDATA "Programs"),
    $env:ProgramFiles,
    ${env:ProgramFiles(x86)}
  )
  foreach ($key in $uninstallKeys) {
    $entries = Get-ItemProperty -Path $key -ErrorAction SilentlyContinue |
      Where-Object { $_.DisplayName -like "*QwenPaw*" }
    foreach ($entry in $entries) {
      if ($entry.InstallLocation) { $roots += $entry.InstallLocation }
      if ($entry.DisplayIcon) {
        $icon = $entry.DisplayIcon.Trim('"').Trim()
        if ($icon -match '(?i)\.exe$') { $roots += (Split-Path -Path $icon -Parent) }
      }
    }
  }
  return @($roots | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique)
}

$exe = $null
$searchRoots = @()
$deadline = (Get-Date).AddSeconds(120)
while ((Get-Date) -lt $deadline) {
  $searchRoots = Get-NSISInstallRoots
  foreach ($root in $searchRoots) {
    $found = Get-ChildItem -LiteralPath $root -Filter "QwenPaw.exe" -File `
      -Recurse -Depth 5 -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { $exe = $found.FullName; break }
  }
  if ($exe) { break }
  Start-Sleep -Seconds 3
}
if (-not $exe) {
  Write-Host "::error::Electron exe (QwenPaw.exe) not found after NSIS install"
  Write-Host "[diagnostic] searched roots:"
  $searchRoots | ForEach-Object { Write-Host "  $_" }
  Write-Host "[diagnostic] QwenPaw uninstall entries:"
  foreach ($key in $uninstallKeys) {
    Get-ItemProperty -Path $key -ErrorAction SilentlyContinue |
      Where-Object { $_.DisplayName -like "*QwenPaw*" } |
      ForEach-Object {
        Write-Host "  $($_.DisplayName) | InstallLocation=$($_.InstallLocation) | DisplayIcon=$($_.DisplayIcon)"
      }
  }
  Write-Host "[diagnostic] any *QwenPaw*.exe under searched roots:"
  foreach ($root in $searchRoots) {
    Get-ChildItem -LiteralPath $root -Filter "*QwenPaw*.exe" -File `
      -Recurse -Depth 5 -ErrorAction SilentlyContinue |
      Select-Object -First 20 -ExpandProperty FullName |
      ForEach-Object { Write-Host "  $_" }
  }
  throw "Electron exe (QwenPaw.exe) not found after NSIS install"
}
Write-Host "Installed at: $exe"

# 3. Launch headless purely to start the backend.
Start-Process -FilePath $exe -ArgumentList "--headless"

# 4. Wait for the sidecar to write the port file and respond.
$portFile = Join-Path $env:USERPROFILE ".qwenpaw\desktop_port"
$port = $null
$backendReady = $false
$deadline = (Get-Date).AddSeconds(180)
while ((Get-Date) -lt $deadline) {
  if (Test-Path $portFile) {
    $port = (Get-Content $portFile -ErrorAction SilentlyContinue).Trim()
    if ($port) {
      try {
        $r = Invoke-WebRequest -Uri "http://127.0.0.1:$port/api/version" `
          -UseBasicParsing -TimeoutSec 5 -ErrorAction Stop
        if ($r.StatusCode -eq 200) {
          Write-Host "Electron backend ready on port $port"
          $backendReady = $true
          break
        }
      } catch {}
    }
  }
  Start-Sleep -Seconds 2
}
if (-not $backendReady) {
  throw "Electron backend did not start within 180s"
}

# 5. Auto-init creates BOOTSTRAP.md during startup. Remove it afterwards so the
#    verifier can drive the agent in normal QA mode.
$bootstrapMd = Join-Path $env:USERPROFILE ".qwenpaw\workspaces\default\BOOTSTRAP.md"
if (Test-Path $bootstrapMd) { Remove-Item -Force $bootstrapMd }

$baseUrl = "http://127.0.0.1:$port"
"BASE_URL=$baseUrl" | Out-File -FilePath $env:GITHUB_ENV -Encoding utf8 -Append
Write-Host "BASE_URL=$baseUrl"
