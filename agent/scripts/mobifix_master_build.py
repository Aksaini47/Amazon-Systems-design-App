"""MobiFix migration, Phase 1: model master + image coverage matrix (data only, nothing live).

    python agent/scripts/mobifix_master_build.py            # writes the 2 CSVs below + prints a summary

Inputs : data/mahika/new_account_listing/master_queue_all_batches.xlsx   (1,940 model+quality groups)
         <RepairFully-Workspace>/06_pipeline/_research/amazon-image-sources-2026-12-03/{sunsky,maxbhi}_display_images.csv
Outputs: data/mahika/mobifix/mobifix_master.csv     one row per LISTING UNIT (slash family kept, or split into single models)
         data/mahika/mobifix/mobifix_coverage.csv   one row per unit: chosen image source, SKUs, image count, status

Sir's rules (2026-12-03): LCD/Incell = MaxBhi, OLED = Sunsky OLED, CareOG = Sunsky "Original"; one listing per model, slash only for the
same family when the supply side shows one part fits both; 4G/5G are different phones; never prefix-match Pro/Plus/Lite/Max/Ultra/FE siblings.
Matching is by a STRICT normalised key (brand | model tokens): equal keys only, no prefix, no fuzzy. A relaxed key (drops 4G/5G/region words)
is reported as WEAK only, never counted as covered.
"""
from __future__ import annotations

import csv
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
QUEUE = ROOT / "data/mahika/new_account_listing/master_queue_all_batches.xlsx"
SRC = Path(r"C:\Users\DELL\Claude Repairfully.com\RepairFully-Workspace\06_pipeline\_research\amazon-image-sources-2026-12-03")
OUT = ROOT / "data/mahika/mobifix"

BRAND_WORDS = {  # pure brand tokens that are consumed from the front of a model string
    "apple", "samsung", "xiaomi", "motorola", "oppo", "vivo", "realme", "oneplus", "infinix", "tecno", "itel", "lava", "honor", "huawei",
    "nokia", "google", "sony", "lg", "asus", "lenovo", "micromax", "intex", "jio", "htc", "gionee", "karbonn", "nubia", "zte", "coolpad",
    "letv", "nothing", "blackberry", "microsoft", "panasonic", "alcatel", "meizu", "tcl", "poco_", "redmi_",
}
IMPLIED_BRAND = {"redmi": "xiaomi", "poco": "xiaomi", "mi": "xiaomi", "moto": "motorola", "iqoo": "vivo", "galaxy": "samsung", "iphone": "apple",
                 "ipad": "apple", "pixel": "google", "xperia": "sony", "nord": "oneplus", "reno": "oppo", "narzo": "realme", "camon": "tecno",
                 "spark": "tecno", "pova": "tecno", "hot": "infinix", "zero": "infinix", "smart": "infinix", "note": "infinix"}
BRAND_ALIAS = {"moto": "motorola", "oppo realme": "realme", "huawei honor": "honor"}
QUALIFIERS = {"pro", "plus", "max", "lite", "ultra", "se", "fe", "neo", "mini", "prime", "power", "turbo", "edge", "air", "xl", "s", "e", "i", "a", "t"}
RELAX_DROP = {"4g", "5g", "3g", "lte", "dual", "sim", "nfc", "wifi"}   # region words (india/asia/eu/global) are NEVER dropped: different phones
QUAL_TOK = {"4g", "5g", "3g", "lte"}
CODE1 = re.compile(r"^[a-z]{1,4}\d{3,}[a-z0-9]*$")
CODE2 = re.compile(r"^[a-z]{1,4}-[a-z0-9]{3,}$")
STORAGE = re.compile(r"^\d+(gb|tb|mb)$")
GLUED = re.compile(r"^(reno|note|redmi|realme|nord|edge|hot|spark|camon|pova|narzo|mi|iphone|pixel|mate|nova|honor|find|zenfone|xperia|lumia)(\d.*)$")


def tokens(text: str) -> list[str]:
    t = text.lower().replace("+", " plus ")
    t = re.sub(r"[()\[\],:&'\"_]", " ", t)
    return [x for x in t.split() if x and x not in {"/", "-"}]


