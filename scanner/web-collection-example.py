# A minimal web collection for the scanner apps: the interface in COLLECTIONS.md, with two
# made-up cards. To try the apps against it: python3 web-collection-example.py 8765, then set
# the collection URL to http://127.0.0.1:8765/api/collection (simulator or Mac).
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlparse, parse_qs

CARDS = {
    "Magic Missiles": {"holdings": [{"layer": "Standard", "qty": 1}], "limit": 3,
                       "needs": [{"list": "Feuer-Deck", "kind": "deck", "need": 3}], "price": {"eur": 0.06, "set": "Beta"}},
    "Blink": {"holdings": [{"layer": "Standard", "qty": 4}, {"layer": "Foil", "qty": 1}], "limit": 4, "needs": [], "price": None},
}
added = []

class H(BaseHTTPRequestHandler):
    def reply(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        u = urlparse(self.path)
        if u.path == "/api/collection/layers":
            return self.reply(200, ["Standard", "Foil"])
        if u.path == "/api/collection/status":
            card = parse_qs(u.query).get("card", [""])[0]
            if card not in CARDS:
                return self.reply(404, {"error": "unknown card"})
            return self.reply(200, {"card": card, **CARDS[card]})
        self.reply(404, {"error": "no such path"})

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if urlparse(self.path).path == "/api/collection/add":
            req = json.loads(body)
            added.append(req)
            print("ADD", json.dumps(req), flush=True)
            return self.reply(200, {"added": sum(c["qty"] for c in req["cards"])})
        self.reply(404, {"error": "no such path"})

    def log_message(self, fmt, *args):
        print(self.command, self.path, flush=True)

HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
