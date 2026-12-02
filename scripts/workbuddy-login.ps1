param(
  [string]$Instance = "",
  [string]$BaseDir = "",
  [switch]$CheckOnly
)

$ErrorActionPreference = "Stop"

function Resolve-NormalizedBaseDir {
  param([string]$InputDir)
  $candidate = if ($InputDir) { $InputDir } else { Join-Path $env:USERPROFILE ".t3" }
  $resolved = [System.IO.Path]::GetFullPath($candidate).TrimEnd('\', '/')
  if ($resolved -match '^(.*)[\\/]userdata$') {
    $resolved = $Matches[1]
  }
  return $resolved
}

function Test-ProxyReachable {
  param([string]$ProxyUrl)
  if (-not $ProxyUrl) {
    return [PSCustomObject]@{ Proxy = "(direct)"; Ok = $true; Reason = "" }
  }
  try {
    $uri = [Uri]$ProxyUrl
    $client = New-Object System.Net.Sockets.TcpClient
    try {
      $task = $client.ConnectAsync($uri.Host, $uri.Port)
      $connected = $task.Wait(2000) -and $client.Connected
      return [PSCustomObject]@{
        Proxy  = $ProxyUrl
        Ok     = $connected
        Reason = if ($connected) { "" } else { "TCP connect to $($uri.Host):$($uri.Port) timed out/refused" }
      }
    } finally {
      $client.Dispose()
    }
  } catch {
    return [PSCustomObject]@{ Proxy = $ProxyUrl; Ok = $false; Reason = $_.Exception.Message }
  }
}

function Invoke-WithIsolatedEnv {
  param(
    [hashtable]$EnvMap,
    [scriptblock]$Action
  )
  $clearNames = @("WORKBUDDY_USER_DATA_DIR", "WORKBUDDY_APP_PATH", "WORKBUDDY_APP_NAME")
  $backup = @{}
  foreach ($name in ($clearNames + @($EnvMap.Keys))) {
    $item = Get-Item -Path "Env:$name" -ErrorAction SilentlyContinue
    $backup[$name] = if ($null -ne $item) { $item.Value } else { $null }
  }
  try {
    foreach ($name in $clearNames) {
      Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
    }
    foreach ($entry in $EnvMap.GetEnumerator()) {
      Set-Item -Path "Env:$($entry.Key)" -Value $entry.Value
    }
    & $Action
  } finally {
    foreach ($entry in $backup.GetEnumerator()) {
      if ($null -eq $entry.Value) {
        Remove-Item -Path "Env:$($entry.Key)" -ErrorAction SilentlyContinue
      } else {
        Set-Item -Path "Env:$($entry.Key)" -Value $entry.Value
      }
    }
  }
}

$resolvedBaseDir = Resolve-NormalizedBaseDir -InputDir $BaseDir
$settingsPath = Join-Path $resolvedBaseDir "userdata\settings.json"
if (-not (Test-Path -LiteralPath $settingsPath)) {
  throw "T3 settings.json not found at '$settingsPath'."
}

$settings = Get-Content -LiteralPath $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
if (-not $settings.providerInstances) {
  throw "No providerInstances configured in '$settingsPath'."
}

$allInstances = @()
foreach ($prop in $settings.providerInstances.PSObject.Properties) {
  $val = $prop.Value
  if ($val.driver -ne "workbuddy" -or $val.enabled -eq $false) {
    continue
  }
  $envMap = @{}
  if ($val.environment) {
    foreach ($e in $val.environment) {
      if ($e.name -and -not $e.sensitive) {
        $envMap[$e.name] = [string]$e.value
      }
    }
  }
  $proxyUrl = if ($envMap["HTTPS_PROXY"]) { $envMap["HTTPS_PROXY"] } elseif ($envMap["HTTP_PROXY"]) { $envMap["HTTP_PROXY"] } else { "" }
  $allInstances += [PSCustomObject]@{
    Id           = $prop.Name
    DisplayName  = if ($val.displayName) { [string]$val.displayName } else { $prop.Name }
    BinaryPath   = [string]$val.config.binaryPath
    CliEntryPath = [string]$val.config.cliEntryPath
    HomePath     = [string]$val.config.homePath
    ConfigDir    = if ($envMap["CODEBUDDY_CONFIG_DIR"]) { $envMap["CODEBUDDY_CONFIG_DIR"] } else { [string]$val.config.homePath }
    Proxy        = $proxyUrl
    EnvMap       = $envMap
  }
}

if ($allInstances.Count -eq 0) {
  throw "No enabled WorkBuddy provider instances found in '$settingsPath'."
}

$selected = @()
if ($CheckOnly -and -not $Instance) {
  $selected = $allInstances
} elseif ($Instance -eq "all") {
  $selected = $allInstances
} elseif ($Instance) {
  $selected = $allInstances | Where-Object {
    $_.Id -ieq $Instance -or $_.DisplayName -ieq $Instance
  }
  if (-not $selected -or $selected.Count -eq 0) {
    $valid = ($allInstances | ForEach-Object { $_.Id }) -join ", "
    throw "WorkBuddy instance '$Instance' not found. Available: $valid"
  }
} else {
  Write-Output "=== 可用的 WorkBuddy 隔离实例 ==="
  for ($i = 0; $i -lt $allInstances.Count; $i++) {
    $item = $allInstances[$i]
    Write-Output ("  [{0}] {1} ({2}) | Proxy: {3} | ConfigDir: {4}" -f ($i + 1), $item.Id, $item.DisplayName, $item.Proxy, $item.ConfigDir)
  }
  Write-Output "  [all] 依次登录以上全部实例"
  $choice = (Read-Host "请输入编号、实例 ID 或 all").Trim()
  if ($choice -eq "all") {
    $selected = $allInstances
  } elseif ($choice -match '^\d+$' -and [int]$choice -ge 1 -and [int]$choice -le $allInstances.Count) {
    $selected = @($allInstances[[int]$choice - 1])
  } else {
    $selected = $allInstances | Where-Object { $_.Id -ieq $choice -or $_.DisplayName -ieq $choice }
  }
  if (-not $selected -or $selected.Count -eq 0) {
    throw "无效的选择: '$choice'"
  }
}

if ($CheckOnly) {
  $rows = @()
  $hasFailure = $false
  foreach ($inst in $selected) {
    $pathsOk = (Test-Path -LiteralPath $inst.BinaryPath) -and (Test-Path -LiteralPath $inst.CliEntryPath) -and (Test-Path -LiteralPath $inst.HomePath)
    $proxyCheck = Test-ProxyReachable -ProxyUrl $inst.Proxy
    $versionOut = ""
    if ($pathsOk -and $proxyCheck.Ok) {
      try {
        $ver = Invoke-WithIsolatedEnv -EnvMap $inst.EnvMap -Action {
          & $inst.BinaryPath $inst.CliEntryPath --version 2>&1
        }
        $versionOut = (($ver | Out-String).Trim() -split "\r?\n")[0]
      } catch {
        $versionOut = "ERROR: $($_.Exception.Message)"
        $hasFailure = $true
      }
    } else {
      $versionOut = if (-not $pathsOk) { "MISSING_PATH" } else { "PROXY_DOWN: $($proxyCheck.Reason)" }
      $hasFailure = $true
    }
    $rows += [PSCustomObject]@{
      InstanceId  = $inst.Id
      DisplayName = $inst.DisplayName
      Proxy       = $proxyCheck.Proxy
      ProxyOK     = $proxyCheck.Ok
      CliVersion  = $versionOut
      ConfigDir   = $inst.ConfigDir
    }
  }
  $rows | Format-Table -AutoSize
  if ($hasFailure) {
    exit 1
  }
  exit 0
}

foreach ($inst in $selected) {
  foreach ($required in @($inst.BinaryPath, $inst.CliEntryPath, $inst.HomePath)) {
    if (-not (Test-Path -LiteralPath $required)) {
      throw "Missing required path for $($inst.Id): '$required'"
    }
  }
  $proxyCheck = Test-ProxyReachable -ProxyUrl $inst.Proxy
  if (-not $proxyCheck.Ok) {
    throw "实例 $($inst.Id) 的代理出口 $($proxyCheck.Proxy) 不可达 ($($proxyCheck.Reason))。请先开启对应代理端口，避免走错出口。"
  }

  Write-Output ""
  Write-Output "=================================================="
  Write-Output "实例: $($inst.DisplayName) ($($inst.Id))"
  Write-Output "隔离目录 (CODEBUDDY_CONFIG_DIR): $($inst.ConfigDir)"
  Write-Output "专属代理出口: $($proxyCheck.Proxy)"
  Write-Output "操作说明: 进入官方 CLI 后执行 /login 完成登录，完成后输入 /exit 退出；本窗口已绑定对应隔离配置目录与代理出口。"
  Write-Output "=================================================="

  Invoke-WithIsolatedEnv -EnvMap $inst.EnvMap -Action {
    & $inst.BinaryPath $inst.CliEntryPath
  }
}
