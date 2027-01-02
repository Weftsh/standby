#!/usr/bin/env python3
"""A tiny fake Stripe API for the Standby gateway smoke test.

Implements just the endpoints tools/stripe_convert.py calls, with
Stripe-shaped responses, so the recurring-billing smoke phases can
exercise the REAL conversion path (gateway convert endpoint ->
operator tool -> Stripe calls -> gateway post-back) with no live
charges and no network:

  GET  /v1/checkout/sessions/{id}   the session's customer + email
  GET  /v1/customers/search         find a customer by email
  POST /v1/customers                create a customer
  GET  /v1/subscriptions?customer=  list a customer's subscriptions
  POST /v1/subscriptions            create a subscription
  GET  /__state                     test-only: everything recorded,
                                    including the create count the
                                    idempotency phase asserts on

One customer is seeded at startup — cus_fake_1, buyer@example.com —
the buyer the smoke deposit provisions for. Subscriptions created
here report status "active" and a fixed current_period_end
(1802592000) so smoke assertions are deterministic.

Usage: fake_stripe.py [port]   (default 18222, binds 127.0.0.1)
"""
import json
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PERIOD_END = 1802592000

STATE = {
    "customers": [
        {"id": "cus_fake_1", "object": "customer",
         "email": "buyer@example.com", "metadata": {}},
    ],
    "subscriptions": [],
    "creates": 0,
    "next_customer": 2,
    "next_sub": 1,
}


def find_customer(email):
    for c in STATE["customers"]:
        if c["email"] == email:
            return c
    return None


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):  # keep smoke output clean
        pass

    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _form(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n).decode() if n else ""
        return urllib.parse.parse_qs(raw)

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        path = url.path
        qs = urllib.parse.parse_qs(url.query)
        if path == "/__state":
            self._json(200, STATE)
            return
        if path.startswith("/v1/checkout/sessions/"):
            sid = path.rsplit("/", 1)[-1]
            self._json(200, {
                "id": sid, "object": "checkout.session",
                "customer": "cus_fake_1",
                "customer_details": {"email": "buyer@example.com"},
            })
            return
        if path == "/v1/customers/search":
            query = qs.get("query", [""])[0]
            email = ""
            if "email:'" in query:
                email = query.split("email:'", 1)[1].split("'", 1)[0]
            found = find_customer(email)
            self._json(200, {"object": "list",
                             "data": [found] if found else []})
            return
        if path == "/v1/subscriptions":
            customer = qs.get("customer", [""])[0]
            data = [s for s in STATE["subscriptions"]
                    if s["customer"] == customer]
            self._json(200, {"object": "list", "data": data})
            return
        self._json(404, {"error": {"message": "fake stripe: no such GET %s" % path}})

    def do_POST(self):
        url = urllib.parse.urlparse(self.path)
        form = self._form()
        flat = {k: v[0] for k, v in form.items()}
        if url.path == "/v1/customers":
            cid = "cus_fake_%d" % STATE["next_customer"]
            STATE["next_customer"] += 1
            cust = {"id": cid, "object": "customer",
                    "email": flat.get("email", ""), "metadata": {}}
            STATE["customers"].append(cust)
            self._json(200, cust)
            return
        if url.path == "/v1/subscriptions":
            STATE["creates"] += 1
            sid = "sub_fake_%d" % STATE["next_sub"]
            STATE["next_sub"] += 1
            metadata = {}
            for k, v in flat.items():
                if k.startswith("metadata[") and k.endswith("]"):
                    metadata[k[len("metadata["):-1]] = v
            sub = {
                "id": sid, "object": "subscription",
                "customer": flat.get("customer", ""),
                "status": "active",
                "current_period_start": PERIOD_END - 2592000,
                "current_period_end": PERIOD_END,
                "metadata": metadata,
                "items": {"object": "list", "data": [
                    {"price": {"id": flat.get("items[0][price]", "")}}]},
                "discounts": ([{"coupon": flat["discounts[0][coupon]"]}]
                              if "discounts[0][coupon]" in flat else []),
            }
            STATE["subscriptions"].append(sub)
            self._json(200, sub)
            return
        self._json(404, {"error": {"message": "fake stripe: no such POST %s" % url.path}})


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 18222
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
