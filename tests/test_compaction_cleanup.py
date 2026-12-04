"""压缩熔断退出后应立即清理状态，同一会话仍可接收后续请求。"""
from __future__ import annotations

from evals.runner import run_cases
from evals.schema import load_all_cases


async def test_compaction_abort_keeps_session_reusable():
    case = next(case for case in load_all_cases() if case.id == "D2-H01")
    results = await run_cases([case])
    assert results[0].ok, results[0].first_failures
