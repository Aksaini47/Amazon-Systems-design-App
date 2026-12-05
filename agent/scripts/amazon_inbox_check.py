"""Read-only Seller Central inbox check for the daily 12pm routine (amazon-inbox-daily-12pm).

Reads Buyer-Seller Messaging "Response needed" cases (every message + the order panel) and the
Seller Central notification unread count, using the persistent Playwright Chromium profile
(visible window - the login lives in that profile). It only clicks list rows; it never replies,
resolves, reports, attaches or changes anything.

Exit codes: 0 ok | 2 login required (do NOT log in from here) | 3 profile busy | 4 other error.
Output: data/mahika/inbox/latest.json (+ timestamped copy) and data/mahika/inbox/state.json (seen keys).
"""
import io
import json
import re
import sys
from datetime import datetime
from pathlib import Path

sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace", line_buffering=True)
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "agent" / "src"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from playwright.sync_api import sync_playwright  # noqa: E402
from mahika.playwright.session import CHROMIUM_PROFILE_DIR  # noqa: E402
import nimbus_track  # noqa: E402  (Nimbus Partner API first, public tracker fallback)
import amazon_api  # noqa: E402  (Seller Central internal APIs, read-only, in-page)

_SAFET_CACHE: dict = {}
from amazon_inbox_reply import msg_by, msg_text, parse_list_rows, thread_order  # noqa: E402  (who wrote a message / its text / the thread's order number)

OUT = ROOT / "data" / "mahika" / "inbox"
INBOX = "https://sellercentral.amazon.in/messaging/inbox"
NOTIF = "https://sellercentral.amazon.in/notifications/inbox"
MSG_TS = re.compile(r"^\d{1,2} [A-Za-z]{3,9} \d{4} \d{1,2}:\d{2} [ap]m$")


def parse_messages(pane: str) -> list[dict]:
    lines = [ln.strip() for ln in pane.splitlines()]
    msgs, cur = [], None
    for ln in lines:
        if MSG_TS.match(ln):
            cur = {"at": ln, "body": []}
            msgs.append(cur)
        elif cur is not None:
            cur["body"].append(ln)
    out = []
    for m in msgs:
        body = "\n".join(x for x in m["body"] if x)
        body = body.split("Spell check settings")[0].split("Attach file(s)")[0].split("\nOrder\n")[0]
        def grab(label):
            r = re.search(label + r":\s*(.*)", body)
            return r.group(1).strip() if r else None
        rec = {"at": m["at"], "product_asin": grab("Product"), "order_no": grab("Order number"),
               "return_requested": grab("Return requested"), "reason": grab("Reason for contact"), "raw": body[:1500]}
        rec["by"] = msg_by(rec)                      # amazon (CS forward) | seller (our reply) | buyer (customer follow-up)
        rec["text"] = msg_text(rec)[:1200]
        out.append(rec)
    return out


def parse_order_panel(pane: str) -> dict:
    i = pane.find("\nOrder\n")
    if i < 0:
        return {}
    t = pane[i:].split("Site map")[0]
    lines = [ln.strip() for ln in t.splitlines() if ln.strip()]
    d = {"product_title": next((ln for ln in lines if ln.startswith("Compatible for") or ln.startswith("Adjustable")), None)}
    for key in ("Qty", "Id", "Purchase date", "Ship by", "Deliver by", "Carrier", "Tracking Number", "Status", "Date Shipped"):
        for n, ln in enumerate(lines):
            if ln == key and n + 1 < len(lines):
                d[key] = lines[n + 1]; break
            if ln.startswith(key + ":"):
                d[key] = ln.split(":", 1)[1].strip(); break
    return d


def parse_language(pane: str) -> str | None:
    m = re.search(r"\nIndia\n\|\n([A-Za-z]+)\n", pane)
    return m.group(1) if m else None


