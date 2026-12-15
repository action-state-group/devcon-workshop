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
print(f"transcript: {files[-1]}")
# One entry per model call, in order; a call is written as several lines sharing its id, and its text can be on
# any of them, so the usage is taken once and the text from every line. A real user message (not a tool result)
# starts a new turn: goose's bar counts one turn's calls, so the running sum restarts there.
turns, calls_by_id = [[]], {}
for line in open(files[-1]):
    try:
        m = json.loads(line)
    except ValueError:
        continue
    msg = m.get("message") or {}
    if not isinstance(msg, dict) or m.get("isSidechain"):
        continue
    body = msg.get("content")
    # A turn starts only at a person's own message. Claude Code also writes user-typed lines of its own (isMeta,
    # isCompactSummary, isVisibleInTranscriptOnly, ...): any flag named is* that is true says it is not the person's.
    if m.get("type") == "user" and not any(v is True for k, v in m.items() if k.startswith("is")):
        blocks = body if isinstance(body, list) else [{"type": "text", "text": str(body)}]
        if not any(isinstance(b, dict) and b.get("type") == "tool_result" for b in blocks):
            turns.append([])
    elif m.get("type") == "assistant":
        texts = " ".join(c.get("text", "") for c in (body if isinstance(body, list) else []) if isinstance(c, dict) and c.get("type") == "text")
        mid, u = msg.get("id"), msg.get("usage") or {}
        if mid in calls_by_id:
            calls_by_id[mid]["text"] += " " + texts
        elif u:
            c = calls_by_id[mid] = {"prompt": u.get("input_tokens", 0) + u.get("cache_read_input_tokens", 0) + u.get("cache_creation_input_tokens", 0), "text": texts}
            turns[-1].append(c)
n = 0
for t, turn in enumerate(turns):
    if not turn:
        continue
    total = 0
    print(f"--- turn {t}: {len(turn)} model calls")
    for k, c in enumerate(turn, 1):
        total += c["prompt"]
        n += 1
        mark = "  <- " + c["text"].strip()[:70] if "sold" in c["text"].lower() else ""
        print(f"call {k:3d}: prompt {c['prompt']:7d} tokens, running sum {total:9d} = {100 * total / WINDOW:5.1f}% of 1.0M{mark}")
    print(f"turn {t} total: {total} prompt tokens ({100 * total / WINDOW:.1f}% of the window)")
if not n:
    sys.exit("the transcript has no model call with usage yet")
