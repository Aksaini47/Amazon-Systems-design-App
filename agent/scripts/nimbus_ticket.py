"""Raise a Nimbuspost escalation ticket (Support > Escalations > Create Ticket) from the saved browser session.

Built 2026-11-30 (tickets #701452 / #701453 / #701454). Usable by Sir's chat or the Samvaad agent.

    python agent/scripts/nimbus_ticket.py raise --category Shipment --sub "RTO Delivery Dispute" --awbs 4218630758636,76522318250 --desc "text, 10-1000 chars"
    python agent/scripts/nimbus_ticket.py raise ... --submit        # also clicks the final Create Ticket button (only when Sir said "create karo")
    python agent/scripts/nimbus_ticket.py list-sub                   # re-reads the sub-category options of every category into the map JSON
    python agent/scripts/nimbus_ticket.py map                        # prints the category -> sub-category map

Without --submit the form is filled and the window stays open (30 min) so Sir presses Create Ticket himself.
Login: the Nimbus session is cookie-based inside the persistent Playwright profile (nimbus_track._launch). If the window shows the sign-in page,
the script waits up to 20 min for Sir to log in; it never types credentials. Never force-kill the browser (that drops the session cookies).

Reason -> category / sub-category (pick the first that fits; the form needs BOTH):
  RTO with no delivery attempt / no NDR, or RTO the courier did not explain ... Shipment / RTO Delivery Dispute
  RTO stuck, not reaching us                                                ... Shipment / RTO Stuck in Transit
  forward shipment stuck / not moving                                       ... Shipment / Forward Stuck in Transit
  courier says delivered but buyer says no / wrong delivery                 ... Shipment / Forward Delivery Dispute
  need proof of delivery (POD, signature, photo)                            ... Shipment / Proof of Delivery
  ask for another delivery attempt                                          ... Shipment / Re-attempt
  tracking status differs from the courier's                                ... Shipment / Status Mismatch
  stop / hold a shipment, or RTO instruction                                ... Shipment / Hold Shipment, Shipment / RTO Instruction
  pickup not done / delayed                                                 ... Pickup (no sub-category)
  panel or API error                                                        ... Technical (no sub-category)

Form rules (verified 2026-11-30): AWBs max 50 (space/comma/newline separated), description 10-1000 characters, attachments optional (10 files, 25 MB).
Nimbus splits one submission into one ticket per courier (3 tickets for Delhivery + Xpressbees + Bluedart AWBs).
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
MAP_FILE = ROOT / "agent" / "samvaad_kb" / "nimbus_ticket_map.json"
URL = "https://app.nimbuspost.com/escalation"
DEFAULT_MAP = {
    "Shipment": ["Proof of Delivery", "Re-attempt", "Self Collect / Branch Address", "Forward Stuck in Transit", "Forward Delivery Dispute", "RTO Stuck in Transit",
                 "RTO Delivery Dispute", "Hold Shipment", "RTO Instruction", "Change Payment Type", "Reverse Pickup Delivery Query", "Reverse Pickup Delivery Issue",
                 "Status Mismatch", "Other"],
    "Pickup": [],         # no sub-category dropdown for Pickup / Technical (verified 2026-11-30)
    "Technical": [],
}


def load_map() -> dict:
    try:
        return json.loads(MAP_FILE.read_text(encoding="utf-8"))
    except Exception:
        return DEFAULT_MAP


def wait_for_form(p, minutes: int = 20) -> None:
    """Open the escalation page and wait until the ticket list (Create Ticket button) is visible; waits for Sir's login if needed."""
    p.goto(URL, wait_until="domcontentloaded", timeout=60000)
    announced = False
    for _ in range(minutes * 20):
        try:
            if "Create Ticket" in p.evaluate("()=>document.body.innerText"):
                p.wait_for_timeout(4000)
                return
        except Exception:
            pass
        if not announced and _ > 5:
            print("WAITING: Nimbus login needed in this window (Sir logs in himself).", flush=True); announced = True
        time.sleep(3)
    raise SystemExit("LOGIN_TIMEOUT")


def open_modal(p) -> None:
    p.get_by_role("button", name=re.compile("Create Ticket", re.I)).first.click(timeout=30000); p.wait_for_timeout(2500)


def pick_category(p, category: str) -> None:
    p.get_by_role("button", name=re.compile("Select category", re.I)).first.click(); p.wait_for_timeout(1200)
    p.get_by_role("button", name=category, exact=True).last.click(); p.wait_for_timeout(1000)


