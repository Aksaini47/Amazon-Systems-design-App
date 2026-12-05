"""Nimbus Partner API v2 client: reads with the viewer key (no login / JWT needed); the only write is ndr_action() with a separate admin key (R-23).

Keys live in the root .env (NIMBUS_PARTNER_API_KEY / NIMBUS_PARTNER_API_SECRET), never printed.
Limit: 60 requests per minute per key.

    python agent/scripts/nimbus_api.py orders [--status delivered] [--limit 20]
    python agent/scripts/nimbus_api.py track <AWB> [<AWB> ...]
    python agent/scripts/nimbus_api.py charges --from 2026-10-01 [--to 2026-10-31]
"""
from __future__ import annotations

import argparse
import datetime
import json
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

BASE = "https://api-v2.nimbuspost.com"
ENV = Path(__file__).resolve().parents[2] / ".env"


def _env() -> dict:
    env = {}
    for line in ENV.read_text(encoding="utf-8", errors="ignore").splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip()
    return env


def _headers(admin: bool = False) -> dict:
    """Viewer key by default. admin=True (the only write, ndr_action) uses NIMBUS_PARTNER_ADMIN_KEY / _SECRET when they exist, else the normal key: Sir may simply give
    the normal key the `ndr.edit` permission in Nimbus (Settings > API Keys). Whether the key really may write is decided by write_access()."""
    env = _env()
    k, s = ("NIMBUS_PARTNER_ADMIN_KEY", "NIMBUS_PARTNER_ADMIN_SECRET") if (admin and env.get("NIMBUS_PARTNER_ADMIN_KEY") and env.get("NIMBUS_PARTNER_ADMIN_SECRET")) else ("NIMBUS_PARTNER_API_KEY", "NIMBUS_PARTNER_API_SECRET")
    return {"x-api-key": env[k], "x-api-secret": env[s], "Accept": "application/json", "User-Agent": "mahika/1.0"}


_WRITE_OK: bool | None = None


def write_access() -> bool:
    """True when the key used for writes holds the `ndr.edit` permission. Probes ONCE per process with a POST for an AWB that does not exist (a key without the permission
    answers 403 `requires permission ndr.edit`; a key with it answers 404 / 400 / 422 for the unknown AWB). Nothing is changed by the probe."""
    global _WRITE_OK
    if _WRITE_OK is None:
        try:
            req = urllib.request.Request(BASE + "/v2/ndr/PROBE0000000/action", data=json.dumps({"action": "reattempt", "remarks": "access probe"}).encode("utf-8"),
                                         headers={**_headers(admin=True), "Content-Type": "application/json"}, method="POST")
            try:
                urllib.request.urlopen(req, timeout=30)
                _WRITE_OK = True
            except urllib.error.HTTPError as e:
                _WRITE_OK = e.code not in (401, 403)
        except Exception:
            _WRITE_OK = False
    return bool(_WRITE_OK)


def has_admin_key() -> bool:
    """Kept for callers: True when a write is possible (separate admin key or a normal key with ndr.edit)."""
    return write_access()


def call(path: str, params: dict | None = None) -> dict:
    url = BASE + path + ("?" + urllib.parse.urlencode(params) if params else "")
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers=_headers()), timeout=30) as r:
            return json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        return {"success": False, "http": e.code, "body": e.read().decode("utf-8", "replace")[:500]}


def orders(status: str | None = None, limit: int = 100, cursor: str | None = None) -> dict:
    p = {"limit": limit}
    if status:
        p["order_status"] = status
    if cursor:
        p["cursor"] = cursor
    return call("/v2/orders", p)


def track(awb: str) -> dict:
    return call(f"/v2/tracking/{urllib.parse.quote(awb)}")


def ndr_list(tab: str = "all", limit: int = 100, max_pages: int = 5) -> list[dict] | None:
    """Every NDR row (read-only, viewer key): awb, order_number (= Amazon order id), status open / action_taken / resolved, available_actions, attempt_count, reason_history.
    tab: all | pending_action | action_requested | delivered | rto. Returns None when the API call fails (callers treat that as 'unknown', never as 'no NDR')."""
    rows, cursor = [], None
    for _ in range(max_pages):
        p = {"tab": tab, "limit": limit}
        if cursor:
            p["cursor"] = cursor
        r = call("/v2/ndr", p)
        if not r.get("success"):
            return rows or None
        rows += r.get("data") or []
        cursor = (((r.get("meta") or {}).get("pagination")) or {}).get("next_cursor")
        if not cursor:
            break
    return rows


def ndr_row(awb: str, order_no: str | None = None, rows: list[dict] | None = None) -> dict | None:
    """The NDR row of one AWB. When order_no is given the row's order_number must match it (identity guard); a mismatch returns None."""
    for r in (rows if rows is not None else ndr_list("all")):
        if str(r.get("awb")) == str(awb) and (not order_no or r.get("order_number") == order_no):
            return r
    return None


NDR_ACTION_FIELDS = {"reattempt": {"preferred_date", "updated_address", "updated_phone", "remarks"}, "rto": {"remarks"}}


def ndr_action(awb: str, payload: dict) -> dict:
    """POST /v2/ndr/{awb}/action, the ONLY write this module can make. Needs the admin key (viewer = 403). Only the documented fields of reattempt / rto are sent
    (R-23 / Sir 2026-12-05: Samvaad uses `reattempt` with the customer's updated phone / address; `rto` is never sent from code). Returns {"ok": bool, "http": int, "body": ...}."""
    act = payload.get("action")
    if act not in NDR_ACTION_FIELDS or act == "rto":
        return {"ok": False, "why": "only the reattempt action is allowed from code"}
    clean = {"action": act, **{k: v for k, v in payload.items() if k in NDR_ACTION_FIELDS[act]}}
    if not write_access():
        return {"ok": False, "why": "the Nimbus key has no ndr.edit permission (give it in Nimbus > Settings > API Keys, or add NIMBUS_PARTNER_ADMIN_KEY / _SECRET to .env)"}
    hdr = _headers(admin=True)
    req = urllib.request.Request(BASE + f"/v2/ndr/{urllib.parse.quote(str(awb))}/action", data=json.dumps(clean).encode("utf-8"),
                                 headers={**hdr, "Content-Type": "application/json"}, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return {"ok": True, "http": r.status, "body": json.loads(r.read().decode("utf-8") or "{}")}
    except urllib.error.HTTPError as e:
        return {"ok": False, "http": e.code, "body": e.read().decode("utf-8", "replace")[:400]}


def charges(from_date: str, to_date: str | None = None, limit: int = 100) -> dict:
    iso = lambda d, end="T00:00:00Z": d if "T" in d else d + end
    p = {"from_date": iso(from_date), "limit": limit}
    p["to_date"] = iso(to_date or datetime.date.today().isoformat(), "T23:59:59Z")
    return call("/v2/shipments/charges", p)


def main() -> int:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    o = sub.add_parser("orders")
    o.add_argument("--status")
    o.add_argument("--limit", type=int, default=20)
    t = sub.add_parser("track")
    t.add_argument("awb", nargs="+")
    c = sub.add_parser("charges")
    c.add_argument("--from", dest="from_date", required=True)
    c.add_argument("--to", dest="to_date")
    a = ap.parse_args()
    if a.cmd == "orders":
        out = orders(a.status, a.limit)
    elif a.cmd == "track":
        out = [track(x) for x in a.awb]
    else:
        out = charges(a.from_date, a.to_date)
    print(json.dumps(out, ensure_ascii=False, indent=1)[:6000])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
