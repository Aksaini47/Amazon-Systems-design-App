"""MobiFix: build the SEARCH-TERMS partial-update flat file (Sir 2026-12-03: search terms are never in the create file).

    python -P agent/scripts/mobifix_search_terms_build.py data/mahika/mobifix/pilot_check/pilot_asins.csv [out_stem]
    python -P agent/scripts/mobifix_search_terms_build.py <csv> <out_stem> --brand RepairFully   # brand+manufacturer partial update instead (no search terms)
    python -P agent/scripts/mobifix_search_terms_build.py <csv with unit_id,sku,image_plan> <out_stem> --images  # main + other image URLs partial update (BLANK units skipped)

Input : csv with at least sku, model_name, quality  (pilot_asins.csv, or wave listing_rows via --rows-csv style: sku, model, quality)
Output: data/mahika/mobifix/flatfile/PHONE_ACCESSORY_mobifix_searchterms_<stem>.xlsm  (MobiFix template, rows 7+ = Edit (Partial Update), only SKU + type + action + generic_keyword)
Rules : <=249 bytes per row; no brand/trademark words that Amazon flags (iPhone/Apple); no 'original/genuine' claims;
        words already in the title are skipped (Amazon indexes the title anyway), so the terms add NEW words + compact model forms.
"""
from __future__ import annotations

import csv
import re
import sys
from pathlib import Path

import openpyxl

ROOT = Path(__file__).resolve().parents[2]
D = ROOT / "data/mahika/mobifix"
MF_TEMPLATE = D / "template_download/PHONE_ACCESSORY_mobifix_template_2026-12-03.xlsm"
BANNED = re.compile(r"(iphone|apple|ipad|original|genuine|oem|super)", re.I)   # substring on purpose: iphone6 must be caught too
APPLE_CODES = {  # public Apple model numbers (A-codes), used instead of the flagged brand words
    "iphone 5s": "A1453 A1457 A1518 A1528 A1530 A1533", "iphone 6": "A1549 A1586 A1589", "iphone 6s": "A1633 A1688 A1700",
}
GENERIC = "digitizer touchscreen panel assembly spare part front glass mobile phone lcd screen folder"


def quality_words(q: str) -> str:
    ql = q.lower()
    if "oled" in ql:
        return "amoled"
    if "lcd" in ql or "incell" in ql or "tft" in ql:
        return "incell tft"
    return ""


def terms(model: str, quality: str) -> str:
    low = model.strip().lower()
    base = re.sub(r"^apple\s+", "", low)
    parts: list[str] = []
    if base in APPLE_CODES:
        parts.append(APPLE_CODES[base].lower())            # A-codes instead of the flagged brand words
    else:
        short = re.sub(r"^(samsung galaxy|samsung|oppo|vivo|realme|redmi|xiaomi|poco|oneplus|google|motorola|moto|asus)\s+", "", low).strip()
        if short.replace(" ", "").isdigit() or len(short) < 3:
            short = low                                    # bare number: keep the brand (realme 6, oneplus 7)
        short = re.sub(r"[()]", "", short)
        parts += [short, re.sub(r"[^a-z0-9]", "", short), re.sub(r"[^a-z0-9]", "", low)]
    parts += [quality_words(quality), GENERIC]
    seen, out = set(), []
    for tok in " ".join(parts).split():
        if BANNED.search(tok) or tok in seen:
            continue
        seen.add(tok)
        out.append(tok)
    s = " ".join(out)
    while len(s.encode("utf-8")) > 249:
        s = s.rsplit(" ", 1)[0]
    return s


def image_urls() -> dict[str, list[str]]:
    out: dict[str, list[tuple[int, str]]] = {}
    for r in csv.DictReader(open(D / "mobifix_image_urls.csv", encoding="utf-8-sig")):
        out.setdefault(r["unit_id"], []).append((int(r["pos"]), r["url"]))
    return {u: [x for _, x in sorted(v)] for u, v in out.items()}


