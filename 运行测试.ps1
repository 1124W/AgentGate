param([ValidateSet('Tests','Smoke','Evals')][string]$Mode = 'Tests')
$ErrorActionPreference = 'Stop'
$projectRoot = $PSScriptRoot
$pythonPath = Join-Path $projectRoot '.venv/Scripts/python.exe'
if (-not (Test-Path -LiteralPath $pythonPath)) { throw '项目 Python 环境不存在，请先安装 .venv 和项目依赖' }

$databaseName = switch ($Mode) {
    'Tests' { 'agentgate_test' }
    'Smoke' { 'agentgate' }
    'Evals' { 'agentgate_eval' }
}
$redisDatabase = switch ($Mode) {
    'Tests' { 1 }
    'Smoke' { 0 }
    'Evals' { 2 }
}
$testEnvironment = @{
    DATABASE_URL = 'postgresql+asyncpg://agentgate@127.0.0.1:15432/' + $databaseName
    REDIS_URL = 'redis://127.0.0.1:16380/' + $redisDatabase
    ANTHROPIC_API_KEY = ''
    OPENAI_API_KEY = ''
    OPENAI_BASE_URL = ''
    APP_ENV = 'dev'
    AUTH_REQUIRED = 'false'
    AUTH_SALT = 'local-reproduction-only-salt'
    PYTHONIOENCODING = 'utf-8'
}
$originalEnvironment = @{}
foreach ($name in $testEnvironment.Keys) { $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
$exitCode = 1
$readinessCode = @'
import asyncio
from sqlalchemy import text
from app.persistence.db import get_sessionmaker, dispose_engine
from app.persistence.redis_client import get_redis, close_redis

async def main():
    try:
        async with get_sessionmaker()() as db:
            name = await db.scalar(text("SELECT current_database()"))
            revision = await db.scalar(text("SELECT version_num FROM alembic_version"))
        await get_redis().ping()
        print(f"Database {name} is migrated at {revision}; Redis is ready.")
    finally:
        await close_redis()
        await dispose_engine()

asyncio.run(main())
'@

Push-Location -LiteralPath $projectRoot
try {
    foreach ($name in $testEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $testEnvironment[$name], 'Process') }
    Write-Output ('验证模式 ' + $Mode + '，数据库 ' + $databaseName + '，Redis DB ' + $redisDatabase)
    & $pythonPath -X utf8 -c $readinessCode
    if ($LASTEXITCODE -ne 0) { throw '专用数据库或 Redis 尚未就绪，请先启动本地依赖并检查迁移记录' }
    switch ($Mode) {
        'Tests' { & $pythonPath -X utf8 -m pytest -q }
        'Smoke' { & $pythonPath -X utf8 -m scripts.local_smoke }
        'Evals' {
            Write-Output 'Evals 退出码表示执行器是否完成。题目是否通过，请查看末尾通过数和 evals/reports/latest.md。'
            & $pythonPath -X utf8 -m scripts.local_evals
        }
    }
    $exitCode = $LASTEXITCODE
} catch {
    Write-Error -Message $_ -ErrorAction Continue
    $exitCode = 1
} finally {
    foreach ($name in $originalEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $originalEnvironment[$name], 'Process') }
    Pop-Location
}
exit $exitCode
