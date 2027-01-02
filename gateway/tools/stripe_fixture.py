#!/usr/bin/env python3
"""Stripe webhook testing double for the Standby gateway smoke test.

Builds a checkout.session.completed event in the shape Stripe delivers
(session under data.object, product inside line_items price), signs it
exactly the way Stripe does — HMAC-SHA256 over "<t>.<raw body>" with
the webhook secret, header "t=<t>,v1=<hex>" — and POSTs it to the
gateway's /webhooks/stripe.

Variants for the negative cases:
  --tamper-body   change amount_total AFTER signing (signature breaks)
  --tamper-sig    flip one hex digit of the signature
  --age N         sign with timestamp N seconds in the past (staleness)
  --product ID    put a different product in the line item
  --type TYPE     send a different event type
  --no-ref        omit client_reference_id (buyer without an angle tag)
  --no-custom-fields  omit the checkout answers

With --type charge.refunded the data object is a CHARGE instead of a
checkout session: --charge-id sets its id and --payment-intent the
payment intent it refunds (the field the gateway matches deposits by).
Checkout sessions carry --payment-intent too (default pi_smoke_1) and
--customer (default cus_smoke_1) — the customer conversion bills.

Subscription lifecycle types (recurring billing):
  invoice.paid / invoice.payment_failed — the data object is an
    INVOICE carrying --subscription, --customer and --period-end.
  customer.subscription.updated / .deleted — the data object is the
    SUBSCRIPTION itself: --subscription is its id, --sub-status its
    status, --period-end its current_period_end.

Prints "HTTP <status>" followed by the response body. Local fixtures
only — this tool never talks to Stripe.
"""
import argparse
import hashlib
import hmac
import json
import sys
import time
import urllib.request
import urllib.error


def build_event(args):
    if args.type in ("invoice.paid", "invoice.payment_failed"):
        invoice = {
            "id": args.invoice_id,
            "object": "invoice",
            "customer": args.customer,
            "subscription": args.subscription,
            "period_start": args.period_end - 2592000,
            "period_end": args.period_end,
            "status": "paid" if args.type == "invoice.paid" else "open",
            "amount_paid": 20000 if args.type == "invoice.paid" else 0,
            "currency": args.currency,
        }
        return {
            "id": args.event_id,
            "object": "event",
            "api_version": "2024-06-20",
            "created": int(time.time()),
            "type": args.type,
            "livemode": False,
            "data": {"object": invoice},
        }
    if args.type in ("customer.subscription.updated",
                     "customer.subscription.deleted"):
        subscription = {
            "id": args.subscription,
            "object": "subscription",
            "customer": args.customer,
            "status": args.sub_status,
            "current_period_start": args.period_end - 2592000,
            "current_period_end": args.period_end,
            "currency": args.currency,
        }
        return {
            "id": args.event_id,
            "object": "event",
            "api_version": "2024-06-20",
            "created": int(time.time()),
            "type": args.type,
            "livemode": False,
            "data": {"object": subscription},
        }
    if args.type == "charge.refunded":
        charge = {
            "id": args.charge_id,
            "object": "charge",
            "amount": args.amount,
            "amount_refunded": args.amount,
            "currency": args.currency,
            "payment_intent": args.payment_intent,
            "refunded": True,
            "status": "succeeded",
        }
        return {
            "id": args.event_id,
            "object": "event",
            "api_version": "2024-06-20",
            "created": int(time.time()),
            "type": args.type,
            "livemode": False,
            "data": {"object": charge},
        }
    session = {
        "id": args.session_id,
        "object": "checkout.session",
        "amount_total": args.amount,
        "currency": args.currency,
        "customer": args.customer,
        "customer_details": {"email": args.email, "name": "Smoke Buyer"},
        "payment_status": "paid",
        "payment_intent": args.payment_intent,
        "status": "complete",
        "mode": "payment",
        "metadata": {},
        "line_items": {
            "object": "list",
            "data": [
                {
                    "id": "li_1",
                    "amount_total": args.amount,
                    "currency": args.currency,
                    "price": {
                        "id": "price_1",
                        "product": args.product,
                        "unit_amount": args.amount,
                        "currency": args.currency,
                    },
                }
            ],
        },
    }
    if args.ref is not None:
        session["client_reference_id"] = args.ref
    if not args.no_custom_fields:
        session["custom_fields"] = [
            {
                "key": "queues",
                "label": {"type": "custom", "custom": "How many queues?"},
                "type": "dropdown",
                "dropdown": {"value": "1"},
            },
            {
                "key": "model",
                "label": {"type": "custom", "custom": "Primary model you need"},
                "type": "text",
                "text": {"value": "deepseek"},
            },
        ]
    return {
        "id": args.event_id,
        "object": "event",
        "api_version": "2024-06-20",
        "created": int(time.time()),
        "type": args.type,
        "livemode": False,
        "data": {"object": session},
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--url", required=True, help="webhook endpoint URL")
    p.add_argument("--secret", required=True, help="webhook signing secret")
    p.add_argument("--event-id", default="evt_smoke_1")
    p.add_argument("--session-id", default="cs_test_smoke_1")
    p.add_argument("--charge-id", default="ch_smoke_1")
    p.add_argument("--payment-intent", default="pi_smoke_1")
    p.add_argument("--customer", default="cus_smoke_1")
    p.add_argument("--subscription", default="sub_smoke_1")
    p.add_argument("--invoice-id", default="in_smoke_1")
    p.add_argument("--period-end", type=int, default=1802592000)
    p.add_argument("--sub-status", default="active")
    p.add_argument("--type", default="checkout.session.completed")
    p.add_argument("--product", default="prod_Vv1006Q5ezbk8u")
    p.add_argument("--email", default="buyer@example.com")
    p.add_argument("--ref", default="angle-a")
    p.add_argument("--no-ref", action="store_true")
    p.add_argument("--amount", type=int, default=5000)
    p.add_argument("--currency", default="usd")
    p.add_argument("--age", type=int, default=0,
                   help="sign with a timestamp this many seconds old")
    p.add_argument("--tamper-body", action="store_true")
    p.add_argument("--tamper-sig", action="store_true")
    p.add_argument("--no-custom-fields", action="store_true")
    args = p.parse_args()
    if args.no_ref:
        args.ref = None

    body = json.dumps(build_event(args), separators=(",", ":")).encode()
    t = int(time.time()) - args.age
    sig = hmac.new(args.secret.encode(), b"%d." % t + body,
                   hashlib.sha256).hexdigest()
    if args.tamper_sig:
        sig = ("0" if sig[0] != "0" else "1") + sig[1:]
    send_body = body
    if args.tamper_body:
        # mutate after signing: the signature no longer covers the body
        send_body = body.replace(b'"amount_total":5000',
                                 b'"amount_total":6000', 1)
        if send_body == body:
            print("fixture error: tamper target not found in body",
                  file=sys.stderr)
            return 2
    req = urllib.request.Request(
        args.url,
        data=send_body,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "Stripe-Signature": "t=%d,v1=%s" % (t, sig),
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            print("HTTP %d" % resp.status)
            print(resp.read().decode())
    except urllib.error.HTTPError as e:
        print("HTTP %d" % e.code)
        print(e.read().decode())
    return 0


if __name__ == "__main__":
    sys.exit(main())
