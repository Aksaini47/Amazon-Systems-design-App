# MobiFix Traders: full migration plan (listings + images + ads)

Written 2026-12-03. Plan only, nothing executed yet. Everything below is built from Sir's rules and from the research done today (Badeja listing patterns, Mongo/RepairFully catalogue, Badeja Ads setup, MaxBhi/Sunsky image tables).

## 1. Goal and Sir's rules (checklist the build must pass)

1. About 1,000 display-combo listings on MobiFix Traders, **one listing per model**. Slash in the title only when the models are the same family and the same part (base + Pro, e.g. `Redmi Note 9 / Redmi Note 9 Pro`). Different series, brand, or confirmed-different parts = separate listings.
2. Title like Badeja: `Compatible for {Model} {Quality} Display+Touch Screen Combo Folder` (frame wording `(with Frame)` where true). **Device name in the title and in the bullets.** Quality in the title: LCD / OLED / CareOG.
3. Images: LCD from **MaxBhi**, OLED and CareOG from **Sunsky** (new rule today). With-frame listing = with-frame images, CareOG = CareOG images. **All images of the product** (Amazon takes 9: 1 main + 8), **800 px**.
4. Every main image is checked against its title (frame / no frame, product is a display assembly, no watermark or tool kit).
5. Ads: same practices as Badeja (ad group per model, keywords, negatives, bids) and Badeja's proven data carried over, then improved.

## 2. What we already have (reuse, don't rebuild)

| Need | Asset |
|---|---|
| Model + quality queue, ranked by sales | `data/mahika/new_account_listing/master_queue_all_batches.xlsx` (1,940 rows; tier 1 = 1,008 sold in the last 24 months, so **the 1,000 listings = tier 1**) |
| Title / bullets / description / attributes | Badeja pattern (LISTING_MANAGER.md C1, flat-file memory): `GTIN Exempt`, brand `Generic`, HSN 851770, tax `A_GEN_STANDARD`, `Migrated Template`, China, warranty, DG Not Applicable, PHONE_ACCESSORY |
| Fee-saving category | node **Mobile Displays 11180541031** from day one (17% referral; Guards node = 25%) |
| Image tables | `Claude Repairfully.com\RepairFully-Workspace\06_pipeline\_research\amazon-image-sources-2026-12-03\` (sunsky 3,794 SKU, maxbhi 10,073 combo pages, overlap by device, README, rebuild script) |
| Local MaxBhi images | `repairfully-fresh\maxbhi-images\MX######\` (1000 px, saved on disk) |
| Sunsky images | our processed copies on R2 `.../products/<SKU>/<SKU>_n.jpg` (1 to 10, ~1600 px, public GET) |
| Mongo | `repairfully.products` (name, `images[]`, `compatibleDevices`, `displayTech`, `tier`) for cross-checks |
| Ads recipe | bulk sheet Create rows (842/843 worked), 19-keyword set, 17-word qualifier negatives, bid tiers, Search_Term_Report_MERGED, ads_harvest/ads_deep, adgroup maps |
| Account | MobiFix is selectable inside the arunsaini416 login; sample listing B0HSQXCDTD / SKU 68-U0K0-STD4 (S23 FE) is live |

## 3. Phases

### Phase 0: account readiness and decisions (before any build)
- Check MobiFix in Seller Central: store status Active, bank verified, no category gating for Mobile Displays, listing limits. Download MobiFix's **own** PHONE_ACCESSORY template (Inventory > Add products via upload) and re-verify every mandatory field against it (the 665-col enum traps in the flat-file memory).
- Check the Ads side exists for MobiFix: Ads console entity, payment method, a campaign. (Never checked.)
- Sir's decisions (section 8).
- The S23 FE sample listing (SKU 68-U0K0-STD4, price 9,999 qty 1): turn it into the real S23 FE listing by edit, never create a duplicate.

