"""Amazon Service Provider Network (SPN) bulk outreach from the MOBIFIX TRADERS seller account (built 2026-12-01; first run 2026-08-16 was Badeja, 30 providers).

    python agent/scripts/spn_outreach.py probe --max 3     # opens providers and logs the form state, sends NOTHING
    python agent/scripts/spn_outreach.py list              # only saves the provider names to data/mahika/spn_outreach/providers.json
    python agent/scripts/spn_outreach.py followup --first 60  # messages inside the first 60 requests (sent with the old phone): 'use 7015436711'
    python agent/scripts/spn_outreach.py run --max 150     # contacts providers one by one (sequential, one window)

Runs in the visible scripted Chrome (nimbus_track._launch profile = the Badeja login arunsaini416, which also holds MOBIFIX TRADERS). The script switches the
active account to MOBIFIX TRADERS > India first and switches back to Badeja Enterprises at the end. Never types credentials: if the profile is logged out the
script waits for Sir. Results: data/mahika/spn_outreach/results.jsonl (one line per provider: id, name, status). Providers already in the log are skipped.

Statuses: SENT (confirmation text seen), ALREADY (Amazon shows no Contact button / duplicate-contact banner: this login already contacted that provider, e.g. the
33 from 2026-08-16), UNCERTAIN (no confirmation text; check Manage Service Requests), BLOCKED (Server Busy / captcha: script stops), ERROR.
Lessons (memory feedback_spn_automation_lessons): sequential only, spacing between providers, attribute selectors, submit with force=True.
"""
from __future__ import annotations

import json
import re
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
SC = "https://sellercentral.amazon.in"
LIST_URL = SC + "/tsba/searchpage/Cataloguing"
SWITCHER = SC + "/account-switcher/default/merchantMarketplace?returnTo=%2Fhome"
OUT = ROOT / "data" / "mahika" / "spn_outreach"
RESULTS = OUT / "results.jsonl"
MESSAGE = ("Hi, we sell mobile spare parts on Amazon India and need help with our listings: getting them set up as non-returnable and reducing the referral fee, "
           "through correct listing creation and flat-file (bulk template) uploads. Please tell us how you can help, your process and your charges.")
GAP_SECONDS = 1.5
CONTACT_PHONE = "7015436711"          # "" = keep the account's own profile phone/email (+919671439013 / arunsaini416@gmail.com)


def say(*a):
    print(*a, flush=True)


def switch_account(p, name: str) -> bool:
    p.goto(SWITCHER, wait_until="domcontentloaded", timeout=60000)
    for i in range(300):                       # waits for Sir's login if needed
        if "signin" not in p.url and "Select an account" in p.evaluate("()=>document.body.innerText"):
            break
        if i == 6:
            say("WAITING: Sir logs in in this window (arunsaini416).")
        time.sleep(3)
    p.wait_for_timeout(3000)
    if f"{name} (current)".lower() in re.sub(r"\s+", " ", p.evaluate("()=>document.body.innerText")).lower():
        say("ACCOUNT", name, "already current"); return True
    try:
        p.get_by_text(name, exact=True).first.wait_for(timeout=25000)
    except Exception:
        say("account list text:", re.sub(r"\s+", " ", p.evaluate("()=>document.body.innerText"))[:200]); raise
    p.get_by_text(name, exact=True).first.click(); p.wait_for_timeout(1200)
    p.get_by_text("India", exact=True).first.click(); p.wait_for_timeout(800)
    p.get_by_role("button", name=re.compile("Select account", re.I)).first.click(timeout=10000); p.wait_for_timeout(6000)
    ok = name.lower() in re.sub(r"\s+", " ", p.evaluate("()=>document.body.innerText")).lower()
    say("ACCOUNT", name, "selected" if ok else "NOT CONFIRMED", p.url[:80])
    return ok


def collect_providers(p) -> dict:
    found: dict[str, str] = {}
    for sort in (None, "Rating", "Recent"):          # the list only exposes ~300 of 387 per ordering; the union reaches more
        try:
            collect_one(p, found, sort)
        except Exception as e:
            say("collect", sort, "failed:", str(e)[:80])
    say("PROVIDERS", len(found))
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / "providers.json").write_text(json.dumps(found, indent=0, ensure_ascii=False), encoding="utf-8")
    return found


