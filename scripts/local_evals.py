"""按匿名租户配额节奏执行原评测题本，保留每题原始断言和重复次数。"""
from __future__ import annotations

import asyncio

from evals.report import write_reports
from evals.runner import (
    CaseResult,
    _ensure_anon_tenant,
    _install_dangerous_tool,
    _print_line,
    run_case,
)
from evals.schema import load_all_cases
from app.persistence.db import dispose_engine
from app.persistence.redis_client import close_redis


async def main() -> None:
    _install_dangerous_tool()
    await _ensure_anon_tenant()
    results: list[CaseResult] = []
    try:
        for case in load_all_cases():
            result = CaseResult(case=case)
            for _ in range(case.repeats):
                single = await run_case(case.model_copy(update={"repeats": 1}))
                result.attempts.extend(single.attempts)
                await asyncio.sleep(0.5)
            results.append(result)
            _print_line(result)
        md, raw = write_reports(results, scope="--all; 0.5s between attempts")
        passed = sum(result.ok for result in results)
        print(f"{passed}/{len(results)} cases passed")
        print(f"Report: {md}")
        print(f"Raw: {raw}")
    finally:
        await dispose_engine()
        await close_redis()


if __name__ == "__main__":
    asyncio.run(main())
