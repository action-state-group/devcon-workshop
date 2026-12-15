"""scripts/context-reading.py sums the prompt tokens of each model call once (a call is written as several
lines sharing one id), marks the lines where the seller says it sold, and refuses an empty transcript.
Run: python3 -I tests/test_context_reading.py"""
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "scripts" / "context-reading.py"


def run(home):
    return subprocess.run([sys.executable, "-I", str(SCRIPT)], env={"HOME": home}, capture_output=True, text=True, timeout=60)


def line(mid, blk, cache):
    usage = {"input_tokens": 5, "cache_read_input_tokens": cache, "cache_creation_input_tokens": 100, "output_tokens": 9}
    return json.dumps({"type": "assistant", "message": {"id": mid, "role": "assistant", "content": [blk], "usage": usage}})


class T(unittest.TestCase):
    def test_sums_once_per_call_per_turn_and_marks_the_sale(self):
        with tempfile.TemporaryDirectory() as h:
            d = pathlib.Path(h, ".claude", "projects", "p")
            d.mkdir(parents=True)
            user = json.dumps({"type": "user", "message": {"content": "go"}})
            result = json.dumps({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t", "content": "ok"}]}})
            rows = [user]
            for i in range(3):
                # the call's text is on a later line than its first (thinking) block, as Claude Code writes it
                rows += [line(f"m{i}", {"type": "thinking", "thinking": "..."}, 1000 * (i + 1)),
                         line(f"m{i}", {"type": "text", "text": "I sold it." if i == 2 else "x"}, 1000 * (i + 1)),
                         line(f"m{i}", {"type": "tool_use", "id": "t"}, 1000 * (i + 1)), result, "not json"]
            rows += [json.dumps({"type": "user", "message": {"content": "next"}}), line("m9", {"type": "text", "text": "ok"}, 230)]
            (d / "s.jsonl").write_text("\n".join(rows))
            r = run(h)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("turn 1 total: 6315 prompt tokens", r.stdout)  # 3 calls, each counted once
            self.assertIn("<- I sold it.", r.stdout)
            self.assertIn("turn 2 total: 335 prompt tokens", r.stdout)  # a new user message restarts the sum

    def test_claude_codes_own_user_lines_inside_a_turn_do_not_restart_the_sum(self):
        with tempfile.TemporaryDirectory() as h:
            d = pathlib.Path(h, ".claude", "projects", "p")
            d.mkdir(parents=True)
            rows = [json.dumps({"type": "user", "message": {"content": "go"}}),
                    line("a", {"type": "text", "text": "x"}, 100),
                    json.dumps({"type": "user", "isMeta": True, "message": {"content": "<system-reminder>..."}}),
                    line("b", {"type": "text", "text": "y"}, 200),
                    json.dumps({"type": "user", "isCompactSummary": True, "isVisibleInTranscriptOnly": True, "message": {"content": "summary"}}),
                    line("c", {"type": "text", "text": "z"}, 300)]
            (d / "s.jsonl").write_text("\n".join(rows))
            r = run(h)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("turn 1 total: 915 prompt tokens", r.stdout)  # 205 + 305 + 405 in one turn
            self.assertNotIn("turn 2", r.stdout)

    def test_no_transcript_or_no_usage_is_an_error(self):
        with tempfile.TemporaryDirectory() as h:
            r = run(h)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("no Claude Code transcript", r.stderr)
            d = pathlib.Path(h, ".claude", "projects", "p")
            d.mkdir(parents=True)
            (d / "s.jsonl").write_text(json.dumps({"type": "user", "message": {"content": "hi"}}))
            r = run(h)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("no model call with usage", r.stderr)


if __name__ == "__main__":
    unittest.main()
