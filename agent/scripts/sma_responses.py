"""Amazon SMA 'Manage Automated Responses' helper (visible Playwright profile, Sir 2026-11-01).
  list              -> show existing responses (read-only)
  create --topic T  -> create ONE response from agent/samvaad_kb/sma_responses.json for the top-contacted ASINs (max 10)
Text is fixed in the JSON (lint-checked below); this script never invents text, never logs in. Exit 2 = login required."""
import argparse, io, json, re, sys
from pathlib import Path
sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace", line_buffering=True)
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "agent" / "src"))
URL = "https://sellercentral.amazon.in/messaging/seller-configurations"
DATA = ROOT / "agent" / "samvaad_kb" / "sma_responses.json"
NAME_OK = re.compile(r"^[A-Za-z0-9_\- ]+$")   # Amazon rejects any other character in the response name
BANNED = re.compile(r"https?://|www\.|@|\.com\b|\b\d{10}\b|refund|discount|compensat|review|rating|fraud|legal|police|[^\x00-\x7f]", re.I)

def load():
    items = json.loads(DATA.read_text(encoding="utf-8"))["responses"]
    for r in items:
        bad = BANNED.search(r["text"])
        if bad: raise SystemExit(f"LINT_FAILED {r['name']}: {bad.group(0)!r}")
        if not NAME_OK.match(r["name"]): raise SystemExit(f"BAD_NAME {r['name']}")
        if len(r["text"]) > 4000: raise SystemExit(f"TOO_LONG {r['name']}")
    return items

def main() -> int:
    ap = argparse.ArgumentParser(); ap.add_argument("cmd", choices=["list", "create", "lint"]); ap.add_argument("--topic"); ap.add_argument("--when")
    a = ap.parse_args(); items = load()
    if a.cmd == "lint": print(f"OK {len(items)} responses pass lint"); return 0
    from playwright.sync_api import sync_playwright
    from mahika.playwright.session import CHROMIUM_PROFILE_DIR
    with sync_playwright() as pw:
        ctx = pw.chromium.launch_persistent_context(user_data_dir=str(CHROMIUM_PROFILE_DIR), headless=False, viewport={"width": 1500, "height": 1000}, args=["--disable-blink-features=AutomationControlled"])
        p = ctx.pages[0] if ctx.pages else ctx.new_page()
        p.goto(URL, wait_until="domcontentloaded", timeout=60000); p.wait_for_timeout(10000)
        if "/ap/signin" in p.url: print("LOGIN_REQUIRED"); ctx.close(); return 2
        if a.cmd == "list":
            print(p.evaluate("() => document.body.innerText").split("Manage Automated Responses", 1)[-1][:2500]); ctx.close(); return 0
        r = next((x for x in items if x["topic"].lower().startswith((a.topic or "").lower()) and a.topic), None)
        if not r: print("UNKNOWN_TOPIC", [x["topic"] for x in items]); ctx.close(); return 4
        p.get_by_text("Create New Response").first.click(timeout=8000); p.wait_for_timeout(5000)
        p.get_by_text(r["topic"], exact=True).first.click(timeout=5000)             # topic chip filters the top-contacted list
        try: p.get_by_text("Select all ASINs").first.click(timeout=5000)
        except Exception:                                                            # no contacted ASINs for this topic: fall back to the Top 10 list
            p.get_by_text("Top 10 ASINs", exact=True).first.click(timeout=5000); p.wait_for_timeout(2000)
            p.get_by_text("Select all ASINs").first.click(timeout=5000)
        p.wait_for_timeout(2000)
        p.locator("kat-input[placeholder^='Enter a name'] input").first.fill(r["name"])
        dds = p.locator("kat-dropdown"); dds.nth(0).scroll_into_view_if_needed(); dds.nth(0).click(); p.wait_for_timeout(800)
        p.get_by_text(r["topic"], exact=True).last.click(); p.wait_for_timeout(800)
        dds.nth(1).scroll_into_view_if_needed(); dds.nth(1).click(); p.wait_for_timeout(800)
        p.screenshot(path=str(ROOT / "data/mahika/inbox/shots/sma_when.png"))
        if a.when: p.get_by_text(a.when, exact=True).last.click(); p.wait_for_timeout(800)
        else: print("PICK --when (see sma_when.png)"); ctx.close(); return 5
        p.locator("kat-textarea textarea").first.fill(r["text"]); p.keyboard.press("Tab"); p.wait_for_timeout(1500)
        p.screenshot(path=str(ROOT / "data/mahika/inbox/shots/sma_before_create.png"))
        p.on("response", lambda rs: print("NET", rs.request.method, rs.status, rs.url[:110], (rs.text()[:300] if rs.request.method == "POST" else "")) if rs.request.method in ("POST", "PUT") else None)
        p.locator("kat-button[label='Create']").last.scroll_into_view_if_needed(); p.wait_for_timeout(1500); p.locator("kat-button[label='Create']").last.click(timeout=10000); p.wait_for_timeout(6000)
        p.evaluate("() => window.scrollTo(0,0)"); p.screenshot(path=str(ROOT / "data/mahika/inbox/shots/sma_after_create.png")); print("CREATED" if "Create Automated Responses" not in p.evaluate("() => document.body.innerText") else "STILL_ON_FORM", r["name"], "|", [l for l in p.evaluate("() => document.body.innerText").splitlines() if re.search(r"error|invalid|unable|failed|must|already", l, re.I)][:4]); ctx.close()
    return 0

if __name__ == "__main__":
    sys.exit(main())
