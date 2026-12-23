"""Deterministic mock Pi JSONL RPC server."""

import json
import os
import subprocess
import sys
import threading
import time
import uuid


def force_utf8_stdio():
    # Windows pipes default to the ANSI code page; JSONL is UTF-8.
    for stream in (sys.stdin, sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8")


def parse_args(argv):
    opts = {
        "session_dir": None,
        "session": None,
        "fork": None,
        "no_session": False,
        "no_tools": False,
        "no_extensions": False,
        "extensions": [],
        "exclude_tools": None,
        "tools": None,
        "model": "mock-sonnet",
        "provider": "mock-provider",
        "thinking": "high",
        "reply_rules": None,
        "trace_log": None,
        "raw_argv": list(argv),
        "with_subagents_cmd": False,
        "with_subagents_tools": False,
    }
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--session-dir" and i + 1 < len(argv):
            opts["session_dir"] = argv[i + 1]
            i += 2
        elif arg == "--session" and i + 1 < len(argv):
            opts["session"] = argv[i + 1]
            i += 2
        elif arg == "--reply-rules" and i + 1 < len(argv):
            opts["reply_rules"] = argv[i + 1]
            i += 2
        elif arg == "--trace-log" and i + 1 < len(argv):
            opts["trace_log"] = argv[i + 1]
            i += 2
        elif arg == "--fork" and i + 1 < len(argv):
            opts["fork"] = argv[i + 1]
            i += 2
        elif arg == "--no-session":
            opts["no_session"] = True
            i += 1
        elif arg == "--no-tools":
            opts["no_tools"] = True
            i += 1
        elif arg in ("-ne", "--no-extensions"):
            opts["no_extensions"] = True
            i += 1
        elif arg in ("-e", "--extension") and i + 1 < len(argv):
            opts["extensions"].append(argv[i + 1])
            i += 2
        elif arg == "--exclude-tools" and i + 1 < len(argv):
            opts["exclude_tools"] = argv[i + 1]
            i += 2
        elif arg == "--tools" and i + 1 < len(argv):
            opts["tools"] = argv[i + 1]
            i += 2
        elif arg == "--model" and i + 1 < len(argv):
            val = argv[i + 1]
            if "/" in val:
                opts["provider"], opts["model"] = val.split("/", 1)
            else:
                opts["model"] = val
            i += 2
        elif arg == "--thinking" and i + 1 < len(argv):
            opts["thinking"] = argv[i + 1]
            i += 2
        elif arg == "--with-subagents-cmd":
            opts["with_subagents_cmd"] = True
            i += 1
        elif arg == "--with-subagents-tools":
            opts["with_subagents_tools"] = True
            i += 1
        else:
            i += 1
    return opts


class MockPi:
    THINKING_LEVELS = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]
    VALID_THINKING = set(THINKING_LEVELS)
    MODEL_THINKING_LEVELS = {
        "claude-sonnet-4-5": ["off", "minimal", "low", "medium", "high"],
        "gpt-5.2": ["off", "low", "medium", "high", "xhigh"],
    }
    DEFAULT_GATE_TIMEOUT_MS = 10000

    def __init__(self, opts):
        self.lock = threading.Lock()
        self.write_lock = threading.Lock()
        self.gate_cond = threading.Condition()
        self.gate_releases = {}
        self.abort_gen = 0
        self.raw_argv = list(opts.get("raw_argv") or [])
        self.no_session = opts["no_session"]
        self.session_dir = None if self.no_session else (opts["session_dir"] or os.getcwd())
        if self.session_dir:
            os.makedirs(self.session_dir, exist_ok=True)
        self.provider = opts["provider"]
        self.model_id = opts["model"]
        self.thinking = (
            opts["thinking"] if opts["thinking"] in self.VALID_THINKING else "minimal"
        )
        self.is_streaming = False
        self.is_compacting = False
        self.post_compaction_pending = False
        self.abort_event = threading.Event()
        self.queue_steering = []
        self.queue_follow_up = []
        self.entries = []
        self.entry_seq = 0
        self.children = []
        self.ui_waiters = {}
        self.commands = [
            {
                "name": "help",
                "description": "Show available commands",
                "source": "prompt",
                "sourceInfo": {"source": "builtin"},
            }
        ]
        if opts["with_subagents_cmd"]:
            self.commands.append(
                {
                    "name": "subagents",
                    "description": "Manage pi-subagents runs",
                    "source": "extension",
                    "sourceInfo": {
                        "source": "npm:pi-subagents",
                        "path": "/mock/node_modules/pi-subagents/index.ts",
                    },
                }
            )
        self.reply_rules = opts["reply_rules"]
        self.trace_log = opts["trace_log"]
        self.trace_seq = 0
        self.fault_counts = {}
        self.dropped_req_ids = set()

        fork_arg = opts["fork"]
        session_arg = opts["session"]
        if self.no_session:
            self.session_id = str(uuid.uuid4())
            self.session_file = None
        elif fork_arg:
            parent_file = self._resolve_session_ref(fork_arg)
            if not parent_file:
                sys.stderr.write(f"Session not found: {fork_arg}\n")
                sys.stderr.flush()
                sys.exit(1)
            self._load_session_file(parent_file, keep_session_id=False)
            self.session_id = str(uuid.uuid4())
            self.session_file = os.path.join(
                self.session_dir, f"mock_{self.session_id}.jsonl"
            )
            self._write_header(parent_session=parent_file)
            for entry in self.entries:
                self._persist_entry(entry)
        else:
            resolved_session = self._resolve_session_ref(session_arg)
            if resolved_session:
                self.session_file = resolved_session
                self._load_session_file(self.session_file, keep_session_id=True)
            else:
                self.session_id = str(uuid.uuid4())
                self.session_file = os.path.join(
                    self.session_dir, f"mock_{self.session_id}.jsonl"
                )
                self._write_header()
        if opts["with_subagents_tools"] and not self.entries:
            self.entry_seq += 1
            sys_entry = {
                "type": "message",
                "id": f"e{self.entry_seq}",
                "parentId": None,
                "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "message": {
                    "role": "system",
                    "toolsAdded": ["subagent", "subagent_supervisor", "bg_wait"],
                },
            }
            self.entries.append(sys_entry)
            self._persist_entry(sys_entry)
        self._record_trace(
            "spawn",
            pid=os.getpid(),
            cwd=os.getcwd(),
            session_file=self.session_file,
        )

    def _resolve_session_ref(self, session_ref):
        if not session_ref:
            return None
        if os.path.isfile(session_ref):
            return session_ref
        candidates = sorted(
            f for f in os.listdir(self.session_dir) if f.endswith(".jsonl")
        )
        for fname in candidates:
            if session_ref in fname:
                return os.path.join(self.session_dir, fname)
        for fname in candidates:
            full = os.path.join(self.session_dir, fname)
            try:
                with open(full, "r", encoding="utf-8") as f:
                    first = f.readline().strip()
                if first:
                    hdr = json.loads(first)
                    if hdr.get("type") == "session" and hdr.get("id") == session_ref:
                        return full
            except (OSError, json.JSONDecodeError):
                continue
        return None

    def _write_header(self, parent_session=None):
        header = {
            "type": "session",
            "id": self.session_id,
            "pid": os.getpid(),
            "cwd": os.getcwd(),
            "argv": self.raw_argv,
            "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        }
        if parent_session:
            header["parentSession"] = parent_session
        with open(self.session_file, "w", encoding="utf-8") as f:
            f.write(json.dumps(header) + "\n")

    def _load_session_file(self, path, keep_session_id=True):
        if keep_session_id:
            self.session_id = os.path.basename(path).replace(".jsonl", "")
        with open(path, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                obj = json.loads(line)
                if obj.get("type") == "session":
                    if keep_session_id and obj.get("id"):
                        self.session_id = obj["id"]
                else:
                    self.entries.append(obj)
                    self.entry_seq += 1
                    eid = obj.get("id")
                    if isinstance(eid, str) and eid.startswith("e") and eid[1:].isdigit():
                        self.entry_seq = max(self.entry_seq, int(eid[1:]))

    def _persist_entry(self, entry):
        if self.no_session or not self.session_file:
            return
        with open(self.session_file, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry) + "\n")

    def _available_thinking_levels(self):
        return list(self.MODEL_THINKING_LEVELS.get(self.model_id, self.THINKING_LEVELS))

    def _current_leaf_id(self):
        for entry in reversed(self.entries):
            eid = entry.get("id")
            if eid is not None and entry.get("type") != "label":
                return eid
        return None

    def _rotate_session(self, entries):
        old_session_file = self.session_file
        self.session_id = str(uuid.uuid4())
        self.session_file = os.path.join(
            self.session_dir, f"mock_{self.session_id}.jsonl"
        )
        self.entries = list(entries)
        self._write_header(parent_session=old_session_file)
        for entry in self.entries:
            self._persist_entry(entry)

    def _append_entry(self, role, text, persist=True, images=None, usage=None):
        self.entry_seq += 1
        parent_id = self._current_leaf_id()
        eid = f"e{self.entry_seq}"
        content = [{"type": "text", "text": text}]
        if images:
            for img in images:
                content.append(
                    {
                        "type": "image",
                        "data": img["data"],
                        "mimeType": img["mimeType"],
                    }
                )
        message_body = {
            "role": role,
            "content": content,
        }
        if usage is not None:
            message_body["usage"] = usage
        entry = {
            "type": "message",
            "id": eid,
            "parentId": parent_id,
            "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "message": message_body,
        }
        self.entries.append(entry)
        if role == "assistant":
            self.post_compaction_pending = False
        if persist:
            self._persist_entry(entry)
        return entry

    def _build_tree(self):
        with self.lock:
            entries = list(self.entries)
            leaf_id = self._current_leaf_id()
        nodes_by_id = {}
        labels = {}
        for entry in entries:
            eid = entry.get("id")
            if eid is not None:
                nodes_by_id[eid] = {"entry": entry, "children": []}
            if entry.get("type") == "label" and entry.get("targetId"):
                labels[entry["targetId"]] = (entry.get("label"), entry.get("timestamp"))

        roots = []
        for entry in entries:
            eid = entry.get("id")
            if eid is None:
                continue
            node = nodes_by_id[eid]
            if eid in labels:
                label_text, label_ts = labels[eid]
                if label_text is not None:
                    node["label"] = label_text
                    if label_ts is not None:
                        node["labelTimestamp"] = label_ts
            pid = entry.get("parentId")
            if pid and pid in nodes_by_id:
                nodes_by_id[pid]["children"].append(node)
            else:
                roots.append(node)
        return {"tree": roots, "leafId": leaf_id}

    def _session_stats(self):
        with self.lock:
            entries = list(self.entries)
            session_file = self.session_file
            session_id = self.session_id
            post_compaction = self.post_compaction_pending

        user_messages = 0
        assistant_messages = 0
        tool_calls = 0
        tool_results = 0
        total_messages = 0
        input_tokens = 0
        output_tokens = 0
        cache_read = 0
        cache_write = 0
        cost = 0.0
        last_ctx_tokens = None
        context_window = 200000

        for entry in entries:
            etype = entry.get("type")
            if etype == "compaction":
                last_ctx_tokens = None
                continue
            if etype != "message":
                continue
            total_messages += 1
            msg = entry.get("message") or {}
            role = msg.get("role")
            if role == "user":
                user_messages += 1
            elif role == "assistant":
                assistant_messages += 1
                content = msg.get("content")
                if isinstance(content, list):
                    for block in content:
                        if isinstance(block, dict) and block.get("type") == "toolCall":
                            tool_calls += 1
                usage = msg.get("usage")
                if not isinstance(usage, dict):
                    usage = {
                        "input": 10,
                        "output": 5,
                        "cacheRead": 0,
                        "cacheWrite": 0,
                        "cost": {"total": 0.0015},
                    }
                inp = usage.get("input", 0) or 0
                out = usage.get("output", 0) or 0
                cr = usage.get("cacheRead", 0) or 0
                cw = usage.get("cacheWrite", 0) or 0
                input_tokens += inp
                output_tokens += out
                cache_read += cr
                cache_write += cw
                u_cost = usage.get("cost")
                if isinstance(u_cost, dict):
                    cost += float(u_cost.get("total", 0) or 0)
                elif isinstance(u_cost, (int, float)):
                    cost += float(u_cost)
                last_ctx_tokens = inp + out + cr + cw
            elif role == "toolResult":
                tool_results += 1

        if post_compaction or last_ctx_tokens is None:
            ctx_tokens = None
            ctx_percent = None
        else:
            ctx_tokens = last_ctx_tokens
            ctx_percent = round((ctx_tokens / context_window) * 100.0, 4)

        return {
            "sessionFile": session_file,
            "sessionId": session_id,
            "userMessages": user_messages,
            "assistantMessages": assistant_messages,
            "toolCalls": tool_calls,
            "toolResults": tool_results,
            "totalMessages": total_messages,
            "tokens": {
                "input": input_tokens,
                "output": output_tokens,
                "cacheRead": cache_read,
                "cacheWrite": cache_write,
                "total": input_tokens + output_tokens + cache_read + cache_write,
            },
            "cost": round(cost, 6),
            "contextUsage": {
                "tokens": ctx_tokens,
                "contextWindow": context_window,
                "percent": ctx_percent,
            },
        }

    def _validate_images(self, images):
        if images is None:
            return [], None
        if not isinstance(images, list):
            return None, "invalid images: expected list"
        out = []
        for item in images:
            if (
                not isinstance(item, dict)
                or item.get("type") != "image"
                or not isinstance(item.get("data"), str)
                or not isinstance(item.get("mimeType"), str)
                or not item.get("mimeType")
            ):
                return None, "invalid image block"
            out.append(
                {
                    "type": "image",
                    "data": item["data"],
                    "mimeType": item["mimeType"],
                }
            )
        return out, None

    def _parse_message_request(self, req_id, cmd, req):
        msg = req.get("message")
        if not isinstance(msg, str):
            self.respond(req_id, cmd, False, error="missing message")
            return None, None
        images, img_err = self._validate_images(req.get("images"))
        if img_err:
            self.respond(req_id, cmd, False, error=img_err)
            return None, None
        return msg, images

    def emit(self, obj):
        raw = json.dumps(obj) + "\n"
        with self.write_lock:
            sys.stdout.write(raw)
            sys.stdout.flush()

    def emit_raw(self, raw):
        with self.write_lock:
            sys.stdout.write(raw)
            sys.stdout.flush()

    def _record_trace(self, kind, **fields):
        if not self.trace_log:
            return
        with self.write_lock:
            self.trace_seq += 1
            record = {"seq": self.trace_seq, "pid": os.getpid(), "kind": kind}
            for key, value in fields.items():
                if value is not None:
                    record[key] = value
            os.makedirs(os.path.dirname(os.path.abspath(self.trace_log)), exist_ok=True)
            with open(self.trace_log, "a", encoding="utf-8") as f:
                f.write(json.dumps(record) + "\n")

    def _emit_events(self, events):
        if not isinstance(events, list):
            return
        for item in events:
            if not isinstance(item, dict):
                continue
            gate = item.get("gate")
            if isinstance(gate, str) and gate:
                if self._wait_gate(gate, item.get("gate_timeout_ms")) != "released":
                    continue
            delay_ms = item.get("delay_ms")
            if delay_ms:
                time.sleep(delay_ms / 1000.0)
            payload = {
                k: v for k, v in item.items() if k not in ("delay_ms", "gate", "gate_timeout_ms")
            }
            if payload:
                self.emit(payload)

    def _next_command_fault(self, cmd):
        spec = self._load_reply_rules_spec()
        if not isinstance(spec, dict):
            return None
        faults = spec.get("command_faults")
        if not isinstance(faults, dict) or cmd not in faults:
            return None
        entry = faults[cmd]
        if isinstance(entry, dict):
            return entry
        if isinstance(entry, list):
            idx = self.fault_counts.get(cmd, 0)
            self.fault_counts[cmd] = idx + 1
            if idx < len(entry) and isinstance(entry[idx], dict):
                return entry[idx]
        return None

    def _emit_queue_update_if_enabled(self):
        spec = self._load_reply_rules_spec()
        if not (isinstance(spec, dict) and spec.get("emit_queue_update")):
            return
        with self.lock:
            steering = [item["message"] for item in self.queue_steering]
            follow_up = [item["message"] for item in self.queue_follow_up]
        self.emit({"type": "queue_update", "steering": steering, "followUp": follow_up})

    def _emit_agent_settled_if_enabled(self, aborted):
        spec = self._load_reply_rules_spec()
        if isinstance(spec, dict) and spec.get("emit_agent_settled"):
            self.emit({"type": "agent_settled", "aborted": bool(aborted)})

    @staticmethod
    def _extract_message_text(entry):
        content = (entry.get("message") or {}).get("content")
        if isinstance(content, str):
            return content
        if isinstance(content, list):
            parts = [
                block.get("text", "")
                for block in content
                if isinstance(block, dict) and block.get("type") == "text"
            ]
            return "".join(parts)
        return ""

    def _queue_modes(self):
        spec = self._load_reply_rules_spec()
        if isinstance(spec, dict) and spec.get("omit_queue_modes"):
            return None, None
        steering_mode = "one-at-a-time"
        follow_up_mode = "one-at-a-time"
        if isinstance(spec, dict):
            if spec.get("steering_mode") in ("one-at-a-time", "all"):
                steering_mode = spec["steering_mode"]
            if spec.get("follow_up_mode") in ("one-at-a-time", "all"):
                follow_up_mode = spec["follow_up_mode"]
        return steering_mode, follow_up_mode

    def state_data(self):
        model_input = ["text"] if "text-only" in self.model_id else ["text", "image"]
        steering_mode, follow_up_mode = self._queue_modes()
        data = {
            "model": {
                "id": self.model_id,
                "provider": self.provider,
                "input": model_input,
            },
            "thinkingLevel": self.thinking,
            "isStreaming": self.is_streaming,
            "isCompacting": self.is_compacting,
            "sessionId": self.session_id,
            "messageCount": len(self.entries),
            "pendingMessageCount": len(self.queue_steering) + len(self.queue_follow_up),
        }
        if steering_mode is not None:
            data["steeringMode"] = steering_mode
        if follow_up_mode is not None:
            data["followUpMode"] = follow_up_mode
        if self.session_file is not None:
            data["sessionFile"] = self.session_file
        return data

    def respond(self, req_id, cmd, success=True, data=None, error=None):
        if req_id is not None and req_id in self.dropped_req_ids:
            self._record_trace("response_dropped", id=req_id, command=cmd, success=success)
            return
        payload = {
            "id": req_id,
            "type": "response",
            "command": cmd,
            "success": success,
        }
        if success and data is not None:
            payload["data"] = data
        if not success:
            payload["error"] = error or "error"
        self.emit(payload)

    def _load_reply_rules_spec(self):
        if not self.reply_rules:
            return None
        try:
            with open(self.reply_rules, "r", encoding="utf-8") as f:
                return json.load(f)
        except FileNotFoundError:
            return None
        except (OSError, json.JSONDecodeError) as exc:
            sys.stderr.write(
                f"mock_pi: invalid reply_rules {self.reply_rules}: {exc}\n"
            )
            sys.stderr.flush()
            raise

    def _resolve_scripted_rule(self, message):
        spec = self._load_reply_rules_spec()
        if spec:
            for rule in spec.get("rules", []):
                needle = rule.get("contains")
                if needle is None or needle in message:
                    return rule
            if "default" in spec:
                return {"reply": spec["default"]}
        return {"reply": f"echo:{message}"}

    def _build_rule_usage(self, step):
        if isinstance(step.get("usage"), dict):
            return step["usage"]
        if "tokens" in step or "cost" in step:
            return {
                "input": int(step.get("tokens", 0) or 0),
                "output": 0,
                "cacheRead": 0,
                "cacheWrite": 0,
                "cost": {"total": float(step.get("cost", 0.0) or 0.0)},
            }
        return None

    def _signal_abort(self):
        with self.gate_cond:
            self.abort_event.set()
            self.abort_gen += 1
            self.gate_cond.notify_all()

    def _release_gate(self, token):
        if not isinstance(token, str) or not token:
            return
        with self.gate_cond:
            self.gate_releases[token] = self.gate_releases.get(token, 0) + 1
            self.gate_cond.notify_all()

    def _wait_gate(self, token, timeout_ms=None, start_abort_gen=None):
        timeout_sec = (
            float(timeout_ms) / 1000.0
            if isinstance(timeout_ms, (int, float)) and not isinstance(timeout_ms, bool)
            else self.DEFAULT_GATE_TIMEOUT_MS / 1000.0
        )
        if timeout_sec < 0:
            timeout_sec = 0.0
        deadline = time.monotonic() + timeout_sec
        with self.gate_cond:
            if start_abort_gen is None:
                start_abort_gen = self.abort_gen
            while (
                not self.abort_event.is_set()
                and self.abort_gen == start_abort_gen
                and self.gate_releases.get(token, 0) <= 0
            ):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                self.gate_cond.wait(timeout=remaining)
            if self.abort_event.is_set() or self.abort_gen != start_abort_gen:
                return "aborted"
            pending = self.gate_releases.get(token, 0)
            if pending > 0:
                if pending == 1:
                    self.gate_releases.pop(token, None)
                else:
                    self.gate_releases[token] = pending - 1
                return "released"
            return "timeout"

    def _wait_message_gate(self, item, start_abort_gen):
        gate = item.get("gate")
        if not isinstance(gate, str) or not gate:
            return ("ok", None)
        self.emit(
            {
                "type": "message_update",
                "assistantMessageEvent": {"type": "text_delta", "delta": ""},
            }
        )
        gate_status = self._wait_gate(gate, item.get("gate_timeout_ms"), start_abort_gen)
        if gate_status != "released":
            return (gate_status, gate)
        return ("ok", None)

    def _emit_batch(self, objs):
        if not objs:
            return
        raw = "".join(json.dumps(obj) + "\n" for obj in objs)
        with self.write_lock:
            sys.stdout.write(raw)
            sys.stdout.flush()

    def _emit_scripted_step(
        self, step, emit_turn_start=False, start_abort_gen=None, defer_turn_end=False
    ):
        if emit_turn_start:
            self.emit({"type": "turn_start"})
        self._emit_events(step.get("before_events"))
        delay_ms = step.get("delay_ms")
        if delay_ms:
            self.abort_event.wait(delay_ms / 1000.0)
            if self.abort_event.is_set():
                return ("aborted", None)
        tc = step.get("tool_call")
        if isinstance(tc, dict):
            tool_name = tc.get("name", "read")
            tool_path = tc.get("path", "")
            self.emit(
                {
                    "type": "tool_execution_start",
                    "toolName": tool_name,
                    "args": {"path": tool_path},
                }
            )
            tc_delay_ms = tc.get("delay_ms")
            if tc_delay_ms:
                self.abort_event.wait(tc_delay_ms / 1000.0)
                if self.abort_event.is_set():
                    return ("aborted", None)
            tc_gate = tc.get("gate")
            if isinstance(tc_gate, str) and tc_gate:
                tc_timeout = tc.get("gate_timeout_ms")
                if tc_timeout is None:
                    tc_timeout = step.get("gate_timeout_ms")
                gate_status = self._wait_gate(tc_gate, tc_timeout, start_abort_gen)
                if gate_status != "released":
                    return (gate_status, tc_gate)
            self.emit(
                {
                    "type": "tool_execution_end",
                    "toolName": tool_name,
                    "result": {"path": tool_path},
                    "isError": False,
                }
            )
        reply_text = step.get("reply", "")
        step_usage = self._build_rule_usage(step)
        self.emit({"type": "message_start", "message": {"role": "assistant", "content": []}})
        gate_status, gate_token = self._wait_message_gate(step, start_abort_gen)
        if gate_status != "ok":
            return (gate_status, gate_token)
        self.emit(
            {
                "type": "message_update",
                "assistantMessageEvent": {"type": "text_delta", "delta": reply_text},
            }
        )
        with self.lock:
            self._append_entry("assistant", reply_text, usage=step_usage)
        self.emit(
            {
                "type": "message_end",
                "message": {
                    "role": "assistant",
                    "content": [{"type": "text", "text": reply_text}],
                    "usage": {"input": 10, "output": 5},
                },
            }
        )
        if not defer_turn_end:
            self.emit({"type": "turn_end"})
        self._emit_events(step.get("after_events"))
        return ("ok", None)

    def _build_agent_end_payload(self, aborted=False, will_retry=None):
        payload = {"type": "agent_end"}
        if aborted:
            payload["aborted"] = True
        if will_retry is not None:
            payload["willRetry"] = bool(will_retry)
        else:
            spec = self._load_reply_rules_spec()
            if isinstance(spec, dict) and spec.get("emit_agent_settled"):
                payload["willRetry"] = False
        return payload

    def _emit_agent_end(self, aborted=False, will_retry=None):
        self.emit(self._build_agent_end_payload(aborted=aborted, will_retry=will_retry))

    def _finish_aborted(self):
        with self.lock:
            self.is_streaming = False
        self.emit({"type": "aborted"})
        self._emit_agent_end()
        self._emit_agent_settled_if_enabled(True)

    def _finish_gate_timeout(self, token):
        with self.lock:
            self.is_streaming = False
        self.emit({"type": "error", "error": f"gate timeout: {token}"})
        self.emit({"type": "turn_end"})
        self._emit_agent_end()
        self._emit_agent_settled_if_enabled(False)

    def _finish_step_interrupted(self, status, token=None):
        if status == "timeout":
            self._finish_gate_timeout(token)
        else:
            self._finish_aborted()

    def _pop_queue_batch(self, lane):
        steering_mode, follow_up_mode = self._queue_modes()
        mode = (steering_mode or "one-at-a-time") if lane == "steering" else (follow_up_mode or "one-at-a-time")
        q = self.queue_steering if lane == "steering" else self.queue_follow_up
        if not q:
            return []
        if mode == "all":
            items = list(q)
            q.clear()
            return items
        return [q.pop(0)]

    def _run_batch_turn(self, items):
        if len(items) == 1:
            self._run_turn(items[0]["message"], items[0].get("images"))
            return
        replies = []
        with self.lock:
            self.is_streaming = True
            entries = []
            for item in items:
                self._record_trace("turn", message=item["message"])
                entry = self._append_entry("user", item["message"], images=item.get("images"))
                entries.append((item, entry))
        self.emit({"type": "agent_start"})
        self.emit({"type": "turn_start"})
        for item, entry in entries:
            user_content = entry["message"]["content"] if item.get("images") else item["message"]
            self.emit({"type": "message_start", "message": {"role": "user", "content": user_content}})
            self.emit({"type": "message_end", "message": {"role": "user", "content": user_content}})
            rule = self._resolve_scripted_rule(item["message"])
            replies.append(rule.get("reply", f"echo:{item['message']}"))
        reply_text = "batch:" + "|".join(replies)
        self.emit({"type": "message_start", "message": {"role": "assistant", "content": []}})
        self.emit(
            {
                "type": "message_update",
                "assistantMessageEvent": {"type": "text_delta", "delta": reply_text},
            }
        )
        with self.lock:
            self._append_entry("assistant", reply_text)
        self.emit(
            {
                "type": "message_end",
                "message": {
                    "role": "assistant",
                    "content": [{"type": "text", "text": reply_text}],
                    "usage": {"input": 10, "output": 5},
                },
            }
        )
        self._finish_or_drain_queue(prepend_events=[{"type": "turn_end"}])

    def _finish_or_drain_queue(self, prepend_events=None):
        next_batch = []
        with self.lock:
            if self.queue_steering:
                next_batch = self._pop_queue_batch("steering")
            elif self.queue_follow_up:
                next_batch = self._pop_queue_batch("follow_up")
            else:
                self.is_streaming = False
        if next_batch and not self.abort_event.is_set():
            if prepend_events:
                self._emit_batch(prepend_events)
            self._emit_queue_update_if_enabled()
            self._run_batch_turn(next_batch)
        else:
            events = list(prepend_events or [])
            events.append(self._build_agent_end_payload())
            spec = self._load_reply_rules_spec()
            if isinstance(spec, dict) and spec.get("emit_agent_settled"):
                events.append(
                    {"type": "agent_settled", "aborted": bool(self.abort_event.is_set())}
                )
            self._emit_batch(events)

    @staticmethod
    def _strip_system_envelope(message):
        prefix = '<pide-system-updates version="1">\n'
        closing = "\n</pide-system-updates>\n\n"
        if message.startswith(prefix):
            idx = message.find(closing)
            if idx != -1:
                return message[idx + len(closing) :]
        return message

    @staticmethod
    def _strip_plan_snapshot(message):
        if message.startswith("[Plan rev="):
            idx = message.find("\n\n")
            if idx != -1:
                return message[idx + 2 :]
        return message

    def _directive_text(self, message):
        stripped = self._strip_plan_snapshot(self._strip_system_envelope(message))
        if stripped.startswith("Role: "):
            for line in stripped.splitlines():
                if line.startswith("Goal: "):
                    return line[len("Goal: ") :]
        return stripped

    def _await_ui_request(self, req, start_abort_gen=None):
        results = self._await_ui_requests([req], start_abort_gen=start_abort_gen)
        if not results:
            return None
        _, resp, expired = results[0]
        if expired or resp is None:
            return None
        return resp

    def _is_aborted(self, start_abort_gen):
        if self.abort_event.is_set():
            return True
        if start_abort_gen is not None and self.abort_gen != start_abort_gen:
            return True
        return False

    def _await_ui_requests(self, reqs, start_abort_gen=None):
        entries = []
        now = time.monotonic()
        with self.gate_cond:
            if start_abort_gen is None:
                start_abort_gen = self.abort_gen
        with self.lock:
            for raw in reqs:
                req = dict(raw)
                req.setdefault("type", "extension_ui_request")
                ui_id = req["id"]
                wait_ev = threading.Event()
                slot = {"response": None}
                timeout_ms = req.get("timeout")
                deadline = (
                    now + (float(timeout_ms) / 1000.0)
                    if isinstance(timeout_ms, (int, float)) and timeout_ms > 0
                    else None
                )
                self.ui_waiters[ui_id] = (wait_ev, slot)
                entries.append(
                    {
                        "req": req,
                        "id": ui_id,
                        "wait_ev": wait_ev,
                        "slot": slot,
                        "deadline": deadline,
                        "done": False,
                        "expired": False,
                    }
                )
        for item in entries:
            self.emit(item["req"])

        aborted = False
        while True:
            with self.gate_cond:
                if self._is_aborted(start_abort_gen):
                    aborted = True
                    break
            now = time.monotonic()
            all_done = True
            for item in entries:
                if item["done"]:
                    continue
                if item["wait_ev"].is_set():
                    item["done"] = True
                    with self.lock:
                        self.ui_waiters.pop(item["id"], None)
                elif item["deadline"] is not None and now >= item["deadline"]:
                    item["done"] = True
                    item["expired"] = True
                    with self.lock:
                        self.ui_waiters.pop(item["id"], None)
                else:
                    all_done = False
            if all_done:
                break
            with self.gate_cond:
                if self._is_aborted(start_abort_gen):
                    aborted = True
                    break
                self.gate_cond.wait(timeout=0.01)

        with self.lock:
            for item in entries:
                self.ui_waiters.pop(item["id"], None)

        if aborted:
            return []
        return [(item["req"], item["slot"]["response"], item["expired"]) for item in entries]

    def _format_concurrent_ui_summary(self, results):
        parts = []
        for req, resp, expired in results:
            if expired or resp is None:
                parts.append(f"{req['id']}=expired")
            else:
                parts.append(f"{req['id']}={self._format_ui_reply(resp, 'ui')}")
        return "concurrent:" + ",".join(parts)

    @staticmethod
    def _format_ui_reply(resp, prefix="ui"):
        if resp.get("cancelled") is True:
            return f"{prefix}:cancelled"
        if "confirmed" in resp:
            return f"{prefix}:confirmed:{'true' if resp['confirmed'] else 'false'}"
        if "value" in resp:
            return f"{prefix}:value:{resp['value']}"
        return f"{prefix}:unknown"

    def _run_turn(self, message, images=None):
        with self.gate_cond:
            start_abort_gen = self.abort_gen
        self._record_trace("turn", message=message)
        directive = self._directive_text(message)
        turn_usage = None
        with self.lock:
            self.is_streaming = True
            entry = self._append_entry("user", message, images=images)

        user_content = entry["message"]["content"] if images else message
        self.emit({"type": "agent_start"})
        self.emit({"type": "turn_start"})
        self.emit({"type": "message_start", "message": {"role": "user", "content": user_content}})
        self.emit({"type": "message_end", "message": {"role": "user", "content": user_content}})

        if directive.startswith("SPAWN_CHILD:"):
            # Grandchild inherits stdout pipe to verify group-kill-then-wait.
            child = subprocess.Popen(
                [sys.executable, "-c", "import time; time.sleep(30)"],
                stdout=sys.stdout,
                stderr=sys.stderr,
            )
            self.children.append(child)
            self.emit({"type": "message_update", "assistantMessageEvent": {"type": "text_delta", "delta": f"spawned:{child.pid}"}})
            while not self.abort_event.is_set():
                time.sleep(0.02)
            self._finish_aborted()
            return

        if directive.startswith("HANG:"):
            self.emit({"type": "message_update", "assistantMessageEvent": {"type": "text_delta", "delta": "working..."}})
            while not self.abort_event.is_set():
                time.sleep(0.02)
            with self.lock:
                self.is_streaming = False
            return

        if directive.startswith("HOLD:"):
            self.emit({"type": "message_start", "message": {"role": "assistant", "content": []}})
            self.emit(
                {
                    "type": "message_update",
                    "assistantMessageEvent": {"type": "thinking_delta", "delta": "thinking..."},
                }
            )
            self.emit(
                {
                    "type": "message_update",
                    "assistantMessageEvent": {"type": "text_delta", "delta": "holding"},
                }
            )
            while not self.abort_event.is_set():
                time.sleep(0.02)
            self._finish_aborted()
            return

        if directive.startswith("HOLD_ABORTED:"):
            self.emit({"type": "message_start", "message": {"role": "assistant", "content": []}})
            self.emit(
                {
                    "type": "message_update",
                    "assistantMessageEvent": {"type": "text_delta", "delta": "partial"},
                }
            )
            while not self.abort_event.is_set():
                time.sleep(0.02)
            with self.lock:
                self.is_streaming = False
            self.emit(
                {
                    "type": "message_end",
                    "message": {
                        "role": "assistant",
                        "content": [{"type": "text", "text": "partial"}],
                        "stopReason": "aborted",
                    },
                }
            )
            self.emit({"type": "turn_end"})
            self.emit({"type": "agent_end"})
            self._emit_agent_settled_if_enabled(True)
            return

        if directive.startswith("ABORT_END:"):
            with self.lock:
                self.is_streaming = False
            self.emit({"type": "agent_end", "aborted": True})
            self._emit_agent_settled_if_enabled(True)
            return

        if directive.startswith("RPC_ERROR:"):
            err_msg = directive.split(":", 1)[1] or "rpc error"
            with self.lock:
                self.is_streaming = False
            self.emit({"type": "error", "error": err_msg})
            self.emit({"type": "agent_end"})
            self._emit_agent_settled_if_enabled(False)
            return

        if directive.startswith("ERROR:"):
            err_msg = directive.split(":", 1)[1] or "provider error"
            with self.lock:
                self.is_streaming = False
            self.emit(
                {
                    "type": "message_end",
                    "message": {
                        "role": "assistant",
                        "content": [{"type": "text", "text": ""}],
                        "stopReason": "error",
                        "errorMessage": err_msg,
                    },
                }
            )
            self.emit({"type": "turn_end"})
            self.emit({"type": "agent_end"})
            self._emit_agent_settled_if_enabled(False)
            return

        if directive.startswith("NEEDS_INPUT:"):
            method = directive.split(":", 1)[1] or "confirm"
            resp = self._await_ui_request(
                {
                    "type": "extension_ui_request",
                    "id": "ui-1",
                    "method": method,
                    "title": "Confirm action?",
                },
                start_abort_gen=start_abort_gen,
            )
            if resp is None:
                with self.lock:
                    self.is_streaming = False
                return
            reply_text = self._format_ui_reply(resp, "ui")
            self.emit({"type": "message_start", "message": {"role": "assistant", "content": []}})
            self.emit(
                {
                    "type": "message_update",
                    "assistantMessageEvent": {"type": "text_delta", "delta": reply_text},
                }
            )
        elif directive.startswith("UI_NOTIFY:"):
            raw_spec = directive.split(":", 1)[1] or "notify,setStatus"
            items = [item.strip() for item in raw_spec.split(",") if item.strip()]
            names = []
            for idx, method in enumerate(items, start=1):
                req = {
                    "type": "extension_ui_request",
                    "id": f"ui-notify-{idx}",
                    "method": method,
                    "title": f"Notice {method}",
                    "message": f"status:{method}",
                }
                self.emit(req)
                names.append(method)
            reply_text = "notified:" + ",".join(names)
            self.emit({"type": "message_start", "message": {"role": "assistant", "content": []}})
            self.emit(
                {
                    "type": "message_update",
                    "assistantMessageEvent": {"type": "text_delta", "delta": reply_text},
                }
            )
        elif directive.startswith("UI_DIALOG:"):
            kind = directive.split(":", 1)[1] or "confirm"
            if kind == "mixed":
                self.emit(
                    {
                        "type": "extension_ui_request",
                        "id": "ui-notify-1",
                        "method": "notify",
                        "message": "starting step",
                    }
                )
                self.emit(
                    {
                        "type": "extension_ui_request",
                        "id": "ui-notify-2",
                        "method": "setStatus",
                        "message": "running checks",
                    }
                )
                sel_resp = self._await_ui_request(
                    {
                        "type": "extension_ui_request",
                        "id": "ui-dlg-1",
                        "method": "select",
                        "title": "Choose output layout",
                        "options": ["Delete branch and reset", "compact", "verbose"],
                    }
                )
                if sel_resp is None:
                    with self.lock:
                        self.is_streaming = False
                    return
                conf_resp = self._await_ui_request(
                    {
                        "type": "extension_ui_request",
                        "id": "ui-dlg-2",
                        "method": "confirm",
                        "title": "Apply standard code formatting?",
                    }
                )
                if conf_resp is None:
                    with self.lock:
                        self.is_streaming = False
                    return
                reply_text = (
                    "mixed:"
                    + self._format_ui_reply(sel_resp, "select")
                    + ","
                    + self._format_ui_reply(conf_resp, "confirm")
                )
            else:
                if kind == "select":
                    req = {
                        "type": "extension_ui_request",
                        "id": "ui-dlg-1",
                        "method": "select",
                        "title": "Choose output layout",
                        "options": ["Delete branch and reset", "compact", "verbose"],
                    }
                elif kind == "input":
                    req = {
                        "type": "extension_ui_request",
                        "id": "ui-dlg-1",
                        "method": "input",
                        "title": "Helper module name",
                        "default": "helper_utils",
                        "placeholder": "module_name",
                    }
                elif kind == "editor":
                    req = {
                        "type": "extension_ui_request",
                        "id": "ui-dlg-1",
                        "method": "editor",
                        "title": "Draft summary note",
                        "default": "summary draft",
                    }
                else:
                    req = {
                        "type": "extension_ui_request",
                        "id": "ui-dlg-1",
                        "method": "confirm",
                        "title": "Apply standard code formatting?",
                    }
                resp = self._await_ui_request(req)
                if resp is None:
                    with self.lock:
                        self.is_streaming = False
                    return
                reply_text = self._format_ui_reply(resp, kind)
            self.emit({"type": "message_start", "message": {"role": "assistant", "content": []}})
            self.emit(
                {
                    "type": "message_update",
                    "assistantMessageEvent": {"type": "text_delta", "delta": reply_text},
                }
            )
        elif directive.startswith("UI_HIGH_RISK:"):
            kind = directive.split(":", 1)[1] or "git_push"
            if kind == "flag":
                req = {
                    "type": "extension_ui_request",
                    "id": "ui-risk-1",
                    "method": "confirm",
                    "title": "Proceed with operation?",
                    "irreversible": True,
                }
            elif kind == "rm_rf":
                req = {
                    "type": "extension_ui_request",
                    "id": "ui-risk-1",
                    "method": "confirm",
                    "title": "Clean directory with rm -rf build/?",
                }
            else:
                req = {
                    "type": "extension_ui_request",
                    "id": "ui-risk-1",
                    "method": "confirm",
                    "title": "Run git push --force to origin/main?",
                    "message": "This will overwrite remote history.",
                }
            resp = self._await_ui_request(req)
            if resp is None:
                with self.lock:
                    self.is_streaming = False
                return
            reply_text = self._format_ui_reply(resp, "risk")
            self.emit({"type": "message_start", "message": {"role": "assistant", "content": []}})
            self.emit(
                {
                    "type": "message_update",
                    "assistantMessageEvent": {"type": "text_delta", "delta": reply_text},
                }
            )
        elif directive.startswith("BASH:"):
            cmd_str = directive.split(":", 1)[1] or "echo ok"
            self.entry_seq += 1
            parent_id = self._current_leaf_id()
            bash_entry = {
                "type": "message",
                "id": f"e{self.entry_seq}",
                "parentId": parent_id,
                "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "message": {
                    "role": "bashExecution",
                    "command": cmd_str,
                    "output": "ran:" + cmd_str,
                    "exitCode": 0,
                },
            }
            with self.lock:
                self.entries.append(bash_entry)
                self._persist_entry(bash_entry)
            reply_text = "bash done"
        elif directive.startswith("TOOL:"):
            self.entry_seq += 1
            parent_id = self._current_leaf_id()
            tc_entry = {
                "type": "message",
                "id": f"e{self.entry_seq}",
                "parentId": parent_id,
                "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "message": {
                    "role": "assistant",
                    "content": [
                        {"type": "thinking", "thinking": "checking file"},
                        {"type": "toolCall", "id": "tc1", "name": "read", "arguments": {"path": "app.lua"}},
                    ],
                },
            }
            self.entry_seq += 1
            tr_entry = {
                "type": "message",
                "id": f"e{self.entry_seq}",
                "parentId": tc_entry["id"],
                "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "message": {
                    "role": "toolResult",
                    "toolCallId": "tc1",
                    "toolName": "read",
                    "isError": False,
                    "content": [{"type": "text", "text": "file body"}],
                },
            }
            with self.lock:
                self.entries.append(tc_entry)
                self._persist_entry(tc_entry)
                self.entries.append(tr_entry)
                self._persist_entry(tr_entry)
            reply_text = "tool done"
        elif directive.startswith("EDIT:"):
            _, rel, content = directive.split(":", 2)
            self.emit({"type": "tool_execution_start", "toolName": "write", "args": {"path": rel}})
            full = os.path.join(os.getcwd(), rel)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8", newline="\n") as f:
                f.write(content + "\n")
            self.emit(
                {
                    "type": "tool_execution_end",
                    "toolName": "write",
                    "result": {"path": rel},
                    "isError": False,
                }
            )
            reply_text = f"edited {rel}"
        elif directive.startswith("EDIT_RPC:"):
            _, rel, content = directive.split(":", 2)
            tc_id = f"tc-edit-{uuid.uuid4().hex[:8]}"
            self.emit(
                {
                    "type": "tool_execution_start",
                    "toolCallId": tc_id,
                    "toolName": "write",
                    "args": {"path": rel},
                }
            )
            full = os.path.join(os.getcwd(), rel)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8", newline="\n") as f:
                f.write(content + "\n")
            self.emit(
                {
                    "type": "tool_execution_end",
                    "toolCallId": tc_id,
                    "toolName": "write",
                    "result": {
                        "content": [{"type": "text", "text": f"Successfully wrote {rel}"}]
                    },
                    "isError": False,
                }
            )
            reply_text = f"edited {rel}"
        elif directive.startswith("EDIT_FAIL:"):
            _, rel, content = directive.split(":", 2)
            tc_id = f"tc-edit-fail-{uuid.uuid4().hex[:8]}"
            self.emit(
                {
                    "type": "tool_execution_start",
                    "toolCallId": tc_id,
                    "toolName": "write",
                    "args": {"path": rel},
                }
            )
            if content:
                full = os.path.join(os.getcwd(), rel)
                os.makedirs(os.path.dirname(full), exist_ok=True)
                with open(full, "w", encoding="utf-8", newline="\n") as f:
                    f.write(content + "\n")
            self.emit(
                {
                    "type": "tool_execution_end",
                    "toolCallId": tc_id,
                    "toolName": "write",
                    "result": {
                        "content": [{"type": "text", "text": f"Failed to write {rel}"}]
                    },
                    "isError": True,
                }
            )
            reply_text = f"failed edit {rel}"
        elif directive.startswith("SUBAGENT:"):
            task = directive.split(":", 1)[1] or "delegate"
            self.emit(
                {
                    "type": "tool_execution_start",
                    "toolCallId": "tc-sub-1",
                    "toolName": "subagent",
                    "args": {"agent": "worker", "task": task},
                }
            )
            self.entry_seq += 1
            parent_id = self._current_leaf_id()
            tc_entry = {
                "type": "message",
                "id": f"e{self.entry_seq}",
                "parentId": parent_id,
                "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "message": {
                    "role": "assistant",
                    "content": [
                        {
                            "type": "toolCall",
                            "id": "tc-sub-1",
                            "name": "subagent",
                            "arguments": {"agent": "worker", "task": task},
                        }
                    ],
                },
            }
            self.entry_seq += 1
            tr_entry = {
                "type": "message",
                "id": f"e{self.entry_seq}",
                "parentId": tc_entry["id"],
                "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "message": {
                    "role": "toolResult",
                    "toolCallId": "tc-sub-1",
                    "toolName": "subagent",
                    "isError": False,
                    "content": [{"type": "text", "text": f"subagent result:{task}"}],
                },
            }
            with self.lock:
                self.entries.append(tc_entry)
                self._persist_entry(tc_entry)
                self.entries.append(tr_entry)
                self._persist_entry(tr_entry)
            self.emit(
                {
                    "type": "tool_execution_end",
                    "toolCallId": "tc-sub-1",
                    "toolName": "subagent",
                    "result": {"content": [{"type": "text", "text": f"subagent result:{task}"}]},
                    "isError": False,
                }
            )
            reply_text = f"delegated:{task}"
        elif directive.startswith("SPLIT:"):
            part1 = json.dumps(
                {
                    "type": "message_update",
                    "assistantMessageEvent": {"type": "text_delta", "delta": "part-A "},
                }
            )
            part2 = json.dumps(
                {
                    "type": "message_update",
                    "assistantMessageEvent": {"type": "text_delta", "delta": "part-B"},
                }
            )
            half = len(part1) // 2
            self.emit_raw(part1[:half])
            time.sleep(0.01)
            self.emit_raw(part1[half:] + "\n" + part2 + "\n")
            reply_text = "part-A part-B"
        elif (
            message.startswith("Synthesize a Merge summary")
            or message.startswith("Synthesize a Handoff Merge summary")
        ) and not self.reply_rules:
            prefix_lines = [
                ln.strip()
                for ln in message.splitlines()
                if ln.strip().startswith("- Common Prefix:")
            ]
            source_lines = [
                ln.strip()
                for ln in message.splitlines()
                if ln.strip().startswith("- Source:") or ln.strip().startswith("- Source Thread:")
            ]
            conflict_lines = [
                ln.strip()
                for ln in message.splitlines()
                if ln.strip().startswith("- Conflict:")
            ]
            prefix_block = (
                "\n".join(prefix_lines)
                if prefix_lines
                else "- No shared common prefix (handoff; no fabricated shared history prefix)."
            )
            source_block = "\n".join(source_lines) if source_lines else "- Combined source threads"
            conflict_block = (
                "\n".join(conflict_lines)
                if conflict_lines
                else "- No conflicting claims detected automatically."
            )
            reply_text = "\n".join(
                [
                    "## 1. Common Prefix Reference",
                    f"- Synthesized by Pi ({self.provider}/{self.model_id}, thinking={self.thinking}).",
                    prefix_block,
                    "",
                    "## 2. Per-Source Suffix Conclusions & Evidence",
                    source_block,
                    "",
                    "## 3. Conflicts & Unresolved Items",
                    conflict_block,
                    "- Context-only Merge: no source code or git history was merged or moved.",
                ]
            )
            self.emit({"type": "message_start", "message": {"role": "assistant", "content": []}})
            self.emit(
                {
                    "type": "message_update",
                    "assistantMessageEvent": {"type": "text_delta", "delta": reply_text},
                }
            )
        elif directive.startswith("USAGE:"):
            parts = directive.split(":", 2)
            ctx_tokens = int(parts[1]) if len(parts) > 1 and parts[1] else 84000
            cost_total = float(parts[2]) if len(parts) > 2 and parts[2] else 0.37
            turn_usage = {
                "input": ctx_tokens,
                "output": 0,
                "cacheRead": 0,
                "cacheWrite": 0,
                "cost": {"total": cost_total},
            }
            reply_text = f"usage:{ctx_tokens}"
            self.emit({"type": "message_start", "message": {"role": "assistant", "content": []}})
            self.emit(
                {
                    "type": "message_update",
                    "assistantMessageEvent": {"type": "text_delta", "delta": reply_text},
                }
            )
        else:
            rule = self._resolve_scripted_rule(message)
            attempts = rule.get("attempts")
            if isinstance(attempts, list) and len(attempts) > 0:
                for idx, attempt in enumerate(attempts):
                    if self.abort_event.is_set():
                        self._finish_aborted()
                        return
                    if idx > 0:
                        self.emit({"type": "agent_start"})
                        self.emit({"type": "turn_start"})
                    self._emit_events(attempt.get("before_events"))
                    if attempt.get("error"):
                        delay_ms = attempt.get("delay_ms")
                        if delay_ms:
                            self.abort_event.wait(delay_ms / 1000.0)
                            if self.abort_event.is_set():
                                self._finish_aborted()
                                return
                        self.emit(
                            {"type": "message_start", "message": {"role": "assistant", "content": []}}
                        )
                        gate_status, gate_token = self._wait_message_gate(
                            attempt, start_abort_gen
                        )
                        if gate_status != "ok":
                            self._finish_step_interrupted(gate_status, gate_token)
                            return
                        self.emit(
                            {
                                "type": "message_end",
                                "message": {
                                    "role": "assistant",
                                    "content": [{"type": "text", "text": ""}],
                                    "stopReason": "error",
                                    "errorMessage": attempt["error"],
                                },
                            }
                        )
                        self.emit({"type": "turn_end"})
                        self._emit_events(attempt.get("mid_events"))
                        self._emit_agent_end(will_retry=attempt.get("will_retry", False))
                    else:
                        mid_events = attempt.get("mid_events")
                        is_last = idx == len(attempts) - 1
                        has_delayed_mid = isinstance(mid_events, list) and any(
                            isinstance(ev, dict) and ev.get("delay_ms") for ev in mid_events
                        )
                        defer_te = (
                            is_last
                            and not attempt.get("after_events")
                            and not has_delayed_mid
                        )
                        step_status, gate_token = self._emit_scripted_step(
                            attempt,
                            emit_turn_start=False,
                            start_abort_gen=start_abort_gen,
                            defer_turn_end=defer_te,
                        )
                        if step_status != "ok":
                            self._finish_step_interrupted(step_status, gate_token)
                            return
                        if defer_te:
                            with self.lock:
                                self.is_streaming = False
                            events = [{"type": "turn_end"}]
                            if isinstance(mid_events, list):
                                for item in mid_events:
                                    if not isinstance(item, dict):
                                        continue
                                    payload = {k: v for k, v in item.items() if k != "delay_ms"}
                                    if payload:
                                        events.append(payload)
                            events.append(
                                self._build_agent_end_payload(
                                    will_retry=attempt.get("will_retry", False)
                                )
                            )
                            spec = self._load_reply_rules_spec()
                            if isinstance(spec, dict) and spec.get("emit_agent_settled"):
                                events.append(
                                    {
                                        "type": "agent_settled",
                                        "aborted": bool(self.abort_event.is_set()),
                                    }
                                )
                            self._emit_batch(events)
                            return
                        self._emit_events(mid_events)
                        self._emit_agent_end(will_retry=attempt.get("will_retry", False))
                    self._emit_events(attempt.get("after_events"))
                with self.lock:
                    self.is_streaming = False
                self._emit_agent_settled_if_enabled(self.abort_event.is_set())
                return

            concurrent_reqs = rule.get("concurrent_ui_requests")
            if isinstance(concurrent_reqs, list) and len(concurrent_reqs) > 0:
                results = self._await_ui_requests(concurrent_reqs)
                if not results:
                    self._finish_aborted()
                    return
                reply_text = self._format_concurrent_ui_summary(results)
                self.emit(
                    {"type": "message_start", "message": {"role": "assistant", "content": []}}
                )
                self.emit(
                    {
                        "type": "message_update",
                        "assistantMessageEvent": {"type": "text_delta", "delta": reply_text},
                    }
                )
            else:
                steps = rule.get("turns")
                if isinstance(steps, list) and len(steps) > 0:
                    for idx, step in enumerate(steps):
                        if self.abort_event.is_set():
                            self._finish_aborted()
                            return
                        is_last = idx == len(steps) - 1
                        defer_te = is_last and not step.get("after_events")
                        step_status, gate_token = self._emit_scripted_step(
                            step,
                            emit_turn_start=(idx > 0),
                            start_abort_gen=start_abort_gen,
                            defer_turn_end=defer_te,
                        )
                        if step_status != "ok":
                            self._finish_step_interrupted(step_status, gate_token)
                            return
                        if defer_te:
                            self._finish_or_drain_queue(prepend_events=[{"type": "turn_end"}])
                            return
                        next_steers = []
                        with self.lock:
                            if self.queue_steering:
                                next_steers = self._pop_queue_batch("steering")
                        if next_steers and not self.abort_event.is_set():
                            self._emit_queue_update_if_enabled()
                            self._run_batch_turn(next_steers)
                            return
                    self._finish_or_drain_queue()
                    return

                defer_te = not rule.get("after_events")
                step_status, gate_token = self._emit_scripted_step(
                    rule,
                    emit_turn_start=False,
                    start_abort_gen=start_abort_gen,
                    defer_turn_end=defer_te,
                )
                if step_status != "ok":
                    self._finish_step_interrupted(step_status, gate_token)
                    return
                self._finish_or_drain_queue(
                    prepend_events=[{"type": "turn_end"}] if defer_te else None
                )
                self._emit_events(rule.get("after_settled_events"))
                return

        with self.lock:
            self._append_entry("assistant", reply_text, usage=turn_usage)
        # Matches real Pi: message_end carries message/usage without entryId.
        self.emit(
            {
                "type": "message_end",
                "message": {
                    "role": "assistant",
                    "content": [{"type": "text", "text": reply_text}],
                    "usage": {"input": 10, "output": 5},
                },
            }
        )
        self._finish_or_drain_queue(prepend_events=[{"type": "turn_end"}])

    def handle(self, req):
        req_id = req.get("id")
        cmd = req.get("type")
        if cmd == "notify" and req.get("event") == "mock_release_gate":
            self._release_gate(req.get("gate"))
            return
        fault = self._next_command_fault(cmd)
        fault_action = fault.get("action", "accept") if fault else "accept"
        self._record_trace(
            "command",
            id=req_id,
            type=cmd,
            message=req.get("message"),
            value=req.get("value") if cmd == "extension_ui_response" else None,
            confirmed=req.get("confirmed") if cmd == "extension_ui_response" else None,
            cancelled=req.get("cancelled") if cmd == "extension_ui_response" else None,
            fault=fault_action if fault else None,
        )
        if fault:
            consume_lane = fault.get("consume_head_lane")
            if consume_lane in ("steering", "follow_up"):
                popped = None
                with self.lock:
                    q = self.queue_steering if consume_lane == "steering" else self.queue_follow_up
                    if q:
                        popped = q.pop(0)
                if popped is not None:
                    self._record_trace("turn", message=popped["message"])
                    with self.lock:
                        entry = self._append_entry(
                            "user", popped["message"], images=popped.get("images")
                        )
                    self._emit_queue_update_if_enabled()
                    user_content = (
                        entry["message"]["content"]
                        if popped.get("images")
                        else popped["message"]
                    )
                    self.emit(
                        {"type": "message_start", "message": {"role": "user", "content": user_content}}
                    )
                    self.emit(
                        {"type": "message_end", "message": {"role": "user", "content": user_content}}
                    )
            self._emit_events(fault.get("before_events"))
            delay_ms = fault.get("delay_ms")
            if delay_ms:
                time.sleep(delay_ms / 1000.0)
            if fault_action == "reject":
                self.respond(
                    req_id,
                    cmd,
                    False,
                    error=fault.get("error", f"{cmd} rejected"),
                )
                self._emit_events(fault.get("after_events"))
                return
            if fault_action == "drop_response" and req_id is not None:
                self.dropped_req_ids.add(req_id)

        try:
            self._dispatch_command(req_id, cmd, req, fault=fault)
        finally:
            if req_id is not None:
                self.dropped_req_ids.discard(req_id)
            if fault:
                self._emit_events(fault.get("after_events"))

    def _dispatch_command(self, req_id, cmd, req, fault=None):
        if cmd == "get_state":
            self.respond(req_id, cmd, True, self.state_data())
        elif cmd == "get_entries":
            since = req.get("since")
            with self.lock:
                entries = list(self.entries)
            if since:
                idx = None
                for i, e in enumerate(entries):
                    if e.get("id") == since:
                        idx = i
                        break
                if idx is None:
                    self.respond(req_id, cmd, False, error=f"Entry not found: {since}")
                    return
                entries = entries[idx + 1 :]
            leaf = self._current_leaf_id()
            self.respond(req_id, cmd, True, {"entries": entries, "leafId": leaf})
        elif cmd == "prompt":
            msg, images = self._parse_message_request(req_id, cmd, req)
            if msg is None:
                return
            rule = self._resolve_scripted_rule(msg)
            spec = self._load_reply_rules_spec()
            emit_settled = bool(isinstance(spec, dict) and spec.get("emit_agent_settled"))
            prompt_dialogs = rule.get("prompt_dialogs")
            if isinstance(prompt_dialogs, list) and len(prompt_dialogs) > 0:
                self.abort_event.clear()

                def _run_prompt_dialogs():
                    results = self._await_ui_requests(prompt_dialogs)
                    if self.abort_event.is_set():
                        return
                    reject_err = rule.get("reject_after_dialogs")
                    if reject_err:
                        self.respond(req_id, cmd, False, error=reject_err)
                        return
                    disp = rule.get("disposition", "started")
                    self.respond(req_id, cmd, True, {"disposition": disp})
                    if disp == "handled":
                        return
                    summary = self._format_concurrent_ui_summary(results)
                    with self.lock:
                        self.is_streaming = True
                        self._append_entry("user", msg, images=images)
                    self.emit({"type": "agent_start"})
                    self.emit({"type": "turn_start"})
                    self.emit({"type": "message_start", "message": {"role": "user", "content": msg}})
                    self.emit({"type": "message_end", "message": {"role": "user", "content": msg}})
                    self.emit(
                        {"type": "message_start", "message": {"role": "assistant", "content": []}}
                    )
                    self.emit(
                        {
                            "type": "message_update",
                            "assistantMessageEvent": {"type": "text_delta", "delta": summary},
                        }
                    )
                    with self.lock:
                        self._append_entry("assistant", summary)
                    self.emit(
                        {
                            "type": "message_end",
                            "message": {
                                "role": "assistant",
                                "content": [{"type": "text", "text": summary}],
                                "usage": {"input": 10, "output": 5},
                            },
                        }
                    )
                    self.emit({"type": "turn_end"})
                    self._finish_or_drain_queue()

                threading.Thread(target=_run_prompt_dialogs, daemon=True).start()
                return
            if rule.get("disposition") == "handled":
                self.respond(req_id, cmd, True, {"disposition": "handled"})
                return
            if rule.get("disposition") == "queued":
                self.respond(req_id, cmd, True, {"disposition": "queued"})
                if rule.get("run_turn"):
                    self.abort_event.clear()
                    t = threading.Thread(target=self._run_turn, args=(msg, images), daemon=True)
                    t.start()
                return
            self.abort_event.clear()
            if emit_settled or rule.get("disposition"):
                self.respond(
                    req_id, cmd, True, {"disposition": rule.get("disposition", "started")}
                )
            else:
                self.respond(req_id, cmd, True)
            t = threading.Thread(target=self._run_turn, args=(msg, images), daemon=True)
            t.start()
        elif cmd == "steer":
            msg, images = self._parse_message_request(req_id, cmd, req)
            if msg is None:
                return
            spec = self._load_reply_rules_spec()
            if spec and spec.get("fail_steer"):
                self.respond(
                    req_id,
                    cmd,
                    False,
                    error=spec.get("fail_steer_error", "steer rejected"),
                )
                return
            rule = self._resolve_scripted_rule(msg)
            if rule.get("disposition") == "handled":
                self.respond(req_id, cmd, True, {"disposition": "handled"})
                return
            if not (spec and spec.get("ignore_steer")):
                with self.lock:
                    self.queue_steering.append({"message": msg, "images": images})
                self._emit_queue_update_if_enabled()
            self.respond(req_id, cmd, True)
        elif cmd == "follow_up":
            msg, images = self._parse_message_request(req_id, cmd, req)
            if msg is None:
                return
            rule = self._resolve_scripted_rule(msg)
            if rule.get("disposition") == "handled":
                self.respond(req_id, cmd, True, {"disposition": "handled"})
                return
            with self.lock:
                self.queue_follow_up.append({"message": msg, "images": images})
            self._emit_queue_update_if_enabled()
            self.respond(req_id, cmd, True)
        elif cmd == "abort":
            self._signal_abort()
            with self.lock:
                self.is_streaming = False
            self.respond(req_id, cmd, True)
        elif cmd == "clear_queue":
            with self.lock:
                st = [item["message"] for item in self.queue_steering]
                fu = [item["message"] for item in self.queue_follow_up]
                self.queue_steering.clear()
                self.queue_follow_up.clear()
            self._emit_queue_update_if_enabled()
            if isinstance(fault, dict) and isinstance(fault.get("rewrite_removed"), dict):
                rw = fault["rewrite_removed"]
                st = list(rw.get("steering", st))
                fu = list(rw.get("followUp", fu))
            self.respond(req_id, cmd, True, {"steering": st, "followUp": fu})
        elif cmd == "compact":
            # Matches real Pi: compact aborts active run and does NOT drain queues.
            self._signal_abort()
            with self.lock:
                self.is_streaming = False
                self.is_compacting = True
            self.emit({"type": "compaction_start"})
            with self.lock:
                self.is_compacting = False
                self.post_compaction_pending = True
            self.emit({"type": "compaction_end"})
            self.respond(req_id, cmd, True, {"summary": "compacted"})
        elif cmd == "fork":
            entry_id = req.get("entryId")
            with self.lock:
                if self.no_session or not self.session_file or not self.entries:
                    self.respond(
                        req_id,
                        cmd,
                        False,
                        error="This session has not been saved yet. Send a message first.",
                    )
                    return
                by_id = {e.get("id"): e for e in self.entries if e.get("id") is not None}
                target = by_id.get(entry_id)
                if (
                    not target
                    or target.get("type") != "message"
                    or (target.get("message") or {}).get("role") != "user"
                ):
                    self.respond(
                        req_id,
                        cmd,
                        False,
                        error=f"Fork target must be a user message entry: {entry_id}",
                    )
                    return
                prefix = []
                cur = target.get("parentId")
                seen = set()
                while cur and cur in by_id and cur not in seen:
                    seen.add(cur)
                    node = by_id[cur]
                    prefix.append(node)
                    cur = node.get("parentId")
                prefix.reverse()
                text = self._extract_message_text(target)
                self._rotate_session(prefix)
            self.respond(req_id, cmd, True, {"text": text, "cancelled": False})
        elif cmd == "clone":
            with self.lock:
                if self.no_session or not self.session_file or not self.entries:
                    self.respond(
                        req_id,
                        cmd,
                        False,
                        error="This session has not been saved yet. Send a message first.",
                    )
                    return
                self._rotate_session(self.entries)
            self.respond(req_id, cmd, True, {"cancelled": False})
        elif cmd == "get_tree":
            self.respond(req_id, cmd, True, self._build_tree())
        elif cmd == "get_session_stats":
            self.respond(req_id, cmd, True, self._session_stats())
        elif cmd == "get_available_thinking_levels":
            self.respond(req_id, cmd, True, {"levels": self._available_thinking_levels()})
        elif cmd == "get_commands":
            self.respond(req_id, cmd, True, {"commands": list(self.commands)})
        elif cmd == "extension_ui_response":
            with self.lock:
                ui_id = req.get("id")
                waiter = self.ui_waiters.get(ui_id)
                if waiter:
                    wait_ev, slot = waiter
                    slot["response"] = req
                    wait_ev.set()
            # One-way frame: Pi does not emit an RPC type="response".
            return
        elif cmd == "set_model":
            provider = req.get("provider")
            model_id = req.get("modelId")
            if not provider or not model_id:
                self.respond(req_id, cmd, False, error="Model not found")
                return
            with self.lock:
                self.provider = provider
                self.model_id = model_id
                allowed = self._available_thinking_levels()
                if self.thinking not in allowed:
                    self.thinking = allowed[-1] if allowed else "off"
            self.respond(req_id, cmd, True)
        elif cmd == "set_thinking_level":
            level = req.get("level")
            # Matches real Pi: silently clamps illegal thinking values to "minimal".
            with self.lock:
                allowed = self._available_thinking_levels()
                if level in allowed:
                    self.thinking = level
                else:
                    self.thinking = (
                        "minimal" if "minimal" in allowed else (allowed[0] if allowed else "off")
                    )
            self.respond(req_id, cmd, True)
        else:
            self.respond(req_id, cmd, False, error=f"Unknown command: {cmd}")

    def run(self):
        for raw in sys.stdin:
            raw = raw.strip()
            if not raw:
                continue
            try:
                req = json.loads(raw)
            except json.JSONDecodeError:
                continue
            self.handle(req)
        self._signal_abort()


if __name__ == "__main__":
    force_utf8_stdio()
    MockPi(parse_args(sys.argv[1:])).run()
