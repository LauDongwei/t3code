param(
  [string]$BaseDir = "",
  [string]$BindHost = "0.0.0.0",
  [int]$Port = 3773,
  [string]$RepoDir = ""
)

$ErrorActionPreference = "Stop"

function Resolve-NormalizedBaseDir {
  param([string]$InputDir)
  $candidate = if ($InputDir) { $InputDir } elseif ($env:T3CODE_HOME) { $env:T3CODE_HOME } else { Join-Path $env:USERPROFILE ".t3" }
  $resolved = [System.IO.Path]::GetFullPath($candidate).TrimEnd('\', '/')
  if ($resolved -match '^(.*)[\\/]userdata$') {
    Write-Warning "Normalized BaseDir '$resolved' by stripping trailing '\userdata' to prevent nested userdata\userdata."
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

$resolvedBaseDir = Resolve-NormalizedBaseDir -InputDir $BaseDir
$resolvedRepoDir = if ($RepoDir) { [System.IO.Path]::GetFullPath($RepoDir) } else { Split-Path -Parent $PSScriptRoot }
$serverEntry = [System.IO.Path]::GetFullPath((Join-Path $resolvedRepoDir "apps\server\dist\bin.mjs"))

if (-not (Test-Path -LiteralPath $serverEntry)) {
  throw "Built Fork server entrypoint not found: '$serverEntry'. Run 'vp run build' first."
}

$nodeCmd = Get-Command node -ErrorAction Stop
$nodeExe = $nodeCmd.Source

$logDir = Join-Path $resolvedBaseDir "userdata\logs"
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$logFile = Join-Path $logDir "fork-server.log"
$prevLogFile = Join-Path $logDir "fork-server.log.prev"

if (Test-Path -LiteralPath $logFile) {
  $info = Get-Item -LiteralPath $logFile
  if ($info.Length -gt (10 * 1024 * 1024)) {
    Move-Item -LiteralPath $logFile -Destination $prevLogFile -Force
  }
}

$owner = Get-ListeningPortOwner -TargetPort $Port
if ($owner) {
  $cmdNormalized = ($owner.CommandLine -replace '/', '\')
  $entryNormalized = ($serverEntry -replace '/', '\')
  if ($cmdNormalized -and $cmdNormalized.IndexOf($entryNormalized, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
    Write-Output "Fork server is already listening on port $Port (PID $($owner.Pid))."
    exit 0
  }
  Write-Error (
    "Port $Port is already occupied by another process (PID=$($owner.Pid), Name=$($owner.Name), " +
    "Executable=$($owner.ExecutablePath), CommandLine=$($owner.CommandLine)). " +
    "Refusing to start or touch '$resolvedBaseDir\userdata\statev2.sqlite'. " +
    "Stop the conflicting official/desktop service first."
  )
  exit 1
}

$env:T3CODE_HOME = $resolvedBaseDir

$syncRoot = New-Object System.Object
$writer = New-Object System.IO.StreamWriter($logFile, $true, (New-Object System.Text.UTF8Encoding($false)))
$writer.AutoFlush = $true

function Write-LogLine {
  param([string]$Line)
  if ($null -eq $Line) { return }
  [System.Threading.Monitor]::Enter($syncRoot)
  try {
    $writer.WriteLine($Line)
  } finally {
    [System.Threading.Monitor]::Exit($syncRoot)
  }
}

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $nodeExe
$psi.Arguments = "`"$serverEntry`" serve --host `"$BindHost`" --port $Port --base-dir `"$resolvedBaseDir`""
$psi.WorkingDirectory = $resolvedRepoDir
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
$psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

$proc = New-Object System.Diagnostics.Process
$proc.StartInfo = $psi

Write-LogLine ("=== Fork server starting at " + (Get-Date -Format "o") + " (BaseDir=" + $resolvedBaseDir + ", Host=" + $BindHost + ", Port=" + $Port + ") ===")

$outSub = Register-ObjectEvent -InputObject $proc -EventName OutputDataReceived -Action {
  if ($null -ne $EventArgs.Data) {
    [System.Threading.Monitor]::Enter($Event.MessageData.Sync)
    try {
      $Event.MessageData.Writer.WriteLine($EventArgs.Data)
    } finally {
      [System.Threading.Monitor]::Exit($Event.MessageData.Sync)
    }
  }
} -MessageData @{ Writer = $writer; Sync = $syncRoot }

$errSub = Register-ObjectEvent -InputObject $proc -EventName ErrorDataReceived -Action {
  if ($null -ne $EventArgs.Data) {
    [System.Threading.Monitor]::Enter($Event.MessageData.Sync)
    try {
      $Event.MessageData.Writer.WriteLine($EventArgs.Data)
    } finally {
      [System.Threading.Monitor]::Exit($Event.MessageData.Sync)
    }
  }
} -MessageData @{ Writer = $writer; Sync = $syncRoot }

try {
  if (-not $proc.Start()) {
    throw "Failed to start Fork server process."
  }
  $proc.BeginOutputReadLine()
  $proc.BeginErrorReadLine()
  while (-not $proc.HasExited) {
    Start-Sleep -Milliseconds 200
  }
  $proc.WaitForExit()
  Start-Sleep -Milliseconds 100
  Write-LogLine ("=== Fork server exited at " + (Get-Date -Format "o") + " with code " + $proc.ExitCode + " ===")
  exit $proc.ExitCode
} finally {
  if ($null -ne $proc -and -not $proc.HasExited) {
    try { $proc.Kill() } catch {}
  }
  if ($outSub) { Unregister-Event -SubscriptionId $outSub.SubscriptionId -ErrorAction SilentlyContinue }
  if ($errSub) { Unregister-Event -SubscriptionId $errSub.SubscriptionId -ErrorAction SilentlyContinue }
  $writer.Dispose()
}
