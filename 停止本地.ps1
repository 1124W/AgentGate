$ErrorActionPreference = 'Stop'
$projectRoot = $PSScriptRoot
foreach ($serviceName in @('web','api','worker')) {
    $pidFile = Join-Path $projectRoot ('runtime/' + $serviceName + '.pid')
    if (-not (Test-Path -LiteralPath $pidFile)) { continue }
    $serviceProcessId = [int](Get-Content -LiteralPath $pidFile)
    $serviceInfo = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $serviceProcessId)
    if ($serviceInfo) {
        $isProjectPython = $serviceInfo.ExecutablePath -and $serviceInfo.ExecutablePath.StartsWith((Join-Path $projectRoot '.venv'), [StringComparison]::OrdinalIgnoreCase)
        $isProjectVite = $serviceInfo.CommandLine -and $serviceInfo.CommandLine.Contains($projectRoot) -and $serviceInfo.CommandLine.Contains('vite') -and $serviceInfo.Name -eq 'node.exe'
        if ($isProjectPython) {
            # Windows venv 启动器会再派生解释器。先停自己的直接子 Python，避免孤儿服务。
            $pythonChildren = Get-CimInstance Win32_Process -Filter ('ParentProcessId=' + $serviceProcessId) | Where-Object { $_.Name -eq 'python.exe' }
            foreach ($child in $pythonChildren) { Stop-Process -Id $child.ProcessId -ErrorAction SilentlyContinue }
            Stop-Process -Id $serviceProcessId -ErrorAction SilentlyContinue
        } elseif ($serviceName -eq 'web' -and $isProjectVite) {
            Stop-Process -Id $serviceProcessId
        } else { throw ('PID 已被其他程序使用，请核对 ' + $pidFile) }
    }
    Remove-Item -LiteralPath $pidFile
}
$redisPidFile = Join-Path $projectRoot 'runtime/redis.pid'
if (Test-Path -LiteralPath $redisPidFile) {
    $redisProcessId = [int](Get-Content -LiteralPath $redisPidFile)
    $redisInfo = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $redisProcessId)
    if ($redisInfo -and $redisInfo.ExecutablePath.StartsWith((Join-Path $projectRoot 'tools'), [StringComparison]::OrdinalIgnoreCase)) {
        & (Join-Path $projectRoot 'tools/redis/Redis-8.12.0-Windows-x64-msys2/redis-cli.exe') -p 16380 shutdown nosave
    } elseif ($redisInfo) { throw 'Redis PID 与当前项目不符' }
    Remove-Item -LiteralPath $redisPidFile
}
& 'C:/Program Files/PostgreSQL/18/bin/pg_ctl.exe' -D (Join-Path $projectRoot 'runtime/postgres') stop -m fast
Write-Output 'AgentGate 的本地专用服务已停止。'
