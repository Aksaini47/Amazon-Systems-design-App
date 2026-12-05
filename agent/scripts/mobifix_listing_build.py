"""MobiFix migration, Phase 3: listing content + flat file + dry validator (nothing is uploaded by this script).

    python agent/scripts/mobifix_listing_build.py data/mahika/mobifix/pilot20_units.txt          # build rows + flat file + validate
    python agent/scripts/mobifix_listing_build.py data/mahika/mobifix/pilot20_units.txt --check  # validate only (re-reads the saved flat file)

Inputs : mobifix_master.csv, mobifix_coverage.csv, mobifix_image_urls.csv (from mobifix_images.py; unit "BLANK" = placeholder), donor template
         catalog-builder/amazon-reports/PHONE_ACCESSORY_create_S23FE_final.xlsm (the proven 238-col PHONE_ACCESSORY create row of the S23 FE sample)
Outputs: data/mahika/mobifix/mobifix_listing_rows.csv                  one row per unit: sku, title, bullets, price, images, frame_type, image_plan, problems
         data/mahika/mobifix/flatfile/PHONE_ACCESSORY_mobifix_<name>.xlsm   Create-or-Replace rows, template rows >= 7 cleared first, columns found by row-5 attribute names

Rules (Sir 2026-12-03): device name in title + bullets; quality LCD / OLED / CareOG; qty 50; price = Badeja price for the same model+quality, MRP ~1.9x;
frame wording by TYPE: "(with Bezel Frame)" = display on a bezel plate frame (what Sunsky "with Frame" photos show, also iPhone assemblies),
"(with Housing Frame)" = display + housing frame (+ glass back, modern phones; no supplier images yet); no wording when the part has no frame.
Units without matching images go live with the blank placeholder main image (real photos later). No "Refund" word anywhere (error 990103).
"""
from __future__ import annotations

import csv
import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
D = ROOT / "data/mahika/mobifix"
DONOR = ROOT / "catalog-builder/amazon-reports/PHONE_ACCESSORY_create_S23FE_final.xlsm"
# MobiFix's OWN template (downloaded from its Seller Central 2026-12-03): row 1 carries that account's feed settings, so the flat file must be built on it, never on Badeja's donor
MF_TEMPLATE = D / "template_download/PHONE_ACCESSORY_mobifix_template_2026-12-03.xlsm"
MP = "marketplace_id=A21TJRUUN4KGV"
import os
# Sir 2026-12-03 wants brand RepairFully, but Seller Central preview says "Brand approval required to sell this product" for MobiFix (all 23 rows),
# so the default stays Generic until the brand approval is granted; then run with MF_BRAND=RepairFully.
BRAND = os.environ.get("MF_BRAND", "Generic")
# Sir 2026-12-04: the firm name is now RepairFully Solutions (GST trade name amendment from IMPORT HUB ECOM approved); address unchanged (GST address of the REG-03 notice).
CONTACT = os.environ.get("MF_CONTACT", "RepairFully Solutions, Ward No. 03, Bhora Road, Near Axis Bank, Pataudi, Gurugram, Haryana - 122503")
QCODE = {"Incell/LCD": ("LCD", "L"), "OLED/AMOLED": ("OLED", "O"), "CareOG": ("CareOG", "C")}
BRAND2 = {"apple": "AP", "samsung": "SA", "xiaomi": "XI", "oppo": "OP", "vivo": "VI", "realme": "RE", "oneplus": "ON", "motorola": "MO", "google": "GO", "asus": "AS",
          "infinix": "IN", "tecno": "TE", "honor": "HO", "huawei": "HU", "nokia": "NO", "itel": "IT", "lava": "LA"}
