"""Tests for Bearer-key OpenAI Responses providers."""

from __future__ import annotations

from src.providers.openai_responses import (
    OpenAIResponsesLLM,
    _json_response_to_message,
    _responses_url,
)


def test_responses_url_appends_endpoint() -> None:
    assert (
        _responses_url("https://crs.acerobotics.com/openai")
        == "https://crs.acerobotics.com/openai/responses"
    )
    assert (
        _responses_url("https://crs.acerobotics.com/openai/responses")
        == "https://crs.acerobotics.com/openai/responses"
    )


def test_responses_body_converts_messages_and_tools() -> None:
    adapter = OpenAIResponsesLLM(
        model="crs/gpt-5.4",
        api_key="cr_test",
        base_url="https://crs.acerobotics.com/openai",
    )

    body = adapter.bind_tools(
        [
            {
                "type": "function",
                "function": {
                    "name": "get_price",
                    "description": "Fetch a price",
                    "parameters": {
                        "type": "object",
                        "properties": {"symbol": {"type": "string"}},
                    },
                },
            }
        ]
    )._body(
        [
            {"role": "system", "content": "You are careful."},
            {"role": "user", "content": "Call get_price for AAPL."},
        ],
        stream=True,
    )

    assert body["model"] == "gpt-5.4"
    assert body["instructions"] == "You are careful."
    assert body["input"][0]["content"][0]["text"] == "Call get_price for AAPL."
    assert body["tools"][0]["name"] == "get_price"
    assert body["stream"] is True


def test_json_response_to_message_parses_text_and_tool_call() -> None:
    message = _json_response_to_message(
        {
            "output": [
                {
                    "type": "message",
                    "content": [{"type": "output_text", "text": "hello"}],
                },
                {
                    "type": "function_call",
                    "id": "fc_1",
                    "call_id": "call_1",
                    "name": "get_price",
                    "arguments": "{\"symbol\":\"AAPL\"}",
                },
            ],
        }
    )

    assert message.content == "hello"
    assert message.tool_calls == [
        {"id": "call_1|fc_1", "name": "get_price", "args": {"symbol": "AAPL"}}
    ]