CONTACT = "RepairFully Solutions, Ward No. 03, Bhora Road, Near Axis Bank, Pataudi, Gurugram, Haryana - 122503"   # Sir 2026-12-04: new firm name


def main(src: str, stem: str | None, brand: str | None = None, images: bool = False, contact: bool = False) -> int:
    rows = list(csv.DictReader(open(src, encoding="utf-8-sig")))
    name_col = "model_name" if "model_name" in rows[0] else "model"
    stem = stem or Path(src).stem
    wb = openpyxl.load_workbook(MF_TEMPLATE, keep_vba=False)
    ws = wb["Template"]
    attr = [c.value for c in ws[5]]
    col = {a: i for i, a in enumerate(attr) if a}
    c_kw = [i for a, i in col.items() if a.startswith("generic_keyword[")][0]
    c_brand = [i for a, i in col.items() if a.startswith("brand[")][0]
    c_manuf = [i for a, i in col.items() if a.startswith("manufacturer[")][0]
    c_contact = [[i for a, i in col.items() if a.startswith(p + "#") or a.startswith(p + "[")][0]
                 for p in ("importer_contact_information", "packer_contact_information", "rtip_manufacturer_contact_information")]
    if ws.max_row >= 7:
        ws.delete_rows(7, ws.max_row - 6)
    out_rows = []
    urls = image_urls() if images else {}
    if images:
        c_main = [i for a, i in col.items() if a.startswith("main_product_image_locator[")][0]
        c_oth = [[i for a, i in col.items() if a.startswith(f"other_product_image_locator_{k}[")][0] for k in range(1, 10)
                 if any(a.startswith(f"other_product_image_locator_{k}[") for a in col)]
        rows = [r for r in rows if r.get("image_plan", "OWN") != "BLANK" and urls.get(r["unit_id"])]
    for n, r in enumerate(rows):
        t = terms(r[name_col], r.get("quality", ""))
        ws.cell(row=7 + n, column=col["contribution_sku#1.value"] + 1).value = r["sku"]
        ws.cell(row=7 + n, column=col["product_type#1.value"] + 1).value = "PHONE_ACCESSORY"
        ws.cell(row=7 + n, column=col["::record_action"] + 1).value = "Edit (Partial Update)"
        if images:
            u = urls[r["unit_id"]]
            ws.cell(row=7 + n, column=c_main + 1).value = u[0]
            for k, ci in enumerate(c_oth):
                ws.cell(row=7 + n, column=ci + 1).value = u[k + 1] if k + 1 < len(u) else None
            t = f"{len(u)} images"
        elif contact:
            for ci in c_contact:
                ws.cell(row=7 + n, column=ci + 1).value = CONTACT
            t = CONTACT
        elif brand:
            ws.cell(row=7 + n, column=c_brand + 1).value = brand
            ws.cell(row=7 + n, column=c_manuf + 1).value = brand
            t = brand
        else:
            ws.cell(row=7 + n, column=c_kw + 1).value = t
        out_rows.append((r["sku"], t))
    out = D / f"flatfile/PHONE_ACCESSORY_mobifix_{'images' if images else 'contact' if contact else 'brand' if brand else 'searchterms'}_{stem}.xlsm"
    out.parent.mkdir(parents=True, exist_ok=True)
    wb.save(out)
    bad = [s for s, t in out_rows if BANNED.search(t) or len(t.encode()) > 249 or not t]
    for s, t in out_rows:
        print(s, "|", t)
    print("rows", len(out_rows), "| problems", bad, "|", out)
    return 1 if bad else 0


if __name__ == "__main__":
    img = "--images" in sys.argv
    con = "--contact" in sys.argv
    a = [x for x in sys.argv[1:] if x not in ("--brand", "--images", "--contact")]
    br = sys.argv[sys.argv.index("--brand") + 1] if "--brand" in sys.argv else None
    if br:
        a = [x for x in a if x != br]
    raise SystemExit(main(a[0], a[1] if len(a) > 1 else None, br, img, con))