def parse_order_page(t: str) -> dict:
    """Facts from sellercentral orders-v3 order page text (read-only)."""
    def g(pat, flags=0):
        m = re.search(pat, t, flags)
        return m.group(1).strip() if m else None
    refunds = sorted({float(x.replace(",", "")) for x in re.findall(r"Refund:\s*\n?\s*-?₹\s*([\d,]+(?:\.\d+)?)", t)})
    title = next((ln.strip() for ln in t.splitlines() if ln.strip().startswith("Compatible for")), None)
    st = re.search(r"Status\s*\n[\s\S]{0,80}?\n(Sent|Shipped|Unshipped|Pending|Canceled|Cancelled|Delivered|Return[^\n]*)\n", t)
    return {"status": st.group(1) if st else None, "purchase_date": g(r"Purchase date:\s*([^\n]+)"), "ship_by": g(r"Ship by:\s*([^\n]+)"),
            "deliver_by": g(r"Deliver by:\s*([^\n]+)"), "carrier": g(r"\nCarrier\s*\n([^\n]+)"), "tracking_id": g(r"\nTracking ID\s*\n([^\n]+)"),
            "ship_date": g(r"\nShip date\s*\n([^\n]+)"), "refunds": refunds, "title": title, "sku": g(r"SKU:\s*(\S+)"), "asin": g(r"ASIN:\s*(\S+)"),
            "grand_total": g(r"Grand total:\s*₹\s*([\d,]+(?:\.\d+)?)"), "item_subtotal": g(r"Item subtotal:\s*\n?\s*₹\s*([\d,]+(?:\.\d+)?)"), "item_tax": g(r"Tax:\s*\n?\s*₹\s*([\d,]+(?:\.\d+)?)"), "ship_to_name": g(r"Ship to\s*\n([^\n]+)"), "contact_buyer": g(r"Contact Buyer:\s*([^\n]+)")}


_NDR_CACHE: dict = {}


def ndr_fact(awb: str, order_no: str | None) -> dict | None:
    """The Nimbus NDR row of this AWB (Partner API, viewer key, read-only; one list call per run). Trimmed to what the decision needs; None when Nimbus has no row or is unreachable."""
    import nimbus_api
    if "rows" not in _NDR_CACHE:
        try:
            _NDR_CACHE["rows"] = nimbus_api.ndr_list("all") or []
        except Exception:
            _NDR_CACHE["rows"] = []
    row = nimbus_api.ndr_row(awb, order_no, _NDR_CACHE["rows"])
    if not row:
        return None
    return {k: row.get(k) for k in ("awb", "order_number", "status", "order_status", "available_actions", "attempt_count", "remarks", "latest_buyer_response")}


def collect_facts(p, case: dict) -> dict:
    """Order page + Nimbus public tracker facts for one case. Read-only."""
    order_no = thread_order(case.get("messages") or [])         # buyer follow-ups carry no order number
    facts = {"order_no": order_no, "language": case.get("language"), "order_page": None, "tracking": None, "buyer_names": []}
    names = {case.get("name")}
    m = re.search(r"customer\s+(\S+)", case.get("subject") or "")
    if m:
        names.add(m.group(1))
    if order_no:
        try:
            p.goto(f"https://sellercentral.amazon.in/orders-v3/order/{order_no}", wait_until="domcontentloaded", timeout=60000); p.wait_for_timeout(9000)
            op = parse_order_page(p.evaluate("() => document.body.innerText")); facts["order_page"] = op
            try:                                                            # Sir 2026-11-16: every Amazon API we know becomes a fact (order record, refund status, SAFE-T claim); never blocks the run
                if "claims" not in _SAFET_CACHE:
                    _SAFET_CACHE["claims"] = amazon_api.safet_claims(p)
                facts["amazon_api"] = amazon_api.order_facts(p, order_no, claims=_SAFET_CACHE["claims"])
            except Exception as e:
                facts["amazon_api"] = {"error": str(e)[:120]}
            names.update(x for x in (op.get("ship_to_name"), op.get("contact_buyer")) if x)
            if op.get("tracking_id"):
                try:
                    r = nimbus_track.track_facts(op["tracking_id"], order_no)
                    facts["tracking"] = {k: r.get(k) for k in ("awb", "state", "courier", "order_id", "latest", "first_ofd_at", "delivered_at", "delivery_verified", "days_since_last_scan", "notes")}
                    facts["ndr"] = ndr_fact(op["tracking_id"], order_no)         # R-23: Nimbus lists this AWB as an open NDR (or not); None = no row
                except Exception as e:
                    facts["tracking"] = {"state": "ERROR", "error": str(e)[:120]}
        except Exception as e:
            facts["order_page_error"] = str(e)[:150]
    facts["buyer_names"] = sorted({w for n in names if n for w in re.findall(r"[A-Za-z]{3,}", n)})
    return facts


RET_URL = ("https://sellercentral.amazon.in/returns/api/return-requests?pagination.pageSize=100&sort.column=CREATED_DATE&sort.order=DESC&marketplaceIds=ATVPDKIKX0DER&marketplaceIds=A21TJRUUN4KGV"
           "&returnRequestStates=Approved&returnRequestStates=PendingLabel&returnRequestStates=PendingRefund&returnRequestStates=PendingApproval&returnRequestStates=Completed&returnRequestStates=Closed"
           "&returnRequestStates=Approving&dateRange.selectedDateRange=90")


