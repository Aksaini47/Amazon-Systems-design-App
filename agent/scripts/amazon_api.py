"""Amazon Seller Central internal APIs, READ-ONLY, replayed in-page (same-origin fetch from the visible Playwright profile; never logs in, never writes).

Used by Samvaad as extra facts next to the order-page text and Nimbus data. SP-API itself is still sandbox-only (production case 22960628261 pending), so these
internal endpoints are the live source until it is approved.

  python agent/scripts/amazon_api.py order <orderId>     consolidated facts for one order (record, refund status, returns, SAFE-T claim, invoice link)

Endpoints (all GET unless noted; verified 2026-11):
  /orders-api/search?...&q=<id>&qt=orderid|asin|sku   order records (status, dates, items, ship-by, shipping service)
  /orders-api/refund-status?orderId=a,b,c              refund state per order
  /orders-api/order/<id>/tax-invoice                   {TaxInvoiceURLs: [...]} (the PDF itself is fetched by the user)
  /returns/api/return-requests (+ trackingDetails)     see amazon_inbox_check.collect_returns
  POST /safet-claims/list/claim-list                   SAFE-T claims (HTML fragment, parsed here)
"""
from __future__ import annotations

import io
import json
import re
import sys
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "agent" / "src"))
SC = "https://sellercentral.amazon.in"
GET = "async (u) => { const r = await fetch(u, {credentials: 'include'}); return {s: r.status, t: await r.text()}; }"
POST = ("async ([u, b]) => { const r = await fetch(u, {method: 'POST', credentials: 'include', headers: {'content-type': 'application/x-www-form-urlencoded; charset=UTF-8', "
        "'x-requested-with': 'XMLHttpRequest'}, body: b}); return {s: r.status, t: await r.text()}; }")


def _get(p, path: str):
    r = p.evaluate(GET, SC + path)
    return r["s"], r["t"]


def _compact(o: dict, order_id: str) -> dict:
    fmt = lambda v: datetime.fromtimestamp(float(v)).strftime("%d %b %Y") if v else None
    items = o.get("orderItems") or []
    return {"order_id": order_id, "order_date": fmt(o.get("orderDate")), "latest_ship_date": fmt(o.get("latestShipDate")), "earliest_delivery": fmt(o.get("earliestDeliveryDate")),
            "latest_delivery": fmt(o.get("latestDeliveryDate")), "fulfillment_status": o.get("orderFulfillmentStatus"), "cancellation_date_raw": fmt(o.get("cancellationDate")),
            "shipping_service": o.get("shippingService"), "sales_channel": o.get("salesChannel"),
            "items": [{"title": i.get("extendedTitle"), "sku": i.get("sku"), "asin": i.get("asin"), "qty_ordered": i.get("quantityOrdered"), "qty_shipped": i.get("quantityShipped"),
                       "buyer_requested_cancel": ((i.get("buyerRequestedCancel") or {}).get("isBuyerRequestedCancel"))} for i in items]}


def order_record(p, order_id: str) -> dict | None:
    """The order's row from the orders list API, compact. The q/qt=orderid search can answer total=1 with an EMPTY orders list for this (secondary) login, so when
    that happens the plain list is scanned (last 30 / 90 / all days, 100 per page) until the id is found."""
    exists = False
    for dr in ("last-30", "last-90", "all"):
        s, t = _get(p, f"/orders-api/search?limit=15&offset=0&sort=ship_by_asc&date-range={dr}&q={order_id}&qt=orderid&forceOrdersTableRefreshTrigger=false")
        if s != 200:
            continue
        j = json.loads(t)
        for o in j.get("orders") or []:
            if o.get("amazonOrderId") == order_id:
                return _compact(o, order_id)
        exists = exists or bool(j.get("total"))
        if exists:
            break
    for dr in ("last-30", "last-90", "all"):
        for off in range(0, 1000, 100):
            s, t = _get(p, f"/orders-api/search?limit=100&offset={off}&sort=order_date_desc&date-range={dr}&forceOrdersTableRefreshTrigger=false")
            if s != 200:
                break
            orders = json.loads(t).get("orders") or []
            for o in orders:
                if o.get("amazonOrderId") == order_id:
                    return _compact(o, order_id)
            if len(orders) < 100:
                break
    return {"order_id": order_id, "found_in_list": False, "search_total_ge_1": exists} if exists else None