def collect_one(p, found: dict, sort) -> None:
    p.goto(LIST_URL, wait_until="domcontentloaded", timeout=60000); p.wait_for_timeout(6000)
    if sort:
        p.get_by_role("button", name=sort, exact=True).first.click(); p.wait_for_timeout(4000)
    js = "()=>[...document.querySelectorAll('a[href*=\"provider-details\"]')].map(a=>[(a.href.match(/Cataloguing\\/([0-9a-f-]{36})/)||[])[1],a.innerText.trim().split('\\n')[0].slice(0,50)]).filter(x=>x[0])"

    def grab():
        for pid, nm in p.evaluate(js):
            found.setdefault(pid, nm)
    grab()
    for page in range(2, 80):
        before = ",".join(x[0] for x in p.evaluate(js))
        link = p.locator(f"li[data-pagenumber='{page}'] a")
        if link.count() == 0:
            nxt = p.get_by_role("link", name=re.compile(r"^Next", re.I))
            if nxt.count() == 0:
                break
            nxt.first.click()
        else:
            link.first.click()
        for _ in range(40):
            p.wait_for_timeout(250)
            now = ",".join(x[0] for x in p.evaluate(js))
            if now and now != before:
                break
        p.wait_for_timeout(400); n0 = len(found); grab()
        if len(found) == n0 and page > 40:
            break
    say("PROVIDERS after", sort or "Popularity", len(found))


def done_ids() -> set:
    if not RESULTS.exists():
        return set()
    return {json.loads(l)["id"] for l in RESULTS.read_text(encoding="utf-8").splitlines() if l.strip()}


def log(pid, name, status, note=""):
    OUT.mkdir(parents=True, exist_ok=True)
    with RESULTS.open("a", encoding="utf-8") as f:
        f.write(json.dumps({"id": pid, "name": name, "status": status, "note": note, "at": time.strftime("%Y-%m-%d %H:%M:%S")}, ensure_ascii=False) + "\n")
    say(status, name, note)


def contact_button(p):
    for loc in (p.get_by_role("button", name=re.compile(r"contact provider|contact", re.I)), p.get_by_role("link", name=re.compile(r"contact provider|contact", re.I)),
                p.locator("input[type=submit][value*=Contact i]"), p.locator("#contactProviderButton,[id*=contactProvider]")):
        try:
            if loc.count() and loc.first.is_visible():
                return loc.first
        except Exception:
            pass
    return None


def contact(p, pid: str, name: str, send: bool) -> str:
    p.goto(f"{SC}/tsba/provider-details/Cataloguing/{pid}?localeSelection=en_US&sellFrom=IN&sellIn=IN", wait_until="domcontentloaded", timeout=60000)
    p.wait_for_timeout(2500)
    title = p.title()
    if "Server Busy" in title or "Robot" in title or "Captcha" in title:
        return "BLOCKED"
    body = re.sub(r"\s+", " ", p.evaluate("()=>document.body.innerText"))
    btn = contact_button(p)
    if btn is None:
        if "recently contacted" in body or "Manage Service Requests" in body:
            return "ALREADY"
        return "ERROR:no contact button"
    btn.click(timeout=8000); p.wait_for_timeout(2000)
    det = p.locator("input[name=service-type][value='Detailed Cataloguing']")
    bas = p.locator("input[name=service-type][value='Basic Cataloguing']")
    box = det if det.count() else bas
    if box.count() == 0:
        return "ERROR:no service type"
    box.first.check(force=True)
    p.locator("textarea#serviceRequestDescription").fill(MESSAGE)
    p.locator("input[name=agreementCheck]").check(force=True)
    if CONTACT_PHONE:                                           # Sir 2026-12-01: his number instead of the account's profile phone
        p.locator("#editInfo").click(force=True); p.locator("#sellerContact").wait_for(state="visible", timeout=8000)
        p.locator("#sellerContact").fill(CONTACT_PHONE)
        got = p.locator("#sellerContact").input_value()
        if got != CONTACT_PHONE:
            return "ERROR:phone not set " + got
    info = {"submit_present": p.locator("[name=submitRequestButton]").count() > 0}
    if not send:
        return "PROBE:" + json.dumps(info)
    sub = p.locator("[name=submitRequestButton]").first
    sub.click(force=True, timeout=8000); p.wait_for_timeout(3000)
    after = re.sub(r"\s+", " ", p.evaluate("()=>document.body.innerText"))
    if re.search(r"request has been submitted|submitted your request|request submitted", after, re.I):
        return "SENT"
    if "recently contacted" in after:
        return "ALREADY"
    if "Server Busy" in p.title():
        return "BLOCKED"
    return "UNCERTAIN"


FOLLOW = OUT / "followup.jsonl"
FOLLOW_MSG = ("Please note: our contact number for this request is 7015436711. Kindly use this number to call or message us about how you can help with "
              "non-returnable listings and referral fee reduction. Thank you.")


