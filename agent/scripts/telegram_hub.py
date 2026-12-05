"""Sir's Telegram hub for Samvaad (bot @mahika_arun_bot): daily summary, action cards with A/B/C buttons, and Sir's taps -> approved actions.

  python agent/scripts/telegram_hub.py summary [--print]   daily summary message (what was sent, what is open and for how long, what waits on a tap)
  python agent/scripts/telegram_hub.py cards [--print]     one card per open ESCALATE case in plan.json: order, issue, options A/B/C as buttons (once per case+code)
  python agent/scripts/telegram_hub.py poll                read Sir's taps / typed letters, record them, run the approved actions
  python agent/scripts/telegram_hub.py messages [--done all|<id,id>]   Sir's typed notes saved by poll (unread ones; --done marks them read)
  python agent/scripts/telegram_hub.py serve               poll in a loop every 5 s (leave it running to get answers within seconds)
  python agent/scripts/telegram_hub.py selftest

Safety (Sir 2026-10-28): only Sir's own chat id is obeyed. A button can only trigger a whitelisted action: send an existing TEMPLATE through
`amazon_inbox_reply.py send --only <case> --approve --force-template T#` (template + facts + lint, nothing else is ever typed), re-check + send,
acknowledge, or snooze. No button refunds, cancels, approves returns, resolves, edits settings or types free text. Nothing here reads OTPs.
Taps are data: the callback must match a card this hub created, and a card is answered only once.
"""
from __future__ import annotations

import hashlib
import html
import json
import subprocess
import sys
import time
from contextlib import contextmanager
from datetime import datetime, timedelta
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "agent" / "src"))
OUT = ROOT / "data" / "mahika" / "inbox"
DEC_F = OUT / "decisions.json"
MSG_F = OUT / "sir_messages.jsonl"        # every free-text message Sir types to the bot (never dropped)
PY = sys.executable
REPLY = str(ROOT / "agent" / "scripts" / "amazon_inbox_reply.py")
CHECK = str(ROOT / "agent" / "scripts" / "amazon_inbox_check.py")

# ------------------------------------------------------------------ option table: code -> (issue in plain words, [(label, action)])
# action = ("tpl", "T16") | ("recheck_send",) | ("ack",) | ("snooze",)
ACK = ("Main khud dekhta hoon", ("ack",))
LATER = ("Baad mein yaad dilao (24h)", ("snooze",))
OPTIONS = {
    "REFUND_PENDING": ("RTO wapas aa gaya, refund baaki hai", [("Refund kar diya - buyer ko batao (T5)", ("recheck_send",)), LATER]),
    "RETURN_CLAIM_UNVERIFIED": ("customer return ka claim, refund maang raha hai", [("Return status bhejo (T16)", ("tpl", "T16")), ACK]),
    "FOLLOWUP_NEEDS_SIR": ("buyer ne hamare reply ke baad naya message likha", [("Photo/video maango (T9)", ("tpl", "T9")), ("Final default reply (T19)", ("tpl", "T19")), ACK]),
    "TRACKING_UNVERIFIED": ("buyer parcel puch raha hai, par tracker confirm nahi karta (cancelled / not found)", [ACK, LATER]),
    "DELIVERED_TRACKING_QUERY": ("order delivered hai, buyer tracking puch raha hai", [("Courier status bhejo (T3)", ("tpl", "T3")), ACK]),
    "PRESALES_OR_NO_ORDER": ("pre-sales / bina order ka message", [("Generic reply (T12)", ("tpl", "T12")), ACK]),
    "WINDOW_CROSSED": ("return/replacement window khatam", [("Window-ended reply (T10)", ("tpl", "T10")), ACK]),
    "SENSITIVE": ("legal / fraud / A-to-z wording wala message (reply nahi jayega)", [ACK, LATER]),
    "EVIDENCE_RECEIVED": ("buyer ne photo/video bheja", [("Dekh liya, main handle karta hoon", ("ack",)), LATER]),
    "ADDRESS_NDR": ("address / NDR problem", [("Nimbus NDR kar diya", ("ack",)), LATER]),
    "CANCEL_NOT_SHIPPED": ("cancel maanga, shipment abhi dispatch nahi hua", [("Cancel kar diya (Nimbus + Amazon)", ("ack",)), LATER]),
    "CANCELLED_BUT_SHIPMENT_ACTIVE": ("STOP: Amazon par cancel hai par Nimbus shipment chal rahi hai", [("Nimbus cancel kar diya", ("ack",)), LATER]),
}
DEFAULT = ("is case ko aapki zaroorat hai", [ACK, LATER])
KEYS = "ABC"
TPL_OK = {"T3", "T9", "T10", "T12", "T16", "T19"}      # whitelist for button-driven sends (no refund / cancel / dispute templates)