def refund_status(p, order_ids: list[str]) -> dict:
    """{orderId: status/raw}. Empty string = nothing refunded."""
    if not order_ids:
        return {}
    s, t = _get(p, "/orders-api/refund-status?orderId=" + ",".join(order_ids))
    try:
        return json.loads(t) if s == 200 else {}
    except Exception:
        return {}


def tax_invoice_urls(p, order_id: str) -> list[str]:
    s, t = _get(p, f"/orders-api/order/{order_id}/tax-invoice")
    try:
        if s == 403:                                   # the Playwright login is a secondary (sub-user) account: Amazon refuses invoices for it
            return ["NO_ACCESS: secondary account cannot read tax invoices (owner login only)"]
        return (json.loads(t).get("TaxInvoiceURLs") or []) if s == 200 else []
    except Exception:
        return []


def safet_claims(p, days: int = 90) -> list[dict]:
    """SAFE-T claim rows (order, status, claim/reimbursement amounts, reason). Parsed from the page's HTML fragment."""
    r = p.evaluate(POST, [SC + "/safet-claims/list/claim-list", f"currentView=all&dateFilterValue={days}&pageSize=100&pageNumber=1"])
    if r["s"] != 200:
        return []
    t = re.sub(r"<script[\s\S]*?</script>|<style[\s\S]*?</style>", " ", r["t"])
    t = re.sub(r"<[^>]+>", "|", t); t = re.sub(r"\s+", " ", t); t = re.sub(r"(\| ?)+", "| ", t)
    num = lambda x: float(x.replace(",", ""))
    out = []
    for part in re.split(r"(?=\| ?\d{3}-\d{7}-\d{7}\|)", t)[1:]:
        g = lambda pat: (re.search(pat, part) or [None, None])[1]
        out.append({"order": g(r"(\d{3}-\d{7}-\d{7})"), "status": g(r"\| (Granted|Denied) \|"), "claim": num(g(r"Claim Amount: \| ₹([\d,\.]+)") or "0"),
                    "reimbursed": num(g(r"Reimbursement Amount: \| ₹([\d,\.]+)") or "0"), "reason": (g(r"Reason: \| ([^|]+)\|") or "").strip(),
                    "claim_id": g(r"SAFE-T Claim ID: \| ([\d-]+)")})
    return out


def order_facts(p, order_id: str, claims: list[dict] | None = None) -> dict:
    """One consolidated, read-only fact block for an order. Every part is best-effort; a failing part is reported, never raised."""
    f: dict = {"order_id": order_id}
    for name, fn in (("record", lambda: order_record(p, order_id)), ("refund_status", lambda: refund_status(p, [order_id]).get(order_id, refund_status(p, [order_id]))),
                     ("invoice_urls", lambda: tax_invoice_urls(p, order_id)),
                     ("safet", lambda: [c for c in (claims if claims is not None else safet_claims(p)) if c.get("order") == order_id])):
        try:
            f[name] = fn()
        except Exception as e:
            f[name] = {"error": str(e)[:100]}
    return f


def main() -> int:
    sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace", line_buffering=True)
    if len(sys.argv) < 3 or sys.argv[1] != "order":
        print(__doc__); return 1
    from playwright.sync_api import sync_playwright
    from mahika.playwright.session import CHROMIUM_PROFILE_DIR
    with sync_playwright() as pw:
        ctx = pw.chromium.launch_persistent_context(user_data_dir=str(CHROMIUM_PROFILE_DIR), headless=False, viewport={"width": 1300, "height": 900},
                                                    args=["--disable-blink-features=AutomationControlled"])
        p = ctx.pages[0] if ctx.pages else ctx.new_page()
        p.goto(SC + "/orders-v3?page=1", wait_until="domcontentloaded", timeout=60000); p.wait_for_timeout(8000)
        if "/ap/signin" in p.url:
            print("LOGIN_REQUIRED"); ctx.close(); return 2
        print(json.dumps(order_facts(p, sys.argv[2]), ensure_ascii=False, indent=1))
        ctx.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
