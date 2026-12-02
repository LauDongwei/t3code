param(
  [string]$Remote = "upstream",
  [string]$UpstreamBranch = "main",
  [switch]$SkipGitSync,
  [switch]$SkipBuild,
  [switch]$InstallService,
  [string]$BaseDir = "",
  [string]$BindHost = "0.0.0.0",
  [int]$Port = 3773,
  [string]$TaskName = "T3Code-Fork-Server"
)

$ErrorActionPreference = "Stop"

function Resolve-NormalizedBaseDir {
  param([string]$InputDir)
  $candidate = if ($InputDir) { $InputDir } else { Join-Path $env:USERPROFILE ".t3" }
  $resolved = [System.IO.Path]::GetFullPath($candidate).TrimEnd('\', '/')
  if ($resolved -match '^(.*)[\\/]userdata$') {
    Write-Warning "Normalized BaseDir '$resolved' by stripping trailing '\userdata'."
    $resolved = $Matches[1]
  }
  return $resolved
}

function Get-ListeningPortOwner {
  param([int]$TargetPort)
  $conn = Get-NetTCPConnection -LocalPort $TargetPort -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
  $ownerPid = $null
  if ($conn) {
    $ownerPid = [int]$conn.OwningProcess
  } else {
    $line = netstat -ano | Select-String -Pattern "^\s*TCP\s+\S+:$TargetPort\s+\S+\s+LISTENING\s+(\d+)\s*$" | Select-Object -First 1
    if ($line -and $line.Matches.Count -gt 0) {
      $ownerPid = [int]$line.Matches[0].Groups[1].Value
    }
  }
  if (-not $ownerPid) {
    return $null
  }
  $proc = Get-CimInstance Win32_Process -Filter "ProcessId = $ownerPid" -ErrorAction SilentlyContinue
  return [PSCustomObject]@{
    Pid            = $ownerPid
    Name           = if ($proc) { $proc.Name } else { "unknown" }
    ExecutablePath = if ($proc) { $proc.ExecutablePath } else { "" }
    CommandLine    = if ($proc) { $proc.CommandLine } else { "" }
  }
}

function Format-SanitizedLogLine {
  param([string]$Line)
  if ($Line -match 'Token:|#token=|pairingUrl=|SECRET|AUTH_TOKEN') {
    return "[REDACTED SENSITIVE LINE]"
  }
  return $Line
}

$repoDir = Split-Path -Parent $PSScriptRoot
$resolvedBaseDir = Resolve-NormalizedBaseDir -InputDir $BaseDir
$runnerScript = [System.IO.Path]::GetFullPath((Join-Path $repoDir "scripts\run-fork-server.ps1"))
$serverEntry = [System.IO.Path]::GetFullPath((Join-Path $repoDir "apps\server\dist\bin.mjs"))
$logFile = Join-Path $resolvedBaseDir "userdata\logs\fork-server.log"

$localBin = Join-Path $repoDir "node_modules\.bin"
if (Test-Path -LiteralPath $localBin) {
  $env:PATH = "$localBin;$env:PATH"
}

Push-Location $repoDir
try {
  if (-not $SkipGitSync) {
    $dirty = git status --porcelain
    if ($LASTEXITCODE -ne 0) {
      throw "Failed to inspect git status in '$repoDir'."
    }
    if ($dirty) {
      throw "Working tree is not clean. Commit or stash your local changes before syncing."
    }

    Write-Output "Fetching $Remote/$UpstreamBranch..."
    git fetch $Remote
    if ($LASTEXITCODE -ne 0) {
      throw "git fetch $Remote failed."
    }

    Write-Output "Merging $Remote/$UpstreamBranch into current branch..."
    git merge "$Remote/$UpstreamBranch"
    if ($LASTEXITCODE -ne 0) {
      throw "Merge conflict detected while merging '$Remote/$UpstreamBranch'. Resolve conflicts manually, run tests/build, and rerun with -SkipGitSync."
    }
  }

  if (-not $SkipBuild) {
    Write-Output "Installing workspace dependencies..."
    $pnpmCmd = Get-Command pnpm -ErrorAction SilentlyContinue
    if ($pnpmCmd) {
      & $pnpmCmd.Source install --frozen-lockfile
      if ($LASTEXITCODE -ne 0) { throw "pnpm install failed with exit code $LASTEXITCODE." }
    } else {
      $vpCmd = Get-Command vp.cmd -ErrorAction SilentlyContinue
      if (-not $vpCmd) { $vpCmd = Get-Command vp -ErrorAction Stop }
      & $vpCmd.Source i
      if ($LASTEXITCODE -ne 0) { throw "vp i failed with exit code $LASTEXITCODE." }
    }

    Write-Output "Building apps..."
    $vpCmd = Get-Command vp.cmd -ErrorAction SilentlyContinue
    if (-not $vpCmd) { $vpCmd = Get-Command vp -ErrorAction Stop }
    & $vpCmd.Source run build
    if ($LASTEXITCODE -ne 0) { throw "vp run build failed with exit code $LASTEXITCODE." }
  }
} finally {
  Pop-Location
}

if (-not (Test-Path -LiteralPath $serverEntry)) {
  throw "Built Fork server entrypoint missing at '$serverEntry'. Run without -SkipBuild."
}

$officialTasks = Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
  $_.TaskName -like "t3code-*" -and $_.TaskName -ne $TaskName -and $_.State -ne "Disabled"
}
if ($officialTasks) {
  $names = ($officialTasks | ForEach-Object { "$($_.TaskName) ($($_.State))" }) -join ", "
  throw (
    "Active official T3 scheduled task(s) detected: $names. " +
    "Official t3.exe will conflict with the Fork server on port $Port and userdata SQLite. " +
    "Stop and remove/disable them first: run 't3 service uninstall --base-dir `"$resolvedBaseDir`"' or 'Stop-ScheduledTask' + 'Disable-ScheduledTask'."
  )
}

$owner = Get-ListeningPortOwner -TargetPort $Port
if ($owner) {
  $cmdNormalized = ($owner.CommandLine -replace '/', '\')
  $entryNormalized = ($serverEntry -replace '/', '\')
  if ($cmdNormalized.IndexOf($entryNormalized, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
    throw (
      "Port $Port is currently occupied by a non-Fork process (PID=$($owner.Pid), Name=$($owner.Name), " +
      "Executable=$($owner.ExecutablePath), CommandLine=$($owner.CommandLine)). " +
      "Stop the official/desktop server first before starting the Fork service."
    )
  }
}

$currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

if ($InstallService) {
  $conhostExe = Join-Path $env:WINDIR "System32\conhost.exe"
  $escapedUser = [System.Security.SecurityElement]::Escape($currentUser)
  $escapedConhost = [System.Security.SecurityElement]::Escape($conhostExe)
  $escapedArgs = [System.Security.SecurityElement]::Escape(
    "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$runnerScript`" -BaseDir `"$resolvedBaseDir`" -BindHost `"$BindHost`" -Port $Port -RepoDir `"$repoDir`""
  )
  $escapedWorkDir = [System.Security.SecurityElement]::Escape($repoDir)

  $taskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>T3 Code Fork Server</Description>
  </RegistrationInfo>
  <Triggers>
    <LogonTrigger>
      <Enabled>true</Enabled>
      <UserId>$escapedUser</UserId>
    </LogonTrigger>
    <TimeTrigger>
      <Repetition>
        <Interval>PT1M</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
      <StartBoundary>2000-01-01T00:00:00</StartBoundary>
      <Enabled>true</Enabled>
    </TimeTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>$escapedUser</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>false</Hidden>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Priority>5</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$escapedConhost</Command>
      <Arguments>$escapedArgs</Arguments>
      <WorkingDirectory>$escapedWorkDir</WorkingDirectory>
    </Exec>
  </Actions>
</Task>
"@

  Register-ScheduledTask -TaskName $TaskName -Xml $taskXml -Force | Out-Null
  Write-Output "Registered/updated scheduled task '$TaskName'."
}

$existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if (-not $existingTask) {
  throw "Scheduled task '$TaskName' does not exist. Re-run with -InstallService."
}
if ($existingTask.State -eq "Disabled") {
  Enable-ScheduledTask -TaskName $TaskName | Out-Null
}
if ($existingTask.State -eq "Running") {
  Write-Output "Stopping running task '$TaskName'..."
  Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
  Start-Sleep -Seconds 1
}

# Stop only exact Fork runner / built server processes owned by this repo.
$entryNormalized = ($serverEntry -replace '/', '\')
$runnerNormalized = ($runnerScript -replace '/', '\')
$forkProcs = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
  if (-not $_.CommandLine) { return $false }
  $cmd = ($_.CommandLine -replace '/', '\')
  return ($cmd.IndexOf($entryNormalized, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
         ($cmd.IndexOf($runnerNormalized, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
}
foreach ($fp in $forkProcs) {
  if ($fp.ProcessId -ne $PID) {
    Write-Output "Stopping Fork process PID=$($fp.ProcessId) ($($fp.Name))..."
    Stop-Process -Id $fp.ProcessId -Force -ErrorAction SilentlyContinue
  }
}

$deadlineWaitExit = (Get-Date).AddSeconds(8)
while ((Get-Date) -lt $deadlineWaitExit) {
  if (-not (Get-ListeningPortOwner -TargetPort $Port)) { break }
  Start-Sleep -Milliseconds 300
}

Write-Output "Starting scheduled task '$TaskName'..."
Start-ScheduledTask -TaskName $TaskName

$deadline = (Get-Date).AddSeconds(20)
$startedOwner = $null
while ((Get-Date) -lt $deadline) {
  $candidate = Get-ListeningPortOwner -TargetPort $Port
  if ($candidate) {
    $cmd = ($candidate.CommandLine -replace '/', '\')
    if ($cmd.IndexOf($entryNormalized, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
      $startedOwner = $candidate
      break
    }
    throw "Port $Port became occupied by unexpected process PID=$($candidate.Pid) ($($candidate.CommandLine))."
  }
  Start-Sleep -Milliseconds 500
}

if (-not $startedOwner) {
  throw "Timed out waiting 20s for Fork server to listen on port $Port. Check '$logFile'."
}

$taskAfter = Get-ScheduledTask -TaskName $TaskName
Write-Output ""
Write-Output "=== Fork Server Restart Complete ==="
Write-Output "TaskName      : $TaskName ($($taskAfter.State))"
Write-Output "BaseDir       : $resolvedBaseDir"
Write-Output "ListeningPort : $BindHost`:$Port (PID $($startedOwner.Pid))"
Write-Output "LogPath       : $logFile"
if (Test-Path -LiteralPath $logFile) {
  Write-Output "--- Recent Log Lines (sanitized) ---"
  Get-Content -LiteralPath $logFile -Tail 12 | ForEach-Object { Format-SanitizedLogLine -Line $_ }
}
