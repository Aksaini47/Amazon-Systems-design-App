"""MobiFix Ads pilot: builds a PAUSED Sponsored Products bulk-upload sheet (xlsx). Offline only: no upload, no browser, no Amazon calls.

    python -P agent/scripts/mobifix_ads_bulk_build.py [--asins data/mahika/mobifix/pilot_check/pilot_asins.csv] [--out ...] [--start-date YYYYMMDD]

Input : pilot_asins.csv (unit_id, sku, asin, model_name, ...), one row per live listing.
Output: data/mahika/mobifix/ads/mobifix_ads_pilot_bulk.xlsx   sheet "Sponsored Products Campaigns" (Create rows only)

Recipe (from Badeja `TL_EL_SPN_SG_Mobile Screens - Arun`, memory feedback_ads_bulk_sheet_creates_adgroups + .claude/rules/amazon-ads-ad-groups.md):
  * 1 campaign, manual targeting, PAUSED, Rs1000/day, Dynamic bids - down only. Ad groups / ads / keywords ENABLED (Sir flips the campaign on in one click).
  * 1 ad group per MODEL (grouping key = model; colour / quality / frame never split a group), 1 product ad per SKU.
  * 19 keywords per model string = 14 suffixes x Phrase + Broad on (display, display original, combo display) + Exact on (display original, display).
    Extra model-name variants (brand-full / spelling) get Phrase + Exact only (16), so Broad never multiplies.
  * Campaign negatives (Negative Phrase): battery, housing, body, screenguard, screen protector  (Sir's fixed set, never changed here).
  * Ad-group negatives: Badeja 17-word qualifier set (Negative Phrase) minus any word of the group's own name(s); Negative Exact for the base model of a
    Pro group and for the s-sibling (6 / 6s, 7 / 7s, A50 / A50s) so a base-only query never reaches the wrong part. NO 4g/5g negatives (Sir's standing ban).
  * Bids: Phrase/Broad Rs1.20 (procure tier), Exact Rs2.00 (PLAN section 5), hard cap Rs2.00.
"""
from __future__ import annotations

import argparse
import csv
import re
import sys
from pathlib import Path

from openpyxl import Workbook, load_workbook
from openpyxl.styles import Font
from openpyxl.utils import get_column_letter

ROOT = Path(__file__).resolve().parents[2]
DEF_ASINS = ROOT / "data/mahika/mobifix/pilot_check/pilot_asins.csv"
DEF_OUT = ROOT / "data/mahika/mobifix/ads/mobifix_ads_pilot_bulk.xlsx"

CAMPAIGN = "MF_SPN_SG_Mobile Screens - Pilot"
CAMPAIGN_TMP_ID = "NEW_MF_PILOT"
DAILY_BUDGET = 1000
BID_STRATEGY = "Dynamic bids - down only"
BID_BASE, BID_EXACT, BID_CAP = 1.20, 2.00, 2.00
SHEET = "Sponsored Products Campaigns"

# Column layout of the Ads bulk export (Bid = column 28, as used for the Badeja uploads).
COLS = [
    "Product", "Entity", "Operation", "Campaign ID", "Ad Group ID", "Portfolio ID", "Ad ID", "Keyword ID", "Product Targeting ID",
    "Campaign Name", "Ad Group Name", "Campaign Name (Informational only)", "Ad Group Name (Informational only)", "Portfolio Name (Informational only)",
    "Start Date", "End Date", "Targeting Type", "State", "Campaign State (Informational only)", "Ad Group State (Informational only)",
    "Daily Budget", "SKU", "ASIN (Informational only)", "Eligibility Status (Informational only)", "Reason for Ineligibility (Informational only)",
    "Ad Group Default Bid", "Ad Group Default Bid (Informational only)", "Bid", "Keyword Text", "Match Type", "Bidding Strategy", "Placement", "Percentage",
    "Product Targeting Expression", "Resolved Product Targeting Expression (Informational only)",
    "Impressions", "Clicks", "Click-through Rate", "Spend", "Sales", "Orders", "Units", "Conversion Rate", "ACOS", "CPC", "ROAS",
]
assert COLS.index("Bid") + 1 == 28

# Badeja proven keyword set: 14 suffixes x Phrase, + Broad on 3, + Exact on 2  (= 19 per model string)
SUFFIXES = ["display original", "display", "display price", "original display price", "combo display", "combo", "folder", "folder original",
            "folder display", "ka display", "ka folder", "mobile display", "touch display", "lcd"]
BROAD_ON = ["display", "display original", "combo display"]
EXACT_ON = ["display original", "display"]

