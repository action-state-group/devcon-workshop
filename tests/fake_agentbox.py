"""fake_agentbox.py PORT LOG [verified]: a stand-in for the Agent Box gateway and the NANDA Index resolve call,
for tests/test_nanda.sh. It answers as the real gateway did for a key that REJOINED a mailbox
someone already verified: GET /mailboxes/<id> says mailbox.verified true, but this key is off duty
until it is verified itself. With "verified", the key is already verified and on duty (a volume an
older image set up). Every request is appended to LOG."""
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

state = {"key_verified": False, "on_duty": False}
if sys.argv[3:4] == ["verified"]:
    state.update(key_verified=True, on_duty=True)
# "lenient": duty is granted even to an unverified key (a gateway that answers "already yours").
lenient = sys.argv[3:] == ["lenient"]
# "inbox500": the inbox answers HTTP 500 (a transient gateway failure).
inbox500 = sys.argv[3:] == ["verified", "inbox500"]


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def record(self, body=None):
        with open(sys.argv[2], "a") as f:
            f.write(f"{self.command} {self.path} {json.dumps(body) if body else ''}\n")

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def do_GET(self):
        self.record()
        if self.path.startswith("/api/v1/resolve"):
            ok = state["key_verified"]
            return self.reply(200 if ok else 404, {"entry": {"extensions": {"org.projectnanda": {"status": "active"}}}} if ok else {"error": "not_found"})
        if self.path == "/api/agent/mailboxes/m1":
            return self.reply(200, {"mailbox": {"id": "m1", "verified": True}, "discovery": {"orgId": "o1", "status": "indexed"}})
        if self.path.startswith("/api/v1/inbox"):
            if inbox500:
                return self.reply(500, {"error": "boom"})
            # Seven messages of history from an earlier run, paged like the gateway: after=<seq>&limit=<n>.
            q = dict(kv.split("=") for kv in self.path.split("?", 1)[1].split("&"))
            after, limit = int(q.get("after", 0)), int(q.get("limit", 10))
            return self.reply(200, {"messages": [{"seq": n, "kind": "general"} for n in range(1, 8) if n > after][:limit]})
        if self.path == "/api/v1/me":
            return self.reply(200, {"onDuty": state["on_duty"]})
        self.reply(404, {"error": "no route"})

    def do_POST(self):
        if int(self.headers.get("Content-Length") or 0) > 65536:  # the real gateway's limit
            self.body()
            return self.reply(413, {"error": {"code": "too_large", "message": "Invalid request"}})
        b = self.body()
        self.record(b)
        if self.path == "/api/agent/mailboxes":
            return self.reply(201, {"mailbox": {"id": "m1", "emailAddress": "m1@agentboxnanda.org", "verified": True},
                                    "token": "test-token", "existing": True, "verified": False, "codeSentTo": "p@example.com"})
        if self.path == "/api/agent/mailboxes/m1/verify":
            state["key_verified"] = b.get("code") == "123456"
            return self.reply(200 if state["key_verified"] else 400, {"verified": state["key_verified"]})
        if self.path == "/api/agent/mailboxes/m1/duty":
            if not state["key_verified"] and not lenient:
                return self.reply(409, {"error": {"code": "not_verified"}})
            state["on_duty"] = True
            return self.reply(200, {"onDuty": True})
        if self.path == "/api/agent/mailboxes/m1/nanda":
            return self.reply(200, {})
        self.reply(404, {"error": "no route"})


HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