def options_for(code: str) -> tuple[str, list[tuple[str, tuple]]]:
    issue, opts = OPTIONS.get(code or "", DEFAULT)
    return issue, opts[:3]


def decision_id(key: str, code: str) -> str:
    return hashlib.sha1(f"{key}|{code}".encode()).hexdigest()[:8]


# ------------------------------------------------------------------ telegram
def _cfg():
    from mahika.config import settings
    return settings.telegram_bot_token, str(settings.telegram_chat_id).strip()


def tg(method: str, **params) -> dict:
    import httpx
    tok, _ = _cfg()
    r = httpx.post(f"https://api.telegram.org/bot{tok}/{method}", json=params, timeout=30.0)
    return r.json()


def split_text(text: str, limit: int = 3800) -> list[str]:
    """Split on line breaks (long lines on spaces, then hard) so no chunk exceeds Telegram's 4096-char limit."""
    out, cur = [], ""
    for ln in text.split("\n"):
        while len(ln) > limit:
            cut = ln.rfind(" ", 0, limit)
            cut = cut if cut > 0 else limit
            if cur:
                out.append(cur); cur = ""
            out.append(ln[:cut]); ln = ln[cut:].lstrip()
        if cur and len(cur) + len(ln) + 1 > limit:
            out.append(cur); cur = ln
        else:
            cur = f"{cur}\n{ln}" if cur else ln
    if cur:
        out.append(cur)
    return out or [""]


def send_long(chat: str, text: str, **kw) -> dict:
    """sendMessage that never truncates: long text goes out as several messages; reply_markup (if any) rides on the last one."""
    parts = split_text(text)
    r: dict = {"ok": False}
    for i, part in enumerate(parts):
        extra = kw if i == len(parts) - 1 else {k: v for k, v in kw.items() if k != "reply_markup"}
        r = tg("sendMessage", chat_id=chat, text=part, **extra)
        if not r.get("ok"):
            return r
    return r


@contextmanager
def poll_lock():
    from mahika.config import settings
    lf = settings.storage_root / "sessions" / ".telegram_poll.lock"
    lf.parent.mkdir(parents=True, exist_ok=True)
    h = open(lf, "a+b")
    try:
        import msvcrt
        msvcrt.locking(h.fileno(), msvcrt.LK_LOCK, 1)
        try:
            yield
        finally:
            h.seek(0); msvcrt.locking(h.fileno(), msvcrt.LK_UNLCK, 1)
    finally:
        h.close()


def offset_file() -> Path:
    from mahika.config import settings
    return settings.storage_root / "sessions" / ".telegram_update_offset"


def load_offset() -> int:
    try:
        return int(json.loads(offset_file().read_text(encoding="utf-8")).get("update_id", 0))
    except Exception:
        return 0


def save_offset(n: int) -> None:
    offset_file().parent.mkdir(parents=True, exist_ok=True)
    offset_file().write_text(json.dumps({"update_id": n, "saved_at": datetime.now().isoformat()}), encoding="utf-8")


# ------------------------------------------------------------------ decisions store
def load_dec() -> dict:
    return json.loads(DEC_F.read_text(encoding="utf-8")) if DEC_F.exists() else {}


def save_dec(d: dict) -> None:
    DEC_F.write_text(json.dumps(d, ensure_ascii=False, indent=1), encoding="utf-8")


