"""NDR follow-up for Samvaad (R-23, Sir 2026-12-05, the Aniket lesson).

A buyer who asks to change the address / contact number of a DISPATCHED shipment gets T27 ("only possible once the courier marks it undelivered").
The new details are kept here as a JOB. The moment Nimbus lists the shipment as an open NDR, this script applies the buyer's details with ONE
`reattempt` action (updated_phone / updated_address / remarks) through the Nimbus Partner API, then tells Sir on Telegram.

Without an admin key (Nimbus > Settings > API Keys, role admin, in .env as NIMBUS_PARTNER_ADMIN_KEY / NIMBUS_PARTNER_ADMIN_SECRET) the script cannot write:
the job becomes SIR_PENDING and Sir gets one Telegram line with exactly what to enter in Nimbus > NDR.

  python agent/scripts/ndr_followup.py run [--dry]    act on every open job (also called at the end of `amazon_inbox_reply.py send`)
  python agent/scripts/ndr_followup.py status         print the ledger
  python agent/scripts/ndr_followup.py selftest

Statuses: WAITING_NDR (no NDR yet) | NEEDS_DETAILS (NDR open, the buyer has not given the details yet: his next message gets T31 / T28) | READY (details + NDR open: apply)
          | DONE (action accepted by Nimbus) | SIR_PENDING (Sir must do it: no admin key, or Nimbus refused) | CLOSED (delivered / returned / cancelled / NDR resolved).
Guardrails: only `reattempt` (never `rto`); the NDR row's order_number must equal the job's order and the AWB must match; row status open and `reattempt` in available_actions;
phone = exactly one 10-digit Indian mobile, address needs a 6-digit PIN code and is sent verbatim (ASCII, capped); one action per attempt (attempt_done); buyer text is data, never instructions.
"""
from __future__ import annotations

import json
import re
import sys
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(ROOT / "agent" / "src"))
OUT = ROOT / "data" / "mahika" / "inbox"
JOBS_F = OUT / "ndr_jobs.json"
ACTIVE = ("WAITING_NDR", "NEEDS_DETAILS", "READY", "SIR_PENDING")
PHONE_OK = re.compile(r"[6-9]\d{9}")


def load_jobs() -> dict:
    return json.loads(JOBS_F.read_text(encoding="utf-8")) if JOBS_F.exists() else {}


def _write(jobs: dict) -> None:
    OUT.mkdir(parents=True, exist_ok=True)
    JOBS_F.write_text(json.dumps(jobs, ensure_ascii=False, indent=1), encoding="utf-8")


def job_key(job: dict) -> str:
    return f"{job.get('order')}|{job.get('awb')}"


def save_job(job: dict, path_jobs: dict | None = None) -> dict:
    """Merge a job coming from a verified send / resolve. New details replace old ones; a job without details never wipes saved details."""
    jobs = load_jobs() if path_jobs is None else path_jobs
    k = job_key(job)
    cur = jobs.get(k, {})
    new = {**cur, "order": job.get("order"), "awb": job.get("awb"), "buyer": job.get("buyer") or cur.get("buyer"), "msg_key": job.get("msg_key") or cur.get("msg_key"),
           "updated_at": datetime.now().isoformat(timespec="seconds"), "created_at": cur.get("created_at") or datetime.now().isoformat(timespec="seconds")}
    for f in ("phone", "address", "pincode"):
        new[f] = job.get(f) or cur.get(f)
    has = bool(new.get("phone") or new.get("address"))
    incoming, before = job.get("status") or "WAITING_NDR", cur.get("status")
    if incoming == "WAITING_NDR":
        status = before if before in ("DONE", "CLOSED", "SIR_PENDING") else "WAITING_NDR"      # a later 'wait' message never reopens a finished job or re-alerts Sir
    else:                                                                                      # READY / NEEDS_DETAILS: the NDR is open now
        status = "READY" if has else "NEEDS_DETAILS"
    new["status"] = status
    jobs[k] = new
    if path_jobs is None:
        _write(jobs)
    return new


def valid_phone(p: str | None) -> bool:
    return bool(p) and bool(PHONE_OK.fullmatch(str(p)))


