"""Read-only recon of Seller Central > Manage Automated Responses (visible Playwright profile). Opens the Create form, dumps it, saves NOTHING."""
import io, sys, json
from pathlib import Path
sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace", line_buffering=True)
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "agent" / "src"))
from playwright.sync_api import sync_playwright
from mahika.playwright.session import CHROMIUM_PROFILE_DIR
URL = "https://sellercentral.amazon.in/messaging/seller-configurations"
with sync_playwright() as pw:
    ctx = pw.chromium.launch_persistent_context(user_data_dir=str(CHROMIUM_PROFILE_DIR), headless=False, viewport={"width": 1500, "height": 1000}, args=["--disable-blink-features=AutomationControlled"])
    p = ctx.pages[0] if ctx.pages else ctx.new_page()
    p.goto(URL, wait_until="domcontentloaded", timeout=60000); p.wait_for_timeout(10000)
    if "/ap/signin" in p.url: print("LOGIN_REQUIRED"); ctx.close(); sys.exit(2)
    print(p.evaluate("() => document.body.innerText")[:1500])
    try:
        p.get_by_text("Create New Response").first.click(timeout=8000); p.wait_for_timeout(5000)
        p.get_by_text("Select all ASINs").first.click(timeout=8000); p.wait_for_timeout(3000)
        p.mouse.wheel(0,6000); p.wait_for_timeout(2000)
        print("---- FORM ----"); print(p.evaluate("() => document.body.innerText")[-3500:])
        for i,dd in enumerate(p.locator("kat-dropdown").all()[:2]):
            dd.scroll_into_view_if_needed(); dd.click(); p.wait_for_timeout(1500)
            print("DD%d:"%i, p.evaluate("() => { const out=[]; const w=(r)=>{ for(const e of r.querySelectorAll('*')){ if(/option|item/i.test(e.tagName+(e.getAttribute('role')||'')+e.className) && e.innerText) out.push(e.innerText.trim().slice(0,60)); if(e.shadowRoot) w(e.shadowRoot);} }; w(document); return [...new Set(out)].join(' | ')}")[:900])
            p.screenshot(path=str(ROOT/("data/mahika/inbox/shots/sma_dd%d.png"%i))); p.keyboard.press("Escape")
        print(json.dumps(p.evaluate("() => [...document.querySelectorAll('input,textarea,select,kat-input,kat-textarea,kat-dropdown,kat-button,kat-radiobutton,kat-checkbox')].map(e=>({t:e.tagName,id:e.id,name:e.getAttribute('name'),ph:e.getAttribute('placeholder'),label:e.getAttribute('label'),type:e.getAttribute('type')}))"), indent=0)[:3500])
    except Exception as e: print("ERR", str(e)[:200])
    p.screenshot(path=str(ROOT/"data/mahika/inbox/shots/sma_recon.png"))
    ctx.close()