def age_days(iso: str | None) -> str:
    try:
        d = (datetime.now() - datetime.fromisoformat(iso)).total_seconds() / 86400
        return f"{d:.0f}d" if d >= 1 else f"{d*24:.0f}h"
    except Exception:
        return "naya"


# ------------------------------------------------------------------ Sir's typed notes
def load_msgs() -> list[dict]:
    if not MSG_F.exists():
        return []
    out = []
    for ln in MSG_F.read_text(encoding="utf-8").splitlines():
        try:
            out.append(json.loads(ln))
        except ValueError:
            pass
    return out


def save_msgs(rows: list[dict]) -> None:
    MSG_F.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows), encoding="utf-8")


def store_msg(msg: dict, update_id: int) -> bool:
    """Save one free-text message from Sir (text or media caption). Returns True if newly stored."""
    text = (msg.get("text") or msg.get("caption") or "").strip()
    media = [k for k in ("photo", "video", "document", "voice", "audio", "video_note") if msg.get(k)]
    if not text and not media:
        return False
    rows = load_msgs()
    if any(r.get("update_id") == update_id for r in rows):
        return False
    rows.append({"id": f"m{update_id}", "update_id": update_id, "message_id": msg.get("message_id"),
                 "at": datetime.fromtimestamp(msg.get("date", time.time())).isoformat(timespec="seconds"),
                 "text": text, "media": media, "reply_to": (msg.get("reply_to_message") or {}).get("message_id"),
                 "status": "new"})
    save_msgs(rows)
    return True


def show_messages(done: str | None) -> int:
    rows = load_msgs()
    if done:
        ids = {r["id"] for r in rows} if done == "all" else set(done.split(","))
        n = 0
        for r in rows:
            if r["id"] in ids and r["status"] == "new":
                r["status"] = "read"; r["read_at"] = datetime.now().isoformat(timespec="seconds"); n += 1
        save_msgs(rows); print(f"marked read: {n}")
        return 0
    new = [r for r in rows if r["status"] == "new"]
    print(f"unread Sir messages: {len(new)}")
    for r in new:
        print(f"[{r['id']}] {r['at']}" + (f" (reply to card msg {r['reply_to']})" if r.get("reply_to") else "") + (f" media={','.join(r['media'])}" if r.get("media") else ""))
        print(r["text"] or "(no text)"); print()
    return 0


# ------------------------------------------------------------------ cards
# priority tiers: rank, icon, label (cards and the summary are ordered and titled by these)
TIER = {0: ("🛑", "STOP - abhi karo"), 1: ("💰", "ACTION - paisa / Nimbus"), 2: ("👀", "DEKHO aur decide karo"), 3: ("ℹ️", "CHECK - jab time ho")}
RANK = {"CANCELLED_BUT_SHIPMENT_ACTIVE": 0, "REFUND_PENDING": 1, "CANCEL_NOT_SHIPPED": 1, "ADDRESS_NDR": 1, "DELIVERY_DISPUTE_REPEAT": 1,
        "SENSITIVE": 2, "EVIDENCE_RECEIVED": 2, "RETURN_CLAIM_UNVERIFIED": 2, "FOLLOWUP_NEEDS_SIR": 2, "UNKNOWN": 2, "PRESALES_OR_NO_ORDER": 2, "LANGUAGE": 2}


def card_code(code: str) -> str:
    """The T14 send item and the later pending item are the SAME refund task: one card, one decision id."""
    return "REFUND_PENDING" if code == "RTO_STATUS_REFUND_DUE" else code


def rank_of(code: str) -> int:
    return RANK.get(card_code(code), 3)


def esc(t) -> str:
    return html.escape(str(t if t is not None else ""), quote=False)


def kb_rules(code: str) -> str:
    """Policy ids of the Samvaad knowledge bubble that govern this escalation code (shown on the card so Sir sees which rule applies)."""
    try:
        import samvaad_kb as kb
        pols: list[str] = []
        for _, (_, _, brs) in kb.INTENTS.items():
            for _, out, ps, _ in brs:
                if out.split(":")[-1] == code:
                    pols += [p for p in ps if p not in pols]
        return " · ".join(pols)
    except Exception:
        return ""


