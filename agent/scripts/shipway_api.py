"""Shipway API client, READ-ONLY (GET endpoints only). Basic auth = Shipway account email + License Key.

Credentials live in the root .env (SHIPWAY_API_USER or, if absent, SHIPWAY_LOGIN = the account email; SHIPWAY_LICENSE_KEY), never printed.
Key source: Shipway > Profile > "API license key". Docs: https://apidocs.shipway.com (public Postman collection).
Every POST endpoint of the API (create/cancel orders, manifests, pickups, returns, NDR actions) changes live data and is deliberately NOT wrapped here.

    python agent/scripts/shipway_api.py orders  [--status DEL] [--from 2026-01-01] [--to 2026-01-31] [--page 1] [--raw]
    python agent/scripts/shipway_api.py order   <orderid>
    python agent/scripts/shipway_api.py awb     <AWB>
    python agent/scripts/shipway_api.py count   --from 2025-08-01 --to 2026-07-31 [--status DEL]        # pages through, prints counts only
    python agent/scripts/shipway_api.py track   <AWB> [<AWB> ...] [--no-history]                        # live tracking + full scan history
    python agent/scripts/shipway_api.py returns --from 2025-08-01 --to 2026-07-31 [--status O]
    python agent/scripts/shipway_api.py ndr     [<AWB> ...] [--from ..] [--to ..] [--page 1] [--per-page 20]
    python agent/scripts/shipway_api.py carriers | warehouses | pincode <PIN> [--payment P|C] | rates --from-pin 122503 --to-pin 110001 [--payment prepaid|cod] [--weight 0.5]

getorders: 100 orders per page; a date range is REQUIRED (without one the API answers "No order found"); shipment_status only works together with a date range.
shipment_status codes (docs): DEL delivered, INT in transit, UND undelivered, RTO, RTD (RTO delivered), CAN cancelled, SCH, ONH, OOD, NFI, ...
Default output is a summary (counts + field names, no customer values); --raw prints the first 3000 characters of the JSON.
"""
from __future__ import annotations

import argparse
import base64
import json
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

BASE = "https://app.shipway.com/api/"
ENV = Path(__file__).resolve().parents[2] / ".env"


def _env() -> dict:
    env = {}
    for line in ENV.read_text(encoding="utf-8", errors="ignore").splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip().strip('"').strip("'")
    return env


def _headers() -> dict:
    env = _env()
    user = env.get("SHIPWAY_API_USER") or env["SHIPWAY_LOGIN"]
    token = base64.b64encode(f"{user}:{env['SHIPWAY_LICENSE_KEY']}".encode()).decode()
    return {"Authorization": "Basic " + token, "Accept": "application/json", "User-Agent": "mahika/1.0"}


def call(path: str, params: dict | None = None):
    """GET <BASE><path>?params -> parsed JSON (or an {'http': code, 'body': ...} dict on an HTTP error)."""
    q = {k: v for k, v in (params or {}).items() if v not in (None, "")}
    url = BASE + path + ("?" + urllib.parse.urlencode(q) if q else "")
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers=_headers()), timeout=60) as r:
            body = r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return {"success": 0, "http": e.code, "body": e.read().decode("utf-8", "replace")[:300]}
    try:
        return json.loads(body)
    except ValueError:
        return {"success": 0, "non_json": body[:300]}


def orders(status=None, date_from=None, date_to=None, page=1, orderid=None, awb=None):
    return call("getorders", {"shipment_status": status, "date_from": date_from, "date_to": date_to, "page": page, "orderid": orderid, "awb_number": awb})


def returns(date_from, date_to, status=None, page=None, rma_no=None):
    """Return requests (order_type=R); the API serves only a few per page."""
    return call("getorders", {"order_type": "R", "requested_date_from": date_from, "requested_date_to": date_to, "status": status, "page": page, "rma_no": rma_no})


def track(awbs, history: bool = True):
    """Live tracking for up to ~100 AWBs; history=True adds the full scan list per shipment."""
    return call("tracking", {"awb_numbers": ",".join(awbs), "tracking_history": 1 if history else 0})


def ndr(awbs=None, page=1, per_page=20, date_from=None, date_to=None):
    if awbs:
        return call("ndr", {"awb": ",".join(awbs)})
    return call("ndr", {"page": page, "per_page": per_page, "from": date_from, "to": date_to})


def carriers(carrierid=None):
    return call("getcarrier", {"carrierid": carrierid})


def warehouses(warehouseid=None):
    return call("getwarehouses", {"warehouseid": warehouseid})


def pincode(pin, payment_type=None):
    return call("pincodeserviceable", {"pincode": pin, "payment_type": payment_type})


