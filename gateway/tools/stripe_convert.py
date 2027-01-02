#!/usr/bin/env python3
"""Convert a Standby deposit into a Stripe subscription (operator tool).

The gateway holds NO Stripe API credential by design (BUILDING.md,
"Recurring billing"): its admin endpoint POST
/admin/deposits/{id}/convert marks the deposit conversion-requested
and returns the exact subscription parameters. This tool — run by
the operator, who holds the Stripe secret key — performs the Stripe
calls and posts the resulting subscription back to POST
/admin/deposits/{id}/subscription.

  1. Ask the gateway to convert. If it reports an existing
     subscription, stop: conversion is idempotent and never creates
     a second one.
  2. Resolve the Stripe customer, in order: the customer recorded
     on the deposit (from the checkout session) -> the checkout
     session itself -> a customer search by the deposit's email ->
     create a customer with that email.
  3. Second idempotency guard: if the customer already has a
     subscription tagged metadata[standby_deposit] = this deposit,
     reuse it instead of creating another.
  4. Create the subscription on the tier's price with the one-time
     deposit-credit coupon applied (the $50 deposit counts toward
     month one), tagged with the deposit + queue ids.
  5. Post the subscription id, status and current period end back
     to the gateway, which records them on the deposit.

Env:
  STANDBY_ADMIN_TOKEN        gateway admin token (required)
  STANDBY_STRIPE_SECRET_KEY  Stripe secret key (required) — read
                             from the environment only, never logged
  STANDBY_STRIPE_API_BASE    default https://api.stripe.com; the
                             smoke test points it at the local fake
                             (tools/fake_stripe.py)

Usage: stripe_convert.py --gateway http://127.0.0.1:8795 --deposit evt_...
Prints one JSON line describing the outcome.
"""
import argparse
import json
import os
import sys
import urllib.parse
import urllib.request
import urllib.error


def call(method, url, token, form=None, json_body=None):
    data = None
    headers = {"Authorization": "Bearer " + token}
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    elif json_body is not None:
        data = json.dumps(json_body).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, method=method,
                                 headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.status, json.loads(resp.read().decode() or "{}")
    except urllib.error.HTTPError as e:
        raw = e.read().decode()
        try:
            return e.code, json.loads(raw or "{}")
        except ValueError:
            return e.code, {"raw": raw}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--gateway", required=True,
                   help="gateway base URL, e.g. http://127.0.0.1:8795")
    p.add_argument("--deposit", required=True,
                   help="deposit id: its Stripe event id or queue id")
    args = p.parse_args()

    admin_token = os.environ.get("STANDBY_ADMIN_TOKEN", "")
    stripe_key = os.environ.get("STANDBY_STRIPE_SECRET_KEY", "")
    api_base = os.environ.get("STANDBY_STRIPE_API_BASE",
                              "https://api.stripe.com").rstrip("/")
    if not admin_token or not stripe_key:
        print(json.dumps({"ok": False, "error":
                          "STANDBY_ADMIN_TOKEN and STANDBY_STRIPE_SECRET_KEY must be set"}))
        return 2
    gw = args.gateway.rstrip("/")
    dep = urllib.parse.quote(args.deposit, safe="")

    # 1. gateway: mark requested / learn the parameters (or the
    #    already-existing subscription).
    code, conv = call("POST", "%s/admin/deposits/%s/convert" % (gw, dep),
                      admin_token, json_body={})
    if code != 200:
        print(json.dumps({"ok": False, "step": "convert", "http": code,
                          "response": conv}))
        return 1
    if conv.get("converted"):
        print(json.dumps({"ok": True, "already_converted": True,
                          "subscription": conv.get("subscription"),
                          "status": conv.get("status")}))
        return 0

    # 2. resolve the customer.
    customer = conv.get("customer") or ""
    if not customer and conv.get("session"):
        _, sess = call("GET", "%s/v1/checkout/sessions/%s"
                       % (api_base, conv["session"]), stripe_key)
        customer = sess.get("customer") or ""
    email = conv.get("email") or ""
    if not customer and email:
        q = urllib.parse.urlencode(
            {"query": "email:'%s'" % email})
        _, found = call("GET", "%s/v1/customers/search?%s" % (api_base, q),
                        stripe_key)
        data = found.get("data") or []
        if data:
            customer = data[0].get("id", "")
    if not customer:
        if not email:
            print(json.dumps({"ok": False, "step": "customer",
                              "error": "deposit has no customer and no email"}))
            return 1
        _, cust = call("POST", "%s/v1/customers" % api_base, stripe_key,
                       form={"email": email,
                             "metadata[standby_deposit]": conv["deposit"]})
        customer = cust.get("id", "")
    if not customer:
        print(json.dumps({"ok": False, "step": "customer",
                          "error": "could not resolve a Stripe customer"}))
        return 1

    # 3. reuse a subscription this deposit already created (e.g. a
    #    previous run died between creating and posting back).
    _, subs = call("GET", "%s/v1/subscriptions?%s" % (
        api_base, urllib.parse.urlencode({"customer": customer,
                                          "status": "all"})), stripe_key)
    sub = None
    for cand in subs.get("data") or []:
        if (cand.get("metadata") or {}).get("standby_deposit") == conv["deposit"]:
            sub = cand
            break

    # 4. create it, with the deposit credit on the first invoice.
    if sub is None:
        form = {
            "customer": customer,
            "items[0][price]": conv["price"],
            "metadata[standby_deposit]": conv["deposit"],
            "metadata[standby_queue]": conv["queue"],
        }
        if conv.get("coupon"):
            form["discounts[0][coupon]"] = conv["coupon"]
        code, sub = call("POST", "%s/v1/subscriptions" % api_base,
                         stripe_key, form=form)
        if code not in (200, 201) or not sub.get("id"):
            print(json.dumps({"ok": False, "step": "create", "http": code,
                              "response": sub}))
            return 1

    # 5. post the result back to the gateway.
    code, back = call("POST", "%s/admin/deposits/%s/subscription" % (gw, dep),
                      admin_token,
                      json_body={"subscription": sub["id"],
                                 "status": sub.get("status", ""),
                                 "current_period_end":
                                     sub.get("current_period_end", 0),
                                 "customer": customer})
    if code != 200:
        print(json.dumps({"ok": False, "step": "postback", "http": code,
                          "response": back}))
        return 1
    print(json.dumps({"ok": True, "subscription": sub["id"],
                      "status": sub.get("status"),
                      "current_period_end": sub.get("current_period_end"),
                      "customer": customer}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