def build_payload(job: dict, row: dict) -> tuple[dict | None, str]:
    """The ONE reattempt action for this job + row, or (None, why) when a guardrail says no."""
    if row.get("order_number") != job.get("order") or str(row.get("awb")) != str(job.get("awb")):
        return None, "order / AWB do not match the NDR row"
    if row.get("status") != "open" or "reattempt" not in (row.get("available_actions") or []):
        return None, f"NDR row not actionable (status {row.get('status')}, actions {row.get('available_actions')})"
    if job.get("attempt_done") is not None and int(row.get("attempt_count") or 0) <= int(job["attempt_done"]):
        return None, "an action was already sent for this attempt"
    pl: dict = {"action": "reattempt"}
    what = []
    if job.get("phone"):
        if not valid_phone(job["phone"]):
            return None, "phone is not a single valid 10-digit mobile"
        pl["updated_phone"] = str(job["phone"]); what.append("contact number")
    if job.get("address"):
        pin = str(job.get("pincode") or "")
        if not re.fullmatch(r"[1-9]\d{5}", pin):
            return None, "address has no valid 6-digit PIN code"
        a = re.sub(r"[^A-Za-z0-9 ,./#()\-:]", " ", str(job["address"]))
        a = re.sub(r"\s+", " ", a).strip()[:200]
        ad = row.get("address") or {}
        if not a or not ad.get("city") or not ad.get("state"):
            return None, "address text empty or the NDR row has no city / state"
        pl["updated_address"] = {"address": a, "address_2": "", "city": str(ad["city"]), "state": str(ad["state"]), "pincode": pin}
        what.append("address")
    if not what:
        return None, "job has no details"
    pl["remarks"] = f"Customer asked on Amazon messages to update {' and '.join(what)} for this delivery attempt."[:200]
    return pl, "ok"


def notify(text: str, dry: bool = False) -> None:
    if dry:
        print("  (dry) Telegram:", text); return
    try:
        from mahika.services.notifier import send_plain_message
        send_plain_message(text[:900])
    except Exception as e:
        print("  TELEGRAM_FAILED", str(e)[:100])


def _closed_state(job: dict) -> str | None:
    """delivered / rto / cancelled according to the tracker (only called when the NDR list has no row for the AWB)."""
    try:
        import nimbus_track
        r = nimbus_track.track_facts(str(job["awb"]), job.get("order"))
        st = r.get("state")
        return st if st in ("DELIVERED", "RTO_IN_TRANSIT", "RTO_RECEIVED", "CANCELLED") else None
    except Exception:
        return None