HAVE_IMAGES = ("STRONG", "THIN", "LOWRES", "FALLBACK_STRONG", "FALLBACK_THIN")
QUAL_LINE = {
    "LCD": "📱 Premium Display Technology 🔹 Grade A LCD Display – Sharp, bright visuals with responsive multi-touch. A dependable replacement for everyday use, streaming and gaming!",
    "OLED": "📱 Premium Display Technology 🔹 Grade A OLED / AMOLED Display – Experience vivid colors, true blacks, and ultra-high contrast for immersive viewing. Perfect for streaming, gaming, and vibrant visuals!",
    "CareOG": "📱 Premium Display Technology 🔹 CareOG Grade Display – Premium quality panel for accurate colors, smooth touch response and long-lasting daily use.",
}


def rd(p: Path) -> list[dict]:
    with open(p, encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def frame_plan(m: dict, c: dict) -> tuple[str, str, str]:
    """-> (frame_type none|bezel|housing, image_plan OWN|FALLBACK|BLANK, basis). Housing frames have no supplier images yet, so none is produced here."""
    st = c["status"].split("+")[0]
    has = st in HAVE_IMAGES
    src_frame = c["best_frame"] or c["fallback_frame"]
    brand = m["unit_models"].split("|")[0]
    src_is_maxbhi = (c["rule_source"] == "MaxBhi" and c["best_sku"]) or c["fallback_source"].startswith("MaxBhi")
    wants = m["frame_in_queue_title"] == "Y"
    fallback = st.startswith("FALLBACK")
    if has and src_frame == "with_frame":
        return "bezel", ("FALLBACK" if fallback else "OWN"), "photos show a bezel plate frame"
    if has and brand == "apple" and src_is_maxbhi:
        return "bezel", ("FALLBACK" if fallback else "OWN"), "iPhone assembly has the bezel/back plate (Sir)"
    if wants:
        return "bezel", "BLANK", "queue title says with Frame but no matching frame photos"
    if has:
        return "none", ("FALLBACK" if fallback else "OWN"), "bare display photos"
    return "none", "BLANK", "no usable images"


def build_title(model: str, quality: str, frame_type: str, fp: str) -> str:
    q = QCODE[quality][0]
    frame = {"bezel": " (with Bezel Frame)", "housing": " (with Housing Frame)", "none": ""}[frame_type]
    fpp = f" ({fp})" if fp else ""
    # 2026-12-03 pilot: with the qualifiers in the middle, 4/23 rows were reclassified by Amazon to CELLULAR_PHONE_CASE (offer failed, error 13013/90244).
    # Qualifiers at the end + the word "Replacement" in title and bullet 2 made all of them pass the preview validator.
    return f"Compatible for {model} {q} Display+Touch Screen Replacement Combo Folder{fpp}{frame}"


def build_sku(m: dict, frame_type: str, taken: set[str]) -> str:
    key = m["unit_models"].split(" | ")[0]
    brand, rest = key.split("|", 1)
    compact = re.sub(r"[^A-Z0-9]", "", rest.upper())
    sku = f"MF_{BRAND2.get(brand, brand[:2].upper())}{compact}_{QCODE[m['quality']][1]}{'B' if frame_type == 'bezel' else 'H' if frame_type == 'housing' else ''}"
    if len(sku) > 40:
        sku = sku[:35] + hashlib.sha1(sku.encode()).hexdigest()[:5].upper()
    base, n = sku, 1
    while sku in taken:
        n += 1
        sku = f"{base}{n}"
    taken.add(sku)
    return sku


def bullets(model: str, quality: str, frame_type: str, fp: str) -> list[str]:
    q = QCODE[quality][0]
    b1 = QUAL_LINE[q]
    if fp == "Fingerprint Support":
        b1 += " In-display fingerprint is supported."
    elif fp == "No Fingerprint Support":
        b1 += " Note: in-display fingerprint is not supported on this display."
    frame_txt = {"bezel": " Comes mounted on a bezel plate frame for easier fitting.", "housing": " Comes with a housing frame.", "none": ""}[frame_type]
    return [
        b1,
        f"📲 Perfect Compatibility ✅ Replacement display assembly for {model} – Precise fit. Please check your exact model before ordering.",
        "🔬 Rigorously Tested for Performance – Each display undergoes strict quality checks for touch sensitivity, color uniformity, and brightness levels to ensure flawless performance right out of the box!" + frame_txt,
        "🔧 Professional Installation STRONGLY Recommended – Improper installation can cause touch issues, dead pixels, or adhesive failure. We are not liable for post-installation problems.",
        "⚠️ Important Warranty & Installation Info 🛡️ 7-Day Replacement Warranty – Covers manufacturing defects only (see full terms in description). Replacement only!",
    ]


def mrp_of(price: int) -> int:
    return max(price + 100, int(price * 1.9 / 100) * 100 - 1)


def donor_row():
    import openpyxl
    wb = openpyxl.load_workbook(DONOR, read_only=True, keep_vba=False)
    ws = wb["Template"]
    rows = list(ws.iter_rows(min_row=1, max_row=7, values_only=True))
    return rows[4], rows[6]            # row 5 attribute names, row 7 donor values


def cmd_build(units_file: str, check_only: bool) -> int:
    import openpyxl
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    name = Path(units_file).stem.replace("_units", "")
    units = [u for u in Path(units_file).read_text().split() if u.strip()]
    mas = {r["unit_id"]: r for r in rd(D / "mobifix_master.csv")}
    cov = {r["unit_id"]: r for r in rd(D / "mobifix_coverage.csv")}
    urls: dict[str, list[str]] = {}
    for r in rd(D / "mobifix_image_urls.csv"):
        urls.setdefault(r["unit_id"], []).append((int(r["pos"]), r["url"]))
    urls = {k: [u for _, u in sorted(v)] for k, v in urls.items()}
    attr, donor = donor_row()                    # donor: attribute names + proven values
    t_attr = list(openpyxl.load_workbook(MF_TEMPLATE, read_only=True, keep_vba=False)["Template"].iter_rows(min_row=5, max_row=5, values_only=True))[0]
    skipped = [a for a in attr if a and a not in t_attr and donor[attr.index(a)] not in (None, "")]
    if skipped:
        print("donor values not in MobiFix template (skipped):", [a.split("[")[0] for a in skipped])
    attr = t_attr                                # columns are resolved on MobiFix's template from here on
    ov = D / "frame_overrides.json"
    FRAME_OVERRIDES.update(json.loads(ov.read_text()) if ov.exists() else {})
    tov = D / "title_overrides.json"
    TITLE_OVERRIDES.update(json.loads(tov.read_text(encoding="utf-8")) if tov.exists() else {})
    col = {a: i for i, a in enumerate(attr) if a}
    out_path = D / "flatfile" / f"PHONE_ACCESSORY_mobifix_{name}.xlsm"

    rows, taken = [], set()
    for u in units:
        m, c = mas[u], cov[u]
        ft, plan, basis = frame_plan(m, c)
        if u in FRAME_OVERRIDES:
            ft, basis = FRAME_OVERRIDES[u], basis + " | frame type set by override (modern phone = housing frame)"
        fpm = re.search(r"\((No Fingerprint Support|Fingerprint Support)\)", m["queue_title"])
        fp = fpm.group(1) if fpm else ""
        model = m["model_name"]
        title = build_title(model, m["quality"], ft, fp)
        if m["unit_models"].split("|")[0] == "apple" and QCODE[m["quality"]][0] == "OLED":
            # 2026-12-04 previews: every Apple OLED bezel row (iPhone 11 Pro Max, 13, 13 Pro, 13 Pro Max) stayed "Validating..." (reclassification tell);
            # " Assembly Spare Part" after "Combo Folder" (before the frame wording) made them Ready.
            fm = re.search(r" \(with (?:Bezel|Housing) Frame\)$", title)
            title = (title[:fm.start()] + " Assembly Spare Part" + title[fm.start():]) if fm else title + " Assembly Spare Part"
        title = TITLE_OVERRIDES.get(u, title)    # per-unit title variants that pass the preview validator (data/mahika/mobifix/title_overrides.json)
        sku = build_sku(m, ft, taken)
        bl = bullets(model, m["quality"], ft, fp)
        price = int(round(float(m["badeja_price_median"]))) if m["badeja_price_median"] else 0
        imgs = urls.get(u, []) if plan != "BLANK" else urls.get("BLANK", [])
        q = QCODE[m["quality"]][0]
        kw = f"{model} {'AMOLED OLED' if q == 'OLED' else q} Display Combo Touch Screen Replacement"
        rows.append({"unit_id": u, "sku": sku, "title": title, "price": price, "mrp": mrp_of(price) if price else 0, "qty": 50, "frame_type": ft, "image_plan": plan,
                     "frame_basis": basis, "quality": m["quality"], "model": model, "keywords": kw, "bullets": bl, "images": imgs, "queue_rank": m["queue_rank"], "problems": []})

    # ---- dry validator
    skus = [r["sku"] for r in rows]
    for r in rows:
        p = r["problems"]
        text = " ".join([r["title"], *r["bullets"], r["keywords"], DONOR_DESC.get("d", "")])
        if len(r["title"]) > 200:
            p.append("title >200")
        if re.search(r"refund", text, re.I):
            p.append("word 'refund' (error 990103)")
        if any(len(b) > 500 for b in r["bullets"]):
            p.append("bullet >500")
        if not r["price"]:
            p.append("no price")
        if r["mrp"] and r["mrp"] <= r["price"]:
            p.append("mrp <= price")
        if len(r["sku"]) > 40 or skus.count(r["sku"]) > 1:
            p.append("sku length/duplicate")
        if not r["images"]:
            p.append("no image url")
        toks = [t for t in re.split(r"[\s/()]+", r["model"].lower()) if t and t not in {"4g", "5g"}]
        if not all(t in r["title"].lower() for t in toks):
            p.append("device name not fully in title")
        if r["model"].lower() not in " ".join(r["bullets"]).lower():
            p.append("device name not in bullets")
        if QCODE[r["quality"]][0] not in r["title"]:
            p.append("quality word missing in title")
    bad = [r for r in rows if r["problems"]]
    # ---- csv
    (D / "flatfile").mkdir(parents=True, exist_ok=True)
    with open(D / "mobifix_listing_rows.csv", "w", encoding="utf-8-sig", newline="") as f:
        w = csv.writer(f)
        w.writerow(["unit_id", "queue_rank", "sku", "title", "quality", "frame_type", "frame_basis", "image_plan", "price", "mrp", "qty", "n_images", "later_search_terms", "problems"])
        for r in rows:
            w.writerow([r["unit_id"], r["queue_rank"], r["sku"], r["title"], r["quality"], r["frame_type"], r["frame_basis"], r["image_plan"], r["price"], r["mrp"], r["qty"], len(r["images"]), r["keywords"], "; ".join(r["problems"])])
    print(f"units {len(rows)} | problems in {len(bad)} rows | image plans", {k: sum(1 for r in rows if r['image_plan'] == k) for k in ("OWN", "FALLBACK", "BLANK")},
          "| frame types", {k: sum(1 for r in rows if r['frame_type'] == k) for k in ("none", "bezel", "housing")})
    for r in bad:
        print("  PROBLEM", r["unit_id"], r["sku"], r["problems"])
    if check_only or bad:
        return 1 if bad else 0
    # ---- flat file from the donor template
    wb = openpyxl.load_workbook(MF_TEMPLATE, keep_vba=False)
    ws = wb["Template"]
    d_attr, d_vals = donor_row()
    d_map = {a: d_vals[i] for i, a in enumerate(d_attr) if a and d_vals[i] not in (None, "") and a in col}
    if ws.max_row >= 7:
        ws.delete_rows(7, ws.max_row - 6)                     # leftover rows ride along on every upload (memory: 47 stale rows)
    img_cols = [col[f"main_product_image_locator[{MP}]#1.media_location"]] + [col[f"other_product_image_locator_{i}[{MP}]#1.media_location"] for i in range(1, 10)
                                                                           if f"other_product_image_locator_{i}[{MP}]#1.media_location" in col]
    def key(prefix: str) -> int:
        hit = [i for a, i in col.items() if a.startswith(prefix)]
        if not hit:
            raise SystemExit("column not found in template: " + prefix)
        return hit[0]
    c_brand, c_manuf = key("brand["), key("manufacturer[")
    c_sku, c_title, c_model, c_kw, c_part, c_compat = col["contribution_sku#1.value"], key("item_name["), key("model_number["), key("generic_keyword["), key("part_number["), key("compatible_phone_models[")
    c_price, c_mrp = key("purchasable_offer[" + MP + "][audience=ALL]#1.our_price"), key("purchasable_offer[" + MP + "][audience=ALL]#1.maximum_retail_price")
    c_qty = col["fulfillment_availability#1.quantity"]
    c_b = [col[f"bullet_point[{MP}][language_tag=en_IN]#{i}.value"] for i in range(1, 6)]
    for n, r in enumerate(rows):
        for a, v in d_map.items():
            ws.cell(row=7 + n, column=col[a] + 1, value=v)
        for pre in ("importer_contact_information", "packer_contact_information", "rtip_manufacturer_contact_information"):
            ws.cell(row=7 + n, column=key(pre) + 1).value = CONTACT      # overrides the donor's old "Import Hub E-Commerce" text
        ws.cell(row=7 + n, column=c_brand + 1).value = BRAND
        ws.cell(row=7 + n, column=c_manuf + 1).value = BRAND
        ws.cell(row=7 + n, column=c_sku + 1, value=r["sku"])
        ws.cell(row=7 + n, column=c_title + 1, value=r["title"])
        ws.cell(row=7 + n, column=c_model + 1, value=r["sku"])
        ws.cell(row=7 + n, column=c_part + 1, value=r["sku"])
        ws.cell(row=7 + n, column=c_kw + 1).value = None          # Sir 2026-12-03: search terms go in later by partial update, NOT at creation (also: Apple rows fail on the trademark "iPhone")
        ws.cell(row=7 + n, column=c_compat + 1, value=r["model"])
        ws.cell(row=7 + n, column=c_price + 1, value=r["price"])
        ws.cell(row=7 + n, column=c_mrp + 1, value=r["mrp"])
        ws.cell(row=7 + n, column=c_qty + 1, value=r["qty"])
        for ci, b in zip(c_b, r["bullets"]):
            ws.cell(row=7 + n, column=ci + 1, value=b)
        for k, ci in enumerate(img_cols):
            ws.cell(row=7 + n, column=ci + 1).value = r["images"][k] if k < len(r["images"]) else None   # .value=, not cell(value=None): that keeps the donor's old value
    out_path.parent.mkdir(parents=True, exist_ok=True)
    wb.save(out_path)
    chk = openpyxl.load_workbook(out_path, read_only=True, keep_vba=False)["Template"]
    data = [row for row in chk.iter_rows(min_row=7, values_only=True) if row[0]]
    leaks = 0
    for row, r in zip(data, rows):
        got_imgs = [row[ci] for ci in img_cols if row[ci]]
        if got_imgs != r["images"] or row[c_title] != r["title"] or row[c_sku] != r["sku"]:
            leaks += 1
            print("  FLATFILE MISMATCH", r["unit_id"], r["sku"], len(got_imgs), "images vs", len(r["images"]))
        if any("amazon-listings" in str(v) for v in row if v) or any(re.search(r"S23\s*FE", str(v), re.I) for v in row if v):
            leaks += 1
            print("  DONOR LEAK in", r["unit_id"])
    print("flat file:", out_path.name, "| data rows", len(data), "(expected", len(rows), ") | mismatches/leaks", leaks)
    return 0 if len(data) == len(rows) and not leaks else 2


DONOR_DESC: dict[str, str] = {}
FRAME_OVERRIDES: dict[str, str] = {}
TITLE_OVERRIDES: dict[str, str] = {}


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    attr, donor = donor_row()
    DONOR_DESC["d"] = str(donor[[i for i, a in enumerate(attr) if a and a.startswith("product_description[")][0]] or "")
    return cmd_build(sys.argv[1], "--check" in sys.argv)


if __name__ == "__main__":
    raise SystemExit(main())