def request_ids(p) -> dict:
    """name -> request id, read from Manage Service Requests (AWS-UI table, 5 rows per page, Next arrow)."""
    p.goto(SC + "/spnsellerdashboard/", wait_until="domcontentloaded", timeout=60000)
    p.get_by_text("View service request").first.wait_for(timeout=40000); p.wait_for_timeout(1500)
    rx = re.compile(r"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\s+(.+?)\s+(?:Yet to contact|Contacted|In progress|Completed|Cancelled|Closed|Active|Pending)")
    out: dict[str, str] = {}
    for _ in range(40):
        txt = re.sub(r"\s+", " ", p.evaluate("()=>document.body.innerText"))
        for rid, nm in rx.findall(txt):
            out.setdefault(nm.strip(), rid)
        if not out:
            say("DEBUG request page text:", txt[:500])
        nxt = p.locator("div[class*=tools-pagination] button[aria-label*=Next i]")
        if nxt.count() == 0 or nxt.first.is_disabled():
            break
        nxt.first.click(); p.wait_for_timeout(1500)
    say("REQUESTS", len(out))
    return out


def cmd_followup(p, old_names: list[str]) -> None:
    reqs = request_ids(p)
    done = {json.loads(l)["name"] for l in FOLLOW.read_text(encoding="utf-8").splitlines() if l.strip()} if FOLLOW.exists() else set()
    for nm in old_names:
        if nm in done:
            continue
        rid = reqs.get(nm)
        if not rid:
            say("no request id for", nm); continue
        p.goto(f"{SC}/spnsellerdashboard/detailPage/{rid}", wait_until="domcontentloaded", timeout=60000); p.wait_for_timeout(3500)
        try:
            ta = p.locator("kat-textarea textarea").first
            ta.fill(FOLLOW_MSG); p.wait_for_timeout(500)
            p.locator("kat-button[label='Send']").first.click(timeout=8000); p.wait_for_timeout(3000)
            ok = "7015436711" in re.sub(r"\s+", " ", p.evaluate("()=>document.body.innerText"))
            st = "SENT" if ok else "UNCERTAIN"
        except Exception as e:
            st = "ERROR:" + str(e)[:80]
        FOLLOW.parent.mkdir(parents=True, exist_ok=True)
        with FOLLOW.open("a", encoding="utf-8") as f:
            f.write(json.dumps({"name": nm, "request": rid, "status": st}) + chr(10))
        say("FOLLOWUP", st, nm)
        time.sleep(GAP_SECONDS)


def main() -> int:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    if len(sys.argv) < 2 or sys.argv[1] not in ("probe", "run", "list", "followup"):
        print(__doc__); return 2
    send = sys.argv[1] == "run"
    mx = int(sys.argv[sys.argv.index("--max") + 1]) if "--max" in sys.argv else 3
    import nimbus_track as t
    from playwright.sync_api import sync_playwright
    with sync_playwright() as pw:
        ctx = t._launch(pw); p = ctx.new_page()
        try:
            if not switch_account(p, "MOBIFIX TRADERS"):
                say("Could not confirm MOBIFIX TRADERS; stopping."); return 3
            if sys.argv[1] == "followup":
                sent = [json.loads(l) for l in RESULTS.read_text(encoding="utf-8").splitlines() if l.strip()]
                old = [x["name"] for x in sent if x["status"] == "SENT"][:int(sys.argv[sys.argv.index("--first") + 1]) if "--first" in sys.argv else 60]
                cmd_followup(p, old); return 0
            provs = collect_providers(p)
            if sys.argv[1] == "list":
                return 0
            seen = done_ids(); n = 0
            for pid, nm in provs.items():
                if pid in seen:
                    continue
                if n >= mx:
                    break
                try:
                    st = contact(p, pid, nm, send)
                except Exception as e:
                    st = "ERROR:" + str(e)[:80]
                if st.startswith("PROBE"):
                    say(st, nm)
                else:
                    log(pid, nm, st.split(":")[0], st if ":" in st else "")
                    if st == "BLOCKED":
                        say("Rate limit / Server Busy: stopping. Re-run later; finished providers are skipped."); break
                n += 1 if st != "ALREADY" else 0
                time.sleep(GAP_SECONDS)
        finally:
            try:
                switch_account(p, "Badeja Enterprises")          # leave the shared profile on Badeja, as the other scripts expect
            except Exception as e:
                say("could not switch back to Badeja:", str(e)[:80])
            time.sleep(5); ctx.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