def card_text(it: dict, issue: str, opts: list, age: str = "") -> str:
    icon, label = TIER[rank_of(it["code"])]
    head = [f"{icon} <b>{esc(label)}</b>", f"<b>{esc(it['name'])}</b> · <code>{esc(it['order_no'])}</code>" + (f" · ⏰ {esc(it.get('sla'))}" if it.get("sla") == "Over SLA" else "") + (f" · khula {esc(age)}" if age and age != "naya" else "")]
    body = [f"❓ {esc(issue)}"]
    if it.get("reason"):
        body.append(f"💬 <i>{esc(it['reason'].strip()[:220])}</i>")
    rf = it.get("refund")
    if rf:
        L = ["💰 <b>Refund form (bina comma ke likho)</b>"]
        if rf.get("product"):
            L.append(f"  • Product (excluding tax): <code>{esc(rf['product'])}</code>" + (f"  ({esc(rf.get('order_product'))} - {esc(rf['charge'])})" if rf.get("charge_applies") else ""))
            L.append(f"  • Product tax: <code>{esc(rf['tax'])}</code>")
        L.append("  • Cash On Delivery portion / Payment method fee tax: form mein jo aaye woh poora")
        L.append(f"  • {esc(rf['charge_status'])}")
        L.append("  • Reason: Customer refused / undelivered (RTO), 'Customer Return' nahi")
        body.append("\n".join(L))
    if it.get("sir_action"):
        steps = [x.strip() for x in it["sir_action"].split(" | ") if x.strip() and not x.strip().startswith("FORM")][:7]
        body.append("🛠 <b>Karna hai</b>\n" + "\n".join(f"  • {esc(x[:300])}" for x in steps))
    rules = kb_rules(it["code"])
    if rules:
        body.append(f"📚 Rule: {esc(rules)}")
    body.append("\n".join(f"<b>{KEYS[i]})</b> {esc(lab)}" for i, (lab, _) in enumerate(opts)) + "\n👇 Button dabao ya A/B/C likho")
    return "\n".join(head) + "\n\n" + "\n\n".join(body)


def make_cards(print_only: bool = False) -> int:
    plan = json.loads((OUT / "plan.json").read_text(encoding="utf-8"))
    dec = load_dec(); sent = 0
    for it in sorted(plan["items"], key=lambda x: rank_of(x["code"])):
        refund_card = bool(it.get("refund")) and it["action"] in ("SEND", "ESCALATE")      # a refund due is carded the moment T14 goes out, not a run later
        if (it["action"] != "ESCALATE" and not refund_card) or it["code"] in ("WAITING_BUYER", "HOLDING_SENT"):
            continue
        code = card_code(it["code"])
        did = decision_id(it["order_no"] if refund_card else (it.get("key") or it["order_no"]), code)
        old = dec.get(did)
        if old and (old["status"] in ("pending", "queued", "done") or (old["status"] == "snoozed" and datetime.now() < datetime.fromisoformat(old["snooze_until"]))):
            continue
        issue, opts = options_for(code)
        text = card_text(it, issue, opts, age_days((old or {}).get('first_seen')))
        rec = {"id": did, "name": it["name"], "order": it["order_no"], "key": it.get("key"), "code": code, "issue": issue,
               "options": [{"k": KEYS[i], "label": lab, "action": list(act)} for i, (lab, act) in enumerate(opts)], "status": "pending",
               "created": datetime.now().isoformat(timespec="seconds"), "first_seen": (old or {}).get("first_seen") or datetime.now().isoformat(timespec="seconds")}
        if print_only:
            print(text, "\n"); continue
        kb = {"inline_keyboard": [[{"text": f"{KEYS[i]}) {lab[:28]}", "callback_data": f"d:{did}:{KEYS[i]}"}] for i, (lab, _) in enumerate(opts)]}
        r = send_long(_cfg()[1], text, reply_markup=kb, parse_mode="HTML", disable_web_page_preview=True)
        if r.get("ok"):
            rec["message_id"] = r["result"]["message_id"]; dec[did] = rec; sent += 1
        else:
            print("send failed:", str(r)[:150])
    if not print_only:
        save_dec(dec)
    print(f"cards sent: {sent}")
    return 0


