"""RepairFully "Refund + cancel" worker (Sir 2026-12-21): does the AMAZON half of an Amazon order that the RepairFully admin dashboard cancelled at NimbusPost.

The dashboard (Orders > an Amazon order > "Refund + cancel", single or bulk) cancels the WHOLE order at NimbusPost first, then leaves a job on the order in Mongo:
`channel_orders.local.amazonRefund = {status:'queued', store:'badeja'|'mobifix', amazonOrderId, reason, nimbusCancelledAt, ...}`. This script reads those jobs and
finishes them in Seller Central. The seller account is the one written on the job (decided by the dashboard from the channel name), never guessed here.

    python -P agent/scripts/rf_refund_worker.py list                                    read-only: the queued jobs
    python -P agent/scripts/rf_refund_worker.py run [--store badeja|mobifix] [--order ID] [--retry]
                                                    [--submit --reason-label "<exact option text>"]

What `run` does, one store after the other (Samvaad R-21 / R-30: switch ONCE per store, verify the header, never back and forth):
  1. Gate 0 per job: Mongo says the NimbusPost order is cancelled and closed (nothing is done for an order that is still alive at NimbusPost).
  2. Account switcher -> the job's store -> the page header must show that exact store name; re-checked before EVERY order. Wrong / unreadable = stop, nothing touched.
  3. Reads the order on Amazon, then:
       - already cancelled or already refunded  -> job done, nothing to do;
       - Unshipped  -> opens the order's own "Cancel order" box (Amazon refunds the buyer when a seller cancels an unshipped order) and prints its reasons;
       - Shipped    -> opens the refund page and fills the FULL amount (no courier charge: the parcel never travelled) plus the notes.
  4. Without --submit the script STOPS before the final button and marks the job `needs_sir` (Samvaad R-27: the refund / cancel click stays Sir's). With --submit and an
     exact --reason-label the cancel box is submitted and checked on Amazon (Unshipped orders only; the refund page's Submit button is always Sir's).
Never logs in (login expired: stop, Sir signs in), never types a password, never prints a secret. Exit: 0 ok | 2 login | 3 profile busy | 4 anything unclear.
"""
from __future__ import annotations

import sys as _pg_sys, pathlib as _pg_pl; _pg_sys.path.insert(0, str(_pg_pl.Path(__file__).resolve().parent)); import profile_guard  # noqa: E402,F401  (no 2nd Chrome on an open profile: blank-tab bug 2026-12-21)
import argparse
import io
import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "agent" / "src"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
SC = "https://sellercentral.amazon.in"
LOG = ROOT / "data" / "mahika" / "inbox" / "rf_refund_log.md"
STORES = {"badeja": "BADEJA ENTERPRISES", "mobifix": "MOBIFIX TRADERS"}          # the header names Gate 1 checks (same as samvaad_store.STORES)
AMAZON_ID = re.compile(r"^\d{3}-\d{7}-\d{7}$")
GET = "async (u) => { const r = await fetch(u, {credentials: 'include'}); return {s: r.status, t: await r.text()}; }"


def env() -> dict:
    out = {}
    for line in (ROOT / ".env").read_text(encoding="utf-8", errors="ignore").splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip().strip('"').strip("'")
    return out


def jobs_col():
    from pymongo import MongoClient
    return MongoClient(env()["MONGODB_URI"], serverSelectionTimeoutMS=30000)["repairfully"]["channel_orders"]


def gate0(doc: dict) -> str | None:
    """None = this job may be worked on. Pure; tested in selftest()."""
    job = (doc.get("local") or {}).get("amazonRefund") or {}
    nim = doc.get("nimbus") or {}
    if job.get("store") not in STORES:
        return "job has no known store"
    if not AMAZON_ID.match(str(job.get("amazonOrderId") or "")):
        return "job has no valid Amazon order id"
    if str(nim.get("status", "")).lower() not in ("cancelled", "canceled") or doc.get("stage") != "closed":
        return f"NimbusPost order is not cancelled here (status {nim.get('status')!r}, stage {doc.get('stage')!r}): nothing done on Amazon"
    if not job.get("nimbusCancelledAt"):
        return "job has no NimbusPost cancel time"
    return None


