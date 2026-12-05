"""Samvaad self-improvement loop (Sir 2026-12-05: "self improving model, only ~5 of 100 replies to me").

Samvaad never rewrites its own rules unattended. It learns in three safe, reversible ways:
  1. OUTCOMES (circuit breaker): after every reply we watch what the buyer did next. A buyer who repeats himself or turns angry (abuse / legal wording) after template Tn is a "bad bounce".
     A template with >= 6 sends in 14 days and >= 50% bad bounces is PAUSED (its cases go to Sir) until the wording is fixed. Final / money templates are never paused.
  2. LESSONS: every case that still needed Sir, and every manual reply Sir typed himself, is written to lessons.jsonl (buyer words + what happened), plus a rolling autonomy figure.
     The agent reads the new lessons each run and either teaches a phrase (3) or, when a new situation needs a template, adds it to the KB + engine + a selftest (samvaad.md rule R-26).
  3. TEACH: `teach "<phrase>" --tags defect,...` stores a phrase -> tags rule in learned_phrases.json. DATA ONLY: a taught phrase can add a tag the engine already knows (never abuse / legal / swear),
     so learning can change which existing template answers, never create a new action, a new send path or a refund.

    python agent/scripts/samvaad_learn.py outcomes        # bounce rates per template, writes outcomes.json (paused list); run BEFORE `plan`
    python agent/scripts/samvaad_learn.py lessons         # after `send`: lessons.jsonl + autonomy.jsonl, prints what is new
    python agent/scripts/samvaad_learn.py teach "kab milega" --tags delay --evidence 402-1234567-1234567
    python agent/scripts/samvaad_learn.py unpause T9
    python agent/scripts/samvaad_learn.py status
    python agent/scripts/samvaad_learn.py selftest
"""
from __future__ import annotations

import json
import sys
from collections import Counter
from datetime import datetime, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import amazon_inbox_reply as air  # noqa: E402

OUT = air.OUT
EVENTS_F = OUT / "outcomes_events.jsonl"
LESSONS_F = OUT / "lessons.jsonl"
AUTONOMY_F = OUT / "autonomy.jsonl"
LEARN_LOG = OUT / "learning_log.md"
WINDOW_DAYS = 14
MIN_SENDS, BAD_RATE = 6, 0.5
SAFE_TAGS = air.VALID_TAGS - {"abuse", "legal", "swear"}


def _read_jsonl(p: Path) -> list[dict]:
    if not p.exists():
        return []
    out = []
    for line in p.read_text(encoding="utf-8").splitlines():
        try:
            out.append(json.loads(line))
        except Exception:
            pass
    return out


def _append_jsonl(p: Path, rows: list[dict]) -> None:
    if rows:
        p.parent.mkdir(parents=True, exist_ok=True)
        with p.open("a", encoding="utf-8") as f:
            for r in rows:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")


# ------------------------------------------------------------------ outcomes (pure core)
def find_bounces(sent: list[dict], cases: list[dict], now: datetime) -> list[dict]:
    """A case that is open again (the buyer wrote last) and whose order we already answered = one bounce of the template we sent last for that order."""
    out = []
    by_order: dict[str, list[dict]] = {}
    for r in sent:
        if r.get("order_no") and r.get("template"):
            by_order.setdefault(r["order_no"], []).append(r)
    for c in cases:
        msgs = [m for m in (c.get("messages") or []) if not air.is_holding(m)]
        if not msgs or air.msg_by(msgs[-1]) == "seller":
            continue
        order = air.thread_order(msgs) or (c.get("facts") or {}).get("order_no")
        prior = sorted(by_order.get(order or "", []), key=lambda r: r.get("at", ""))
        if not prior:
            continue
        rec = prior[-1]
        if c.get("key") == rec.get("key"):
            continue                                                     # the very message we answered (send failed): not a bounce
        by = [air.msg_by(m) for m in msgs]
        last_s = max((i for i, b in enumerate(by) if b == "seller"), default=-1)
        if last_s < 0:
            continue
        new_text = " ".join(air.msg_text(m) for m in msgs[last_s + 1:])
        earlier = [air.msg_text(m) for m, b in zip(msgs[:last_s], by[:last_s]) if b != "seller"]
        bad = bool(air.is_repeat(new_text, earlier) or (air.tags_of(new_text) & {"abuse", "legal", "swear"}))
        out.append({"id": f"{rec.get('key')}->{c.get('key')}", "template": rec["template"], "order": order, "at": now.isoformat(timespec="seconds"), "bad": bad})
    return out