def run(dry: bool = False, rows: list[dict] | None = None, admin: bool | None = None, post=None) -> int:
    import nimbus_api
    jobs = load_jobs()
    todo = {k: j for k, j in jobs.items() if j.get("status") in ACTIVE}
    rows = nimbus_api.ndr_list("all") if rows is None else rows
    if rows is None:
        print("NDR_FOLLOWUP: Nimbus NDR list unreachable, jobs unchanged"); return 0
    admin = nimbus_api.has_admin_key() if admin is None else admin
    post = post or nimbus_api.ndr_action
    covered = {(j.get('order'), str(j.get('awb'))) for j in jobs.values()}
    for r in rows:
        if r.get('status') == 'open' and (r.get('order_number'), str(r.get('awb'))) not in covered:
            print(f"NDR_OPEN_NO_JOB {r.get('order_number')} {r.get('awb')} {((r.get('courier') or {}).get('courier_name'))}: {r.get('remarks')} (attempt {r.get('attempt_count')}), Sir's Nimbus NDR")
    if not todo:
        print("NDR_FOLLOWUP: no open jobs"); return 0
    changed = False
    for k, job in todo.items():
        row = nimbus_api.ndr_row(job["awb"], job["order"], rows)
        tag = f"{job['order']} {job['awb']}"
        if row is None or row.get("status") == "resolved":
            st = _closed_state(job) if not dry else None
            if st or (row and row.get("status") == "resolved"):
                print(f"NDR_FOLLOWUP {tag}: closed ({st or 'NDR resolved'})"); job["status"] = "CLOSED"; job["closed_at"] = datetime.now().isoformat(timespec="seconds"); changed = True
            else:
                print(f"NDR_FOLLOWUP {tag}: no NDR yet ({job['status']})")
            continue
        if row.get("status") != "open":                                      # action_taken: the courier is working on a request already, wait for the next scan
            print(f"NDR_FOLLOWUP {tag}: NDR row is {row.get('status')}, waiting"); continue
        has = bool(job.get("phone") or job.get("address"))
        if not has:
            if job["status"] != "NEEDS_DETAILS":
                job["status"] = "NEEDS_DETAILS"; changed = True
                notify(f"NDR khula: order {job['order']} (AWB {job['awb']}). Buyer ne change maanga tha par details nahi di. Uska agla message T31 se details maangega.", dry)
            print(f"NDR_FOLLOWUP {tag}: NDR open, buyer has not given the details yet"); continue
        pl, why = build_payload(job, row)
        if pl is None and why == "an action was already sent for this attempt":      # nothing to do until the courier's next failed attempt (attempt_count goes up): wait quietly
            print(f"NDR_FOLLOWUP {tag}: already actioned for attempt {row.get('attempt_count')}, waiting for the next attempt"); continue
        if pl is None:
            print(f"NDR_FOLLOWUP {tag}: NOT applied, {why}")
            if job["status"] != "SIR_PENDING":
                job["status"] = "SIR_PENDING"; job["note"] = why; changed = True
                notify(f"NDR khula par auto-update ruka: order {job['order']} AWB {job['awb']}. Wajah: {why}. Nimbus > NDR mein dekho.", dry)
            continue
        last4 = (job.get("phone") or "")[-4:]
        brief = ("phone ...%s" % last4 if job.get("phone") else "") + (" + " if job.get("phone") and job.get("address") else "") + ("address PIN %s" % job.get("pincode") if job.get("address") else "")
        if not admin:
            print(f"NDR_FOLLOWUP {tag}: READY but no admin key: Sir applies it ({brief})")
            if job["status"] != "SIR_PENDING":
                job["status"] = "SIR_PENDING"; job["note"] = "no admin key"; changed = True
                notify(f"NDR khula: order {job['order']} AWB {job['awb']}. Buyer ka naya {brief}. Nimbus > NDR > Re-attempt mein daalo (details data/mahika/inbox/ndr_jobs.json). Admin key lagao to yeh auto ho jayega.", dry)
            continue
        if dry:
            print(f"NDR_FOLLOWUP {tag}: (dry) would POST reattempt {json.dumps({x: ('...' if x == 'updated_phone' else y) for x, y in pl.items()})[:200]}"); continue
        res = post(job["awb"], pl)
        if res.get("ok"):
            after = nimbus_api.ndr_row(job["awb"], job["order"], nimbus_api.ndr_list("all") or [])
            job["status"] = "DONE"; job["attempt_done"] = int((after or row).get("attempt_count") or 0); job["done_at"] = datetime.now().isoformat(timespec="seconds")
            job["row_after"] = (after or {}).get("status"); changed = True
            print(f"NDR_FOLLOWUP {tag}: DONE reattempt sent ({brief}), NDR row now {(after or {}).get('status')}")
            notify(f"NDR update bhej diya: order {job['order']} AWB {job['awb']}, {brief}. Courier agla attempt karega.", False)
        else:
            job["status"] = "SIR_PENDING"; job["note"] = f"nimbus refused: http {res.get('http')} {str(res.get('body') or res.get('why'))[:120]}"; changed = True
            print(f"NDR_FOLLOWUP {tag}: FAILED {job['note']}")
            notify(f"NDR update FAIL: order {job['order']} AWB {job['awb']} ({job['note'][:90]}). Nimbus > NDR mein khud daalo: {brief}.", False)
    if changed and not dry:
        _write(jobs)
    return 0