def note(col, doc_id: str, status: str, message: str, done: bool = False) -> None:
    now = datetime.now(timezone.utc)
    sets = {"local.amazonRefund.status": status, "local.amazonRefund.message": message[:300], "local.amazonRefund.updatedAt": now}
    if done:
        sets["local.amazonRefund.doneAt"] = now
    col.update_one({"_id": doc_id}, {"$set": sets})


def log(line: str) -> None:
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a", encoding="utf-8") as f:
        f.write(f"- {datetime.now().isoformat(timespec='seconds')} {line}\n")
    print(line, flush=True)


# ---------------------------------------------------------------- Amazon side (needs Sir's visible Seller Central window)

def order_text(p, oid: str) -> str:
    p.goto(f"{SC}/orders-v3/order/{oid}", wait_until="domcontentloaded", timeout=60000)
    p.wait_for_timeout(7000)
    return re.sub(r"\s+", " ", p.evaluate("() => document.body.innerText"))


def amazon_state(p, oid: str) -> str:
    """cancelled | refunded | unshipped | shipped | unknown | login. Read-only."""
    if "/ap/signin" in p.url:
        return "login"
    r = p.evaluate(GET, f"{SC}/orders-api/refund-status?orderId={oid}")
    if r["s"] == 200 and any(x.get("OrderId") == oid for x in (json.loads(r["t"]).get("refundSummaryList") or [])):
        return "refunded"
    txt = order_text(p, oid)
    if "/ap/signin" in p.url:
        return "login"
    if oid not in txt:
        return "unknown"
    if re.search(r"\b(Canceled|Cancelled)\b", txt):
        return "cancelled"
    if re.search(r"\bUnshipped\b", txt):
        return "unshipped"
    if re.search(r"\b(Shipped|Delivered)\b", txt):
        return "shipped"
    return "unknown"


def cancel_unshipped(p, oid: str, submit: bool, reason_label: str | None) -> str:
    """The order's own 'Cancel order' box. Returns BOX_OPEN (stopped before the final button) or CLICKED."""
    p.goto(SC + "/orders-v3?page=1", wait_until="domcontentloaded", timeout=60000)
    p.wait_for_timeout(10000)
    for tab in ("#myo-spa-programs-selfship",):
        try:
            p.locator(tab).click(timeout=15000)
            p.wait_for_timeout(8000)
        except Exception:
            pass
    n = p.evaluate("""(oid) => { let hit = 0; document.querySelectorAll('button, a, kat-button, span[role=button]').forEach(b => {
        if (!/^\\s*Cancel order\\s*$/i.test(b.innerText || b.getAttribute('label') || '')) return;
        let e = b; for (let i = 0; i < 12 && e; i++, e = e.parentElement) { const ids = (e.innerText || '').match(/\\d{3}-\\d{7}-\\d{7}/g);
            if (ids) { if (new Set(ids).size === 1 && ids[0] === oid) { b.setAttribute('data-rfc', '1'); hit++; } break; } } });
        return hit; }""", oid)
    if n != 1:
        return f"BUTTON_MATCH_{n}"
    p.locator("[data-rfc='1']").first.click()
    p.wait_for_timeout(3000)
    if oid not in p.evaluate("() => document.body.innerText"):
        return "CANCEL_PAGE_ORDER_MISMATCH"
    opts = p.evaluate("() => [...document.querySelectorAll('select option')].map(o => o.textContent.trim()).filter(Boolean)")
    print("CANCEL_REASONS:", json.dumps(opts, ensure_ascii=False), flush=True)
    if not (submit and reason_label):
        return "BOX_OPEN"
    sel = p.locator("select").filter(has=p.locator("option", has_text=reason_label))
    if sel.count() != 1:
        return f"REASON_SELECT_{sel.count()}"
    sel.first.select_option(label=reason_label)
    p.wait_for_timeout(1000)
    btn = p.get_by_role("button", name=re.compile(r"^Cancel order$", re.I))
    if btn.count() < 1:
        btn = p.locator("input[type=submit][value*='Cancel order' i], span.a-button-text:text-is('Cancel order')")
    btn.last.click()
    p.wait_for_timeout(8000)
    return "CLICKED"


def verify_cancelled(p, oid: str) -> bool:
    for _ in range(6):
        p.wait_for_timeout(8000)
        r = p.evaluate(GET, SC + "/orders-api/search?limit=100&offset=0&sort=order_date_desc&date-range=last-30&fulfillmentType=mfn&orderStatus=canceled&program=selfship&forceOrdersTableRefreshTrigger=false")
        if r["s"] == 200 and any(o.get("amazonOrderId") == oid for o in (json.loads(r["t"]).get("orders") or [])):
            return True
    return False


