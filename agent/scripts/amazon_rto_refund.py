"""Prepare Amazon Seller Central refund forms for RTO orders (amounts, Rs 100 courier-charge gate, buyer note, our remark). NEVER submits.

Built 2026-11-30 (407-6963171-2769115, 403-2891662-8971540, 404-8855179-4184321). Usable by Sir's chat or the Samvaad agent.

    python agent/scripts/amazon_rto_refund.py plan 407-6963171-2769115 403-2891662-8971540        # numbers only, no refund tab (still opens the browser to read the order pages)
    python agent/scripts/amazon_rto_refund.py fill 407-6963171-2769115 ... [--reason RefusedDelivery] [--no-charge ORDER ...] [--charge ORDER ...]
    python agent/scripts/amazon_rto_refund.py fill ORDER --reason RefusedDelivery

`fill` opens one refund tab per order in the visible Playwright profile, waits for Sir to type the Amazon password (the refund page re-asks it every ~5 min; the
script never types it), then fills Principal / PrincipalTax / PaymentMethodFee(+Tax) and both notes. The final "Submit refund" is pressed by Sir, one order at a time.

Rules (Sir 2026-10-28 / 10-30, courier_gate in amazon_inbox_reply.py):
  * Rs 100 courier charge comes off the item price (product excluding tax); tax and any payment-method fee are refunded in full.
  * Charge only when the FIRST out-for-delivery (Nimbus tracking firstAttemptAt, else the shipment record's ofd_at) is on or before Amazon's deliver-by date.
    No OFD on record, or OFD after the date = no charge. --charge / --no-charge override after Sir has looked at the Nimbus panel.
  * Only RTO-delivered orders are refunded; the script skips orders that are not RTO delivered or already show a refund ("Applied").
Form facts (verified 2026-11-30): refund page /gp/orders-v2/refund?orderID=<id>; visible fields input[type=text][id^=textInput-][id$=-Principal|-PrincipalTax|
-PaymentMethodFee|-PaymentMethodFeeTax] (the same ids also exist as hidden inputs, so always filter type=text); #refund-memo-to-buyer and #refund-seller-memo cap at 255
characters; reason dropdown #return-request-reason-dropdown (default CustomerReturn; RefusedDelivery fits a refused parcel). The "Refund full amount" checkbox is only
used to read the full values (tick, read, untick).
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
IST = timezone(timedelta(hours=5, minutes=30))
SC = "https://sellercentral.amazon.in"
RTO_STATES = ("rto_delivered", "rto_in_transit", "rto_out_for_delivery", "rto_lost")


def ist(s: str | None):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone(IST) if s else None


def nimbus_lookup(order_ids: list[str]) -> dict:
    import nimbus_api as n
    found, cur = {}, None
    for _ in range(10):
        r = n.orders(status="rto", limit=100, cursor=cur)
        for o in r.get("data", []):
            if o["order_number"] in order_ids:
                found[o["order_number"]] = o
        cur = (r.get("meta") or {}).get("pagination", {}).get("next_cursor")
        if not cur or len(found) == len(order_ids):
            break
        time.sleep(1.1)
    out = {}
    for oid, o in found.items():
        s = o.get("shipment") or {}
        first = ist(s.get("ofd_at")); src = "shipment.ofd_at" if first else None
        if s.get("awb"):
            tr = n.track(str(s["awb"])); time.sleep(1.1)
            fa = (((tr.get("data") or {}).get("milestones") or {}).get("firstAttemptAt")) if tr.get("success") else None
            if fa:
                first, src = ist(fa), "tracking.firstAttemptAt"
        out[oid] = {"status": o["order_status"], "awb": s.get("awb"), "courier": s.get("courier_name"), "picked": ist(s.get("picked_at")),
                    "first_ofd": first, "first_ofd_src": src, "rto_delivered": ist(s.get("rto_delivered_at"))}
    return out


def read_order_page(p, oid: str) -> dict:
    p.goto(f"{SC}/orders-v3/order/{oid}", wait_until="domcontentloaded", timeout=60000); p.wait_for_timeout(7000)
    txt = re.sub(r"\s+", " ", p.evaluate("()=>document.body.innerText"))
    g = lambda rx: (re.search(rx, txt) or [None, None])[1]
    return {"item_subtotal": (g(r"Item subtotal:\s*₹\s*([\d,.]+)") or "").replace(",", ""), "item_tax": (g(r"Tax:\s*₹\s*([\d,.]+)") or "").replace(",", ""),
            "deliver_by": g(r"Deliver by:\s*(.*?IST)"), "signin": "/ap/signin" in p.url}


def refund_applied(p, oid: str) -> bool:
    r = p.evaluate("async (id)=>{const r=await fetch('/orders-api/refund-status?orderId='+id,{credentials:'include'});return r.status==200?await r.json():null}", oid)
    return any(x.get("OrderId") == oid for x in ((r or {}).get("refundSummaryList") or []))


def build_plan(p, ids: list[str], force_charge: set, force_no: set) -> dict:
    import amazon_inbox_reply as R
    nim = nimbus_lookup(ids)
    plan = {}
    for oid in ids:
        n = nim.get(oid)
        if not n:
            plan[oid] = {"skip": "not found in Nimbus RTO list"}; continue
        if n["status"] != "rto_delivered":
            plan[oid] = {"skip": f"Nimbus status {n['status']}: refund after RTO delivered"}; continue
        if refund_applied(p, oid):
            plan[oid] = {"skip": "refund already applied"}; continue
        op = read_order_page(p, oid)
        if op["signin"] or not op["item_subtotal"]:
            plan[oid] = {"skip": "order page not readable (Amazon login?)"}; continue
        tr = {"state": "RTO_RECEIVED", "first_ofd_at": n["first_ofd"].strftime("%b %d, %Y %H:%M") if n["first_ofd"] else None}
        bd = R.refund_breakdown({"item_subtotal": op["item_subtotal"], "item_tax": op["item_tax"], "deliver_by": op["deliver_by"]}, tr)
        sub = float(op["item_subtotal"])
        if oid in force_charge: bd["charge_applies"] = True
        if oid in force_no: bd["charge_applies"] = False
        bd["product"] = f"{sub - (100 if bd['charge_applies'] else 0):.2f}"
        plan[oid] = {"nimbus": {k: (v.strftime("%d %b %Y %H:%M") if hasattr(v, "strftime") else v) for k, v in n.items()}, "order": op, "charge": bd["charge_applies"],
                     "why": bd["charge_status"], "product": bd["product"], "tax": bd["tax"]}
    return plan


def notes(oid: str, e: dict, total: float) -> tuple[str, str]:
    n = e["nimbus"]
    if e["charge"]:
        buyer = (f"Order {oid} could not be delivered and was returned to us by the courier. Refund Rs {total:.2f} is issued to your original payment method "
                 f"after a Rs 100 courier charge for the failed delivery.")
        seller = (f"RTO {n['awb']} {n['courier']}. Picked {n['picked']}, OFD {n['first_ofd']} (Amazon date {e['order']['deliver_by']}), RTO delivered {n['rto_delivered']}. "
                  f"Rs 100 courier charge deducted, tax full. Total {total:.2f}. Claude")
    else:
        buyer = f"Order {oid} could not be delivered and was returned to us by the courier. Refund Rs {total:.2f} is issued to your original payment method in full."
        seller = (f"RTO {n['awb']} {n['courier']}. Picked {n['picked']}, first OFD {n['first_ofd']}, Amazon date {e['order']['deliver_by']}, RTO delivered {n['rto_delivered']}. "
                  f"No courier charge ({e['why'][:60]}). Total {total:.2f}. Claude")
    return buyer[:255], seller[:255]


def cmd_fill(ctx, plan: dict, reason: str | None) -> None:
    pages = {}
    for oid, e in plan.items():
        if e.get("skip"):
            continue
        p = ctx.new_page(); p.goto(f"{SC}/gp/orders-v2/refund?orderID={oid}", wait_until="domcontentloaded", timeout=60000); pages[oid] = p
    if not pages:
        return
    print("TABS OPEN: Sir types the Amazon password on any refund tab (once; the others follow).", flush=True)
    done = set()
    for _ in range(400):
        for oid, p in pages.items():
            if oid in done or "signin" in p.url:
                continue
            try:
                if p.locator("textarea#refund-memo-to-buyer").count() == 0:
                    continue
                p.wait_for_timeout(1500)
                e = plan[oid]
                cb = p.locator("[id^=refund_full_amount_checkbox]").first
                cb.check(); p.wait_for_timeout(1200)
                full = p.evaluate("()=>Object.fromEntries([...document.querySelectorAll('input[type=text][id^=textInput-]')].map(x=>[x.id.split('-').slice(2).join('-'),x.value]))")
                cb.uncheck(); p.wait_for_timeout(800)

                def setv(suffix, val):
                    el = p.locator(f"input[type=text][id^=textInput-][id$=-{suffix}]").first
                    el.click(); el.fill(""); el.type(val, delay=20); el.press("Tab")
                setv("Principal", e["product"]); setv("PrincipalTax", e["tax"])
                fee = tax = 0.0
                if "PaymentMethodFee" in full:
                    fee, tax = float(full["PaymentMethodFee"]), float(full.get("PaymentMethodFeeTax") or 0)
                    setv("PaymentMethodFee", full["PaymentMethodFee"]); setv("PaymentMethodFeeTax", full.get("PaymentMethodFeeTax") or "0")
                total = float(e["product"]) + float(e["tax"]) + fee + tax
                buyer, seller = notes(oid, e, total)
                p.locator("textarea#refund-memo-to-buyer").fill(buyer); p.locator("textarea#refund-seller-memo").fill(seller)
                if reason:
                    p.locator("#return-request-reason-dropdown").select_option(reason)
                p.wait_for_timeout(800)
                print("FILLED", oid, json.dumps({"product": e["product"], "tax": e["tax"], "fee": fee, "fee_tax": tax, "total": round(total, 2), "charge": e["charge"]}), flush=True)
                done.add(oid)
            except Exception as ex:
                print("fill error", oid, str(ex)[:150], flush=True); time.sleep(2)
        if len(done) == len(pages):
            break
        time.sleep(3)
    print("READY: Sir checks each tab and presses 'Submit refund' himself (window stays open 40 min).", flush=True)
    for _ in range(800):
        if not ctx.pages:
            break
        time.sleep(3)


def main() -> int:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=("plan", "fill")); ap.add_argument("orders", nargs="+")
    ap.add_argument("--reason"); ap.add_argument("--charge", nargs="*", default=[]); ap.add_argument("--no-charge", nargs="*", default=[])
    a = ap.parse_args()
    import nimbus_track as t
    from playwright.sync_api import sync_playwright
    with sync_playwright() as pw:
        ctx = t._launch(pw)
        p = ctx.pages[0] if ctx.pages else ctx.new_page()
        p.goto(f"{SC}/orders-v3?page=1", wait_until="domcontentloaded", timeout=60000); p.wait_for_timeout(6000)
        if "/ap/signin" in p.url:
            print("LOGIN_REQUIRED: Sir signs in to Amazon (Badeja) in this window; waiting up to 10 min.", flush=True)
            for _ in range(200):
                time.sleep(3)
                if "/ap/signin" not in p.url:
                    break
        plan = build_plan(p, a.orders, set(a.charge), set(a.no_charge))
        print("PLAN", json.dumps(plan, indent=1, ensure_ascii=False, default=str), flush=True)
        if a.cmd == "fill":
            cmd_fill(ctx, plan, a.reason)
        ctx.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