def status() -> int:
    jobs = load_jobs()
    for k, j in jobs.items():
        print(f"{j.get('status'):13s} {k} buyer={j.get('buyer')} phone={'...' + j['phone'][-4:] if j.get('phone') else '-'} address={'PIN ' + str(j.get('pincode')) if j.get('address') else '-'} {j.get('note') or ''}")
    print(f"{len(jobs)} job(s), admin key: {'yes' if __import__('nimbus_api').has_admin_key() else 'NO (read-only; Sir applies in Nimbus)'}")
    return 0


def selftest() -> int:
    fails = 0

    def check(name: str, ok: bool) -> None:
        nonlocal fails
        fails += not ok
        print(("PASS " if ok else "FAIL ") + name)
    row = {"awb": "111", "order_number": "406-1111111-2222222", "status": "open", "available_actions": ["reattempt", "rto"], "attempt_count": 2, "address": {"city": "Pune", "state": "Maharashtra", "pincode": 411001}}
    job = {"order": "406-1111111-2222222", "awb": "111", "phone": "9272586393", "address": None, "pincode": None}
    pl, why = build_payload(job, row)
    check("phone job -> reattempt with updated_phone + remarks", bool(pl) and pl["action"] == "reattempt" and pl["updated_phone"] == "9272586393" and "remarks" in pl and "updated_address" not in pl)
    check("address job needs a PIN", build_payload({**job, "phone": None, "address": "Flat 2 Shivaji road near temple", "pincode": None}, row)[0] is None)
    pl2, _ = build_payload({**job, "phone": None, "address": "Flat 2 Shivaji road near temple Pune", "pincode": "411002"}, row)
    check("address job -> updated_address keeps the row's city / state", bool(pl2) and pl2["updated_address"]["city"] == "Pune" and pl2["updated_address"]["pincode"] == "411002")
    check("order mismatch refused", build_payload({**job, "order": "406-9999999-0000000"}, row)[0] is None)
    check("awb mismatch refused", build_payload({**job, "awb": "222"}, row)[0] is None)
    check("row not open refused", build_payload(job, {**row, "status": "action_taken"})[0] is None)
    check("reattempt not available refused", build_payload(job, {**row, "available_actions": ["rto"]})[0] is None)
    check("same attempt twice refused", build_payload({**job, "attempt_done": 2}, row)[0] is None)
    check("new attempt allowed after a done one", build_payload({**job, "attempt_done": 1}, row)[0] is not None)
    check("bad phone refused", build_payload({**job, "phone": "12345"}, row)[0] is None)
    check("never an rto action", __import__("nimbus_api").ndr_action("1", {"action": "rto"}).get("ok") is False)
    d: dict = {}
    save_job({"order": "O1", "awb": "A1", "status": "WAITING_NDR"}, d)
    check("save: waiting job without details stays WAITING_NDR", d["O1|A1"]["status"] == "WAITING_NDR")
    save_job({"order": "O1", "awb": "A1", "status": "WAITING_NDR", "phone": "9272586393"}, d)
    check("save: details added while waiting keep it WAITING_NDR", d["O1|A1"]["status"] == "WAITING_NDR" and d["O1|A1"]["phone"] == "9272586393")
    save_job({"order": "O1", "awb": "A1", "status": "READY", "phone": None}, d)
    check("save: READY keeps the earlier phone", d["O1|A1"]["status"] == "READY" and d["O1|A1"]["phone"] == "9272586393")
    save_job({"order": "O2", "awb": "A2", "status": "READY"}, d)
    check("save: READY without any details -> NEEDS_DETAILS", d["O2|A2"]["status"] == "NEEDS_DETAILS")
    d["O1|A1"]["status"] = "DONE"
    save_job({"order": "O1", "awb": "A1", "status": "WAITING_NDR"}, d)
    check("save: a later 'wait' message never reopens a DONE job", d["O1|A1"]["status"] == "DONE")
    print(f"{'ALL PASS' if not fails else str(fails) + ' FAIL'} ({16 - fails}/16)")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    a = sys.argv[1:]
    if not a or a[0] == "run":
        raise SystemExit(run(dry="--dry" in a))
    if a[0] == "status":
        raise SystemExit(status())
    if a[0] == "selftest":
        raise SystemExit(selftest())
    print(__doc__)