def collect_returns(p, order_nos: set[str]) -> dict[str, list[dict]]:
    """Manage Returns API replay (read-only): the return requests of the given orders + the return shipment's tracking. {order_id: [compact request, ...]}."""
    js = "async (url) => { const r = await fetch(url, {credentials: 'include'}); return {s: r.status, t: await r.text()}; }"
    out: dict[str, list[dict]] = {}
    scroll = ""
    for _ in range(8):
        r = p.evaluate(js, RET_URL + (f"&pagination.scrollId={scroll}" if scroll else ""))
        if r["s"] != 200:
            break
        j = json.loads(r["t"])
        for x in j.get("returnRequests") or []:
            oid = ((x.get("orderInfo") or {}).get("orderId") or {}).get("value")
            if oid not in order_nos:
                continue
            it = (x.get("items") or [{}])[0]
            lab = x.get("labelInfo") or {}
            btn = [b.get("textStringId") for b in ((x.get("actions") or {}).get("returnRequestButtons") or [])]
            rec = {"request_id": x.get("returnRequestId"), "requested": datetime.fromtimestamp((x.get("returnRequestDate") or 0) / 1000).strftime("%d %b %Y"),
                   "state": "Closed" if x.get("closeDate") else ("Pending refund" if "sc_myr_refund" in btn else "Open"),
                   "reason": ((it.get("returnReason") or {}).get("value")), "comment": it.get("customerComments"), "resolution": ((it.get("resolution") or {}).get("value")),
                   "carrier": lab.get("carrierName"), "tracking_id": ((lab.get("carrierTrackingId") or {}).get("value")), "merchant": x.get("merchantPartyId"), "marketplace": x.get("marketplaceId")}
            out.setdefault(oid, []).append(rec)
        scroll = ((j.get("metadata") or {}).get("pagination") or {}).get("scrollId") or ""
        if not scroll or not (j.get("returnRequests") or []):
            break
    for recs in out.values():
        for rec in recs:                                                      # the return shipment's own tracking (Amazon-arranged pickup)
            try:
                r = p.evaluate(js, f"https://sellercentral.amazon.in/returns/api/trackingDetails?marketplaceId={rec['marketplace']}&merchantPartyId={rec['merchant']}&returnRequestId={rec['request_id']}")
                t = json.loads(r["t"]) if r["s"] == 200 else {}
                ev = (t.get("trackingEvents") or [{}])[0]
                rec["tracking_status"] = t.get("currentStatus") or "no tracking yet"
                rec["last_event"] = " ".join(x for x in (ev.get("eventDate"), (ev.get("eventAddress") or {}).get("city")) if x)
            except Exception:
                rec["tracking_status"] = "tracking unreadable"; rec["last_event"] = ""
    return out


