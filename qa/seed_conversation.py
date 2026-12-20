#!/usr/bin/env python3
"""Writes a made-up conversation whose first turn holds a fact, followed by
about CHARS characters of small talk that is not summarized yet.

usage: seed_conversation.py <dir> [chars]   -> prints the file
Ask "How many apples are in the blue box?": the answer is seventeen.
"""
import datetime
import json
import pathlib
import sys

out = pathlib.Path(sys.argv[1])
chars = int(sys.argv[2]) if len(sys.argv) > 2 else 15000
start = datetime.datetime.now() - datetime.timedelta(hours=1)
messages = []


def add(kind, text):
    at = start + datetime.timedelta(seconds=5 * len(messages))
    messages.append({"id": f"seed{len(messages)}", "kind": kind, "createdAt": at.isoformat(), "text": text})


add("user", "Please remember: there are seventeen apples in the blue box.")
add("assistant", "Got it, seventeen apples in the blue box.")
size = 0
i = 0
while size < chars:
    i += 1
    a = f"Tell me something about walk number {i} along the river in the morning."
    b = f"On walk {i} the river was calm, the path was dry and a few birds sat on the old wooden fence near the mill."
    add("user", a)
    add("assistant", b)
    size += len(a) + len(b)
now = datetime.datetime.now().isoformat()
conversation = {"version": 1, "id": "seed", "title": "Seed", "createdAt": start.isoformat(), "updatedAt": now, "messages": messages}
out.mkdir(parents=True, exist_ok=True)
path = out / "seed.json"
path.write_text(json.dumps(conversation))
print(path)