def compute_paused(sent: list[dict], events: list[dict], now: datetime, unpaused: set[str] = frozenset()) -> tuple[dict, list[str]]:
    cutoff = (now - timedelta(days=WINDOW_DAYS)).isoformat(timespec="seconds")
    sends = Counter(r["template"] for r in sent if r.get("at", "") >= cutoff and r.get("template") and r["template"] != "T22")
    bad = Counter(e["template"] for e in events if e.get("at", "") >= cutoff and e.get("bad"))
    stats = {t: {"sends": n, "bad": bad.get(t, 0), "rate": round(bad.get(t, 0) / n, 2)} for t, n in sends.items()}
    paused = sorted(t for t, v in stats.items() if v["sends"] >= MIN_SENDS and v["rate"] >= BAD_RATE and t not in air.NEVER_PAUSED and t not in unpaused)
    return stats, paused


def cmd_outcomes() -> int:
    now = datetime.now()
    sent = [r for r in air.read_log() if r.get("sent") and not r.get("dry")]
    latest = OUT / "latest.json"
    cases = json.loads(latest.read_text(encoding="utf-8")).get("cases", []) if latest.exists() else []
    events = _read_jsonl(EVENTS_F)
    seen = {e["id"] for e in events}
    new = [b for b in find_bounces(sent, cases, now) if b["id"] not in seen]
    _append_jsonl(EVENTS_F, new)
    events += new
    prev = json.loads(air.OUTCOMES_F.read_text(encoding="utf-8")) if air.OUTCOMES_F.exists() else {}
    unp = set(prev.get("force_unpaused", []))
    stats, paused = compute_paused(sent, events, now, unp)
    air.OUTCOMES_F.write_text(json.dumps({"at": now.isoformat(timespec="seconds"), "stats": stats, "paused": paused, "force_unpaused": sorted(unp)}, indent=1), encoding="utf-8")
    for t, v in sorted(stats.items(), key=lambda kv: -kv[1]["sends"]):
        print(f"OUTCOME {t} sends={v['sends']} bad_bounces={v['bad']} ({int(v['rate'] * 100)}%)")
    for t in paused:
        print(f"TEMPLATE_PAUSED {t}: {stats[t]['bad']} of {stats[t]['sends']} replies were followed by a repeat / angry message; its cases now go to Sir until the wording is fixed (samvaad_learn.py unpause {t} after the fix)")
    if not paused:
        print("OUTCOMES_OK no template paused")
    return 0


# ------------------------------------------------------------------ lessons + autonomy
def lesson_rows(items: list[dict], cases: list[dict], seen_ids: set[str], now: datetime) -> list[dict]:
    rows = []
    by_key = {c.get("key"): c for c in cases}
    for it in items:
        if it.get("action") == "ESCALATE" and it.get("code") not in ("WAITING_BUYER", "HOLDING_SENT", "ALREADY_REPLIED"):
            lid = f"esc:{it.get('key')}:{it.get('code')}"
            if lid not in seen_ids:
                rows.append({"id": lid, "kind": "escalation", "at": now.isoformat(timespec="seconds"), "code": it.get("code"), "order": it.get("order_no"), "name": it.get("name"),
                             "buyer_text": (it.get("reason") or "")[:220], "why": (it.get("why") or "")[:200]})
    for c in cases:                                                       # Sir's own replies (not our templates): the best training pairs
        msgs = c.get("messages") or []
        by = [air.msg_by(m) for m in msgs]
        for i, (m, b) in enumerate(zip(msgs, by)):
            raw = (m.get("raw") or m.get("text") or "").strip()
            if b == "seller" and raw and not raw.startswith("Dear Customer") and len(raw) > 25 and not air.is_holding(m):
                lid = "man:" + air.sha16(raw)
                if lid in seen_ids:
                    continue
                prev = next((air.msg_text(x) for x, bb in zip(reversed(msgs[:i]), reversed(by[:i])) if bb != "seller"), "")
                rows.append({"id": lid, "kind": "manual_reply", "at": now.isoformat(timespec="seconds"), "order": air.thread_order(msgs), "buyer_text": prev[:220], "sir_reply": raw[:300]})
    return rows[:50]