def sub_options(p) -> list[str]:
    if p.get_by_role("button", name=re.compile("Select Subcategory", re.I)).count() == 0:
        return []                                                    # category without sub-categories (Pickup, Technical)
    p.get_by_role("button", name=re.compile("Select Subcategory", re.I)).first.click(); p.wait_for_timeout(1200)
    opts = p.evaluate("()=>[...document.querySelectorAll('button,li,[role=option],[role=menuitem]')].filter(e=>e.offsetParent).map(e=>(e.innerText||'').replace(/\\s+/g,' ').trim()).filter(x=>x&&x.length<80)")
    return opts


def cmd_list_sub() -> int:
    import nimbus_track as t
    from playwright.sync_api import sync_playwright
    out = {}
    with sync_playwright() as pw:
        ctx = t._launch(pw); p = ctx.new_page(); wait_for_form(p)
        for cat in ("Shipment", "Pickup", "Technical"):
            open_modal(p); pick_category(p, cat)
            opts = sub_options(p)
            i = opts.index("Select Subcategory") if "Select Subcategory" in opts else -1
            j = opts.index("browse from your computer") if "browse from your computer" in opts else len(opts)
            out[cat] = opts[i + 1:j] if i >= 0 else []
            print(cat, "->", out[cat], flush=True)
            p.get_by_role("button", name="Cancel", exact=True).last.click(); p.wait_for_timeout(1000)
        MAP_FILE.parent.mkdir(parents=True, exist_ok=True)
        MAP_FILE.write_text(json.dumps(out, indent=1, ensure_ascii=False), encoding="utf-8")
        print("saved", MAP_FILE); ctx.close()
    return 0


def cmd_raise(a) -> int:
    awbs = [x for x in re.split(r"[\s,]+", a.awbs) if x]
    desc = a.desc.strip()
    if not (1 <= len(awbs) <= 50) or not (10 <= len(desc) <= 1000):
        print(f"BAD INPUT: awbs={len(awbs)} (1-50), desc={len(desc)} chars (10-1000)"); return 2
    m = load_map()
    if a.category not in m:
        print("unknown category", a.category, list(m)); return 2
    if m[a.category] and a.sub not in m[a.category]:
        print("unknown sub-category for", a.category, m[a.category]); return 2
    if m[a.category] and not a.sub:
        print("this category needs --sub", m[a.category]); return 2
    import nimbus_track as t
    from playwright.sync_api import sync_playwright
    with sync_playwright() as pw:
        ctx = t._launch(pw); p = ctx.new_page(); wait_for_form(p); open_modal(p); pick_category(p, a.category)
        if m[a.category]:
            p.get_by_role("button", name=re.compile("Select Subcategory", re.I)).first.click(); p.wait_for_timeout(1200)
            p.get_by_text(a.sub, exact=True).last.click(); p.wait_for_timeout(800)
        p.locator("#ticket-awbs").fill(" ".join(awbs)); p.locator("#ticket-awbs").press("Tab")
        p.locator("#ticket-description").fill(desc); p.wait_for_timeout(800)
        if a.attach:
            p.locator("input[type=file]").first.set_input_files(a.attach); p.wait_for_timeout(1500)
        btn = p.get_by_role("button", name=re.compile("^Create Ticket$")).last
        state = {"category": a.category, "sub": a.sub, "awbs": len(awbs), "desc_chars": len(desc), "create_enabled": not btn.is_disabled()}
        print("FORM", json.dumps(state), flush=True)
        if a.submit:
            if btn.is_disabled():
                print("Create Ticket is disabled (category/sub-category/AWBs/description missing)"); return 3
            btn.click(timeout=10000); p.wait_for_timeout(12000)          # Sir 2026-11-30: wait 5-10 s after the click, never close the window straight away
            txt = re.sub(r"\s+", " ", p.evaluate("()=>document.body.innerText"))
            ids = re.findall(r"#(\d{5,7})", txt.split("New tickets")[-1]) if "New tickets" in txt else []
            print("TICKETS", json.dumps({"ids": ids, "raised": "Ticket raised" in txt}), flush=True)
            p.wait_for_timeout(8000); ctx.close(); return 0 if ids else 4
        print("READY: Sir checks the form and presses Create Ticket (window stays open 30 min).", flush=True)
        for _ in range(600):
            if not ctx.pages:
                break
            time.sleep(3)
        try:
            ctx.close()
        except Exception:
            pass
    return 0


def main() -> int:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("raise"); r.add_argument("--category", required=True); r.add_argument("--sub", default=""); r.add_argument("--awbs", required=True)
    r.add_argument("--desc", required=True); r.add_argument("--attach", nargs="*"); r.add_argument("--submit", action="store_true")
    sub.add_parser("list-sub"); sub.add_parser("map")
    a = ap.parse_args()
    if a.cmd == "map":
        print(json.dumps(load_map(), indent=1, ensure_ascii=False)); return 0
    return cmd_list_sub() if a.cmd == "list-sub" else cmd_raise(a)


if __name__ == "__main__":
    raise SystemExit(main())