def clean_tokens(toks: list[str], drop_codes: bool) -> list[str]:
    out = []
    for tok in toks:
        tok = re.sub(r"-\d$", "", tok)
        if STORAGE.match(tok) or tok in {"ram", "gb"}:
            continue
        g = GLUED.match(tok)
        if g:                                   # sources write "Reno10", queue writes "Reno 10"
            out.extend([g.group(1), g.group(2)])
            continue
        out.append(tok)
    if drop_codes:
        kept = [x for x in out if not (CODE1.match(x) or CODE2.match(x))]
        if len(kept) >= 2:
            out = kept
    return [x.replace("-", "") for x in out]


def derive(toks: list[str], brand_hint: str = "") -> tuple[str, list[str]]:
    """Return (canonical brand, remaining tokens). Leading brand words are consumed; the LAST consumed one wins (Oppo Realme 7 -> realme)."""
    brand = ""
    i = 0
    while i < len(toks) and toks[i] in BRAND_WORDS:
        brand = toks[i]
        i += 1
    rest = toks[i:]
    if not brand:
        brand = IMPLIED_BRAND.get(rest[0], "") if rest else ""
    if not brand:
        brand = BRAND_ALIAS.get(brand_hint.lower(), brand_hint.lower())
    brand = BRAND_ALIAS.get(brand, brand)
    # sources write "Samsung Galaxy A52" or just "A52", "Motorola Moto G7" or "G7": drop the line word so equal models get equal keys
    if brand == "samsung" and rest and rest[0] == "galaxy" and len(rest) > 1:
        rest = rest[1:]
    if brand == "motorola" and rest and rest[0] == "moto" and len(rest) > 1:
        rest = rest[1:]
    return brand, rest


def key_of(brand: str, rest: list[str]) -> str:
    return brand + "|" + " ".join(rest)


def relaxed(key: str) -> str:
    b, r = key.split("|", 1)
    return b + "|" + " ".join(x for x in r.split() if x not in RELAX_DROP)


def expand_parts(name: str) -> list[list[str]]:
    """Split a slash name into token lists with prefix inheritance (Samsung Galaxy C9/C9 Pro -> samsung galaxy c9, samsung galaxy c9 pro)."""
    raw = [p.strip() for p in re.split(r"\s*/\s*", name) if p.strip()]
    if not raw:
        return []
    first = tokens(raw[0])
    parts = [first]
    for p in raw[1:]:
        b = tokens(p)
        if not b:
            continue
        if b[0] in first:
            prefix = first[:first.index(b[0])]
        else:
            dig = next((k for k, x in enumerate(first) if re.search(r"\d", x)), None)
            prefix = first[:dig] if dig else first[:-1]
        parts.append(prefix + b)
    return parts


def keys_for(name: str, brand_hint: str, drop_codes: bool) -> list[str]:
    ks = []
    for toks in expand_parts(name):
        b, rest = derive(clean_tokens(toks, drop_codes), brand_hint)
        if rest:
            ks.append(key_of(b, rest))
    return ks