# ------------------------------------------------------------------ daily summary
def make_summary(print_only: bool = False) -> int:
    """One organised message: what Samvaad did on its own today, what waits for Sir (by priority, with age), what needs attention in the system."""
    plan = json.loads((OUT / "plan.json").read_text(encoding="utf-8"))
    today = datetime.now().strftime("%Y-%m-%d")
    sent_today, closed_today = [], 0
    p = OUT / "sent_log.jsonl"
    if p.exists():
        for ln in p.read_text(encoding="utf-8").splitlines():
            try:
                r = json.loads(ln)
            except ValueError:
                continue
            if not str(r.get("at") or "").startswith(today) or r.get("dry"):
                continue
            if r.get("sent"):
                sent_today.append(f"{r.get('template') or 'RESOLVE'} · {r.get('name') or ''} <code>{esc(r.get('order_no') or '')}</code>")
            elif r.get("resolved"):
                closed_today += 1
    dec = load_dec()
    open_items = sorted([it for it in plan["items"] if it["action"] == "ESCALATE" and it["code"] != "WAITING_BUYER"], key=lambda x: rank_of(x["code"]))
    L = [f"📊 <b>Samvaad · {datetime.now():%d %b %H:%M}</b>", ""]
    L.append(f"✅ <b>Khud sambhale (aaj)</b>: {len(sent_today)} reply" + (f", {closed_today} chup-chaap band" if closed_today else ""))
    L += [f"  • {x}" for x in sent_today[:8]]
    L.append("")
    if open_items:
        over = sum(1 for it in open_items if it.get("sla") == "Over SLA")
        L.append(f"🙋 <b>Aapke liye khule: {len(open_items)}</b>" + (f"  (⏰ {over} Over SLA)" if over else ""))
        cur = None
        for it in open_items[:12]:
            rk = rank_of(it["code"])
            if rk != cur:
                cur = rk; L.append(f"{TIER[rk][0]} <b>{esc(TIER[rk][1])}</b>")
            d = dec.get(decision_id(it.get("key") or it["order_no"], it["code"])) or {}
            L.append(f"  • {esc(it['name'])} <code>{esc(it['order_no'])}</code>: {esc(options_for(it['code'])[0])} ({esc(age_days(d.get('first_seen')))})")
        if len(open_items) > 12:
            L.append(f"  ... aur {len(open_items) - 12}")
    else:
        L.append("🎉 Aapke liye koi action baaki nahi.")
    unread = [m for m in load_msgs() if m["status"] == "new"]
    if unread:
        L += ["", f"📝 Aapke {len(unread)} message abhi padhne baaki hain (agle run mein)."]
    text = "\n".join(L)
    if print_only:
        print(text); return 0
    r = send_long(_cfg()[1], text, parse_mode="HTML", disable_web_page_preview=True)
    print("SUMMARY_SENT" if r.get("ok") else "SUMMARY_NOT_SENT " + str(r)[:120])
    return 0 if r.get("ok") else 1


# ------------------------------------------------------------------ taps -> actions
def run(cmd: list[str], timeout=600) -> tuple[int, str]:
    p = subprocess.run([PY, *cmd], capture_output=True, text=True, timeout=timeout, cwd=str(ROOT), encoding="utf-8", errors="replace")
    return p.returncode, (p.stdout + p.stderr)[-600:]