def autonomy_row(items: list[dict], now: datetime) -> dict:
    n = len(items)
    sir = [i for i in items if i.get("action") == "ESCALATE" and i.get("code") not in ("WAITING_BUYER", "ALREADY_REPLIED")]
    done = [i for i in items if i.get("action") in ("SEND", "RESOLVE")]
    return {"at": now.isoformat(timespec="seconds"), "total": n, "auto": len(done), "to_sir": len(sir), "codes": dict(Counter(i.get("code") for i in sir))}


def cmd_lessons() -> int:
    now = datetime.now()
    _, items = air.build_items()
    latest = json.loads((OUT / "latest.json").read_text(encoding="utf-8")).get("cases", [])
    seen = {r["id"] for r in _read_jsonl(LESSONS_F)}
    rows = lesson_rows(items, latest, seen, now)
    _append_jsonl(LESSONS_F, rows)
    ar = autonomy_row([i for i in items if i.get("action") != "SKIP"], now)
    _append_jsonl(AUTONOMY_F, [ar])
    print(f"AUTONOMY this run: {ar['auto']} of {ar['total']} handled by Samvaad, {ar['to_sir']} for Sir {ar['codes']}")
    for r in rows[:12]:
        if r["kind"] == "escalation":
            print(f"LESSON_NEW escalation {r['code']} order {r['order']}: {r['buyer_text'][:110]!r}")
        else:
            print(f"LESSON_NEW manual_reply order {r['order']}: buyer {r['buyer_text'][:70]!r} -> Sir {r['sir_reply'][:90]!r}")
    if len(rows) > 12:
        print(f"... {len(rows) - 12} more in lessons.jsonl")
    return 0


# ------------------------------------------------------------------ teach (data only)
def teach(phrase: str, tags: list[str], evidence: str = "", path: Path | None = None, now: datetime | None = None) -> tuple[bool, str]:
    p = path or air.LEARNED_F
    ph = " ".join(phrase.lower().split())
    bad = [t for t in tags if t not in SAFE_TAGS]
    if bad:
        return False, f"tags not allowed for teaching: {bad} (allowed: {sorted(SAFE_TAGS)})"
    if not tags:
        return False, "no tags"
    if len(ph) < 8 or len(ph.split()) < 2:
        return False, "phrase too short (needs >= 8 characters and >= 2 words, so it cannot match by accident)"
    rows = json.loads(p.read_text(encoding="utf-8")) if p.exists() else []
    if any(r.get("phrase") == ph for r in rows):
        return False, "phrase already taught"
    if len(rows) >= 500:
        return False, "learned_phrases.json is full (500)"
    rows.append({"phrase": ph, "tags": sorted(set(tags)), "evidence": evidence, "at": (now or datetime.now()).isoformat(timespec="seconds")})
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(rows, ensure_ascii=False, indent=1), encoding="utf-8")
    return True, f"taught: {ph!r} -> {sorted(set(tags))}"


