param([int]$ApiPort = 18800, [int]$WebPort = 18801, [switch]$UseConfiguredModel)
$ErrorActionPreference = 'Stop'
$projectRoot = $PSScriptRoot
$pythonPath = Join-Path $projectRoot '.venv/Scripts/python.exe'
$pgBin = 'C:/Program Files/PostgreSQL/18/bin'
$pgData = Join-Path $projectRoot 'runtime/postgres'
$redisPath = Join-Path $projectRoot 'tools/redis/Redis-8.12.0-Windows-x64-msys2/redis-server.exe'
$vitePath = Join-Path $projectRoot 'web/node_modules/vite/bin/vite.js'
$logDir = Join-Path $projectRoot 'runtime/logs'
$apiUrl = 'http://127.0.0.1:' + $ApiPort
$webUrl = 'http://127.0.0.1:' + $WebPort
if ($ApiPort -lt 1024 -or $ApiPort -gt 65535 -or $WebPort -lt 1024 -or $WebPort -gt 65535 -or $ApiPort -eq $WebPort) {
    throw 'API 和前端端口需介于 1024 至 65535 之间，且互不相同'
}
if (-not (Test-Path -LiteralPath $pythonPath)) { throw '请先建立项目 .venv 并安装 pyproject.toml 依赖' }
if (-not (Test-Path -LiteralPath (Join-Path $pgData 'PG_VERSION'))) { throw '本地 PostgreSQL 数据目录尚未初始化，请查看 .local-notes/verification.md' }
$providerDescription = '当前 Provider 为 Mock，本地演示不调用付费模型。'
if ($UseConfiguredModel) {
    # 仅在本地读取配置和实例化适配器，不发送请求，也不输出 API Key。
    $providerCheck = @'
import json
import sys

try:
    from app.config import get_settings
    from app.routing.factory import get_provider

    settings = get_settings()
    provider = get_provider()
    if provider.name == "mock":
        print(json.dumps({"error": "missing_provider"}))
        sys.exit(1)
    if not settings.default_model.strip():
        raise ValueError("missing model")
    print(json.dumps({"provider": provider.name, "model": settings.default_model}))
except Exception:
    print(json.dumps({"error": "invalid_configuration"}))
    sys.exit(2)
'@
    Push-Location -LiteralPath $projectRoot
    try {
        $providerOutput = & $pythonPath -B -c $providerCheck
        $providerExitCode = $LASTEXITCODE
    } finally { Pop-Location }
    if ($providerExitCode -ne 0) {
        if ($providerOutput -match 'missing_provider') {
            throw '尚未配置真实模型。请在项目 .env 设置 OPENAI_BASE_URL、OPENAI_API_KEY 和 DEFAULT_MODEL，或配置 Anthropic；未启动或停止任何服务。'
        }
        throw '模型配置预检失败。请检查项目 .env 的模型及应用配置；未启动或停止任何服务。'
    }
    $providerConfig = $providerOutput | ConvertFrom-Json
    $providerDescription = '本次配置 Provider 为 ' + $providerConfig.provider + '，模型为 ' + $providerConfig.model + '。配置变更必须先停止再启动，已有服务会继续复用。'
}
New-Item -ItemType Directory -Path $logDir -Force | Out-Null

function Ensure-ProjectProcess {
    param([string]$Name, [string]$Executable, [string[]]$Arguments, [string]$WorkingDirectory, [string]$Marker)
    $Executable = (Resolve-Path -LiteralPath $Executable).Path
    $pidFile = Join-Path $projectRoot ('runtime/' + $Name + '.pid')
    if (Test-Path -LiteralPath $pidFile) {
        $recordedProcessId = [int](Get-Content -LiteralPath $pidFile)
        $existing = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $recordedProcessId)
        if ($existing) {
            $sameExecutable = $existing.ExecutablePath -and [string]::Equals($existing.ExecutablePath, $Executable, [StringComparison]::OrdinalIgnoreCase)
            if (-not $sameExecutable -or -not $existing.CommandLine.Contains($Marker)) {
                throw ('记录的 PID 已属于其他程序，请核对 ' + $pidFile)
            }
            return
        }
    }
    $startedProcess = Start-Process -FilePath $Executable -ArgumentList $Arguments -WorkingDirectory $WorkingDirectory -WindowStyle Hidden -RedirectStandardOutput (Join-Path $logDir ($Name + '.log')) -RedirectStandardError (Join-Path $logDir ($Name + '-error.log')) -PassThru
    $startedProcess.Id | Set-Content -LiteralPath $pidFile
}

