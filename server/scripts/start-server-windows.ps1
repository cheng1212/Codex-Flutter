param(
    [Parameter(Mandatory = $true)][string]$ServerScript,
    [Parameter(Mandatory = $true)][string]$ExpectedSourceDir,
    [Parameter(Mandatory = $true)][string]$LogDir,
    [ValidateRange(1, 65535)][int]$Port = 3005,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

function Show-Result([string]$Message, [bool]$Failed = $false) {
    if ($Quiet) { Write-Output $Message; return }
    Add-Type -AssemblyName System.Windows.Forms
    $icon = if ($Failed) { 'Error' } else { 'Information' }
    [System.Windows.Forms.MessageBox]::Show($Message, 'Codex Flutter 服务器', 'OK', $icon) | Out-Null
}

function Get-ServerHealth {
    try { Invoke-RestMethod -Uri "http://127.0.0.1:$Port/api/health" -TimeoutSec 2 }
    catch { return $null }
}

function Test-ExpectedServer($Health) {
    if (!$Health -or !$Health.ok -or !$Health.sourceDir) { return $false }
    $actual = [IO.Path]::GetFullPath([string]$Health.sourceDir).TrimEnd('\', '/')
    $expected = [IO.Path]::GetFullPath($ExpectedSourceDir).TrimEnd('\', '/')
    return [string]::Equals($actual, $expected, [StringComparison]::OrdinalIgnoreCase)
}

$launchLock = $null
try {
    if (!(Test-Path -LiteralPath $ServerScript -PathType Leaf)) {
        throw "找不到服务器启动配置：$ServerScript"
    }
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
    # FileShare.None prevents simultaneous double-clicks from spawning duplicates.
    $lockPath = Join-Path $LogDir "start-$Port.lock"
    try {
        $launchLock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
    } catch [IO.IOException] {
        Show-Result '服务器正在启动，请稍候。'
        exit 0
    }
    $health = Get-ServerHealth
    if (Test-ExpectedServer $health) {
        Show-Result "服务器已经运行，无需重复启动。`r`n手机连接原来的服务器地址即可。"
        exit 0
    }
    if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) {
        throw "端口 $Port 已被其他服务占用，未启动第二个服务器。"
    }
    $stdout = Join-Path $LogDir 'server.stdout.log'
    $stderr = Join-Path $LogDir 'server.stderr.log'
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if ($ServerScript.Contains('"')) { throw '启动配置路径含非法字符。' }
    $startArgs = '-NoProfile -ExecutionPolicy Bypass -File "' + $ServerScript + '"'
    $child = Start-Process -FilePath $powershell -ArgumentList $startArgs -WindowStyle Hidden `
        -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru
    $deadline = [DateTime]::UtcNow.AddSeconds(35)
    do {
        $health = Get-ServerHealth
        if (Test-ExpectedServer $health) {
            Show-Result "服务器启动成功。`r`n手机连接原来的服务器地址即可。"
            exit 0
        }
        $child.Refresh()
        if ($child.HasExited) { throw "服务器启动失败，请查看日志：$stderr" }
        Start-Sleep -Milliseconds 500
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "35 秒内未检测到服务器就绪。进程可能仍在启动，请查看日志：$stderr"
} catch {
    Show-Result $_.Exception.Message $true
    exit 1
} finally {
    if ($launchLock) { $launchLock.Dispose() }
}