def fill_refund_page(p, oid: str, job: dict) -> str:
    """Full refund of a parcel that never travelled. FILLS ONLY: the Submit button is Sir's (the page re-asks the password about every 5 minutes; never typed here)."""
    p.goto(f"{SC}/gp/orders-v2/refund?orderID={oid}", wait_until="domcontentloaded", timeout=60000)
    for _ in range(100):                                    # up to ~5 min for Sir to sign in again if the page asks
        if "signin" not in p.url and p.locator("textarea#refund-memo-to-buyer").count():
            break
        p.wait_for_timeout(3000)
    else:
        return "REFUND_PAGE_NOT_READY"
    p.wait_for_timeout(1500)
    p.locator("[id^=refund_full_amount_checkbox]").first.check()
    p.wait_for_timeout(1500)
    buyer = f"Order {oid} was cancelled before it was delivered. Your full payment is refunded to your original payment method."
    seller = f"Seller cancel from the RepairFully dashboard. NimbusPost order cancelled {str(job.get('nimbusCancelledAt'))[:19]}. Full refund, no charge. Reason: {str(job.get('reason') or '')[:80]}"
    p.locator("textarea#refund-memo-to-buyer").fill(buyer[:255])
    p.locator("textarea#refund-seller-memo").fill(seller[:255])
    p.wait_for_timeout(800)
    return "FILLED"


def open_profile():
    from playwright.sync_api import sync_playwright
    from mahika.playwright.session import CHROMIUM_PROFILE_DIR
    pw = sync_playwright().start()
    try:
        ctx = pw.chromium.launch_persistent_context(user_data_dir=str(CHROMIUM_PROFILE_DIR), headless=False, viewport={"width": 1500, "height": 950},
                                                    args=["--disable-blink-features=AutomationControlled"])
    except Exception as e:
        pw.stop()
        if re.search(r"existing browser session|ProcessSingleton|already in use|user data directory", str(e), re.I):
            raise SystemExit("PROFILE_BUSY (close the other Seller Central window / sweep, then run again)") from None
        raise
    p = ctx.pages[0] if ctx.pages else ctx.new_page()
    p.goto(SC + "/orders-v3?page=1", wait_until="domcontentloaded", timeout=60000)
    p.wait_for_timeout(8000)
    if "/ap/signin" in p.url or p.locator("#ap_email, #auth-mfa-otpcode").count():
        ctx.close(); pw.stop()
        raise SystemExit("LOGIN_REQUIRED (Sir signs in to Seller Central in the scripted window, then run again)")
    return pw, ctx, p


