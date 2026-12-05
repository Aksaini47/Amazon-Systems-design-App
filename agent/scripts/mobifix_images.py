"""MobiFix migration, Phase 2: image pipeline (download -> 800x800 -> review sheets -> R2 upload).

    python agent/scripts/mobifix_images.py prepare data/mahika/mobifix/pilot20_units.txt      # download + process + contact sheets
    python agent/scripts/mobifix_images.py upload  data/mahika/mobifix/pilot20_units.txt      # push the processed files to R2 amazon-mobifix/ (after review)
    python agent/scripts/mobifix_images.py blank                                               # one white 800x800 placeholder -> R2 (units without matching images)
    python agent/scripts/mobifix_images.py purge   data/mahika/mobifix/pilot20_units.txt      # delete them from R2 once Amazon has ingested them

Inputs : data/mahika/mobifix/mobifix_coverage.csv (chosen source SKU per unit, rule source or flagged fallback) + the MaxBhi/Sunsky tables.
Outputs: data/mahika/mobifix/images/<unit>/<hash>.jpg    800x800 white-padded JPEG, sRGB, no EXIF, random 16-hex file name (no SKU / supplier id)
         data/mahika/mobifix/mobifix_images.csv           unit -> position -> file -> source -> flags (the only link back to the supplier)
         data/mahika/mobifix/sheets/sheet_NN.jpg          contact sheets for the main-image-vs-title review
         data/mahika/mobifix/image_overrides.json         {unit: {"drop": [source positions], "main": source position}} written after the review
Sir's image rules (2026-12-03): low-res (800 px) copies only, originals never referenced; frame/no-frame must match the title; no watermark / tool kit.
"""
from __future__ import annotations

import csv
import hashlib
import json
import re
import secrets
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
D = ROOT / "data/mahika/mobifix"
RAW = D / "_raw"
IMG = D / "images"
SHEETS = D / "sheets"
SRC = Path(r"C:\Users\DELL\Claude Repairfully.com\RepairFully-Workspace\06_pipeline\_research\amazon-image-sources-2026-12-03")
MAXBHI_LOCAL = Path(r"C:\Users\DELL\Claude Repairfully.com\repairfully-fresh\maxbhi-images")
UA = {"User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36"}
SIZE = 800
MAX_UP = 1.25            # never upscale more than this
MAXBHI_GAP = 2.2         # seconds between MaxBhi requests (<= 0.5 req/s)
R2_PREFIX = "amazon-mobifix"