def main() -> int:
    OUT.mkdir(parents=True, exist_ok=True)
    now = datetime.now()
    result = {"checked_at": now.isoformat(timespec="seconds"), "cases": [], "notifications": None, "summary": {}}
    try:
        pw_cm = sync_playwright()
        pw = pw_cm.start()
        try:
            ctx = pw.chromium.launch_persistent_context(user_data_dir=str(CHROMIUM_PROFILE_DIR), headless=False,
                                                         viewport={"width": 1500, "height": 1000},
                                                         args=["--disable-blink-features=AutomationControlled"])
        except Exception as e:  # profile locked by another Playwright process
            msg = str(e)
            if re.search(r"existing browser session|ProcessSingleton|already in use|user data directory", msg, re.I):
                print("PROFILE_BUSY", msg[:200]); pw.stop(); return 3
            raise
        p = ctx.pages[0] if ctx.pages else ctx.new_page()
        p.goto(INBOX, wait_until="domcontentloaded", timeout=60000); p.wait_for_timeout(12000)
        if "/ap/signin" in p.url or "/ap/mfa" in p.url or p.locator("#ap_email, #auth-mfa-otpcode").count():
            print("LOGIN_REQUIRED", p.url[:120]); ctx.close(); pw.stop(); return 2
        text = p.evaluate("() => document.body.innerText")
        m = re.search(r"Cases requiring attention\s+(\d+)", text); result["summary"]["response_needed"] = int(m.group(1)) if m else None
        m = re.search(r"Cases resolved\s+(\d+)", text); result["summary"]["resolved"] = int(m.group(1)) if m else None
        a, b = text.find("Filters ("), text.find("\n1\n", text.find("Filters ("))
        listing = [ln.strip() for ln in text[a:b].splitlines()[1:] if ln.strip()] if a >= 0 and b > a else []
        rows = parse_list_rows(listing)
        seen_names = {}
        for r in rows:
            r["click_text"] = r["name"] or r["subject"]            # a nameless row (Amazon shows no buyer name on some forwards) is clicked by its subject
            n = seen_names.get(r["click_text"], 0); seen_names[r["click_text"]] = n + 1
            try:
                p.get_by_text(r["click_text"], exact=True).nth(n).click(timeout=8000); p.wait_for_timeout(4000)
                pane = p.evaluate("() => document.body.innerText")
                j = pane.find(r["name"] + "\nIndia") if r["name"] else pane.find("\nIndia\n|", max(pane.rfind("Filters ("), 0))
                pane = pane[j:] if j >= 0 else pane
                r["messages"] = parse_messages(pane); r["order_panel"] = parse_order_panel(pane); r["language"] = parse_language(pane)
                sides = p.evaluate("() => [...document.querySelectorAll('.case-message-view-messages .message-component')].map(e => e.classList.contains('sent-message-component') ? 'sent' : 'received')")
                if len(sides) == len(r["messages"]):                    # the DOM tells who wrote each message (sent = our reply, incl. Sir's manual ones)
                    att = p.evaluate("() => [...document.querySelectorAll('.case-message-view-messages .message-component')].map(e => e.querySelectorAll('video, a[download], [class*=attach], [class*=Attach], [class*=media-file]').length)")
                    for m, sd, n_att in zip(r["messages"], sides, att):
                        m["attachments"] = n_att
                        m["side"] = sd
                        m["by"] = "seller" if sd == "sent" else ("amazon" if (m.get("reason") or m["raw"].startswith("Dear Amazon Seller")) else "buyer")
                r["amazon_templates"] = p.evaluate("() => [...document.querySelectorAll('kat-button')].map(e => e.getAttribute('label')).filter(l => l && /template/i.test(l))")
            except Exception as e:
                r["error"] = str(e)[:200]
            if not r["name"]:                                      # display name for a nameless row: keeps cards, holds and logs readable
                o = thread_order(r.get("messages") or [])
                r["name"] = f"NoName-{o[-7:]}" if o else "NoName"
            result["cases"].append(r)
        for c in result["cases"]:                      # facts for the reply agent (order page + Nimbus tracker)
            try:
                c["facts"] = collect_facts(p, c)
            except Exception as e:
                c["facts"] = {"error": str(e)[:150]}
        try:                                                      # Manage Returns facts for the threads' orders (customer-return decisions need them)
            nos = {thread_order(c.get("messages") or []) for c in result["cases"]} - {None}
            if nos:
                p.goto("https://sellercentral.amazon.in/gp/returns/list/v2", wait_until="domcontentloaded", timeout=60000); p.wait_for_timeout(6000)
                rets = collect_returns(p, nos)
                for c in result["cases"]:
                    c.setdefault("facts", {})["returns"] = rets.get(thread_order(c.get("messages") or []), [])
        except Exception as e:
            print("returns facts failed:", str(e)[:100])
        p.goto(NOTIF, wait_until="domcontentloaded", timeout=60000); p.wait_for_timeout(5000)
        try:
            result["notifications"] = json.loads(p.evaluate("() => document.body.innerText"))
        except Exception:
            result["notifications"] = {"error": "unparsed"}
        ctx.close(); pw.stop()
    except Exception as e:
        print("ERROR", repr(e)[:300]); return 4

    state_f = OUT / "state.json"
    seen = set(json.loads(state_f.read_text(encoding="utf-8")).get("seen", [])) if state_f.exists() else set()
    for c in result["cases"]:
        last = (c.get("messages") or [{}])[-1]
        c["key"] = f"{thread_order(c.get('messages') or [])}|{last.get('at')}"
        c["new"] = c["key"] not in seen
    result["summary"]["new_cases"] = sum(1 for c in result["cases"] if c["new"])
    result["summary"]["over_sla"] = sum(1 for c in result["cases"] if "over sla" in (c.get("sla") or "").lower())
    result["summary"]["cases_listed"] = len(result["cases"])
    gap = (result["summary"].get("response_needed") or 0) - len(result["cases"])
    result["summary"]["list_gap"] = max(gap, 0)                    # >0 = Amazon counts cases the parser could not read: SLA risk, Sir checks Response Needed by eye
    if gap > 0:
        print(f"LIST_GAP {gap}: header counts {result['summary'].get('response_needed')} cases but only {len(result['cases'])} were read")
    (OUT / "latest.json").write_text(json.dumps(result, ensure_ascii=False, indent=1), encoding="utf-8")
    (OUT / f"{now:%Y-%m-%d_%H%M}.json").write_text(json.dumps(result, ensure_ascii=False, indent=1), encoding="utf-8")
    state_f.write_text(json.dumps({"seen": sorted(seen | {c["key"] for c in result["cases"]}), "updated": result["checked_at"]}), encoding="utf-8")
    print("OK", json.dumps(result["summary"]), str(OUT / "latest.json"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
