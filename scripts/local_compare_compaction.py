"""单独对照上游与修复后的压缩熔断案例，运行过程只替换当前进程中的类。"""
from __future__ import annotations

import argparse
import asyncio
import json
import subprocess
from pathlib import Path

from evals.runner import run_cases
from evals.schema import load_all_cases


async def compare(baseline: bool) -> None:
    if baseline:
        source = subprocess.check_output(
            ["git", "show", "HEAD:app/orchestration/agent_loop.py"],
            text=True,
            encoding="utf-8",
        )
        from app.orchestration import agent_loop as module
        # 在同名模块装入上游原文，使题本的阈值注入仍指向实际执行的全局变量。
        exec(compile(source, "upstream_agent_loop.py", "exec"), module.__dict__)
        from app.api.v1 import chat
        chat.AgentLoop = module.AgentLoop
    case = next(case for case in load_all_cases() if case.id == "D2-H01")
    results = await run_cases([case])
    result = results[0]
    payload = {
        "source": "upstream-c41a09c" if baseline else "local-aclosing-fix",
        "case": case.id,
        "passed": result.ok,
        "repeats": case.repeats,
        "failures": result.first_failures,
        "avg_ms": result.avg_ms,
        "provider": "EvalMockProvider",
        "condition": "one original D2-H01 case, isolated Redis DB, unchanged assertions",
    }
    suffix = "baseline" if baseline else "fixed"
    Path(f".local-notes/d2-{suffix}.json").write_text(
        json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    print(json.dumps(payload, ensure_ascii=False))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--baseline", action="store_true")
    args = parser.parse_args()
    asyncio.run(compare(args.baseline))