def rd(p: Path) -> list[dict]:
    with open(p, encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def salt() -> str:
    p = D / ".salt"
    if not p.exists():
        p.write_text(secrets.token_hex(16))
    return p.read_text().strip()


def env() -> dict:
    e = {}
    for line in open(ROOT / ".env", encoding="utf-8", errors="replace"):
        m = re.match(r"^([A-Z0-9_]+)=(.*)$", line.strip())
        if m:
            e[m.group(1)] = m.group(2).strip().strip('"').strip("'")
    return e


def source_images(cov: dict, sun: dict, mbx: dict) -> tuple[str, str, list[str], str]:
    """-> (source kind, sku, [urls or local paths], note). Uses the rule source, else the flagged fallback SKU."""
    sku = cov["best_sku"] or cov["fallback_sku"]
    if not sku:
        return "", "", [], "no source"
    if sku in sun:
        r = sun[sku]
        return "sunsky", sku, [u.strip() for u in r["our_r2_image_urls"].split("|") if u.strip()], ""
    if sku in mbx:
        r = mbx[sku]
        local = []
        imp = r.get("imported_item_number") or ""
        if imp and (MAXBHI_LOCAL / imp).is_dir():
            local = [str(p) for p in sorted((MAXBHI_LOCAL / imp).glob("*.jpg"))]
        urls = [u.strip() for u in r["image_urls"].split("|") if u.strip()]
        use_local = bool(local) and len(local) >= len(urls)      # the local import often holds only the main image
        return "maxbhi", sku, (local if use_local else urls), ("local" if use_local else "download")
    return "", sku, [], "sku not in tables (Mongo fallback not wired in this script yet)"


def fetch(url: str, dest: Path, kind: str, last: list[float]) -> bool:
    import requests
    if dest.exists() and dest.stat().st_size > 1000:
        return True
    if kind == "maxbhi":
        wait = MAXBHI_GAP - (time.time() - last[0])
        if wait > 0:
            time.sleep(wait)
    try:
        r = requests.get(url, headers=UA, timeout=40)
        last[0] = time.time()
        if r.status_code != 200 or len(r.content) < 1000:
            print("   http", r.status_code, url[-60:])
            return False
        dest.write_bytes(r.content)
        return True
    except Exception as e:
        print("   fetch error", type(e).__name__, url[-60:])
        return False


def load_rgb(path: Path):
    from PIL import Image, ImageOps
    im = ImageOps.exif_transpose(Image.open(path))
    if im.mode in ("RGBA", "LA", "P"):
        im = im.convert("RGBA")
        bg = Image.new("RGB", im.size, (255, 255, 255))
        bg.paste(im, mask=im.split()[-1])
        im = bg
    return im.convert("RGB")


def mask_of(im):
    from PIL import Image, ImageChops
    return ImageChops.difference(im, Image.new("RGB", im.size, (255, 255, 255))).convert("L").point(lambda v: 255 if v > 14 else 0)


def trim(im, margin=0.06):
    """Crop to the product (non-white pixels) plus a small margin."""
    bbox = mask_of(im).getbbox()
    if not bbox:
        return im
    bw, bh = bbox[2] - bbox[0], bbox[3] - bbox[1]
    mx, my = int(bw * margin), int(bh * margin)
    return im.crop((max(0, bbox[0] - mx), max(0, bbox[1] - my), min(im.width, bbox[2] + mx), min(im.height, bbox[3] + my)))


def split_composite(im):
    """Front+back side by side (the usual supplier layout): split at the empty vertical gap. Returns (left, right) or None."""
    m = mask_of(im)
    w, h = im.size
    cols = [m.crop((x, 0, x + 1, h)).getbbox() is not None for x in range(w)]
    lo, hi = int(w * 0.25), int(w * 0.75)
    best, run_start = None, None
    for x in range(lo, hi + 1):
        empty = x < hi and not cols[x]
        if empty and run_start is None:
            run_start = x
        if (not empty) and run_start is not None:
            if best is None or x - run_start > best[1] - best[0]:
                best = (run_start, x)
            run_start = None
    if not best or best[1] - best[0] < max(2, int(w * 0.008)):
        return None
    left, right = im.crop((0, 0, best[0], h)), im.crop((best[1], 0, w, h))
    lb, rb = mask_of(left).getbbox(), mask_of(right).getbbox()
    if not lb or not rb:
        return None
    if (lb[2] - lb[0]) < 0.2 * w or (rb[2] - rb[0]) < 0.2 * w or (lb[3] - lb[1]) < 0.55 * h or (rb[3] - rb[1]) < 0.55 * h:
        return None
    return trim(left), trim(right)


def erase_boxes(im, boxes):
    """Remove supplier marks (e.g. the GX logo on the iPhone back plate): boxes are fractions [x0, y0, x1, y1] of the trimmed image.
    Only pixels that differ from the surrounding ring's median colour are painted over (cv2 inpaint), so plate structure is kept."""
    import cv2
    import numpy as np
    from PIL import Image
    a = np.array(im)
    h, w = a.shape[:2]
    mask = np.zeros((h, w), np.uint8)
    for x0, y0, x1, y1 in boxes:
        X0, Y0, X1, Y1 = int(x0 * w), int(y0 * h), int(x1 * w), int(y1 * h)
        ex0, ey0, ex1, ey1 = max(0, X0 - 8), max(0, Y0 - 8), min(w, X1 + 8), min(h, Y1 + 8)
        ring = np.ones((ey1 - ey0, ex1 - ex0), bool)
        ring[Y0 - ey0:Y1 - ey0, X0 - ex0:X1 - ex0] = False
        med = np.median(a[ey0:ey1, ex0:ex1][ring], axis=0)
        diff = np.abs(a[Y0:Y1, X0:X1].astype(int) - med).max(axis=2) > 12
        mask[Y0:Y1, X0:X1][diff] = 255
    mask = cv2.dilate(mask, np.ones((11, 11), np.uint8))
    return Image.fromarray(cv2.inpaint(a, mask, 5, cv2.INPAINT_TELEA))


def donor_back(unit: str):
    """Back half of another unit's already-prepared combo (same model/assembly), for units whose supplier has no back photo."""
    for r in rd(D / "mobifix_images.csv"):
        if r["unit_id"] == unit and r["status"] == "ok" and r["role"] == "combo" and r["pos"] == "1":
            parts = split_composite(trim(load_rgb(IMG / unit / r["file"])))
            return parts[1] if parts else None
    return None


def darkness(im) -> float:
    """Mean luminance of the non-white pixels (dark glass front ~ 20-60, backs with flex / frame are brighter)."""
    from PIL import ImageStat
    g = im.convert("L")
    m = mask_of(im)
    return ImageStat.Stat(g, mask=m).mean[0]


def colorful(im) -> float:
    """Share of non-white pixels that are saturated and not dark: a lit display showing a wallpaper (black-off glass ~0)."""
    import numpy as np
    a = np.asarray(im.convert("HSV")).astype(float) / 255
    sat, val = a[..., 1], a[..., 2]
    nonwhite = ~((val > 0.93) & (sat < 0.08))
    return float((((sat > 0.30) & (val > 0.25)) & nonwhite).sum() / max(1, nonwhite.sum()))


def make_combo(front, back):
    """Front glass + back side by side on one white canvas (used when the supplier has no combined shot)."""
    from PIL import Image
    h = 700
    f = front.resize((max(1, round(front.width * h / front.height)), h), Image.LANCZOS)
    b = back.resize((max(1, round(back.width * h / back.height)), h), Image.LANCZOS)
    gap = 36
    im = Image.new("RGB", (f.width + gap + b.width, h), (255, 255, 255))
    im.paste(f, (0, 0))
    im.paste(b, (f.width + gap, 0))
    return im


def to_canvas(im):
    from PIL import Image
    w, h = im.size
    scale = min(SIZE / w, SIZE / h)
    upscaled = scale > 1.0
    scale = min(scale, MAX_UP)
    nw, nh = max(1, round(w * scale)), max(1, round(h * scale))
    im = im.resize((nw, nh), Image.LANCZOS)
    canvas = Image.new("RGB", (SIZE, SIZE), (255, 255, 255))
    canvas.paste(im, ((SIZE - nw) // 2, (SIZE - nh) // 2))
    return canvas, upscaled


def cmd_prepare(units_file: str) -> int:
    import imagehash
    from PIL import Image, ImageDraw, ImageFont
    units = [u.strip() for u in Path(units_file).read_text().split() if u.strip()]
    cov = {r["unit_id"]: r for r in rd(D / "mobifix_coverage.csv")}
    mas = {r["unit_id"]: r for r in rd(D / "mobifix_master.csv")}
    sun = {r["item_number"]: r for r in rd(SRC / "sunsky_display_images.csv")}
    mbx = {r["source_sku"]: r for r in rd(SRC / "maxbhi_display_images.csv") if r["product_kind"] == "combo_folder"}
    ov_path = D / "image_overrides.json"
    ov = json.loads(ov_path.read_text()) if ov_path.exists() else {}
    s = salt()
    last = [0.0]
    out_rows, thumbs = [], {}
    base = {"source": "", "source_sku": "", "src_w": "", "src_h": "", "flags": "", "role": "", "pos": "", "file": ""}
    for u in units:
        c = cov[u]
        kind, sku, srcs, note = source_images(c, sun, mbx)
        print(u, c["model_name"], "|", c["quality"], "|", kind, sku, len(srcs), note, flush=True)
        if not srcs:
            continue
        (RAW / u).mkdir(parents=True, exist_ok=True)
        (IMG / u).mkdir(parents=True, exist_ok=True)
        for old in (IMG / u).glob("*.jpg"):
            old.unlink()
        ovu = ov.get(u, {})
        drop = set(ovu.get("drop", []))
        # Sir 2026-12-03 (PDP review): the MAIN image must be the front+back combined shot, with the wallpaper (lit display) version first.
        # MaxBhi's position-1 composite is exactly that, so it is no longer dropped and composites are no longer split.
        main = ov.get(u, {}).get("main_v2")     # legacy "main" (old black-front choice) is ignored on purpose
        cands = []            # (role, canvas, src_pos, flags, sw, sh)
        for n, src in enumerate(srcs, 1):
            row = dict(base, unit_id=u, src_pos=n, source=kind, source_sku=sku)
            if n in drop:
                out_rows.append(dict(row, status="dropped_by_review"))
                continue
            if src.startswith("http"):
                dest = RAW / u / f"{n}{Path(src.split('?')[0]).suffix or '.jpg'}"
                if not fetch(src, dest, kind, last):
                    out_rows.append(dict(row, status="download_failed"))
                    continue
            else:
                dest = Path(src)
            try:
                im = trim(load_rgb(dest))
                if str(n) in ovu.get("erase", {}):
                    im = erase_boxes(im, ovu["erase"][str(n)])
            except Exception as e:
                out_rows.append(dict(row, status="process_error:" + type(e).__name__))
                continue
            sw, sh = im.size
            parts = split_composite(im)
            if parts:
                lit = colorful(parts[0]) > 0.28
                items = [("combo", im, ["LIT_WALLPAPER"] if lit else [])]
            elif n in ovu.get("combo_src", []) or (kind == "maxbhi" and n == 1 and 0.7 <= im.width / im.height <= 1.4):
                # dark front + back so close together that the gap split fails: still a combined shot (MaxBhi position 1 is always the composite)
                lit = colorful(im.crop((0, 0, im.width // 2, im.height))) > 0.28
                items = [("combo", im, ["FORCED_COMBO"] + (["LIT_WALLPAPER"] if lit else []))]
            else:
                items = [("front" if (im.height / max(1, im.width) > 1.5 and darkness(im) < 75) else "other", im, [])]
            for role, part, extra in items:
                cv, up = to_canvas(part)
                fl = list(extra)
                if max(part.size) < 500:
                    fl.append("LOW_RES_SOURCE")
                if up:
                    fl.append("UPSCALED")
                cands.append((role, cv, n, fl, sw, sh, darkness(part), part))
        # order: main override first, then dark fronts, other fronts, backs, rest; drop near-duplicates
        if ovu.get("back_from") and not any(c[0] == "combo" for c in cands):
            fr = [c for c in cands if c[0] in ("front", "other")]
            back = donor_back(ovu["back_from"])
            if fr and back is not None:
                cb, up = to_canvas(make_combo(fr[0][7], back))
                cands.append(("combo", cb, 0, ["SYNTH_COMBO", "DONOR_BACK"], 0, 0, 0.0, None))
        if not any(c[0] == "combo" for c in cands):
            fronts = [c for c in cands if c[0] == "front"]
            backs = [c for c in cands if c[0] == "other" and c[6] >= 75 and c[7].height / max(1, c[7].width) > 1.3]
            if fronts and backs:
                cb, up = to_canvas(make_combo(fronts[0][7], backs[0][7]))
                cands.append(("combo", cb, 0, ["SYNTH_COMBO"], 0, 0, 0.0, None))
        # order: main override, lit combo (wallpaper), dark combo, fronts, other; drop near-duplicates
        rank = lambda c: 0 if (c[0] == "combo" and "LIT_WALLPAPER" in c[3]) else 1 if c[0] == "combo" else 2 if c[0] == "front" else 3
        cands.sort(key=lambda x: (0 if x[2] == main else 1, rank(x), x[2] == 0, x[2]))
        seen, kept, pos = [], [], 0
        for role, cv, n, fl, sw, sh, dk, _part in cands:
            ph = imagehash.phash(cv)
            row = dict(base, unit_id=u, src_pos=n, source=kind, source_sku=sku, role=role, src_w=sw, src_h=sh)
            if any(ph - o <= 6 for o in seen):
                out_rows.append(dict(row, status="duplicate"))
                continue
            if pos >= 9:
                out_rows.append(dict(row, status="over_limit_9"))
                continue
            seen.append(ph)
            pos += 1
            name = hashlib.sha1(f"{s}|{u}|{n}|{role}|{pos}".encode()).hexdigest()[:16] + ".jpg"
            cv.save(IMG / u / name, "JPEG", quality=88, optimize=True)   # no exif passed -> none written
            out_rows.append(dict(row, pos=pos, file=name, status="ok", flags=" ".join(fl)))
            kept.append((pos, n, role, cv))
        thumbs[u] = kept
    p = D / "mobifix_images.csv"
    old = [r for r in rd(p) if r["unit_id"] not in set(units)] if p.exists() else []
    fields = ["unit_id", "src_pos", "role", "pos", "file", "source", "source_sku", "status", "flags", "src_w", "src_h"]
    with open(p, "w", encoding="utf-8-sig", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields, extrasaction="ignore")
        w.writeheader()
        w.writerows(old + out_rows)
    # contact sheets: 3 units per sheet, one row per unit, up to 9 thumbnails (3 rows of 3 would be too tall: one row of 9 small ones)
    SHEETS.mkdir(parents=True, exist_ok=True)
    for old_sheet in SHEETS.glob("sheet_*.jpg"):
        old_sheet.unlink()
    try:
        font = ImageFont.load_default(size=15)
    except Exception:
        font = ImageFont.load_default()
    T, LAB, ROWS, COLS = 200, 230, 4, 9
    ulist = [u for u in units if u in thumbs]
    for si in range(0, len(ulist), ROWS):
        group = ulist[si:si + ROWS]
        sheet = Image.new("RGB", (LAB + COLS * T, ROWS * (T + 6)), (235, 235, 235))
        dr = ImageDraw.Draw(sheet)
        for ri, u in enumerate(group):
            y = ri * (T + 6)
            m, c = mas[u], cov[u]
            lines = [u, m["model_name"][:28], c["quality"], "title frame: " + m["frame_in_queue_title"], "src: " + (c["best_frame"] or c["fallback_frame"] or "?"),
                     (c["rule_source"] if c["best_sku"] else "FALLBACK " + c["fallback_source"])[:26]]
            for li, t in enumerate(lines):
                dr.text((6, y + 6 + li * 20), t, fill=(0, 0, 0), font=font)
            for k, (pos, n, role, cv) in enumerate(thumbs[u][:COLS]):
                sheet.paste(cv.resize((T, T)), (LAB + k * T, y))
                dr.rectangle([LAB + k * T, y, LAB + k * T + 78, y + 20], fill=(255, 255, 0))
                dr.text((LAB + k * T + 3, y + 2), f"{pos}:#{n}{role[0].upper()}", fill=(0, 0, 0), font=font)
        sheet.save(SHEETS / f"sheet_{si // ROWS + 1:02d}.jpg", "JPEG", quality=85)
    ok = [r for r in out_rows if r["status"] == "ok"]
    print("units", len(ulist), "images kept", len(ok), "| not kept", len(out_rows) - len(ok), "| sheets", (len(ulist) + ROWS - 1) // ROWS)
    return 0


def r2_client():
    import boto3
    e = env()
    cli = boto3.client("s3", endpoint_url=f"https://{e['R2_ACCOUNT_ID']}.r2.cloudflarestorage.com", aws_access_key_id=e["R2_ACCESS_KEY_ID"],
                       aws_secret_access_key=e["R2_SECRET_ACCESS_KEY"], region_name="auto")
    return cli, e["R2_BUCKET"], e["R2_CDN_BASE"].rstrip("/")


def cmd_upload(units_file: str, purge: bool = False) -> int:
    units = set(Path(units_file).read_text().split())
    rows = [r for r in rd(D / "mobifix_images.csv") if r["unit_id"] in units and r["status"] == "ok"]
    cli, bucket, base = r2_client()
    n = 0
    for r in rows:
        key = f"{R2_PREFIX}/{r['file']}"
        if purge:
            cli.delete_object(Bucket=bucket, Key=key)
        else:
            cli.upload_file(str(IMG / r["unit_id"] / r["file"]), bucket, key, ExtraArgs={"ContentType": "image/jpeg", "CacheControl": "public, max-age=86400"})
            r["url"] = f"{base}/{key}"
        n += 1
    if not purge:
        up = D / "mobifix_image_urls.csv"
        keep = [r for r in rd(up) if r["unit_id"] not in units] if up.exists() else []
        with open(up, "w", encoding="utf-8-sig", newline="") as f:
            w = csv.writer(f)
            w.writerow(["unit_id", "pos", "url"])
            for r in keep:
                w.writerow([r["unit_id"], r["pos"], r["url"]])
            for r in sorted(rows, key=lambda x: (x["unit_id"], int(x["pos"]))):
                w.writerow([r["unit_id"], r["pos"], r["url"]])
    print(("purged" if purge else "uploaded"), n, "files", "(prefix", R2_PREFIX + ")")
    return 0


def cmd_blank() -> int:
    """One plain white 800x800 placeholder (Sir 2026-12-03: units without matching images go live with a blank main image, real photos later)."""
    from PIL import Image
    (IMG / "_blank").mkdir(parents=True, exist_ok=True)
    name = "blank_" + hashlib.sha1((salt() + "|blank").encode()).hexdigest()[:12] + ".jpg"
    Image.new("RGB", (SIZE, SIZE), (255, 255, 255)).save(IMG / "_blank" / name, "JPEG", quality=90)
    cli, bucket, base = r2_client()
    cli.upload_file(str(IMG / "_blank" / name), bucket, f"{R2_PREFIX}/{name}", ExtraArgs={"ContentType": "image/jpeg", "CacheControl": "public, max-age=86400"})
    up = D / "mobifix_image_urls.csv"
    keep = [r for r in rd(up) if r["unit_id"] != "BLANK"] if up.exists() else []
    with open(up, "w", encoding="utf-8-sig", newline="") as f:
        w = csv.writer(f)
        w.writerow(["unit_id", "pos", "url"])
        for r in keep:
            w.writerow([r["unit_id"], r["pos"], r["url"]])
        w.writerow(["BLANK", 1, f"{base}/{R2_PREFIX}/{name}"])
    print("blank placeholder uploaded:", f"{R2_PREFIX}/{name}")
    return 0


def main() -> int:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    if len(sys.argv) == 2 and sys.argv[1] == "blank":
        return cmd_blank()
    if len(sys.argv) < 3 or sys.argv[1] not in ("prepare", "upload", "purge"):
        print(__doc__)
        return 2
    if sys.argv[1] == "prepare":
        return cmd_prepare(sys.argv[2])
    return cmd_upload(sys.argv[2], purge=(sys.argv[1] == "purge"))


if __name__ == "__main__":
    raise SystemExit(main())