# 所有覆盖只在启动子进程期间生效。父 PowerShell 中原有值保留在内存并最终还原。
$localEnvironment = @{
    ANTHROPIC_API_KEY = ''
    OPENAI_API_KEY = ''
    OPENAI_BASE_URL = ''
    PYTHONIOENCODING = 'utf-8'
    AGENTGATE_API_URL = $apiUrl
    DATABASE_URL = 'postgresql+asyncpg://agentgate@127.0.0.1:15432/agentgate'
    REDIS_URL = 'redis://127.0.0.1:16380/0'
    APP_ENV = 'dev'
    AUTH_REQUIRED = 'false'
    AUTH_SALT = 'local-reproduction-only-salt'
}
if ($UseConfiguredModel) {
    foreach ($name in @('ANTHROPIC_API_KEY', 'OPENAI_API_KEY', 'OPENAI_BASE_URL')) {
        $localEnvironment.Remove($name)
    }
}
$originalEnvironment = @{}
foreach ($name in $localEnvironment.Keys) { $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
try {
    foreach ($name in $localEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $localEnvironment[$name], 'Process') }
    & (Join-Path $pgBin 'pg_ctl.exe') -D $pgData status *> $null
    if ($LASTEXITCODE -ne 0) {
        & (Join-Path $pgBin 'pg_ctl.exe') -D $pgData -l (Join-Path $logDir 'postgres.log') -o '-p 15432 -h 127.0.0.1' start
        if ($LASTEXITCODE -ne 0) { throw 'PostgreSQL 启动失败' }
    }
    Ensure-ProjectProcess -Name 'redis' -Executable $redisPath -Arguments @('.local-notes/redis.conf') -WorkingDirectory $projectRoot -Marker '.local-notes/redis.conf'
    Ensure-ProjectProcess -Name 'api' -Executable $pythonPath -Arguments @('-m','uvicorn','app.main:app','--host','127.0.0.1','--port',"$ApiPort") -WorkingDirectory $projectRoot -Marker ('--port ' + $ApiPort)
    Ensure-ProjectProcess -Name 'worker' -Executable $pythonPath -Arguments @('-m','app.async_.main') -WorkingDirectory $projectRoot -Marker 'app.async_.main'
    $nodePath = (Get-Command node -ErrorAction Stop).Source
    Ensure-ProjectProcess -Name 'web' -Executable $nodePath -Arguments @(('"' + $vitePath + '"'),'--host','127.0.0.1','--port',"$WebPort",'--strictPort') -WorkingDirectory (Join-Path $projectRoot 'web') -Marker $vitePath
    for ($attempt = 0; $attempt -lt 40; $attempt++) {
        try {
            $ready = Invoke-RestMethod ($apiUrl + '/readyz') -TimeoutSec 1
            $webHealth = Invoke-RestMethod ($webUrl + '/healthz') -TimeoutSec 1
            if ($ready.status -eq 'ready' -and $webHealth.status -eq 'ok') {
                Write-Output ('API 与 Swagger ' + $apiUrl + '/docs')
                Write-Output ('React 控制台 ' + $webUrl)
                Write-Output $providerDescription
                return
            }
        } catch {}
        Start-Sleep -Milliseconds 800
    }
    throw ('启动超时，请查看 ' + $logDir)
} finally {
    foreach ($name in $originalEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $originalEnvironment[$name], 'Process') }
}
