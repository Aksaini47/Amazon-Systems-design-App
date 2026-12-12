# RF Logger

Android app for Amazon-seller shipment evidence: record packing (PK) and
return-unpacking (RT) video + QC photos per order, named and foldered so a
SAFE-T claim can be filed from the media alone. **Local-only** — media stays
on the phone (backend sync was removed in 2.0.0 patch 8).

## Flow

- **Accounts**: the home screen has four buttons — **Badeja Enterprises** and
  **MobiFix Traders**, each with its own PK (Pack) and RT (Unpack). The account
  is saved with every shipment: an `account` section (`name` + `code`) in
  `meta.json`, `account=` on every activity-log line, and a `-BD` / `-MF` tag
  on draft file names so a draft finished later from the Gallery keeps it
  (drafts from before this have none — set it in Edit order). Edit order also
  changes an order's account. The volume keys open the account used last.
- **PK** — scan the order label (barcode/OCR) → record packing video →
  front/back photos → saved to `{orderId}-PK/`.
- **RT** — record unpacking → QC verdict (OK / DAMAGED / DIFFERENT /
  DAMAGED + DIFFERENT / EMPTY BOX) → claim photos when the verdict is not OK
  (contents, front, back, serial — optional — then the return label LAST, as
  the product is already in hand when the video stops) → scan the return label
  (**either** an Order ID — Amazon `407-1234567-1234567` or the website's `RF-YYMMDD-NNNN`, e.g. `RF-261104-0004`, typed with the RF- shortcut — **or** a tracking ID (AWB) is enough to save; the order folder is named after the Order ID, or after the AWB when only that was read. A typed AWB needs 12+ digits or the exact format of India Post / DTDC / Shadowfax / Ekart / Xpressbees; a half-typed Order ID still blocks until fixed or cleared. Settings > Returns > Save needs = "Order ID" brings back the old rule) →
  saved to `{orderId}-RT/` with `claim_trigger` in `meta.json`.
  A **Remarks** box (optional, RT) sits right under the AWB / Order ID fields on
  the label screen for what is actually different in the shipment or product
  when the reason and sub-reason are not enough; it is saved as `remarks` in
  `meta.json` and editable in Edit order. Order ID, AWB and Remarks all open the
  full Gboard (suggestion strip + voice mic); the Order ID / AWB formatters
  still keep each shape strict however the text arrives.
  Sub-reasons (Amazon's SAFE-T wording) exist only inside DAMAGED (heavily
  damaged / minor damage / mildly used / heavily used) and DIFFERENT
  (different item / counterfeit); DAMAGED + DIFFERENT, OK and EMPTY BOX ask
  none. The main reason and its sub-reason are written together — `qc=` +
  `qc_sub=` on every activity-log line, `verdict` + `qc_sub_reasons` in
  `meta.json`.
- **Settings are arranged by mode**: General (resolution, frame rate, shutter
  sounds, photo timestamp, Do Not Disturb while recording), Packing (PK),
  Returns (RT), Storage & log. PK and RT each have their own frame ratio,
  default zoom, microphone, **photo countdown** (Off / 3 / 5 / 10 s; PK = front
  and back photos, RT = the claim photos; Off = tap CAPTURE for each), label
  scanner, auto scan + delay and auto save; PK also has "Start video after
  photos", RT has "Save needs". A mode never set keeps what it used before
  (the old single values are read as fallbacks), Restore defaults clears all.
- Label screen (PK + RT): opens on the scanner chosen in Settings > Packing (PK) / Returns (RT) > Label scanner (each Barcode unless changed); BARCODE is the live reader (a short strip frame, one barcode at a time); a floating BARCODE | TEXT switcher moves to OCR (3:4 frame) for torn/faded labels. The reader analyses every frame for Code128 / Code39 / QR only; "Camera not starting" + Retry appears only when the camera itself fails (no barcode in view just changes the hint), and Retry rebuilds the scanner from scratch. OCR AWBs are repaired by position (0/O, 1/I, 5/S ...) against the courier format, and a lettered or repaired OCR read waits for a SAVE tap instead of auto-saving. Order ID and AWB use the English Gboard (suggestions + voice on, autocorrect off). **The fields are never rewritten while they are being typed or dictated** — Android restarts the keyboard when the app changes the text it just sent, and that switches Gboard's voice typing off after a few digits (Sir, 2026-12-12). Hyphens, CAPITALS and dropped spaces are applied when the field is left, when SAVE is tapped, or (Order ID) when it is complete; every check and the saved value use the tidy form (`OrderIdFormat` / `AwbFormat` in `utils/order_id_input_formatter.dart`).
- Activity log (Settings): opens on **Orders** — one card per order under each
  day, in plain words (result chip Saved / Draft / Problem, QC reason, AWB,
  video length); tap a card for the whole story, with the raw log lines
  verbatim under "Technical details". **Find** (Order ID or AWB, hyphens and
  case ignored, or a word like "damaged"), quick filters (All / PK / RT /
  Problems / Drafts) and a go-to-date calendar. The **Raw log** tab is the
  every-line viewer with the fast scroller. Parsing / grouping / find live in
  `utils/activity_log_model.dart`.
  Every app run gets a **session ID** (`yyMMdd-HHmm-xxx`), written on each log
  line as a last `session=` field (older lines simply have none), mirrored to
  Firestore as `session_id`, and shown in a card's detail sheet. The **Export**
  button (top right) saves the whole log as one `rf_activity_log_<day>.txt`;
  open it on the office PC with `tools/activity_log_viewer.html` (double-click,
  drop the file; offline, nothing uploaded): the same Orders view plus an
  "App sessions" tab, find, filters and the raw lines.
- Gallery: browse, edit, re-tag, pinch-zoom; drafts auto-recovered after a
  crash. "Replace photo" (and capturing a missing draft photo) opens the app's
  own camera — 3:4 viewfinder, tap to focus, pinch zoom, flash, Retake / Use
  photo — never the phone's camera app.
- Video player (`widgets/rf_video_player.dart`): pinch to zoom (6x) and pan
  while zoomed; double-tap the left / right edge for -10 s / +10 s (keep
  tapping to keep skipping), middle double-tap zooms; swipe sideways to scrub;
  48 dp seek bar with a time bubble; 0.5x-2x speed; real full screen
  (immersive, screen kept awake, rotate button, swipe down to close) that hands
  the same controller over, so playback carries on. Bottom sheets with fields
  (Edit order) use `RfSheetBody`, which clears the navigation bar and keyboard.

## Stack

Flutter (Shorebird-pinned SDK), CameraX, ML Kit OCR, mobile_scanner,
Firebase Crashlytics. Design tokens live in `lib/theme/` (RfColors / RfGlass).

## Develop

```powershell
flutter pub get
flutter analyze   # must stay at 0 issues (CI enforces)
flutter test      # 35+ tests, CI enforces
```

## Ship

OTA patches and releases go through **Shorebird** — never bare
`flutter build`. Rules live in `.claude/skills/shorebird-release/SKILL.md`;
the automation is [tools/ship.ps1](tools/ship.ps1):

```powershell
./tools/ship.ps1                      # auto: Dart-only → patch, native → release
./tools/ship.ps1 -Mode release        # full release (bumps pubspec build number)
./tools/ship.ps1 -Mode patch -ReleaseVersion 2.1.0+9
```

Key rules: `--no-tree-shake-icons` always (baked into ship.ps1); a patch's
`--release-version` must exactly match the release installed on the phone;
native/dependency changes require a full release + reinstall.

Release builds are **deliberately debug-signed** (see the note in
`android/app/build.gradle`) — the keystore is backed up at
`C:\RF-Logger-Backups\`. Changing the signature would force an uninstall and
wipe captured evidence.
