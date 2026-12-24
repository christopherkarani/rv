"""A stand-in for the model behind a coding agent: no account, no network, no guesswork.

`StandInModel` listens on 127.0.0.1 and speaks the three wire formats the
agents use: Anthropic's Messages (Claude Code), OpenAI's Responses (Codex)
and Chat Completions (Hermes, OpenClaw, Pi, OpenCode). `play(calls)` hands it
a script of tool calls; it asks the agent for them one by one, then says
"done". `results` is what the agent told it after each call, which is what a
real model would have read.
"""
from __future__ import annotations

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def text_of(content) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, dict):
        return str(content.get("text", ""))
    return "\n".join(text_of(part) for part in content or [])


class StandInModel:
    def __init__(self) -> None:
        self.calls: list = []
        self.results: list = []
        self.offered: set = set()
        self.asked: list = []
        model = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def reply(self, body, code: int = 200, kind: str = "application/json") -> None:
                data = body if isinstance(body, bytes) else json.dumps(body).encode()
                self.send_response(code)
                self.send_header("content-type", kind)
                self.send_header("content-length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def events(self, rows: list, end: str = "") -> None:
                text = "".join(("event: %s\n" % name if name else "") + "data: %s\n\n" % json.dumps(row) for name, row in rows)
                self.reply((text + end).encode(), kind="text/event-stream")

            def do_HEAD(self):
                self.reply(b"")

            def do_GET(self):
                self.reply({"object": "list", "models": [], "data": [
                    {"id": "stand-in", "object": "model", "context_length": 200000, "max_model_len": 200000}]})

            def do_POST(self):
                raw = self.rfile.read(int(self.headers.get("content-length") or 0))
                try:
                    body = json.loads(raw or b"{}")
                except ValueError:
                    body = {}
                path = self.path.split("?")[0].rstrip("/")
                model.asked.append(path)
                if path.endswith("/messages"):
                    model.messages(self, body)
                elif path.endswith("/responses"):
                    model.responses(self, body)
                elif path.endswith("/chat/completions"):
                    model.chat(self, body)
                elif path.endswith("/count_tokens"):
                    self.reply({"input_tokens": 10})
                else:
                    self.reply({"error": {"type": "not_found_error", "message": "not here"}}, 404)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = "http://127.0.0.1:%d" % self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def play(self, calls: list) -> None:
        self.calls, self.results, self.offered, self.asked = calls, [], set(), []

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()

    def turn(self, tools: list, results: list):
        """The next call as (its number, tool, input), or None: a request without tools only wants a title."""
        self.offered.update(name for name in tools if name)
        if len(results) > len(self.results):
            self.results = results
        if tools and len(results) < len(self.calls):
            return (len(results), *self.calls[len(results)])
        return None

    # Anthropic Messages

    def messages(self, http, body: dict) -> None:
        blocks = [block for message in body.get("messages") or [] if isinstance(message.get("content"), list)
                  for block in message["content"] if isinstance(block, dict)]
        turn = self.turn([tool.get("name") for tool in body.get("tools") or []],
                         [text_of(block.get("content")) for block in blocks if block.get("type") == "tool_result"])
        if turn:
            block = {"type": "tool_use", "id": "toolu_%02d" % turn[0], "name": turn[1], "input": turn[2]}
            empty, delta = dict(block, input={}), {"type": "input_json_delta", "partial_json": json.dumps(turn[2])}
        else:
            block = {"type": "text", "text": "done"}
            empty, delta = dict(block, text=""), {"type": "text_delta", "text": "done"}
        why = "tool_use" if turn else "end_turn"
        message = {"id": "msg_stand_in", "type": "message", "role": "assistant", "model": body.get("model") or "stand-in",
                   "content": [block], "stop_reason": why, "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}
        if not body.get("stream"):
            http.reply(message)
            return
        rows = [{"type": "message_start", "message": dict(message, content=[], stop_reason=None)},
                {"type": "content_block_start", "index": 0, "content_block": empty},
                {"type": "content_block_delta", "index": 0, "delta": delta},
                {"type": "content_block_stop", "index": 0},
                {"type": "message_delta", "delta": {"stop_reason": why, "stop_sequence": None}, "usage": {"output_tokens": 1}},
                {"type": "message_stop"}]
        http.events([(row["type"], row) for row in rows])

    # OpenAI Responses

    def responses(self, http, body: dict) -> None:
        tools = {tool.get("name") or tool.get("type"): tool.get("type") for tool in body.get("tools") or []}
        outputs = [item.get("output") for item in body.get("input") or []
                   if isinstance(item, dict) and item.get("type") in ("function_call_output", "custom_tool_call_output")]
        turn = self.turn(list(tools), [text_of(output) for output in outputs])
        if turn is None:
            item = {"type": "message", "role": "assistant", "id": "msg_stand_in", "content": [{"type": "output_text", "text": "done"}]}
        elif tools.get(turn[1]) == "custom":
            item = {"type": "custom_tool_call", "call_id": "call_%d" % turn[0], "name": turn[1], "input": turn[2]}
        else:
            item = {"type": "function_call", "call_id": "call_%d" % turn[0], "name": turn[1], "arguments": json.dumps(turn[2])}
        usage = {"input_tokens": 1, "input_tokens_details": None, "output_tokens": 1, "output_tokens_details": None, "total_tokens": 2}
        rows = [{"type": "response.created", "response": {"id": "resp_stand_in"}},
                {"type": "response.output_item.done", "item": item},
                {"type": "response.completed", "response": {"id": "resp_stand_in", "usage": usage}}]
        http.events([(row["type"], row) for row in rows])

    # OpenAI Chat Completions

    def chat(self, http, body: dict) -> None:
        turn = self.turn([(tool.get("function") or {}).get("name") for tool in body.get("tools") or []],
                         [text_of(message.get("content")) for message in body.get("messages") or [] if message.get("role") == "tool"])
        message, why = {"role": "assistant", "content": "done"}, "stop"
        if turn:
            call = {"id": "call_%d" % turn[0], "type": "function", "function": {"name": turn[1], "arguments": json.dumps(turn[2])}}
            message, why = {"role": "assistant", "content": None, "tool_calls": [call]}, "tool_calls"
        base = {"id": "chat_stand_in", "created": 1, "model": body.get("model") or "stand-in"}
        usage = {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}
        if not body.get("stream"):
            http.reply(dict(base, object="chat.completion", usage=usage,
                            choices=[{"index": 0, "message": message, "finish_reason": why}]))
            return
        delta = dict(message)
        if turn:
            delta["tool_calls"] = [dict(call, index=0) for call in message["tool_calls"]]
        chunk = dict(base, object="chat.completion.chunk")
        http.events([("", dict(chunk, choices=[{"index": 0, "delta": delta, "finish_reason": None}])),
                     ("", dict(chunk, choices=[{"index": 0, "delta": {}, "finish_reason": why}])),
                     ("", dict(chunk, choices=[], usage=usage))], end="data: [DONE]\n\n")