def rates(from_pin, to_pin, payment="prepaid", weight=None, length=None, breadth=None, height=None, cod_amount=None):
    # the docs say Frompincode/Topincode/Paymenttype but the live API wants camelCase (fromPincode, toPincode, paymentType, weight, ...)
    return call("getshipwaycarrierrates", {"fromPincode": from_pin, "toPincode": to_pin, "paymentType": payment, "weight": weight, "length": length,
                                            "breadth": breadth, "height": height, "cummulativePrice": cod_amount})


def rows(resp) -> list:
    """The list of order dicts inside a getorders response (the API wraps it; find the first list of dicts)."""
    if isinstance(resp, list):
        return resp
    if not isinstance(resp, dict):
        return []
    for v in resp.values():
        if isinstance(v, list) and (not v or isinstance(v[0], dict)):
            return v
        if isinstance(v, dict):
            inner = rows(v)
            if inner:
                return inner
    return []


def all_orders(status=None, date_from=None, date_to=None, max_pages: int = 200):
    """Yield every order, 100 per page, stopping at the first empty page (about 1 request per second to stay polite)."""
    for page in range(1, max_pages + 1):
        batch = rows(orders(status, date_from, date_to, page))
        if not batch:
            return
        yield from batch
        time.sleep(1)


def shape(x, depth: int = 0):
    """Structure of a JSON value without any leaf values (safe to print: no customer data)."""
    if isinstance(x, dict):
        return {k: shape(v, depth + 1) for k, v in x.items()} if depth < 3 else "{...}"
    if isinstance(x, list):
        return [f"{len(x)} x", shape(x[0], depth + 1)] if x else []
    return type(x).__name__


def _summary(resp) -> str:
    b = rows(resp)
    top = {k: (v if isinstance(v, (str, int, float, bool)) else type(v).__name__) for k, v in resp.items()} if isinstance(resp, dict) else {"list": len(resp)}
    return json.dumps({"top_level": top, "rows": len(b), "shape_of_first_row": shape(b[0]) if b else None}, ensure_ascii=False, indent=1)


def main() -> int:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    o = sub.add_parser("orders")
    o.add_argument("--status")
    o.add_argument("--from", dest="date_from")
    o.add_argument("--to", dest="date_to")
    o.add_argument("--page", type=int, default=1)
    o.add_argument("--raw", action="store_true")
    sub.add_parser("order").add_argument("orderid")
    sub.add_parser("awb").add_argument("awb")
    c = sub.add_parser("count")
    c.add_argument("--from", dest="date_from", required=True)
    c.add_argument("--to", dest="date_to", required=True)
    c.add_argument("--status")
    t = sub.add_parser("track")
    t.add_argument("awbs", nargs="+")
    t.add_argument("--no-history", action="store_true")
    t.add_argument("--raw", action="store_true")
    r = sub.add_parser("returns")
    r.add_argument("--from", dest="date_from", required=True)
    r.add_argument("--to", dest="date_to", required=True)
    r.add_argument("--status")
    n = sub.add_parser("ndr")
    n.add_argument("awbs", nargs="*")
    n.add_argument("--from", dest="date_from")
    n.add_argument("--to", dest="date_to")
    n.add_argument("--page", type=int, default=1)
    n.add_argument("--per-page", type=int, default=20)
    sub.add_parser("carriers")
    sub.add_parser("warehouses")
    p = sub.add_parser("pincode")
    p.add_argument("pin")
    p.add_argument("--payment")
    q = sub.add_parser("rates")
    q.add_argument("--from-pin", required=True)
    q.add_argument("--to-pin", required=True)
    q.add_argument("--payment", default="prepaid")
    q.add_argument("--weight")
    a = ap.parse_args()
    if a.cmd == "orders":
        resp = orders(a.status, a.date_from, a.date_to, a.page)
        print(json.dumps(resp, ensure_ascii=False, indent=1)[:3000] if a.raw else _summary(resp))
    elif a.cmd == "order":
        print(_summary(orders(orderid=a.orderid)))
    elif a.cmd == "awb":
        print(_summary(orders(awb=a.awb)))
    elif a.cmd == "count":
        n_orders, by = 0, {}
        for row in all_orders(a.status, a.date_from, a.date_to):
            n_orders += 1
            st = str(row.get("shipment_status") or row.get("status") or "?")
            by[st] = by.get(st, 0) + 1
        print(json.dumps({"orders": n_orders, "by_status": by}, ensure_ascii=False))
    else:
        resp = {"track": lambda: track(a.awbs, not a.no_history), "returns": lambda: returns(a.date_from, a.date_to, a.status),
                "ndr": lambda: ndr(a.awbs, a.page, a.per_page, a.date_from, a.date_to), "carriers": carriers, "warehouses": warehouses,
                "pincode": lambda: pincode(a.pin, a.payment), "rates": lambda: rates(a.from_pin, a.to_pin, a.payment, a.weight)}[a.cmd]()
        print(json.dumps(resp, ensure_ascii=False, indent=1)[:3000] if getattr(a, "raw", False) else json.dumps(shape(resp), ensure_ascii=False, indent=1)[:3000])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