def cmd_teach(args: list[str]) -> int:
    if not args or "--tags" not in args:
        print('usage: samvaad_learn.py teach "<phrase>" --tags defect,refund [--evidence <order>]'); return 4
    phrase = args[0]
    tags = [t for t in args[args.index("--tags") + 1].split(",") if t]
    ev = args[args.index("--evidence") + 1] if "--evidence" in args else ""
    ok, msg = teach(phrase, tags, ev)
    print(("TAUGHT " if ok else "REFUSED ") + msg)
    if ok:
        with LEARN_LOG.open("a", encoding="utf-8") as f:
            f.write(f"- {datetime.now():%Y-%m-%d %H:%M} taught phrase {phrase!r} -> {tags} (evidence {ev or '-'})\n")
    return 0 if ok else 4


def cmd_unpause(args: list[str]) -> int:
    if not args:
        print("usage: samvaad_learn.py unpause T9"); return 4
    d = json.loads(air.OUTCOMES_F.read_text(encoding="utf-8")) if air.OUTCOMES_F.exists() else {"paused": []}
    d["paused"] = [t for t in d.get("paused", []) if t != args[0]]
    d["force_unpaused"] = sorted(set(d.get("force_unpaused", [])) | {args[0]})
    air.OUTCOMES_F.write_text(json.dumps(d, indent=1), encoding="utf-8")
    print(f"UNPAUSED {args[0]}")
    return 0


def cmd_status() -> int:
    rows = _read_jsonl(AUTONOMY_F)
    week = [r for r in rows if r["at"] >= (datetime.now() - timedelta(days=7)).isoformat(timespec="seconds")]
    tot, auto = sum(r["total"] for r in week), sum(r["auto"] for r in week)
    print(f"AUTONOMY last 7 days: {auto} of {tot} cases handled by Samvaad ({(100 * auto // tot) if tot else 100}%, target 95%)")
    o = json.loads(air.OUTCOMES_F.read_text(encoding="utf-8")) if air.OUTCOMES_F.exists() else {}
    print("paused templates:", o.get("paused") or "none")
    print("learned phrases:", len(air.learned_phrases()), "| lessons logged:", len(_read_jsonl(LESSONS_F)))
    codes = Counter()
    for r in week:
        codes.update(r.get("codes", {}))
    print("what still goes to Sir (7 days):", dict(codes.most_common(8)) or "nothing")
    return 0