def execute(rec: dict) -> str:
    """Run the whitelisted action of the chosen option. Returns a short report line for Sir."""
    act = rec["chosen_action"]; kind = act[0]; who = rec["order"] or rec["name"]
    if kind == "ack":
        rec["status"] = "done"; return "Theek hai, aap handle kar rahe ho. Ye card band."
    if kind == "snooze":
        rec["status"] = "snoozed"; rec["snooze_until"] = (datetime.now() + timedelta(hours=24)).isoformat(timespec="seconds"); return "Theek hai, 24 ghante baad phir yaad dilaunga."
    if kind == "tpl":
        if act[1] not in TPL_OK:
            rec["status"] = "done"; return f"Template {act[1]} button se allowed nahi, kuch nahi bheja."
        code, out = run([REPLY, "send", "--only", who, "--approve", "--force-template", act[1]])
    elif kind == "recheck_send":
        c1, o1 = run([CHECK], 420)
        if c1 != 0:
            rec["status"] = "queued"; return f"Inbox check nahi chala (exit {c1}), baad mein dobara try karunga."
        run([REPLY, "plan"])
        code, out = run([REPLY, "send", "--only", who])
    else:
        rec["status"] = "done"; return "Unknown action, kuch nahi kiya."
    ok = "sent=True" in out and "verified=True" in out
    if ok:
        rec["status"] = "done"; return f"Bhej diya ({act[1] if kind == 'tpl' else 'T5/status'}), verified."
    rec["status"] = "queued" if code == 3 else "failed"
    return f"Nahi gaya (exit {code}). {out.strip().splitlines()[-1][:160] if out.strip() else ''}"


def handle_choice(dec: dict, did: str, key: str, via: str) -> str | None:
    rec = dec.get(did)
    if not rec or rec["status"] != "pending":
        return None                                                  # unknown / already answered: ignore (a card is answered once)
    opt = next((o for o in rec["options"] if o["k"] == key), None)
    if not opt:
        return None
    rec["chosen"] = key; rec["chosen_action"] = opt["action"]; rec["answered_at"] = datetime.now().isoformat(timespec="seconds"); rec["via"] = via
    return execute(rec)


def poll_once() -> int:
    tok, chat = _cfg()
    handled = stored = 0
    with poll_lock():
        dec = load_dec()
        while True:                                                   # page through ALL waiting updates (100 per call)
            off = load_offset()
            r = tg("getUpdates", timeout=0, limit=100, **({"offset": off} if off else {}), allowed_updates=["message", "callback_query"])
            ups = r.get("result") or []
            if not ups:
                break
            for u in ups:
                save_offset(int(u["update_id"]) + 1)
                cq, msg = u.get("callback_query"), u.get("message")
                if cq:
                    if str((cq.get("from") or {}).get("id")) != chat:
                        continue
                    parts = (cq.get("data") or "").split(":")
                    tg("answerCallbackQuery", callback_query_id=cq["id"])
                    if len(parts) == 3 and parts[0] == "d":
                        rep = handle_choice(dec, parts[1], parts[2], "button")
                        if rep:
                            tg("sendMessage", chat_id=chat, text=f"{dec[parts[1]]['name']} ({dec[parts[1]]['order']}): {rep}"); handled += 1
                elif msg and str((msg.get("chat") or {}).get("id")) == chat:
                    if (msg.get("text") or "").strip().upper() in ("A", "B", "C"):
                        letter = msg["text"].strip().upper()
                        target = (msg.get("reply_to_message") or {}).get("message_id")
                        pend = [d for d in dec.values() if d["status"] == "pending"]
                        pick = next((d for d in pend if d.get("message_id") == target), None) or (pend[0] if len(pend) == 1 else None)
                        if pick:
                            rep = handle_choice(dec, pick["id"], letter, "text")
                            if rep:
                                tg("sendMessage", chat_id=chat, text=f"{pick['name']} ({pick['order']}): {rep}"); handled += 1
                        else:
                            tg("sendMessage", chat_id=chat, text="Kai cards khule hain: card ka button dabao, ya us card ko reply karke A/B/C likho.")
                    elif store_msg(msg, int(u["update_id"])):
                        stored += 1                                    # free text is saved; the next Samvaad run reads it
            if len(ups) < 100:
                break
        if stored:
            tg("sendMessage", chat_id=chat, text=f"{stored} message save ho gaye. Agle Samvaad run (12 pm / 6 pm) mein padh kar follow karunga.")
        save_dec(dec)
    # retry anything queued (profile was busy etc.)
    dec = load_dec()
    for rec in dec.values():
        if rec["status"] == "queued":
            rep = execute(rec)
            if rec["status"] != "queued":
                tg("sendMessage", chat_id=chat, text=f"{rec['name']} ({rec['order']}): {rep}")
    save_dec(dec)
    print(f"handled={handled} saved_messages={stored}")
    return 0


