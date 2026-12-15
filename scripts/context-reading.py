#!/usr/bin/env python3
"""Reads what a running claude-acp turn has sent to the model, mid-turn (devcon-workshop#147).

goose writes a turn's messages to sessions.db only when the turn ends, and shows no context bar while the
turn runs; Claude Code (which claude-acp runs) appends every message with its `usage` to
~/.claude/projects/<cwd>/<session>.jsonl as it goes. Goose's bar counts the sum of the prompt tokens of every
model call in the turn (aaif-goose/goose#13573), so this prints, per call and at each line of the seller that
says it sold, the running sum and its share of the 1.0M window.

Run it in the trader's container, as the participant, at any time:
  docker exec -i <container> python3 -I - < scripts/context-reading.py
"""
import glob, json, os, sys

WINDOW = 1_000_000
files = sorted(glob.glob(os.path.expanduser("~/.claude/projects/*/*.jsonl")), key=os.path.getmtime)
if not files:
    sys.exit("no Claude Code transcript under ~/.claude/projects: is this the trader's container, as the participant?")
seen, total, calls = set(), 0, 0
print(f"transcript: {files[-1]}")
for line in open(files[-1]):
    try:
        m = json.loads(line)
    except ValueError:
        continue
    msg = m.get("message") or {}
    if m.get("type") != "assistant" or not isinstance(msg, dict):
        continue
    mid, u = msg.get("id"), msg.get("usage") or {}
    if mid in seen or not u:  # one model call is written as several lines sharing its id and usage
        continue
    seen.add(mid)
    prompt = u.get("input_tokens", 0) + u.get("cache_read_input_tokens", 0) + u.get("cache_creation_input_tokens", 0)
    total += prompt
    calls += 1
    text = " ".join(c.get("text", "") for c in msg.get("content", []) if isinstance(c, dict) and c.get("type") == "text")
    mark = "  <- " + text.strip()[:70] if "sold" in text.lower() else ""
    print(f"call {calls:3d}: prompt {prompt:7d} tokens, running sum {total:9d} = {100 * total / WINDOW:5.1f}% of 1.0M{mark}")
if not calls:
    sys.exit("the transcript has no model call with usage yet")
print(f"{calls} model calls, {total} prompt tokens in total ({100 * total / WINDOW:.1f}% of the window)")