CAMPAIGN_NEGATIVES = ["battery", "housing", "body", "screenguard", "screen protector"]  # Negative Phrase, Sir's fixed set
QUALIFIERS = ["pro max", "pro", "max", "plus", "lite", "ultra", "se", "power", "prime", "neo", "gt", "turbo", "mini", "edge", "air", "xl", "fe"]  # Badeja 17-word set (no 4g/5g)
BLOCK_SUFFIXES = ["", "display", "display original", "combo display", "lcd"]  # literal strings used for Negative Exact

# brand handling
DROP_BRAND = {"apple", "samsung", "google", "motorola"}  # primary drops the brand word, alternate = full name
KEEP_BRAND = {"oppo", "realme", "vivo", "oneplus", "asus"}
XIAOMI_LINES = ("redmi", "poco", "mi")  # model names start with the sub-brand; alternate adds "xiaomi "

# explicit extras where evidence exists (all other models use the generic derivation)
EXTRA_VARIANTS = {
    "MF_ONNORDCE2LITE_L": ["oneplus ce 2 lite"],     # real Badeja search term "oneplus ce 2 lite display price"
    "MF_OPA534G_CB": ["oppo a53 4g"],                # the listing title says (4G)
    "MF_ASZENFONEMAXPROM1_CB": ["zenfone max pro m1"],  # brand-less form
}
EXPLICIT_BASES = {"MF_ASZENFONEMAXPROM1_CB": ["asus zenfone max m1", "zenfone max m1"]}  # base sibling of "Max Pro M1" (Max M1 is a different, smaller panel)


def clean(s: str) -> str:
    s = re.sub(r"\(\s*[45]g\s*\)", "", s, flags=re.I)  # the (4G)/(5G) tag is handled through EXTRA_VARIANTS, never by default
    return re.sub(r"\s+", " ", s.replace("+", " plus ")).strip().lower()


def derive_variants(unit: dict) -> list[str]:
    """First item = primary (Badeja style, shortest natural form); the rest = brand-full / spelling variants. Never a bare model code (A53 is Samsung AND Oppo)."""
    full = clean(unit["model_name"])
    first, rest = full.split(" ", 1) if " " in full else (full, "")
    out: list[str] = []
    if first in DROP_BRAND:
        out = [rest, full]  # "samsung galaxy a50" -> "galaxy a50", "motorola moto g72" -> "moto g72"
    elif first in XIAOMI_LINES:
        out = [full, "xiaomi " + full]
    elif first == "oneplus":
        out = [full, "one plus " + rest]
    else:
        out = [full]
    out += [v for v in EXTRA_VARIANTS.get(unit["sku"], [])]
    seen, uniq = set(), []
    for v in out:
        if v and v not in seen:
            seen.add(v)
            uniq.append(v)
    return uniq


def positives(variants: list[str]) -> list[tuple[str, str, float]]:
    """-> [(keyword text, match type, bid)] for one ad group; primary gets the full 19, alternates Phrase + Exact only (16)."""
    rows, seen = [], set()
    for i, v in enumerate(variants):
        plan = [(s, "Phrase", BID_BASE) for s in SUFFIXES]
        if i == 0:
            plan += [(s, "Broad", BID_BASE) for s in BROAD_ON]
        plan += [(s, "Exact", BID_EXACT) for s in EXACT_ON]
        for s, mt, bid in plan:
            k = (f"{v} {s}", mt)
            if k not in seen:
                seen.add(k)
                rows.append((k[0], mt, bid))
    return rows


def block_exact(bases: list[str]) -> list[str]:
    return [f"{b} {s}".strip() for b in bases for s in BLOCK_SUFFIXES]


def build(units: list[dict]) -> dict:
    vmap = {u["unit_id"]: derive_variants(u) for u in units}
    prim = {u["unit_id"]: vmap[u["unit_id"]][0] for u in units}
    groups = []
    for u in units:
        uid, vs = u["unit_id"], vmap[u["unit_id"]]
        own_tokens = {t for v in vs for t in v.split()}
        # 1) qualifier phrase negatives: drop any whose word appears in the group's own name(s)
        negp = [q for q in QUALIFIERS if not (set(q.split()) & own_tokens)]
        # 2) Negative Exact: base model of a Pro group, and the s-sibling pair within this sheet
        exact: list[str] = []
        if u["sku"] in EXPLICIT_BASES:
            exact += block_exact(EXPLICIT_BASES[u["sku"]])
        else:
            bases = [v[:-4] for v in vs if v.endswith(" pro") and len(v) > 8]
            if bases and prim[uid].startswith("redmi "):
                bases.append(bases[0].removeprefix("redmi "))   # "note 8" (rule file lists it as a Negative Exact candidate)
            exact += block_exact(bases)
        for o in units:
            if o["unit_id"] == uid:
                continue
            a, b = prim[uid], prim[o["unit_id"]]
            if a + "s" == b or b + "s" == a:  # 6 / 6s, 7 / 7s, A50 / A50s: each group blocks the literal strings of the other
                exact += block_exact(vmap[o["unit_id"]])
        exact = list(dict.fromkeys(exact))
        groups.append({"unit": u, "variants": vs, "pos": positives(vs), "neg_phrase": negp, "neg_exact": exact})
    return {"groups": groups}