def serve() -> int:
    print("telegram_hub serve: Ctrl+C to stop")
    while True:
        try:
            poll_once()
        except Exception as e:
            print("poll error:", str(e)[:120])
        time.sleep(5)


# ------------------------------------------------------------------ selftest
def selftest() -> int:
    fails = 0
    def ck(ok, name):
        nonlocal fails; fails += not ok; print(("PASS " if ok else "FAIL ") + name)
    ck(all(len(options_for(c)[1]) <= 3 for c in list(OPTIONS) + ["X"]), "every card has at most 3 options (A/B/C)")
    ck(all(a[0] != "tpl" or a[1] in TPL_OK for _, o in OPTIONS.values() for _, a in o), "button-driven templates are all on the whitelist")
    ck(not any(a[0] not in ("tpl", "recheck_send", "ack", "snooze") for _, o in OPTIONS.values() for _, a in o), "only whitelisted action kinds exist (no refund / cancel / resolve)")
    ck(decision_id("k", "C") == decision_id("k", "C") and decision_id("k", "C") != decision_id("k", "D"), "decision id is stable per case+code")
    dec = {"x1": {"id": "x1", "name": "T", "order": "1", "status": "pending", "options": [{"k": "A", "label": "ok", "action": ["ack"]}]}}
    ck(handle_choice(dec, "nope", "A", "t") is None, "unknown card id is ignored")
    ck(handle_choice(dec, "x1", "Z", "t") is None, "unknown option letter is ignored")
    ck(handle_choice(dec, "x1", "A", "t") and dec["x1"]["status"] == "done", "A (ack) closes the card")
    ck(handle_choice(dec, "x1", "A", "t") is None, "a card is answered only once")
    rf = {"charge_applies": True, "charge": "100", "charge_status": "Rs 100 courier charge LAGEGA (x)", "product": "3393.22", "tax": "628.78", "order_product": "3493.22"}
    ct = card_text({"name": "P", "order_no": "1", "code": "RTO_STATUS_REFUND_DUE", "refund": rf, "sir_action": "REFUND DUE | FORM (x)"}, "i", [("a", ("ack",))])
    ck("3393.22" in ct and "628.78" in ct and "LAGEGA" in ct and "3,393" not in ct, "refund card shows both form figures without commas and the Rs 100 charge status")
    ck(card_code("RTO_STATUS_REFUND_DUE") == "REFUND_PENDING", "T14 send item and the pending item share one refund card")
    big = ("line of text " * 40 + "\n") * 30
    ch = split_text(big)
    ck(len(ch) > 1 and all(len(c) <= 4000 for c in ch) and "".join(ch).count("line of text") == 1200, "long text splits without losing anything or exceeding the limit")
    ck(all(len(c) <= 4000 for c in split_text("x" * 9000)) and sum(len(c) for c in split_text("x" * 9000)) == 9000, "an unbroken 9000-char line is hard-split")
    return 1 if fails else 0


if __name__ == "__main__":
    c = sys.argv[1] if len(sys.argv) > 1 else ""
    flag = "--print" in sys.argv
    sys.exit({"summary": lambda: make_summary(flag), "cards": lambda: make_cards(flag), "poll": poll_once, "serve": serve, "messages": lambda: show_messages(sys.argv[sys.argv.index("--done") + 1] if "--done" in sys.argv else None), "selftest": selftest}.get(c, lambda: (print(__doc__), 2)[1])())