# ------------------------------------------------------------------ selftest
def cmd_selftest() -> int:
    import tempfile
    fails = 0

    def chk(name, ok):
        nonlocal fails
        fails += not ok
        print(("PASS " if ok else "FAIL ") + name)
    now = datetime(2026, 12, 5, 12, 0)
    iso = lambda d: (now - timedelta(days=d)).isoformat(timespec="seconds")
    sent = [{"at": iso(1), "key": f"k{i}", "order_no": f"402-000000{i}-0000000", "template": "T9", "sent": True} for i in range(8)] + \
           [{"at": iso(1), "key": f"z{i}", "order_no": f"402-111111{i}-0000000", "template": "T3", "sent": True} for i in range(8)] + \
           [{"at": iso(1), "key": f"w{i}", "order_no": f"402-222222{i}-0000000", "template": "T21", "sent": True} for i in range(8)]
    events = [{"id": f"k{i}->n{i}", "template": "T9", "at": iso(0), "bad": i < 5} for i in range(8)] + [{"id": f"z{i}->n{i}", "template": "T3", "at": iso(0), "bad": i < 1} for i in range(8)] + \
             [{"id": f"w{i}->n{i}", "template": "T21", "at": iso(0), "bad": True} for i in range(8)]
    stats, paused = compute_paused(sent, events, now)
    chk("a template with >= 6 sends and >= 50% bad bounces is paused", paused == ["T9"])
    chk("a template with few bad bounces stays on", "T3" not in paused and stats["T3"]["rate"] == 0.12)
    chk("final templates (T21) are never paused", "T21" not in paused)
    _, paused2 = compute_paused(sent, events, now, {"T9"})
    chk("unpause is respected", paused2 == [])
    _, paused3 = compute_paused(sent[:3], events, now)
    chk("fewer than 6 sends never pauses", paused3 == [])
    # bounce detection on a synthetic case
    me = {"raw": "Dear Customer,\nRegarding order 402-0000000-0000000: x\nRegards,\nBadeja Enterprises"}
    amz = {"raw": "Dear Amazon Seller,\nReason for contact: want refund", "reason": "want refund"}
    buy = {"raw": "Hello,\nwant refund now now", "text": "want refund now now"}
    case = {"key": "new|1", "messages": [amz, me, buy], "facts": {"order_no": "402-0000000-0000000"}}
    b = find_bounces([{"at": iso(1), "key": "old|1", "order_no": "402-0000000-0000000", "template": "T9", "sent": True}], [case], now)
    chk("an open case on an order we answered is a bounce of that template", len(b) == 1 and b[0]["template"] == "T9" and b[0]["bad"])
    case2 = {**case, "key": "old|1"}
    chk("the message we answered ourselves is not a bounce", find_bounces([{"at": iso(1), "key": "old|1", "order_no": "402-0000000-0000000", "template": "T9", "sent": True}], [case2], now) == [])
    # teach rules
    with tempfile.TemporaryDirectory() as td:
        p = Path(td) / "learned.json"
        ok, _ = teach("screen kharab hai", ["defect"], "402-1", p, now)
        chk("teach stores a phrase", ok and json.loads(p.read_text(encoding="utf-8"))[0]["tags"] == ["defect"])
        chk("teach refuses abuse / legal / swear tags", not teach("will go to court now", ["abuse"], "", p, now)[0] and not teach("send legal notice", ["legal"], "", p, now)[0])
        chk("teach refuses a short or one-word phrase", not teach("kharab", ["defect"], "", p, now)[0] and not teach("ab c", ["defect"], "", p, now)[0])
        chk("teach refuses a duplicate and unknown tags", not teach("Screen  KHARAB hai", ["defect"], "", p, now)[0] and not teach("some new phrase", ["refundnow"], "", p, now)[0])
    chk("taught tags can never reach a new action: only existing safe tags", SAFE_TAGS <= air.VALID_TAGS and not SAFE_TAGS & {"abuse", "legal", "swear"})
    # lessons
    items = [{"action": "ESCALATE", "code": "UNKNOWN", "key": "a|1", "order_no": "402-1", "name": "Ravi", "reason": "some strange question", "why": "no rule matched"},
             {"action": "SEND", "code": "ETA"}, {"action": "RESOLVE", "code": "BUYER_THANKS"}, {"action": "SKIP", "code": "WAITING_BUYER"}]
    cs = [{"key": "a|1", "messages": [amz, {"raw": "Hello, I am Sir, here is the replacement process for you, please follow it", "text": "x", "by": "seller"}]}]
    rows = lesson_rows(items, cs, set(), now)
    chk("lessons: an escalation and Sir's own reply are both recorded", sorted(r["kind"] for r in rows) == ["escalation", "manual_reply"])
    chk("lessons: nothing is recorded twice", lesson_rows(items, cs, {r["id"] for r in rows}, now) == [])
    a = autonomy_row([i for i in items if i["action"] != "SKIP"], now)
    chk("autonomy row: 2 of 3 handled, 1 to Sir", (a["total"], a["auto"], a["to_sir"]) == (3, 2, 1))
    print("ALL PASS" if not fails else f"{fails} FAILED")
    return 1 if fails else 0


def main() -> int:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    cmd = sys.argv[1] if len(sys.argv) > 1 else "status"
    args = sys.argv[2:]
    table = {"outcomes": cmd_outcomes, "lessons": cmd_lessons, "status": cmd_status, "selftest": cmd_selftest, "teach": lambda: cmd_teach(args), "unpause": lambda: cmd_unpause(args)}
    if cmd not in table:
        print("usage: samvaad_learn.py outcomes | lessons | teach | unpause | status | selftest"); return 4
    return table[cmd]()


if __name__ == "__main__":
    raise SystemExit(main())