### Phase 1: model master + coverage matrix (data only)
Build `mobifix_master.csv` from the tier-1 queue:
1. Split each `Compatible Model Name` into models; normalise brand (Redmi/Poco/Mi = Xiaomi, iQOO under vivo, `+` = plus).
2. **Listing unit decision per row:** one listing per model+quality(+frame). Merge into a slash title only when (a) the same family (base + Pro style), (b) the supply side shows one part fits both (Sunsky/MaxBhi title lists both, or Badeja already lists both on one ASIN). Everything else stays separate. 4G and 5G stay separate. Never prefix-match (Pro / Plus / Lite / Max / Ultra / FE / Neo are 1,096 sibling groups).
3. Match each listing to image sources with strict rules only: Sunsky `S_exact` and `S_code` matches (not the title-guess ones), MaxBhi by exact model page, quality-aware.
4. Output a **coverage matrix**: per listing, LCD -> MaxBhi pages, OLED/CareOG -> Sunsky SKUs, fallback Mongo, frame flag, image count, min resolution, confidence. Listings with no strong match go to a "no images" list (Sir decides: skip, or find another source). Mongo alone covers only about 50%, so this matrix decides the real number of listings.

**Phase 1 DONE 2026-12-03** (script `agent/scripts/mobifix_master_build.py`, outputs `data/mahika/mobifix/mobifix_master.csv` + `mobifix_coverage.csv`, re-runnable):
- 1,940 queue groups became **2,048 listing units** (slash rows: 102 kept as slash family, 189 split into single models = +108 units; the rule is conservative: keep only when the Badeja title lists both AND a Sunsky SKU lists all parts or the difference is a pure qualifier like Pro/Plus/Max; Sir can override in `slash_decision`).
- Matching is by strict key (brand | model tokens), equal keys only; 4G/5G-blind matches count only when the variant is unique (`Q_UNIQUE`), otherwise `WEAK_4G5G_UNPROVEN`.
- Coverage by the rule source (LCD = MaxBhi, OLED = Sunsky OLED, CareOG = Sunsky Original): **STRONG (3+ images) 1,095**, THIN 85, LOWRES 2, WEAK 34 (4G/5G unproven).
- **Flagged fallback (Sir approved 2026-12-03):** same EXACT model, another grade/source (MaxBhi LCD 239, Sunsky LCD 180, Sunsky OLED 73, Sunsky Original 30, Sunsky Incell 8, Mongo 60): **FALLBACK_STRONG 502 + FALLBACK_THIN 88**. Title always states the true quality; columns `fallback_*` in the coverage CSV. Mongo (live, 9,897 display docs, 4,541 not already in the tables) rescued only about 60 units, because Mongo mostly mirrors Sunsky/MaxBhi.
- **Covered in total: 1,772 of 2,048 units.** Still **NO_IMAGES 242** (tier 1: 104; tier 2: 16; tier 3: 122) + 34 WEAK; these need another image source or skipping.
- Tier 1 (1,071 units): 623 strong, 18 thin, 290 fallback-strong, 23 fallback-thin, 13 weak, 104 none.
- Frame: 203 units want "with Frame"; only 45 have a Sunsky with-frame source (MaxBhi never states frame, so the visual check decides).
- Key normalisation notes: Samsung "Galaxy" and Motorola "Moto" words dropped from keys; "Reno10" = "Reno 10" (glued letter+digit split); region words (India/Asia/EU) are never dropped.