def work_store(col, store: str, docs: list[dict], submit: bool, reason_label: str | None) -> tuple[int, int]:
    from mobifix_sc import ensure_store, header_store
    want = STORES[store]
    pw, ctx, p = open_profile()
    ok = bad = 0
    try:
        if not ensure_store(p, want):
            log(f"STORE_MISMATCH {store}: wanted {want}, page shows {header_store(p)!r}; nothing touched, jobs stay queued")
            return 0, len(docs)
        print("STORE_OK", header_store(p), flush=True)
        for d in docs:
            oid = d["local"]["amazonRefund"]["amazonOrderId"]
            if header_store(p) != want and not ensure_store(p, want):         # re-check before EVERY order: a session can silently come back on the other store
                log(f"STORE_MISMATCH before {oid}: stopped; remaining jobs stay queued")
                bad += 1
                break
            note(col, d["_id"], "working", "Amazon script is working on it")
            st = amazon_state(p, oid)
            if st == "login":
                log("LOGIN_REQUIRED mid-run: stopped"); note(col, d["_id"], "queued", "Seller Central login expired; will retry"); bad += 1; break
            if st in ("cancelled", "refunded"):
                note(col, d["_id"], "done", f"Amazon already shows it {st}", done=True); log(f"{store} {oid}: already {st}"); ok += 1
            elif st == "unshipped":
                r = cancel_unshipped(p, oid, submit, reason_label)
                if r == "BOX_OPEN":
                    note(col, d["_id"], "needs_sir", "Cancel box is open on Amazon: pick the reason and press Cancel order")
                    log(f"{store} {oid}: cancel box open, waiting for Sir"); ok += 1
                elif r == "CLICKED":
                    good = verify_cancelled(p, oid)
                    note(col, d["_id"], "done" if good else "failed", "Cancelled on Amazon (buyer refunded by Amazon)" if good else "Clicked Cancel order but Amazon does not list it as cancelled yet; check it", done=good)
                    log(f"{store} {oid}: cancel clicked, verified={good}"); ok += int(good); bad += int(not good)
                else:
                    note(col, d["_id"], "failed", f"Cancel box: {r}"); log(f"{store} {oid}: {r}"); bad += 1
            elif st == "shipped":
                r = fill_refund_page(p, oid, d["local"]["amazonRefund"])
                if r == "FILLED":
                    note(col, d["_id"], "needs_sir", "Refund form filled (full amount): check it and press Submit refund")
                    log(f"{store} {oid}: refund form filled, waiting for Sir to press Submit"); ok += 1
                else:
                    note(col, d["_id"], "failed", f"Refund page: {r}"); log(f"{store} {oid}: {r}"); bad += 1
            else:
                note(col, d["_id"], "failed", "Order not found on this Amazon account (wrong store or not imported)"); log(f"{store} {oid}: not found / unreadable"); bad += 1
        if ok and not submit:
            print("READY: the Amazon pages above are filled or open. Sir checks each and presses the final button. Window stays open 20 min.", flush=True)
            for _ in range(400):
                if not ctx.pages:
                    break
                p.wait_for_timeout(3000)
    finally:
        try:
            ctx.close()
        except Exception:
            pass
        pw.stop()
    return ok, bad


def selftest() -> None:
    good = {"_id": "n1", "stage": "closed", "nimbus": {"status": "cancelled"}, "local": {"amazonRefund": {"store": "badeja", "amazonOrderId": "407-6963171-2769115", "nimbusCancelledAt": "x"}}}
    assert gate0(good) is None
    alive = {**good, "stage": "booked", "nimbus": {"status": "pickup_pending"}}
    assert gate0(alive) and "not cancelled" in gate0(alive)
    assert gate0({**good, "local": {"amazonRefund": {**good["local"]["amazonRefund"], "store": "other"}}}) == "job has no known store"
    assert gate0({**good, "local": {"amazonRefund": {**good["local"]["amazonRefund"], "amazonOrderId": "abc"}}}) == "job has no valid Amazon order id"
    print("selftest ok")


def main() -> int:
    sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace", line_buffering=True)
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=("list", "run", "selftest"))
    ap.add_argument("--store", choices=tuple(STORES)); ap.add_argument("--order"); ap.add_argument("--retry", action="store_true")
    ap.add_argument("--submit", action="store_true"); ap.add_argument("--reason-label")
    a = ap.parse_args()
    if a.cmd == "selftest":
        selftest(); return 0
    if a.submit and not a.reason_label:
        print("--submit needs --reason-label \"<exact option text>\" (run once without --submit to see the reasons Amazon offers)"); return 4
    col = jobs_col()
    states = ["queued"] + (["failed", "working"] if a.retry else [])
    q: dict = {"local.amazonRefund.status": {"$in": states}}
    if a.store:
        q["local.amazonRefund.store"] = a.store
    if a.order:
        q["local.amazonRefund.amazonOrderId"] = a.order
    docs = list(col.find(q))
    by_store: dict[str, list[dict]] = {}
    for d in docs:
        why = gate0(d)
        job = d["local"]["amazonRefund"]
        if why:
            print(f"SKIP {job.get('amazonOrderId')}: {why}")
            continue
        by_store.setdefault(job["store"], []).append(d)
    for s, ds in by_store.items():
        print(f"{s}: {len(ds)} job(s): " + ", ".join(x["local"]["amazonRefund"]["amazonOrderId"] for x in ds))
    if a.cmd == "list" or not by_store:
        print("nothing queued" if not by_store else "(list only: nothing done)")
        return 0
    ok = bad = 0
    for s, ds in by_store.items():                       # one store completely, then the next: the account is switched once per store
        o, b = work_store(col, s, ds, a.submit, a.reason_label)
        ok, bad = ok + o, bad + b
    print(f"RESULT: ok={ok} stopped={bad}")
    return 4 if bad else 0


if __name__ == "__main__":
    raise SystemExit(main())
