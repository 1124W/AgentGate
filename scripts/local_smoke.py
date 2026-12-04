"""对已启动的本机 API、SSE、租户权限与真实 Redis 队列做冒烟验证。"""
from __future__ import annotations

import asyncio
import json
import uuid
from pathlib import Path

import httpx
from redis.asyncio import Redis

from app.async_.idempotency import RedisDoneStore
from app.async_.queue import TaskMessage
from app.async_.redis_queue import RedisStreamsQueue
from app.async_.worker import Worker
from app.config import get_settings
from app.domain.errors import RetryableError
from app.persistence.db import dispose_engine, get_sessionmaker
from app.persistence.tables import ApiKeyRow, TenantRow
from app.security.keys import generate_api_key


async def make_key(name: str) -> str:
    generated = generate_api_key(salt=get_settings().auth_salt)
    async with get_sessionmaker()() as db:
        tenant = TenantRow(name=name, status="active", quota={"qps":100, "burst":100, "max_concurrency":8})
        db.add(tenant)
        await db.flush()
        db.add(ApiKeyRow(tenant_id=tenant.id, name="local-smoke", prefix=generated.prefix,
                        key_hash=generated.key_hash, scopes=["sessions:*"]))
        await db.commit()
    return generated.full_key


async def run() -> None:
    checks: list[dict] = []
    token_a = await make_key("local-smoke-a-" + uuid.uuid4().hex[:8])
    token_b = await make_key("local-smoke-b-" + uuid.uuid4().hex[:8])
    async with httpx.AsyncClient(base_url="http://127.0.0.1:18800", timeout=15) as client:
        health = await client.get("/healthz")
        ready = await client.get("/readyz")
        assert health.status_code == 200
        assert ready.json()["status"] == "ready", ready.text
        checks.append({"name":"health_and_real_dependencies", "ok":True, "body":ready.json()})
        created = await client.post("/v1/sessions", json={"external_user":"local-smoke"})
        created.raise_for_status()
        sid = created.json()["session_id"]
        reply = await client.post(f"/v1/sessions/{sid}/messages", json={"content":"你好"})
        reply.raise_for_status()
        assert reply.json()["reply"]
        checks.append({"name":"create_session_and_mock_chat", "ok":True})
        tool = await client.post(f"/v1/sessions/{sid}/messages", json={"content":"[[tool:weather city=Beijing]]"})
        tool.raise_for_status()
        assert tool.json()["tool_calls"], tool.text
        checks.append({"name":"weather_tool_roundtrip", "ok":True})
        streamed = await client.post(f"/v1/sessions/{sid}/messages/stream", json={"content":"流式回答"})
        streamed.raise_for_status()
        ids = [line[3:].strip() for line in streamed.text.splitlines() if line.startswith("id:")]
        assert len(ids) > 1 and "event: done" in streamed.text, streamed.text
        resumed = await client.get(f"/v1/sessions/{sid}/messages/stream", headers={"Last-Event-ID":ids[0]})
        resumed.raise_for_status()
        assert "event: done" in resumed.text
        assert ("id: " + ids[0] + "\n") not in resumed.text
        checks.append({"name":"sse_and_last_event_id_replay", "ok":True, "frames":len(ids)})
        headers_a = {"Authorization":"Bearer " + token_a}
        headers_b = {"Authorization":"Bearer " + token_b}
        owned = await client.post("/v1/sessions", json={"external_user":"tenant-user"}, headers=headers_a)
        owned.raise_for_status()
        tenant_sid = owned.json()["session_id"]
        denied = await client.post(f"/v1/sessions/{tenant_sid}/messages", json={"content":"cross tenant"}, headers=headers_b)
        assert denied.status_code == 403, denied.text
        invalid = await client.post("/v1/sessions", json={}, headers={"Authorization":"Bearer invalid"})
        assert invalid.status_code == 401, invalid.text
        checks.append({"name":"tenant_isolation_and_invalid_key", "ok":True, "cross_tenant_status":403, "invalid_key_status":401})
        metrics = await client.get("/metrics")
        assert metrics.status_code == 200 and "http_requests_total" in metrics.text
        checks.append({"name":"prometheus_metrics", "ok":True})
        frontend = await client.get("http://127.0.0.1:18801/")
        assert frontend.status_code == 200 and "AgentGate" in frontend.text
        checks.append({"name":"react_frontend", "ok":True})

    redis = Redis.from_url(get_settings().redis_url, decode_responses=True)
    try:
        queue = RedisStreamsQueue(redis)
        topic = "local-smoke-" + uuid.uuid4().hex
        calls: list[dict] = []
        async def handler(payload: dict) -> None:
            calls.append(payload)
        key = topic + ":dedup"
        for _ in range(2):
            await queue.enqueue(topic, TaskMessage(type="check", payload={"value":1}, idempotency_key=key))
        worker = Worker(queue, {"check":handler}, done_store=RedisDoneStore(redis))
        assert await asyncio.wait_for(worker.run(topic, "local-checks", max_messages=2), 8) == 2
        assert len(calls) == 1
        checks.append({"name":"redis_streams_worker_dedup", "ok":True, "deliveries":2, "handler_effects":1})
        await queue.enqueue(topic, TaskMessage(type="unknown"))
        await asyncio.wait_for(worker.run(topic, "local-checks", max_messages=1), 8)
        assert await redis.xlen("mq:" + topic + ":dlq") == 1
        checks.append({"name":"redis_streams_dlq", "ok":True})
        attempts = 0
        async def retrying(payload: dict) -> None:
            nonlocal attempts
            attempts += 1
            if attempts == 1:
                raise RetryableError("retry once")
        await queue.enqueue(topic, TaskMessage(type="retry", payload={}, idempotency_key=topic + ":retry"))
        retry_worker = Worker(queue, {"retry":retrying}, done_store=RedisDoneStore(redis))
        await asyncio.wait_for(retry_worker.run(topic, "local-checks", max_messages=2), 10)
        assert attempts == 2
        checks.append({"name":"redis_streams_delayed_retry", "ok":True, "attempts":attempts})
    finally:
        await redis.aclose()
        await dispose_engine()
    result = {"api_url":"http://127.0.0.1:18800", "provider":"MockProvider", "checks":checks,
              "passed":sum(check["ok"] for check in checks), "count":len(checks)}
    Path(".local-notes/http-smoke.json").write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    asyncio.run(run())