def rows_for(plan: dict, start_date: str) -> list[dict]:
    R: list[dict] = []

    def add(entity, **kw):
        r = {c: None for c in COLS}
        r.update({"Product": "Sponsored Products", "Entity": entity, "Operation": "Create"})
        r.update(kw)
        R.append(r)

    add("Campaign", **{"Campaign ID": CAMPAIGN_TMP_ID, "Campaign Name": CAMPAIGN, "Start Date": start_date or None, "Targeting Type": "Manual",
                       "State": "paused", "Daily Budget": DAILY_BUDGET, "Bidding Strategy": BID_STRATEGY})
    for t in CAMPAIGN_NEGATIVES:
        add("Campaign Negative Keyword", **{"Campaign ID": CAMPAIGN_TMP_ID, "State": "enabled", "Keyword Text": t, "Match Type": "Negative Phrase"})
    for g in plan["groups"]:
        u = g["unit"]
        gid = "NEW_" + u["unit_id"]
        base = {"Campaign ID": CAMPAIGN_TMP_ID, "Ad Group ID": gid}
        add("Ad Group", **base, **{"Ad Group Name": u["model_name"], "State": "enabled", "Ad Group Default Bid": BID_BASE})
        add("Product Ad", **base, **{"State": "enabled", "SKU": u["sku"], "ASIN (Informational only)": u["asin"]})
        for text, mt, bid in g["pos"]:
            add("Keyword", **base, **{"State": "enabled", "Bid": bid, "Keyword Text": text, "Match Type": mt})
        for t in g["neg_phrase"]:
            add("Negative Keyword", **base, **{"State": "enabled", "Keyword Text": t, "Match Type": "Negative Phrase"})
        for t in g["neg_exact"]:
            add("Negative Keyword", **base, **{"State": "enabled", "Keyword Text": t, "Match Type": "Negative Exact"})
    return R


def write_xlsx(rows: list[dict], out: Path) -> None:
    out.parent.mkdir(parents=True, exist_ok=True)
    wb = Workbook()
    ws = wb.active
    ws.title = SHEET
    ws.append(COLS)
    for r in rows:
        ws.append([r[c] for c in COLS])
    for c in ws[1]:
        c.font = Font(bold=True)
    ws.freeze_panes = "A2"
    for i, c in enumerate(COLS, 1):
        ws.column_dimensions[get_column_letter(i)].width = 34 if c in ("Campaign Name", "Ad Group Name", "Keyword Text") else 16
    wb.save(out)


def has_phrase(text: str, phrase: str) -> bool:
    """whole-word contiguous containment (how a Negative Phrase blocks a query)"""
    return f" {phrase} " in f" {text} "