### Phase 2: image pipeline
1. Pick the source set per listing by the new rule: LCD -> MaxBhi, OLED / CareOG -> Sunsky.
2. Drop unusable images: tool kit or screwdriver shots (Sunsky), comparison shots, watermark text (GSMArena-type), back/other-model images (MaxBhi back shots are 557x962), duplicates (perceptual hash).
3. Process to **800x800 JPEG**, white background, sRGB, padded not stretched, no upscaling beyond 1.25x. Sources below 800 px go to a flagged list (try the alternate source, else skip that image). Up to 9 images; the clean front view is the main image.
4. **Frame rule:** with-frame listing only when the source says "with frame" AND the main image shows a frame. Everything else is the plain (no frame) listing. Unknown (MaxBhi never states it, 2,601 Sunsky titles don't) is decided by the visual check below.
5. **Image vs title verification:** contact sheets (about 40 main images per sheet, labelled with SKU, title, quality, frame flag) reviewed by cheap vision agents (Sonnet, max 10 agents, short file lists). Checks: is a display assembly (not a case, battery or glass only), frame matches the title, no watermark/tool kit/text, brand-plausible cutout (punch hole / notch). Honest limit: LCD vs OLED vs original grade is **not** visible in a photo, so quality comes from the source tag, not from vision. A human spot-check of 5% plus every flagged listing. Failures re-picked or dropped.
6. Upload the finished images to a **dedicated R2 prefix** (`amazon-mobifix/<SKU>/<SKU>_<n>.jpg`), public URLs for the feed (needs Sir's OK, section 8). Record every URL in `mobifix_images.csv`.

**Phase 2 pilot DONE 2026-12-03** (script `agent/scripts/mobifix_images.py prepare|upload|purge`, units in `data/mahika/mobifix/pilot20_units.txt`):
- 20 pilot units (10 MaxBhi LCD, 5 Sunsky OLED, 5 Sunsky Original; 3 with-frame) -> **82 images**, all 800x800 JPEG, no EXIF, random 16-hex names; link back to supplier only in `mobifix_images.csv`; review sheets in `data/mahika/mobifix/sheets/`; uploaded to R2 `amazon-mobifix/` (urls in `mobifix_image_urls.csv`, one URL tested 200 image/jpeg).
- What the pipeline does: download (MaxBhi 0.45 req/s), trim white, **split front+back composites** (supplier standard layout) into a clean front and a back, drop duplicates (phash), order = dark front (main) / lit front / back / angled, max 9; MaxBhi's leading composite image is auto-dropped.
- Found in review: images with overlay text must be dropped by hand (A50 "6.4 inch / 6.36 inch OLED" comparison, Zenfone "OUR PHONE LOOK LIKE NEW" before/after) via `image_overrides.json` (`{"M0020": {"drop": [2]}}`); at scale this needs a vision-reviewer pass per sheet (Sonnet, short file lists). Fronts show the phone's own wallpaper on some lit images (fine).
- Frame mismatch to decide: M0091 Pixel 6 Pro, M0092 Reno 7 Pro, M0190 Oppo A53 (4G): queue title says no frame but the only Sunsky Original photos show the frame -> these become "(with Frame)" listings or wait for a no-frame source.
- Honest note on image safety: the existing public R2 `products/` folder already serves the 1,600 px Sunsky copies; the Amazon copies are 800 px. For stronger protection use a Cloudflare custom domain with hotlink protection or a private bucket with signed URLs; delete `amazon-mobifix/` files (`purge`) after Amazon has ingested them.

**Frame types + blank rule (Sir 2026-12-03):** two different frames exist and must be named differently. **Bezel frame** = display on a bezel plate frame (old style: screen + bezel frame + housing back panel; all Sunsky "with Frame" photos, iPhone and Pixel 6 Pro photos) -> title/bullet wording "(with Bezel Frame)". **Housing frame** = modern paper-thin display + housing frame + glass back (no supplier photos exist) -> "(with Housing Frame)". Units whose images are missing or do not match go live with the **blank white placeholder** (R2 `amazon-mobifix/blank_*.jpg`) as the only image and real photos are added later; if the queue title wants a frame they still get the with-frame listing. Frame type of units without photos is a guess by phone age, overridable in `data/mahika/mobifix/frame_overrides.json` (`{"M0206": "housing"}`).

**Phase 3 pilot BUILT 2026-12-03** (`agent/scripts/mobifix_listing_build.py <units file>`, `pilot23_units.txt` = pilot 20 + 3 blank-image units M0034 / M0142 / M0206): dry validator 0 problems, flat file `data/mahika/mobifix/flatfile/PHONE_ACCESSORY_mobifix_pilot23.xlsm` (template rows >= 7 cleared, per-row read-back check for donor-image / "S23 FE" leaks; bug fixed: openpyxl `cell(value=None)` keeps the old value, so use `.value =`). Not uploaded yet.

### Phase 3: listing content build
Generated by one script `agent/scripts/mobifix_listing_build.py` (deterministic, no hand edits), per listing:
- **Title** (<=200 chars) from the Badeja live titles per quality (LCD / OLED / CareOG, `(with Frame)`), device name inside; slash only per Phase 1 rule.
- **Bullets:** 1 quality line (Grade A LCD/TFT, Grade A AMOLED, 100% Original Grade), 2 `Designed for {Model} - Precise fit` (device name), 3 frame / fingerprint-hedged / tested, 4 professional installation, 5 replacement warranty (**no "Refund" word**: it hard-fails a create). No case / cover wording.
- Description (Badeja boilerplate, rewritten to pass the scrubber), search term `{Model} {Quality} Display`, Apple listings avoid "Apple/iPhone" in keywords.
- SKU: `MF_<brand3><model><Q>[F]` (unique per account, short codes like Badeja's Blue Shark scheme); Model Number and Part Number = SKU.
- Price / MRP / qty per section 8 (default: Badeja's current cost-floor price for the same model+quality; MRP about 1.9x; models not on Badeja priced from the cost model with the Rs60-per-order floor).
- Image columns from `mobifix_images.csv`.
- Template safety: delete the template's leftover rows 7+, resolve columns by row-5 attribute names, `Fulfillment by Merchant (Default)`, `Centimetres` / `Centimeters` per Valid Values, lowercase `count`, tax code A_GEN_STANDARD. A **dry validator** checks every row against the Valid Values sheet and the rules above before any upload.

### Phase 4: pilot, then waves
- **Pilot 20** (mix of brands, LCD/OLED/CareOG, 3 with-frame). Upload via the role-based "Submit products" click and confirm the filename at `/listing/status`. Gates after processing: all Success, node reads Mobile Displays, fee estimator 17%, images show on the PDP, price/qty right.
- Then waves of 100, 200, 300, 380 with a pause of at least 24 h between waves and a check each time (fee estimator, suppressed/incomplete count, Account Health). Stop on more than 5% problems.
- Rollback: qty 0 / Inactive feed per wave (never delete; the same row set builds it).

### Phase 5: Ads migration (stages as listings go live)
Mirrors Badeja, built by a new repo script `agent/scripts/ads_bulk_build.py` (the old session scripts were lost; write from the recipe):
1. **Campaign** on the MobiFix Ads account: Sponsored Products, manual keywords, screens only, same targeting/budget style as `TL_EL_SPN_SG_Mobile Screens - Arun`; the 5 campaign negatives (`battery`, `housing`, `body`, `screenguard`, `screen protector`, Negative Phrase). Campaign is created by hand once; its numeric id goes into the sheet.
2. **One ad group per model family**, all qualities/frames of that model as ads in the same group (Sir's 2026-08-09 rule); slash families share one group; 4G/5G separate. Ad groups can be pre-built now; Product Ad rows (by SKU) wait until the SKU is live with an image.
3. **Keywords per group:** the 19-keyword set (Phrase suffixes + Broad + 2 Exact: display, display original, combo display, display price, folder, ka display, mobile display, touch display, lcd; model strings in the style of the existing groups). Bare `<model> screen` stays out.
4. **Negatives per group:** the qualifier words (pro, max, plus, lite, ultra, se, power, prime, neo, gt, turbo, mini, edge, air, xl, fe) minus any word in the group's own name; Negative Exact for a Pro group blocking the base; never a phrase-negative that is a substring of the group's own model; no blanket 4g/5g negatives. Archive is banned for groups, ads and positive keywords (pause only).
5. **Proven data carried over:** join Badeja's performance (Search_Term_Report_MERGED, ads_harvest, ads_deep, adgroup maps) to MobiFix models. Models that converted on Badeja start with their winning terms as Exact and the proven bid; the rest start at Rs1.20 (Phrase/Broad) and Rs2.00 (Exact). The 39 proven groups and the 14 harvested exact terms go first.
6. **Enhancements (mine):** (a) roll out in tiers, top 100 sellers first, because 87 of 127 Badeja groups got almost no traffic; (b) quality-aware negatives (an LCD-only group blocks `oled`, `original` etc.); (c) auto-pause rule at 30 clicks with no order, review at 60; (d) a hard daily budget cap while the account has no reviews; (e) check price/PDP before blaming keywords (Badeja's wasted clicks were conversion, not keyword, problems); (f) weekly search-term pass reusing the existing weekly optimisation pipeline; (g) ROAS target 10-12x, breakeven 6.35x.
7. Upload the Create rows via the Bulk Operations sheet (about 36,000 rows for 1,000 groups, in batches of a few hundred groups), verify with the retrieveReport replay, log results.

### Phase 6: monitoring and tracking
Per wave: suppressed/incomplete count, fee estimator, first orders, ad spend vs sales. One tracker file, updated in place (`project_mobifix_migration` memory + `data/mahika/mobifix_migration/`). SPN replies (99 providers contacted, from 3 Dec) feed the non-returnable / fee-reduction question; flat file cannot set non-returnable, so it is not a goal of this build.

## 4. Scripts to write (repo, `agent/scripts/`)
- `mobifix_master.py` (Phase 1 master + coverage matrix)
- `mobifix_images.py` (select, clean, 800 px process, contact sheets, R2 upload, urls csv)
- `mobifix_listing_build.py` (titles, bullets, attributes, dry validator, feed .xlsm)
- `ads_bulk_build.py` (campaign-ready bulk sheet; reuses the Badeja recipe and negatives rules)
- Reuse: `nimbus_track._launch` profile pattern, the flat-file XML-surgery builder pattern, `spn_outreach.py` account-switch code.

## 5. Verification
- Phase 1: no listing without a strict match; counts reported (LCD / OLED / CareOG, with frame) and a no-image list.
- Phase 2: every main image reviewed (vision + 5% human), all images 800x800, no tool kit / watermark, frame matches the title; pass-rate reported.
- Phase 3: dry validator zero errors; spot-read 20 titles and bullets (device name present in both).
- Phase 4: per wave: processing report all Success, fee estimator 17%, PDP image check on 10 random ASINs, Account Health.
- Phase 5: bulk upload row success rate, one ad group opened in the console, bids and negatives equal to the sheet.

## 6. Risks
- Image coverage is the limit: Mongo alone about 50%; after MaxBhi/Sunsky the real count comes from the matrix. Wrong-model matches (Hot S3X vs S3, 300 vs 300 Ultra) are the biggest accuracy risk: strict matches only.
- MaxBhi has one grade only, so LCD is safe; Sunsky OLED/Original labels come from titles (needs a CareOG = Sunsky "Original" mapping rule, to be confirmed with Sir).
- New account with 1,000 listings and no reviews may convert worse than Badeja; Badeja already runs at ROAS about 10 with thin margin (breakeven 6.35x). Hence tiers, budget cap and waves.
- Account health: mass creation, high refund rates (55 to 70% on Badeja) and a fresh account; keep prices on the cost-floor rule and watch ODR/late shipment.
- Image copyright/watermark: MaxBhi/Sunsky images are competitors' photos; keep them watermark-free and expect possible takedown notices (Sir to accept this risk).
- Rate limits: MaxBhi 0.5 req/s max; Amazon Ads console 3-way concurrency; one Seller Central window at a time.
- Seller Central flat-file validation takes minutes per batch; one missed enum fails the whole batch.

## 7. Order of work and rough effort
1. Phase 0 decisions + readiness checks (same day).
2. Phase 1 matrix (1 day), Phase 2 images (2 to 3 days incl. review), Phase 3 build (1 day).
3. Pilot 20 (1 day plus processing), then 4 waves (about 5 days with the 24 h gaps).
4. Ads: pre-build now, Product Ad rows follow each wave; tier 1 (top 100) the same week, rest over the next 2 to 3 weeks.

## 8. Decisions (Sir, 2026-12-03)
1. Scope: **all 1,940 groups** (list everything, stock is matched afterwards). Still built in waves, tier 1 (1,008) first, then tier 3 (841) and tier 2 (91).
2. Qty per listing: **50** on every listing (listing only, stock aligned later).
3. Prices: **Badeja's current cost-floor price** for the same model+quality, MRP about 1.9x. Yes.
4. Images: Sir wants **low resolution on Amazon** so the originals on the site / Cloudflare stay safe from copying. Protection rules (see 8a). Upload permission for a new prefix still to be re-confirmed by Sir after he sees 8a.
5. CareOG = Sunsky "Original" grade: **yes**.
6. Frame listings: only where the source says "with frame" AND the image shows it: **yes**.
7. MobiFix Ads: Sir said create the Ads account if it does not exist. **Blocked** until the seller account's bank verification passes (see 8b). Daily budget not answered: keep **Rs 1,000 cap, tier 1 only** as the default, campaign created Paused.
8. Titles: keep `(No Fingerprint Support)` on LCD titles: **yes**.

### 8a. Keeping the originals safe (image rules)
- Only downsized copies ever leave our storage: Amazon copies get **800 px max** (Sir may lower it; Amazon accepts about 500 px minimum, zoom needs about 1,000 px, so 800 px means no zoom, to be confirmed in the pilot).
- Originals (Mongo / R2 products/, MaxBhi, Sunsky) are never referenced in the flat file.
- New separate prefix `amazon-mobifix/`; file names are random hashes (no SKU or supplier id in the name or path); EXIF/metadata stripped; no directory listing.
- Prefer time-limited signed URLs, or a public prefix that is **emptied after Amazon has ingested the images** (Amazon re-hosts them on its own CDN, so the R2 copies are not needed afterwards).
- No watermark on the main image (Amazon policy); a small corner mark on secondary images is allowed if Sir wants it.
- Honest limit: anyone can still save the 800 px image from the Amazon page; the protection is that nobody gets the full-size file.

### 8b. Blocker found 2026-12-03: MobiFix bank verification FAILED
- Seller Central India, merchant A1SNIQC3RMITB8 (MobiFix): onboarding step "Bank details" shows "Bank account verification failed as bank account details are invalid. Please provide valid bank details linked to your GST/PAN."
- The form has the **Account holder name autofilled with an email address** (not the name on GST/PAN) and a pre-filled account number; the re-enter and IFSC fields are empty. This is the likely cause and also why Account Info says "India Inactive".
- Only Sir can fix it (bank account number, IFSC and holder name are never typed by Claude). Amazon text says products can still be added while verification is pending; Advertising menu / Ads account need the account to leave onboarding.

### 8c. Import Hub category / all-listings report check (Sir 2026-12-03)
- `data/mahika/business_reports/importhub/raw/importhub_all_listings_report_2026-11-21.txt`: 2,419 rows, 2,410 ASINs, status 2,413 Inactive + 6 Incomplete (no active listing). Basic fields only (title, price, qty, status); no bullets or image URLs.
- Queue coverage: 1,672 of 1,940 groups have their ASIN in this report; Badeja's report adds 245; **1,917 of 1,940 covered**, 23 groups (14 tier 1, 9 tier 2) are in neither report (titles/models come from the sales data only).
- A real **Category Listings Report** (bullets, images, attributes) for Import Hub was **not found locally**; it has to be requested in the Import Hub Seller Central (Inventory > Inventory Reports) if Sir wants its bullets/images as extra source.
