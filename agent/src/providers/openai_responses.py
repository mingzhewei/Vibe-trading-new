"""OpenAI Responses API-key provider.

This adapter is for OpenAI-compatible relays that expose the Responses API
with Bearer API-key authentication instead of Chat Completions.
"""

from __future__ import annotations

import asyncio
import json
import os
from typing import Any, Iterable, Optional

try:
    import httpx
except ImportError:
    httpx = None  # type: ignore

from src.providers.openai_codex import (
    CodexAIMessage,
    _convert_messages,
    _convert_tools,
    _events_from_lines,
    _message_chunks_from_events,
)

DEFAULT_RESPONSES_USER_AGENT = "codex_cli_rs/0.2333"


def _responses_url(base_url: str) -> str:
    value = base_url.strip().rstrip("/")
    if not value:
        raise RuntimeError("OPENAI_BASE_URL is required for Responses API providers")
    if value.endswith("/responses"):
        return value
    return f"{value}/responses"


def _strip_provider_prefix(model: str) -> str:
    if "/" in model:
        provider, raw = model.split("/", 1)
        if provider in {"crs", "openai-responses", "openai_responses"}:
            return raw
    return model


def _json_response_to_message(payload: dict[str, Any]) -> CodexAIMessage:
    chunks: list[CodexAIMessage] = []
    output = payload.get("output", [])
    for item in output if isinstance(output, list) else []:
        if not isinstance(item, dict):
            continue
        if item.get("type") == "message":
            text = ""
            for part in item.get("content", []) or []:
                if isinstance(part, dict) and part.get("text"):
                    text += str(part["text"])
            if text:
                chunks.append(CodexAIMessage(content=text))
        elif item.get("type") == "function_call":
            call_id = item.get("call_id") or item.get("id") or "call_0"
            raw_args = item.get("arguments") or "{}"
            try:
                parsed_args = json.loads(raw_args) if isinstance(raw_args, str) else raw_args
            except json.JSONDecodeError:
                parsed_args = {"raw": raw_args}
            if not isinstance(parsed_args, dict):
                parsed_args = {"raw": parsed_args}
            chunks.append(CodexAIMessage(tool_calls=[
                {
                    "id": f"{call_id}|{item.get('id') or 'fc_0'}",
                    "name": item.get("name") or "",
                    "args": parsed_args,
                }
            ]))
    chunks.append(CodexAIMessage(response_metadata={"finish_reason": "stop"}))
    accumulated: CodexAIMessage | None = None
    for chunk in chunks:
        accumulated = chunk if accumulated is None else accumulated + chunk
    return accumulated or CodexAIMessage()


class OpenAIResponsesLLM:
    """Minimal LangChain-compatible adapter for Bearer-key Responses APIs."""

    def __init__(
        self,
        *,
        model: str,
        api_key: str | None = None,
        base_url: str | None = None,
        temperature: float = 0.0,
        timeout: int = 120,
        max_retries: int = 2,
        tools: list[dict[str, Any]] | None = None,
        reasoning_effort: str | None = None,
        user_agent: str | None = None,
    ) -> None:
        if httpx is None:
            raise RuntimeError("Responses API providers require httpx. Install dependencies first.")
        self.model = model
        self.api_key = api_key or os.getenv("OPENAI_API_KEY", "")
        self.responses_url = _responses_url(
            base_url or os.getenv("OPENAI_BASE_URL") or os.getenv("OPENAI_API_BASE", "")
        )
        self.temperature = temperature
        self.timeout = timeout
        self.max_retries = max_retries
        self.tools = tools or []
        self.reasoning_effort = reasoning_effort
        self.user_agent = user_agent or os.getenv("OPENAI_RESPONSES_USER_AGENT", DEFAULT_RESPONSES_USER_AGENT)
        if not self.api_key:
            raise RuntimeError("OPENAI_API_KEY is required for Responses API providers")

    def bind_tools(self, tools: list[dict[str, Any]]) -> "OpenAIResponsesLLM":
        return OpenAIResponsesLLM(
            model=self.model,
            api_key=self.api_key,
            base_url=self.responses_url,
            temperature=self.temperature,
            timeout=self.timeout,
            max_retries=self.max_retries,
            tools=tools,
            reasoning_effort=self.reasoning_effort,
            user_agent=self.user_agent,
        )

    def _headers(self, *, stream: bool) -> dict[str, str]:
        headers = {
            "Authorization": f"Bearer {self.api_key}",
            "Content-Type": "application/json",
            "User-Agent": self.user_agent,
        }
        if stream:
            headers["Accept"] = "text/event-stream"
        return headers

    def _body(self, messages: list[dict[str, Any]], *, stream: bool) -> dict[str, Any]:
        system_prompt, input_items = _convert_messages(messages)
        body: dict[str, Any] = {
            "model": _strip_provider_prefix(self.model),
            "stream": stream,
            "instructions": system_prompt,
            "input": input_items,
            "tool_choice": "auto",
            "parallel_tool_calls": True,
        }
        tools = _convert_tools(self.tools)
        if tools:
            body["tools"] = tools
        if self.reasoning_effort and self.reasoning_effort.lower() != "none":
            body["reasoning"] = {"effort": self.reasoning_effort.lower()}
        return body

    def _post_json(self, body: dict[str, Any], *, timeout: int) -> dict[str, Any]:
        last_error: Exception | None = None
        for attempt in range(max(1, self.max_retries + 1)):
            try:
                with httpx.Client(timeout=timeout, follow_redirects=True, trust_env=True) as client:
                    response = client.post(
                        self.responses_url,
                        headers=self._headers(stream=False),
                        json=body,
                    )
                if response.status_code == 200:
                    return response.json()
                raw = response.text
                raise RuntimeError(f"Responses API HTTP {response.status_code}: {raw[:500]}")
            except Exception as exc:
                last_error = exc
                if attempt >= self.max_retries:
                    break
        raise RuntimeError(str(last_error) if last_error else "Responses API request failed")

    def stream(
        self,
        messages: list[dict[str, Any]],
        config: Optional[dict[str, Any]] = None,
    ) -> Iterable[CodexAIMessage]:
        timeout = (config or {}).get("timeout") or self.timeout
        with httpx.Client(timeout=timeout, follow_redirects=True, trust_env=True) as client:
            with client.stream(
                "POST",
                self.responses_url,
                headers=self._headers(stream=True),
                json=self._body(messages, stream=True),
            ) as response:
                if response.status_code != 200:
                    raw = response.read().decode("utf-8", "ignore")
                    raise RuntimeError(f"Responses API HTTP {response.status_code}: {raw[:500]}")
                yield from _message_chunks_from_events(_events_from_lines(response.iter_lines()))

    def invoke(self, messages: list[dict[str, Any]], config: Optional[dict[str, Any]] = None) -> CodexAIMessage:
        timeout = (config or {}).get("timeout") or self.timeout
        payload = self._post_json(self._body(messages, stream=False), timeout=timeout)
        return _json_response_to_message(payload)

    async def ainvoke(
        self,
        messages: list[dict[str, Any]],
        config: Optional[dict[str, Any]] = None,
    ) -> CodexAIMessage:
        return await asyncio.to_thread(self.invoke, messages, config)