def validate(out: Path, units: list[dict]) -> list[str]:
    """Re-reads the written xlsx (not the in-memory plan) and returns a list of problems (empty = clean)."""
    ws = load_workbook(out, read_only=True)[SHEET]
    it = ws.iter_rows(values_only=True)
    hdr = list(next(it))
    rows = [dict(zip(hdr, r)) for r in it if any(v is not None for v in r)]
    P: list[str] = []
    ent = lambda e: [r for r in rows if r["Entity"] == e]
    camp, ags, ads = ent("Campaign"), ent("Ad Group"), ent("Product Ad")
    kws, negs, cnegs = ent("Keyword"), ent("Negative Keyword"), ent("Campaign Negative Keyword")
    if hdr != COLS:
        P.append("header differs from COLS")
    if len(camp) != 1 or camp[0]["State"] != "paused" or camp[0]["Daily Budget"] != DAILY_BUDGET or camp[0]["Bidding Strategy"] != BID_STRATEGY or camp[0]["Targeting Type"] != "Manual":
        P.append("campaign row wrong")
    if camp and camp[0]["Campaign Name"] != CAMPAIGN:
        P.append("campaign name wrong")
    if any(r["State"] != "enabled" for r in rows if r["Entity"] != "Campaign"):
        P.append("a non-campaign row is not enabled")
    if any(r["Operation"] != "Create" for r in rows):
        P.append("non-Create operation present")
    if any(r["Campaign ID"] != CAMPAIGN_TMP_ID for r in rows):
        P.append("Campaign ID differs on some row")
    # ad groups / ads
    names = [r["Ad Group Name"].casefold() for r in ags]
    if len(set(names)) != len(names):
        P.append("duplicate ad group name (case-insensitive)")
    if len(ags) != len(units):
        P.append(f"ad groups {len(ags)} != units {len(units)}")
    if sorted(r["ASIN (Informational only)"] for r in ads) != sorted(u["asin"] for u in units):
        P.append("product-ad ASINs differ from input (missing or duplicated)")
    if len({r["SKU"] for r in ads}) != len(ads) or len({r["Ad Group ID"] for r in ads}) != len(ads):
        P.append("duplicate SKU or more than one ad per group")
    if {r["Ad Group ID"] for r in ads} != {r["Ad Group ID"] for r in ags}:
        P.append("ad group ids differ between Ad Group and Product Ad rows")
    # per ad group
    gname = {r["Ad Group ID"]: r["Ad Group Name"] for r in ags}
    for gid, nm in gname.items():
        pk = [r for r in kws if r["Ad Group ID"] == gid]
        pn = [r for r in negs if r["Ad Group ID"] == gid]
        keys = [(r["Keyword Text"], r["Match Type"]) for r in pk]
        if len(set(keys)) != len(keys):
            P.append(f"{nm}: duplicate keyword")
        nkeys = [(r["Keyword Text"], r["Match Type"]) for r in pn]
        if len(set(nkeys)) != len(nkeys):
            P.append(f"{nm}: duplicate negative")
        if len(pk) < 19:
            P.append(f"{nm}: only {len(pk)} keywords")
        texts = [r["Keyword Text"] for r in pk]
        for r in pk:
            t = r["Keyword Text"]
            if not re.fullmatch(r"[a-z0-9]+( [a-z0-9]+){0,9}", t) or len(t) > 80:
                P.append(f"{nm}: bad keyword text {t!r}")
            if r["Bid"] is None or not (0 < r["Bid"] <= BID_CAP):
                P.append(f"{nm}: bid {r['Bid']} outside 0..{BID_CAP}")
            if r["Match Type"] not in ("Phrase", "Broad", "Exact"):
                P.append(f"{nm}: bad match type {r['Match Type']!r}")
        for r in pn:
            nt, mt = r["Keyword Text"], r["Match Type"]
            if mt == "Negative Phrase":
                hit = [t for t in texts if has_phrase(t, nt)]
                if hit:
                    P.append(f"{nm}: Negative Phrase {nt!r} would block own keyword {hit[0]!r}")
            elif mt == "Negative Exact":
                if nt in texts:
                    P.append(f"{nm}: Negative Exact {nt!r} equals an own positive keyword")
            else:
                P.append(f"{nm}: bad negative match type {mt!r}")
            if re.search(r"\b[45]g\b", nt):
                P.append(f"{nm}: 4g/5g negative present (standing ban): {nt!r}")
    for r in cnegs:
        hit = [r2["Keyword Text"] for r2 in kws if has_phrase(r2["Keyword Text"], r["Keyword Text"])]
        if hit:
            P.append(f"campaign negative {r['Keyword Text']!r} blocks own keyword {hit[0]!r}")
    if [r["Keyword Text"] for r in cnegs] != CAMPAIGN_NEGATIVES:
        P.append("campaign negatives differ from the fixed set")
    return P


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--asins", type=Path, default=DEF_ASINS)
    ap.add_argument("--out", type=Path, default=DEF_OUT)
    ap.add_argument("--start-date", default="", help="YYYYMMDD; blank = Amazon uses the upload date")
    a = ap.parse_args()
    with open(a.asins, encoding="utf-8-sig", newline="") as f:
        units = [r for r in csv.DictReader(f) if r.get("asin")]
    plan = build(units)
    rows = rows_for(plan, a.start_date)
    write_xlsx(rows, a.out)
    problems = validate(a.out, units)
    cnt: dict[str, int] = {}
    for r in rows:
        cnt[r["Entity"]] = cnt.get(r["Entity"], 0) + 1
    print(f"wrote {a.out}  ({len(rows)} rows)")
    for k, v in cnt.items():
        print(f"  {k:28s} {v}")
    print(f"  match types: " + ", ".join(f"{m}={sum(1 for r in rows if r['Entity']=='Keyword' and r['Match Type']==m)}" for m in ("Phrase", "Broad", "Exact")))
    print(f"  max bid: {max(r['Bid'] for r in rows if r['Bid'] is not None)}")
    if problems:
        print("PROBLEMS:")
        for p in problems:
            print("  -", p)
        return 1
    print("validation: 0 problems")
    return 0


if __name__ == "__main__":
    sys.exit(main())