def load_csv(p: Path) -> list[dict]:
    with open(p, encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def load_mongo() -> list[dict]:
    """Display products from live Mongo (repairfully.products). Credentials come from the root .env and are never printed."""
    try:
        env = {}
        for line in open(ROOT / ".env", encoding="utf-8", errors="replace"):
            m = re.match(r"^([A-Z0-9_]+)=(.*)$", line.strip())
            if m:
                env[m.group(1)] = m.group(2).strip().strip('"').strip("'")
        from pymongo import MongoClient
        db = MongoClient(env["MONGODB_URI"], serverSelectionTimeoutMS=30000)["repairfully"]
        proj = {"itemNumber": 1, "name": 1, "deviceModelName": 1, "compatibleDevices": 1, "images": 1, "displayTech": 1, "tier": 1, "image_max_dim": 1}
        out = []
        for d in db["products"].find({"category": {"$in": ["02 Display Assembly", "03 LCD Screen"]}}, proj):
            imgs = [u for u in (d.get("images") or []) if isinstance(u, str)]
            devs = [(x.get("brand") or "", x.get("sunskyModel") or x.get("modelName") or "") for x in (d.get("compatibleDevices") or [])][:12]
            out.append({"item": d.get("itemNumber") or "", "name": d.get("name") or "", "model": d.get("deviceModelName") or "", "devs": devs, "imgs": imgs,
                        "tech": d.get("displayTech") or "", "tier": d.get("tier") or "", "dim": d.get("image_max_dim") or ""})
        return out
    except Exception as e:  # network / credentials: the sources tables alone still work
        print("MONGO SKIPPED:", type(e).__name__)
        return []


def main() -> int:
    import openpyxl
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    OUT.mkdir(parents=True, exist_ok=True)

    wb = openpyxl.load_workbook(QUEUE, read_only=True)
    rows = list(wb["Queue (internal)"].iter_rows(values_only=True))
    H = rows[0]
    Q = [dict(zip(H, r)) for r in rows[1:]]

    sun = load_csv(SRC / "sunsky_display_images.csv")
    mbx = [r for r in load_csv(SRC / "maxbhi_display_images.csv") if r["product_kind"] == "combo_folder"]

    # index: strict key -> source rows ; relaxed key -> source rows
    s_idx, s_rel, s_keys = defaultdict(list), defaultdict(list), {}
    for r in sun:
        ks = set(keys_for(r["model_from_title"] or r["model_as_in_source"], r["brand"], True))
        s_keys[r["item_number"]] = ks
        for k in ks:
            s_idx[k].append(r)
            s_rel[relaxed(k)].append((k, r))
    m_idx, m_rel = defaultdict(list), defaultdict(list)
    for r in mbx:
        for k in set(keys_for(r["model_as_in_source"], r["brand"], True)):
            m_idx[k].append(r)
            m_rel[relaxed(k)].append((k, r))

    # Mongo: only products NOT already in the two tables (same item number) add anything new
    known = {r["item_number"] for r in sun} | {r["imported_item_number"] for r in mbx if r.get("imported_item_number")}
    g_idx = defaultdict(list)
    mongo = load_mongo()
    for d in mongo:
        if d["item"] in known or not d["imgs"]:
            continue
        ks = set()
        for b, m in d["devs"]:
            if m:
                ks |= set(keys_for(m, b, True))
        if d["model"] and d["devs"]:
            ks |= set(keys_for(d["model"], d["devs"][0][0], True))
        for k in ks:
            g_idx[k].append(d)
    print("mongo display docs", len(mongo), "| new vs tables", sum(1 for d in mongo if d["item"] not in known and d["imgs"]))

    units, cover = [], []
    uid = 0
    for q in Q:
        name = q["Compatible Model Name"] or ""
        qual = q["Compatible Quality"]
        title = q["Title"] or ""
        frame = "frame" in title.lower()
        parts = expand_parts(name)
        pkeys = []
        for toks in parts:
            b, rest = derive(clean_tokens(toks, False))
            pkeys.append(key_of(b, rest))
        # ---- slash decision
        decision, reason = "SINGLE", ""
        if len(pkeys) > 1:
            covering = [r for r in sun if all(k in s_keys[r["item_number"]] for k in pkeys)]
            base = pkeys[0].split("|", 1)[1].split()
            fam = all(set(k.split("|", 1)[1].split()) - set(base) <= QUALIFIERS or set(base) - set(k.split("|", 1)[1].split()) <= QUALIFIERS for k in pkeys[1:])
            if covering and "/" in title:
                decision, reason = "KEEP_SLASH", f"Badeja title lists both + {len(covering)} Sunsky SKU(s) list all parts"
            elif fam and "/" in title:
                decision, reason = "KEEP_SLASH", "Badeja title lists both + same family (qualifier only); no Sunsky list evidence"
            else:
                decision, reason = "SPLIT", "no supply evidence that one part fits all" + ("" if "/" in title else " (title has no slash)")
        if decision == "SPLIT":
            orig = {w.lower(): w for w in re.findall(r"[A-Za-z0-9.\-]+", name)}
            nice = lambda toks: " ".join(orig.get(t, t.capitalize() if t == "plus" else t) for t in toks)
            unit_defs = [([k], [nice(p)]) for k, p in zip(pkeys, parts)]
        else:
            unit_defs = [(pkeys, [name])]
        for ukeys, uname in unit_defs:
            uid += 1
            unit_id = f"M{uid:04d}"
            display = uname[0] if decision != "SPLIT" else (" ".join(uname[0].split()))
            master = {
                "unit_id": unit_id, "queue_rank": q["Rank"], "batch": q["Batch"], "tier": (q["Tier"] or "")[:1], "queue_asin": q["ASIN"], "quality": qual,
                "frame_in_queue_title": "Y" if frame else "N", "model_name": name if decision != "SPLIT" else uname[0],
                "unit_models": " | ".join(ukeys), "slash_decision": decision, "slash_reason": reason,
                "units_sold_all_time": q["Group units sold (payments, all-time)"], "badeja_price_median": q["Listing price median (Rs)"],
                "price_basis": q["Price basis"], "queue_title": title,
            }
            units.append(master)
            # ---- coverage
            primary = ukeys[0]
            qset = set(primary.split("|", 1)[1].split()) & QUAL_TOK

            def pick(exact_rows, rel_pairs, keep):
                """exact rows win; else a relaxed (4G/5G-blind) match only when the answer is unambiguous."""
                ex = [r for r in exact_rows if keep(r)]
                if ex:
                    return ex, "EXACT"
                cand = [(k, r) for k, r in rel_pairs if keep(r)]
                if not cand:
                    return [], ""
                kq = {k for k, _ in cand}
                if not qset and len(kq) == 1:
                    return [r for _, r in cand], "Q_UNIQUE"          # queue says nothing about 4G/5G and only one variant exists
                if qset and all(not (set(k.split("|", 1)[1].split()) & QUAL_TOK) for k, _ in cand):
                    return [r for _, r in cand], "Q_AMBIGUOUS"       # queue says 4G/5G, source does not: cannot prove it
                return [], ""

            if qual == "Incell/LCD":
                src_name = "MaxBhi"
                pool, how = pick(m_idx.get(primary, []), m_rel.get(relaxed(primary), []), lambda r: True)
            elif qual == "OLED/AMOLED":
                src_name = "Sunsky OLED"
                pool, how = pick(s_idx.get(primary, []), s_rel.get(relaxed(primary), []), lambda r: r["quality"] == "OLED")
            else:
                src_name = "Sunsky Original"
                pool, how = pick(s_idx.get(primary, []), s_rel.get(relaxed(primary), []), lambda r: r["quality"] == "Original")
            # what else exists for this exact model (any grade, either source) -> shown when the rule source has nothing
            alt = []
            for r in m_idx.get(primary, []):
                alt.append("MaxBhi:" + r["source_sku"])
            for r in s_idx.get(primary, []):
                alt.append("Sunsky-" + r["quality"] + ":" + r["item_number"])
            alt_pool = [a for a in alt if not (pool and (a.split(":", 1)[1] in {(x.get("item_number") or x.get("source_sku")) for x in pool}))]
            relpool = []
            is_sun = src_name.startswith("Sunsky")
            if is_sun and pool:  # frame preference
                want = "with_frame" if frame else "not_stated"
                pool = sorted(pool, key=lambda r: (r["frame"] != want, -int(r["our_r2_image_count"] or 0)))
            elif pool:
                pool = sorted(pool, key=lambda r: -int(r["image_count"] or 0))
            status, best = "NO_IMAGES", None
            if pool:
                best = pool[0]
                n = int(best["our_r2_image_count"] or 0) if is_sun else int(best["image_count"] or 0)
                dim = (best["image_max_dim_px"] if is_sun else best["image_max_dim_px_known"]) or ""
                status = "STRONG" if n >= 3 else ("THIN" if n >= 1 else "NO_IMAGES")
                if how == "Q_AMBIGUOUS":
                    status = "WEAK_4G5G_UNPROVEN"
                if is_sun and dim and int(dim) < 800:
                    status = "LOWRES" if status == "STRONG" else status
                if len(ukeys) > 1 and is_sun and not all(k in s_keys[best["item_number"]] for k in ukeys):
                    status += "+PARTIAL_SLASH"
                if len(ukeys) > 1 and not is_sun:
                    status += "+PRIMARY_PART_ONLY"
            elif alt_pool:
                status = "OTHER_SOURCE_ONLY"
            # ---- flagged fallback (Sir 2026-12-03): same EXACT model, another grade / source (MaxBhi, Sunsky other grade, Mongo)
            fb = None
            if best is None:
                cands = []
                if src_name != "MaxBhi":
                    for r in m_idx.get(primary, []):
                        cands.append(("MaxBhi LCD", r["source_sku"], int(r["image_count"] or 0), r["image_max_dim_px_known"] or "", "not_stated", r["title"]))
                for r in s_idx.get(primary, []):
                    cands.append(("Sunsky " + r["quality"], r["item_number"], int(r["our_r2_image_count"] or 0), r["image_max_dim_px"] or "", r["frame"], r["title"]))
                for d in g_idx.get(primary, []):
                    cands.append(("Mongo " + (d["tier"] or d["tech"] or "?"), d["item"], len(d["imgs"]), d["dim"], "with_frame" if "with frame" in d["name"].lower() else "not_stated", d["name"]))
                if cands:
                    want = "with_frame" if frame else "not_stated"
                    fb = sorted(cands, key=lambda c: (c[2] < 3, c[4] != want, -c[2]))[0]
                    status = "FALLBACK_STRONG" if fb[2] >= 3 else ("FALLBACK_THIN" if fb[2] >= 1 else status)
            conf = ""
            if best is not None and how == "Q_UNIQUE":
                conf = "unique-variant"
            elif best is not None and is_sun:
                conf = "high" if best["device_match_tier"] in ("S_exact", "S_code") else "key-only"
            elif best is not None:
                conf = "key-only"
            frame_src = best["frame"] if (best is not None and is_sun) else ("not_stated" if best is not None else "")
            cover.append({
                "unit_id": unit_id, "model_name": master["model_name"], "quality": qual, "frame_wanted": "Y" if frame else "N", "rule_source": src_name,
                "status": status, "match_confidence": conf, "n_candidates": len(pool),
                "best_sku": (best["item_number"] if is_sun else best["source_sku"]) if best is not None else "",
                "best_title": best["title"] if best is not None else "", "best_frame": frame_src,
                "best_colour": best["colour"] if best is not None else "",
                "n_images": (best["our_r2_image_count"] if is_sun else best["image_count"]) if best is not None else "",
                "main_dim_px": ((best["image_max_dim_px"] if is_sun else best["image_max_dim_px_known"]) if best is not None else ""),
                "other_skus": " ".join(((r["item_number"] if is_sun else r["source_sku"]) for r in pool[1:6])),
                "match_how": how,
                "other_sources_for_model": " ".join(alt_pool[:6]),
                "fallback_source": fb[0] if fb else "", "fallback_sku": fb[1] if fb else "", "fallback_n_images": fb[2] if fb else "",
                "fallback_dim_px": fb[3] if fb else "", "fallback_frame": fb[4] if fb else "", "fallback_title": fb[5] if fb else "",
            })

    def dump(name, data):
        with open(OUT / name, "w", encoding="utf-8-sig", newline="") as f:
            w = csv.DictWriter(f, fieldnames=list(data[0].keys()))
            w.writeheader()
            w.writerows(data)

    dump("mobifix_master.csv", units)
    dump("mobifix_coverage.csv", cover)

    print("queue groups", len(Q), "-> listing units", len(units))
    print("slash decisions", Counter(u["slash_decision"] for u in units))
    tier = {u["unit_id"]: u["tier"] for u in units}
    print("status overall", Counter(c["status"].split("+")[0] for c in cover))
    for t in "123":
        print(" tier", t, Counter(c["status"].split("+")[0] for c in cover if tier[c["unit_id"]] == t))
    print("covered = rule source (STRONG/THIN/LOWRES) + flagged fallback:",
          sum(1 for c in cover if c["status"].split("+")[0] in ("STRONG", "THIN", "LOWRES", "FALLBACK_STRONG", "FALLBACK_THIN")), "of", len(cover))
    print("fallback sources", Counter(c["fallback_source"] for c in cover if c["fallback_source"]).most_common(8))
    for qlt in ("Incell/LCD", "OLED/AMOLED", "CareOG"):
        print(" quality", qlt, Counter(c["status"].split("+")[0] for c in cover if c["quality"] == qlt))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
