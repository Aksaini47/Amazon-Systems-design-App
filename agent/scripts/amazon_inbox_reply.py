"""Samvaad reply pipeline for Amazon Buyer-Seller Messaging (see .claude/agents/samvaad.md).

  python agent/scripts/amazon_inbox_reply.py plan        latest.json (facts from amazon_inbox_check.py) -> scenario + draft + lint -> plan.json (offline)
  python agent/scripts/amazon_inbox_reply.py send [--dry] [--only <name|order>] [--approve] [--resolve] [--force-template T#]
                                                         sends SEND items through the case composer (visible Playwright).
                                                         --dry fills the composer, screenshots, clears it (nothing is sent).
  python agent/scripts/amazon_inbox_reply.py templates   print every template (EN / HI)
  python agent/scripts/amazon_inbox_reply.py lint "text" run the strict pre-send lint on a text
  python agent/scripts/amazon_inbox_reply.py selftest    lint + decision unit tests

Safety: the model never types into the composer. Replies are built only from TEMPLATES + facts, must pass lint(), are verified by
sha16 before Send and re-read after Send. Live sends need samvaad_state.json auto_send=true, or --only <case> --approve (Sir's OK).
Refunds, cancellations, return decisions, Report Message, attachments and settings are never touched.
"""
from __future__ import annotations

import difflib
import hashlib
import io
import json
import re
import sys
from datetime import datetime, timedelta
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / "data" / "mahika" / "inbox"
STATE_F = OUT / "samvaad_state.json"
SENT_LOG = OUT / "sent_log.jsonl"
INBOX = "https://sellercentral.amazon.in/messaging/inbox"
SIGN = {"en": "Regards,\nBadeja Enterprises"}
RTO = ("RTO_RECEIVED", "RTO_IN_TRANSIT")
RTO_COURIER_CHARGE = 100      # Sir 2026-10-28: refused / unreachable BEFORE the Amazon promised delivery date -> Rs 100 courier charge from the customer (deducted from the refund)
MOVING = ("DELIVERED", "IN_TRANSIT", "OUT_FOR_DELIVERY")

# ------------------------------------------------------------------ templates (single source of truth)
TEMPLATES = {
    # English only, professional and technical (Sir 2026-10-21). One template = one scenario; wording is the single source of truth.
    "T1": {"name": "cancel asked, order already dispatched / delivered", "resolve": True,
           "en": "Dear Customer,\nRegarding order {order_no}: the shipment was dispatched via {carrier} (tracking ID {awb}){clause_en}. As the order has already been shipped, it cannot be cancelled.{t1_tail}\n" + SIGN["en"]},
    "T2": {"name": "shipped-marked but not moving (delay)", "resolve": True,
           "en": "Dear Customer,\nRegarding order {order_no}: we apologise for the delay. The shipment is still being processed for dispatch.{eta_clause}\n" + SIGN["en"]},
    "T3": {"name": "where is my order / ETA (moving)", "resolve": True,
           "en": "Dear Customer,\nRegarding order {order_no}: {t3_lead} {carrier} (tracking ID {awb}). Current courier status: {status_en}.{eta_clause}\n" + SIGN["en"]},
    "T5": {"name": "refund already issued (fact from the order page): details + Amazon Customer Support for the status", "resolve": True,
           "en": "Dear Customer,\nRegarding order {order_no}: {rto_en}a refund of Rs {amount} has been issued for this order.{rto_charge_done} Refunds are processed by Amazon to the original payment method. If the amount is not reflected in your account, please contact Amazon Customer Support by phone from the Customer Service section of your Amazon account; they can check the refund status with the payment partner.\n" + SIGN["en"]},
    "T6": {"name": "tracker says delivered but buyer says not received: delivery facts + ask to check with family/neighbours/security", "resolve": True, "alert": True,
           "en": "Dear Customer,\nRegarding order {order_no}: as per the courier tracking, this shipment was delivered by {carrier} (tracking ID {awb}) on {delivered_date}. Please check with your family members, neighbours or building security, as the parcel may have been received on your behalf.\nIf you still cannot locate the parcel, please reply here and we will check further with the courier.\n" + SIGN["en"]},
    # Sir 2026-10-20: buyer still disputes delivery after T6 -> courier tracking facts. TEXT ONLY (no link, no attachment: Amazon G1701);
    # the tracker-page screenshot is saved to data/mahika/inbox/proof/ for Sir. Sent once per order (T7_MARKS detect a repeat), then Sir takes over.
    "T7": {"name": "buyer disputes a delivered shipment: courier tracking facts (text only, screenshot saved for Sir)", "resolve": True, "alert": True,
           "en": "Dear Customer,\nRegarding order {order_no}: the courier tracking shows this shipment ({carrier}, tracking ID {awb}) as Delivered. Delivery was recorded on {when_en}{loc_en}.{ver_en}\nWe request you to check once more with your family members, neighbours or building security. You may also look up the same tracking ID in the courier's own app or on its tracking page.\n" + SIGN["en"]},
    # Sir-approved text for a defect claim where Amazon still shows the order as not delivered (ayesha 2026-10-20). Only via `send --only <case> --approve --force-template T8`.
    "T8": {"name": "defect claim while Amazon's status lags: ask for evidence + state the courier delivery fact (Sir-approved text, manual use)", "resolve": True,
           "en": "Dear Customer,\nRegarding order {order_no}: we are sorry that the display is not working properly. To investigate your request, please share a clear video and photos that show the problem.\nOur records show that this order was delivered by {carrier} (tracking ID {awb}) on {delivered_date}. The order status in your Amazon account is updated by Amazon from the courier tracking.\n" + SIGN["en"]},
    # Sir 2026-10-20: defective product inside the return/replacement window (7 days from the courier delivery date): photos here first, then a replacement request in Amazon.
    # Replacements and refunds are raised and processed by Amazon and the buyer, never by us; policy = steer to a replacement ONLY, even when the buyer asked for a refund (Sir 2026-10-21).
    # Sir 2026-12-05: replacement-only policy. A defect on arrival inside 7 days + all warranty conditions met -> the buyer contacts our WhatsApp support, submits the proof THERE, then raises the replacement request in Amazon.
    "T9": {"name": "defect inside the 7-day window: WhatsApp support for the proof, then a replacement request in Amazon (Sir 2026-12-05)", "resolve": True,
           "en": "Dear Customer,\nRegarding order {order_no}: a replacement is available only for a defect on arrival, reported within 7 days of delivery, and only when all the warranty conditions are met: the screen has not been pasted or fitted on the device, and the warranty protection film or sticker has not been removed.\nIf the product you received is defective on arrival and these conditions are met, please contact our WhatsApp support {wa_line} and quote your order number. Please submit your proof there: clear photos of the product you received (with the packaging label visible), clear photos of all sides of the product, and a video that shows the problem (an unboxing video for a missing, wrong or damaged item).\nAfter that, you can raise a replacement request for this order from Your Orders in your Amazon account. Replacement requests are raised and processed through Amazon.\n" + SIGN["en"]},
    # Sir 2026-10-21: defect/refund asked AFTER the 7-day window -> WhatsApp support (number lives in samvaad_state.json "support_whatsapp", not in code; remove the key = kill switch,
    # the case then escalates as WINDOW_CROSSED). Amazon G1701 bans phone numbers / moving buyers off Amazon: Sir's own risk decision.
    "T10": {"name": "defect/refund asked after the return/replacement window: point to WhatsApp support (Sir's risk decision)", "resolve": True, "alert": True,
            "en": "Dear Customer,\nRegarding order {order_no}: the return and replacement window for this order has ended. For further assistance with this product, please contact our WhatsApp support on {whatsapp} and quote your order number.\n" + SIGN["en"]},
    # Sir 2026-10-30 (Telegram, Rajat): buyer cannot upload a large video in chat -> share evidence on the customer-support WhatsApp number printed on the back of the product box.
    # No number in the text; only Sir picks it (--force-template T20). Amazon G1701 moving-off-platform risk is Sir's own decision, same as T10.
    "T20": {"name": "evidence too large for chat: share it on the customer-support WhatsApp number printed on the product box (Sir's risk decision)", "resolve": True, "alert": True,
            "en": "Dear Customer,\nRegarding order {order_no}: to share large photos and videos as evidence, please contact our customer support on WhatsApp using the support number printed on the back of the product box, and quote your order number.\n" + SIGN["en"]},
    # Sir 2026-10-21: refund not received -> the buyer asks Amazon Customer Support by phone (a refund is already issued; follow-up after T5).
    "T11": {"name": "buyer still asks about a refund that is already issued: Amazon Customer Support by phone", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: a refund of Rs {amount} has already been issued for this order. Refunds are processed by Amazon to the original payment method, and the credit timeline depends on the payment method. To check the refund status, please contact Amazon Customer Support by phone from the Customer Service section of your Amazon account.\n" + SIGN["en"]},
    # Sir 2026-10-21: pre-sales question without an order -> one generic reply, Sir is alerted to answer the specifics (no link, no price, no stock claim).
    "T12": {"name": "pre-sales enquiry without an order: generic reply, Sir answers the specifics", "resolve": True, "alert": True,
            "en": "Dear Customer,\nThank you for your enquiry. Please refer to the product listing for specifications and compatibility. To confirm availability and compatibility for your device, please reply here with your phone brand and model name.\n" + SIGN["en"]},
    # Sir 2026-10-21: change-of-mind return ('I no longer want the item') on a delivered order -> policy reply. Policy text = Sir's own wording (7 days replacement for defects on arrival, warranty conditions).
    "T13": {"name": "change of mind on a delivered order: return policy", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: as per our return policy, a replacement is available only for a defect on arrival, reported within 7 days of delivery. Returns or refunds for reasons such as a change of mind are not accepted. The warranty does not apply once the screen has been pasted or fitted on the device, or if the warranty protection film or sticker has been removed.\n" + SIGN["en"]},
    # Sir 2026-10-21: refused / undelivered shipment on its way back (RTO): tell the buyer the status; Sir gets a refund card (Samvaad never refunds). Guardrails: tracker order-id match,
    # RTO state, no conflicting scans, no refund yet. Sir monitors the first orders; whether this ever becomes more automatic is his decision.
    "T14": {"name": "RTO (refused / undelivered): courier status for the buyer, refund card for Sir", "resolve": True, "alert": True,
            "en": "Dear Customer,\nRegarding order {order_no}: the shipment ({carrier}, tracking ID {awb}) could not be delivered and {rto_verb} to the seller (return to origin, RTO). Current courier status: {rto_status}. The refund will be processed against this return to origin.{rto_charge}\n" + SIGN["en"]},
    # Sir 2026-10-21: Sir cancels in Nimbus first, then on Amazon; when both show cancelled, confirm to the buyer and resolve the case. Amazon refunds on cancel by itself (we trigger nothing).
    "T15": {"name": "order cancelled (Amazon + Nimbus): confirmation, then resolve", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: your order has been cancelled. Any amount paid for this order will be refunded by Amazon to the original payment method.\n" + SIGN["en"]},
    # Sir 2026-10-21 (Himani): a CUSTOMER return (Amazon return request) -> the buyer gets the return shipment's status; the refund is processed ONLY by Amazon (we are bound by Amazon's policy,
    # a refund we trigger forfeits SAFE-T). Neutral on purpose: no accusation, no promise, no word about the inspection result (a fake / wrong-item return stays between Sir and Amazon).
    "T16": {"name": "customer return: return shipment status + the refund is processed by Amazon only (Amazon Customer Support for the status)", "resolve": True, "alert": True,
            "en": "Dear Customer,\nRegarding order {order_no}: {return_line}\nRefunds for customer returns are processed by Amazon in line with Amazon's return policy, so we cannot process or track this refund from our side. Please contact Amazon Customer Support by phone from the Customer Service section of your Amazon account to check the refund status.{photo_line}\n" + SIGN["en"]},
    # Sir 2026-10-22 round 5 (recommended options): pre-sales without an order, two specific questions. Honest wording only: our listings are COMPATIBLE replacement parts.
    "T17": {"name": "pre-sales: is it original / OEM? honest listing-based answer, Sir alerted", "resolve": True, "alert": True,
            "en": "Dear Customer,\nThank you for your enquiry. Our product is a compatible replacement display as described in the listing title and bullet points. We do not describe it as an OEM or original part. Please refer to the product listing for specifications and compatibility, and reply here with your phone brand and model name so that we can confirm availability.\n" + SIGN["en"]},
    "T18": {"name": "pre-sales: price / discount / COD / bulk: as shown on the listing, Sir alerted", "resolve": True, "alert": True,
            "en": "Dear Customer,\nThank you for your enquiry. Price and payment options are as shown on the product listing. We are unable to change them through messages.\n" + SIGN["en"]},
    # Sir 2026-10-25: a buyer who keeps asking us to refund gets one final default message and the case is resolved (refunds on returns are Amazon's, we are bound by its policy).
    # Never used for abuse / legal / A-to-z wording (those stay with Sir), never when we owe the refund (RTO), never twice for one order.
    "T19": {"name": "repeated refund demand: final default message, then resolve", "resolve": True, "alert": True,
            "en": "Dear Customer,\nRegarding order {order_no}: we have already responded to your refund request and our position remains the same. We are unable to help you further on this request. For any refund-related query, please contact Amazon Customer Support by phone from the Customer Service section of your Amazon account.\n" + SIGN["en"]},
    # Sir 2026-10-30 (railguard): the buyer repeats the same thing after our answer(s) -> one neutral final message, then resolve; later repeats are closed silently.
    "T21": {"name": "repeated message on the same request: neutral final reply, then resolve", "resolve": True, "alert": True,
            "en": "Dear Customer,\nRegarding order {order_no}: we have already shared all the information available on this request, and our position remains the same. Please refer to our earlier messages in this conversation. For any further assistance, please contact Amazon Customer Support by phone from the Customer Service section of your Amazon account.\n" + SIGN["en"]},
    # Sir 2026-10-31 (Tushar's SLA broke while his case waited): EVERY case that would go to Sir unanswered gets this neutral holding reply so the 48h SLA never runs out.
    # Overrides R-6 (no acknowledgement-only messages) on Sir's live instruction. Sent once per buyer message, max twice per thread; the case stays open for Sir (no resolve).
    "T22": {"name": "holding reply so the SLA clock stops while Sir looks at the case", "resolve": False, "alert": False,
            "en": "Dear Customer,\n{hold_lead} received your message and it is being looked into by our team. We will reply in this conversation as soon as this is done. Thank you for your patience.\n" + SIGN["en"]},
    # Sir 2026-11-28 (Ramkumar, "size issue, want to return"): we delivered exactly what the listing says -> no replacement or refund for a wrong model / size choice or a fitment mismatch.
    "T23": {"name": "delivered as listed: wrong model / size chosen or fitment mismatch, no replacement or refund", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: the product delivered matches the listing title, bullet points and compatible model details that were shown at the time of ordering. A replacement is available only for a defect on arrival, reported within 7 days of delivery. Returns or refunds for an incorrect model or size selection, or for a fitment mismatch, are not accepted. The warranty does not apply once the screen has been pasted or fitted on the device, or if the warranty protection film or sticker has been removed.\n" + SIGN["en"]},
    # Sir 2026-11-28 (Alex, no order id, model that does not exist): ask for the order number once; if the buyer writes again without one, the case is closed silently.
    "T24": {"name": "complaint without an order id: ask for the order number and phone model once", "resolve": True,
            "en": "Dear Customer,\nTo look into your request, please reply here with your Amazon order number (shown in Your Orders in your Amazon account) and the phone brand and model name.\n" + SIGN["en"]},
    # Sir 2026-11-28 (Prinsi): after an RTO the same order is never re-delivered; the buyer places a fresh order and the refund goes against the RTO (Rs 100 courier charge when the R-13 gate says so).
    "T25": {"name": "RTO and the buyer asks for re-delivery: no re-delivery, place a fresh order; refund against the RTO", "resolve": True, "alert": True,
            "en": "Dear Customer,\nRegarding order {order_no}: the shipment ({carrier}, tracking ID {awb}) could not be delivered and {rto_verb} to the seller (return to origin, RTO). Current courier status: {rto_status}. The same order cannot be delivered again. To receive the product, please place a fresh order from the product listing. The refund for this order will be processed against this return to origin.{rto_charge}\n" + SIGN["en"]},
    # Sir 2026-11-28 (Aniket asked for tracking for 4 days; the courier scan said ADDRESS INCOMPLETE/INCORRECT): give the buyer the tracking + the courier's reason, so he can fix it. Sir still gets the NDR card.
    "T26": {"name": "buyer asks for tracking / status and the courier reports a delivery problem (address / not reachable): tracking + the reason", "resolve": True, "alert": True,
            "en": "Dear Customer,\nRegarding order {order_no}: your order was dispatched via {carrier} (tracking ID {awb}). {ndr_line}\n" + SIGN["en"]},
    # Sir 2026-12-05 (Aniket lesson, R-23): a DISPATCHED shipment's address / contact number cannot be changed; the courier's NDR (undelivered) window is the only moment we can update it.
    # The buyer gets this short message; the details are kept in data/mahika/inbox/ndr_jobs.json and applied by ndr_followup.py as soon as Nimbus lists the NDR.
    "T27": {"name": "address / contact number change asked on a dispatched shipment: only possible once the courier marks it undelivered (NDR); details kept on record", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: the shipment has already been dispatched, so the delivery address or contact number cannot be changed at this stage. Once the courier marks the shipment as undelivered, we can update these details.{details_line}\n" + SIGN["en"]},
    "T28": {"name": "NDR is open and the buyer gave the new contact number / address: noted, shared with the courier for the next attempt", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: we have noted your updated {contact_what}. These details will be shared with the courier for the next delivery attempt. Please keep your phone reachable.\n" + SIGN["en"]},
    # Sir 2026-12-05 (Moto E40 "send original item"): an order-bound "original item" request. Not dispatched yet: the item is dispatched as described; already dispatched: it was dispatched after a quality check
    # as described in the listing. Never says OEM / original (T17 honesty rule stays).
    "T29": {"name": "order-bound 'send the original item' before dispatch: the item is dispatched as described in the listing after a quality check", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: we will dispatch the item as described in the product listing, after a quality check. Thank you for your patience.\n" + SIGN["en"]},
    "T30": {"name": "order-bound 'send the original item' after dispatch: already dispatched after a quality check, as described in the listing", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: the item has already been dispatched via {carrier} (tracking ID {awb}). It was dispatched after a quality check, as described in the product listing. Current courier status: {status_en}.{eta_clause}\n" + SIGN["en"]},
    "T31": {"name": "NDR is open and the buyer asked for a change without giving the details: ask for the contact number and the complete address once", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: the courier has reported that the delivery attempt was unsuccessful. Please reply here with the correct contact number and the complete delivery address, including house number, landmark and PIN code, so that they can be shared with the courier for the next delivery attempt.\n" + SIGN["en"]},
    # ---- Sir 2026-12-05 (fully autonomous mode): policy-bound replies. Every text favours the seller's policy: 7-day replacement-only, no refund promise, as described in the listing.
    "T32": {"name": "buyer says Amazon shows 10 days: the policy of this product is 7-day replacement-only, no refund", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: as stated in the product listing, this product is covered by a 7-day replacement policy, counted from the date of delivery. A return period of 10 days is not applicable to this product, and refunds are not offered under this policy. A replacement is available only for a defect on arrival, reported within 7 days of delivery, and only when all the warranty conditions are met. The warranty does not apply once the screen has been pasted or fitted on the device, or if the warranty protection film or sticker has been removed.\nIf the product is defective on arrival and these conditions are met, please contact our WhatsApp support {wa_line} and quote your order number, and submit your proof there. You can then raise a replacement request from Your Orders in your Amazon account.\n" + SIGN["en"]},
    "T33": {"name": "legal / complaint wording: the product was supplied as described, we follow Amazon's policies, nothing beyond the policy", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: the product has been supplied as described in the product listing, and we follow Amazon's seller policies and the return and replacement policy shown on the listing for every order. Under this policy, a replacement is available only for a defect on arrival, reported within 7 days of delivery, when all the warranty conditions are met. We are unable to offer anything beyond this policy. For any other query related to this order, please use the options available in your Amazon account.\n" + SIGN["en"]},
    "T34": {"name": "buyer wrote again with nothing the rules can answer: neutral, policy-bound reply", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: thank you for your message. The product has been supplied as described in the product listing, and our replies in this conversation explain the position on this order. A replacement is available only for a defect on arrival, reported within 7 days of delivery, as per the policy shown on the listing. For any other assistance, please refer to the product listing or contact Amazon Customer Support by phone from the Customer Service section of your Amazon account.\n" + SIGN["en"]},
    "T35": {"name": "buyer sends photos / video in the chat: the proof is submitted on WhatsApp support, then the replacement request in Amazon", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: we have received your message. To have the proof for this order checked, please contact our WhatsApp support {wa_line}, quote your order number and submit the photos and videos there. Proof shared on WhatsApp is checked by our support team. If the product is defective on arrival and the warranty conditions are met, you can then raise a replacement request from Your Orders in your Amazon account. Replacement requests are raised and processed through Amazon.\n" + SIGN["en"]},
    "T36": {"name": "buyer asks where a refund is, nothing is refunded and nothing is owed: policy + Amazon Customer Support", "resolve": True,
            "en": "Dear Customer,\nRegarding order {order_no}: as per our records, no refund has been issued against this order so far. Refunds are processed in line with Amazon's return policy and the policy shown on the product listing (a replacement for a defect on arrival, reported within 7 days of delivery). For any refund-related query, please contact Amazon Customer Support by phone from the Customer Service section of your Amazon account.\n" + SIGN["en"]},
    "T40": {"name": "pre-sales follow-up (the buyer replied to our pre-sales answer): refer to the listing", "resolve": True,
            "en": "Dear Customer,\nThank you for your message. Please refer to the product listing for the specifications, compatibility and availability for your device. You can place your order directly from the product listing.\n" + SIGN["en"]},
}
T9_MARKS = ("share here in this chat clear photos of the product", "Please submit your proof there")
T10_MARKS = ("return and replacement window for this order has ended",)
T12_MARKS = ("To confirm availability and compatibility for your device",)
T13_MARKS = ("Returns or refunds for reasons such as a change of mind are not accepted",)
T17_MARKS = ("We do not describe it as an OEM",)
T18_MARKS = ("Price and payment options are as shown",)
T20_MARKS = ("using the support number printed on the back of the product box",)
T32_MARKS = ("A return period of 10 days is not applicable",)
T33_MARKS = ("we follow Amazon's seller policies",)
T34_MARKS = ("our replies in this conversation explain the position",)
T35_MARKS = ("Proof shared on WhatsApp is checked",)
T36_MARKS = ("no refund has been issued against this order so far",)
T40_MARKS = ("You can place your order directly from the product listing",)
T1_MARKS = ("it cannot be cancelled",)
T27_MARKS = ("cannot be changed at this stage",)
T28_MARKS = ("we have noted your updated",)
T29_MARKS = ("we will dispatch the item as described in the product listing",)
T30_MARKS = ("It was dispatched after a quality check",)
T31_MARKS = ("Please reply here with the correct contact number",)
T22_MARKS = ("it is being looked into by our team",)
T23_MARKS = ("matches the listing title, bullet points and compatible model details",)
T24_MARKS = ("please reply here with your Amazon order number",)
T25_MARKS = ("please place a fresh order from the product listing",)
T26_MARKS = ("reply here with the complete delivery address", "keep your phone reachable for the next delivery attempt")
T21_MARKS = ("we have already shared all the information available on this request",)
T19_MARKS = ("We are unable to help you further on this request",)
T16_MARKS = ("Refunds for customer returns are processed by Amazon",)
T15_MARKS = ("your order has been cancelled",)
T14_MARKS = ("could not be delivered and",)
T7_MARKS = ("Delivery was recorded on",)         # a seller message containing one of these = T7 already sent in this thread
T5_MARKS = ("has been issued for this order",)          # T5 already sent in this thread
T11_MARKS = ("has already been issued",)         # T11 already sent in this thread

# ------------------------------------------------------------------ lint
BANNED_EN = [r"\bwill refund", r"\bwe will (process|issue|refund|replace|send|arrange)", r"\breplac", r"\bdiscount", r"\bcompensat", r"\bcoupon", r"\bvoucher",
             r"\bcashback", r"\bfraud", r"\bfake\b", r"\bcheat", r"\bpolice", r"\blegal", r"\bcourt\b", r"\bIPC\b", r"\bscam", r"\breview", r"\brating",
             r"\bfeedback", r"\bstars?\b", r"\bsupplier", r"\bprocure", r"\bwholesale", r"\bwhatsapp", r"call us", r"contact us", r"\bvisit\b", r"repairfully",
             r"\bpromise", r"\bguarantee", r"\bfree\b",
             r"\bour (mistake|fault|error)", r"\bwe (admit|accept (the |our )?(fault|responsib))", r"\b(sent|shipped|supplied|delivered) (you )?(a |an |the )?(wrong|defective|damaged|faulty)",
             r"\bfull refund", r"\bmoney.?back"]
WA_TEMPLATES = ("T9", "T10", "T20", "T32", "T35")                     # WhatsApp wording + the support number are allowed only here (Sir's risk decision)
REPLAC_TEMPLATES = ("T9", "T10", "T13", "T17", "T23", "T32", "T33", "T34", "T35", "T36")
SEVEN_DAY_TEMPLATES = ("T9", "T13", "T23", "T32", "T33", "T34", "T35", "T36")
REFUND_WORD_TEMPLATES = ("T1", "T13", "T14", "T15", "T16", "T19", "T23", "T25", "T32", "T36")
URL_RE = re.compile(r"https?://|www\.|\b[A-Za-z0-9-]+\.(?:com|in|co|net|org|store|shop|io|me|app|xyz|info)\b", re.I)
EMAIL_RE = re.compile(r"[\w.+-]+@[\w-]+\.[\w.-]+")
PHONE_RE = re.compile(r"(?<!\d)(?:\+?91[\s-]?)?[6-9]\d{9}(?!\d)")
ALLOWED_CHARS = re.compile(r"^[\x20-\x7E\n]+$")      # plain ASCII only (English only, no emoji, no symbols)


def _norm_num(tok: str) -> str:
    t = tok.replace(",", "")
    if "." in t:
        return t.rstrip("0").rstrip(".")
    return t.lstrip("0") or "0" if len(t) < 4 else t          # day numbers: "01" == "1"; long ids (AWB, order numbers) untouched


def _fact_numbers(facts: dict) -> set[str]:
    blob = json.dumps({k: facts.get(k) for k in ("order_no", "order_page", "tracking", "returns")}, ensure_ascii=False)
    nums = set(_norm_num(x) for x in re.findall(r"\d[\d,]*(?:\.\d+)?", blob))
    for r in ((facts.get("order_page") or {}).get("refunds") or []):
        nums.add(_norm_num(f"{r:.2f}"))
    return nums


def lint(text: str, facts: dict | None = None, template: str | None = None, lang: str = "en") -> list[str]:
    """Return the list of violations (empty = safe to send)."""
    facts = facts or {}
    errs: list[str] = []
    if not (20 <= len(text) <= 1000):
        errs.append(f"length {len(text)} outside 20-1000")
    if not ALLOWED_CHARS.match(text):
        errs.append("characters outside ASCII/Devanagari (emoji or symbol)")
    if re.search(r"\n{3,}", text):
        errs.append("more than two line breaks in a row")
    stripped = text
    for known in [facts.get("order_no"), ((facts.get("order_page") or {}).get("tracking_id")), ((facts.get("tracking") or {}).get("awb")), support_number() if template in WA_TEMPLATES else None]:
        if known:
            stripped = stripped.replace(str(known), " ")
    if URL_RE.search(stripped):
        errs.append("URL / domain")
    if EMAIL_RE.search(stripped):
        errs.append("email address")
    if PHONE_RE.search(stripped):
        errs.append("phone number")
    for pat in BANNED_EN:
        if template in REPLAC_TEMPLATES and pat == r"\breplac":   # T9 guides the buyer to raise a replacement request, T10 names the ended window (promises stay banned)
            continue
        if template in WA_TEMPLATES and pat == r"\bwhatsapp":   # T10 / T20 only: Sir's WhatsApp-support rule (his risk decision)
            continue
        if re.search(pat, text, re.I):
            errs.append(f"banned wording /{pat}/")
    has_refund = bool((facts.get("order_page") or {}).get("refunds"))
    if re.search(r"refund", text, re.I) and not (template in REFUND_WORD_TEMPLATES or (template in ("T5", "T11") and has_refund)):
        errs.append("refund wording only allowed in T1 / T13 / T14 / T15 / T16 / T19 / T23 / T25 / T32 / T36 (policy, RTO, cancel, customer return, final reply) and in T5 / T11 with a refund on the order page")
    if facts:
        allowed = _fact_numbers(facts)
        if template in WA_TEMPLATES and support_number():
            allowed.add(support_number())
        if template in ("T1", "T5", "T14", "T25"):
            allowed.add(str(RTO_COURIER_CHARGE))                                      # Sir 2026-10-28 courier charge
        if template in SEVEN_DAY_TEMPLATES:
            allowed.add("7")                                                        # the 7-day replacement window in Sir's policy text
        if template == "T32":
            allowed.add("10")                                                       # the buyer's "10 days" is named once, to say it does not apply
        for tok in re.findall(r"\d[\d,]*(?:\.\d+)?", text):
            if _norm_num(tok) not in allowed:
                errs.append(f"number {tok} not found in facts")
        for nm in facts.get("buyer_names") or []:
            if len(nm) >= 3 and re.search(rf"\b{re.escape(nm)}\b", text, re.I):
                errs.append(f"customer name {nm}")
    if not re.match(r"^Dear Customer,\n", text):
        errs.append("missing greeting")
    if not text.rstrip().endswith("Badeja Enterprises"):
        errs.append("missing sign-off")
    return errs


# ------------------------------------------------------------------ date helpers
MONTHS = {m: i for i, m in enumerate(["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"], 1)}


def fmt_date(s: str | None) -> str | None:
    """'Mon, 28 Sept, 2026 IST' / 'Sep 22, 2026 17:24' / '22 Sept 2026 ...' -> '28 Sep 2026'."""
    if not s:
        return None
    m = re.search(r"(\d{1,2})\s+([A-Za-z]{3,9})\.?,?\s+(\d{4})", s)
    if m:
        d, mon, y = m.groups()
    else:
        m = re.search(r"([A-Za-z]{3,9})\.?\s+(\d{1,2}),?\s+(\d{4})", s)
        if not m:
            return None
        mon, d, y = m.groups()
    if mon[:3].lower() not in MONTHS:
        return None
    return f"{int(d)} {mon[:3].title()} {y}"


# ------------------------------------------------------------------ decision
CANCEL = re.compile(r"cancel|रद्द|कैंसल", re.I)
REFUND = re.compile(r"refund|money back|paise|पैसे|रिफंड", re.I)
RETURNED = re.compile(r"already returned|returned the|return(ed)? (the )?(item|product|order)|self[- ]?return|return (picked|pick ?up|delivered|reached)|item return|वापस (कर|भेज)", re.I)
NOTREC = re.compile(r"not (yet )?(received|recieved|delivered|come|arrived)|undeliver|did(n.?t| not) (get|receive|recieve)|haven.?t (got|received)|mark(ed)? (as )?delivered|showing delivered|shows delivered|never received|नहीं मिला", re.I)
DELAY = re.compile(r"delay|\blate\b|where is|when (will|can|i will)|how long|\bstatus\b|\btrack|ship (it|the order|my order)|dispatch|कब (तक|मिलेगा)", re.I)
DEFECT = re.compile(r"defect|damag|not working|broken|dead|not starting|wrong (item|product|size|model)|wor?ng (item|product|size|model)|not what i ordered|display (is )?not|touch (is )?not|crack|खराब|टूट|item (is )?missing|missing (item|part)|incomplete|short (item|piece)", re.I)
ABUSE = re.compile(r"\bpolice\b|\blegal\b|\blawyer\b|\bcourt\b|consumer (forum|court)|\bfraud|\bcheat|\bscam|\ba[\s-]?to[\s-]?z\b|\bharass|complaint (against|to)|action against|\bsue\b|\bsuing\b", re.I)


# "I did not receive my refund" is a refund question, not a "parcel not received" claim
REFUND_NOTREC = re.compile(r"(refund|रिफंड|paise|पैसे)[^.,\n]{0,25}\b(not|never|nahi)\b|\b(not|never|nahi)\b[^.,\n]{0,25}(receiv\w*|reciev\w*|got|मिला)[^.,\n]{0,12}(refund|रिफंड|paise|पैसे)", re.I)


# Sir 2026-10-22 round 5: address / NDR problems, original-OEM questions, price / COD / discount / bulk questions
ADDRESS_RX = re.compile(r"address(?!ed)|pin ?code|landmark|unable to deliver|undeliverable|\bndr\b|incorrect add|wrong add", re.I)
PRICE_Q = re.compile(r"\b(cod|cash on delivery|discount|price|prise|cheaper|bulk|wholesale|best price|last price|rate|sasta|kam kar|offer)\b|कीमत|दाम", re.I)
ORIG_Q = re.compile(r"\b(original|orignal|oem|genuine|copy|duplicate|first copy|og|branded)\b|ओरिजिनल", re.I)
RECEIPT_ACK = re.compile(r"\b(arrived|received|recieved|delivered to me|got (the|my|it)|i have the)\b", re.I)         # the buyer confirms the parcel reached them
CHANGEMIND = re.compile(r"no longer (want|need)|don.?t (want|need)|do not (want|need)|changed my mind|change of mind|ordered by mistake|order(ed)? (it )?by mistake|not needed|no need now", re.I)


# Sir 2026-11-28: the buyer chose the wrong model / size or the part does not fit (we delivered what the listing says), asks for re-delivery after an RTO, or complains about an order without giving its id
MISMATCH = re.compile(r"size (issue|problem|is (not|wrong)|does ?n.?t)|does ?n.?t fit|do not fit|not fit(ting)?\b|too (big|small|large|tight)|(is|are|was) not (compatible|matching)|(does ?n.?t|do not|did ?n.?t) (match|suit)|ordered (the )?wrong|wrong (order|selection)|(order|ordered|bought)\w* (it )?by mistake|selected (the )?wrong", re.I)
REDELIVER = re.compile(r"re-?deliver|deliver (it |the \w+ )?again|(send|ship|dispatch|attempt|try)\w* (it |the \w+ )?again|re-?ship|re-?send|re-?attempt|(one|1) more (time|attempt|chance)|once more|dobara|phir se", re.I)
POSTORDER = re.compile(r"\b(i|we)\s+(have\s+|had\s+|already\s+)?(ordered|bought|purchased|received|got)\b|\bmy order\b|\border(ed)?\s*(id|number|no)\b|\bi placed (an|the) order\b", re.I)
NDR_RX = re.compile(r"address (incomplete|incorrect|not (found|correct|available)|issue)|incomplete[ /]*(or )?(incorrect )?address|incorrect address|(customer|consignee|cnee) (not available|unavailable|not reachable|not responding|refused)|unable to (contact|reach)|door (is )?lock|premises (closed|locked)|\bndr\b", re.I)


WINDOW10_RX = re.compile(r"\b10[\s-]*(days?|din)\b|\bten[\s-]*days?\b|return (window|period|policy)[^.\n]{0,30}\b10\b", re.I)     # "Amazon shows 10 days return" (Sir 2026-12-05: this product has a 7-day replacement-only policy)
LEGAL_RX = re.compile(r"legal notice|\badvocate\b|\battorney\b|\bFIR\b|police complaint|consumer (court|forum|commission)|court case|\bsummons\b|\bhigh court\b", re.I)    # a formal legal step: still answered, Sir gets a one-line FYI
SWEAR_RX = re.compile(r"\b(fuck\w*|bastard|bitch|asshole|madarchod|bhenchod|behenchod|chutiya|gandu|harami|kutta|bsdk)\b", re.I)                    # abusive language: silently ignored
BIGFILE_RX = re.compile(r"(video|file|photo|image|pic|clip)s?[^.\n]{0,50}(too (big|large|heavy)|large size|size (is )?(large|big|more|limit)|not (uploading|sending|going|able to (upload|send))|cannot (upload|send)|can.?t (upload|send)|upload (fail|limit|issue|error|problem))|(share|send|upload)[^.\n]{0,20}(link|drive)|\bgoogle drive\b|mail id|email id", re.I)
WANORESP_RX = re.compile(r"whatsapp[^.\n]{0,70}\b(no|not|never|didn.?t|did not|nobody|no one)\b[^.\n]{0,20}(respon|repl|answer|pick)|\b(no|not|never)\b[^.\n]{0,20}(respon|repl|answer)\w*[^.\n]{0,40}whatsapp|support (is )?not (responding|replying|picking)", re.I)


def ndr_remark(tr: dict | None) -> str | None:
    """The tracker's newest scan remark when it is an address / not-available (NDR) problem."""
    rm = ((tr or {}).get("latest") or {}).get("remark") or ""
    return rm if rm and NDR_RX.search(rm) and (tr or {}).get("state") not in ("DELIVERED", "RTO_RECEIVED", "RTO_IN_TRANSIT") else None


# Sir 2026-12-05 (R-23, R-24): the buyer asks to change the delivery address / contact number of a DISPATCHED shipment, or asks for the "original" item on an order
_PHONE_N = r"(?:phone|mobile|mob|contact|cell|whatsapp)(?:\s+(?:number|no\.?|num))?"
CONTACT_RX = re.compile(
    r"\b(?:chang\w*|updat\w*|edit\w*|correct\w*|modif\w*|alter\w*|add(?:ed|ing)?|use|put|give|take|save)\b[^.\n]{0,30}\b(?:" + _PHONE_N + r"|address|pin ?code|landmark)\b"
    r"|\b(?:new|another|different|alternate|alternative)\s+(?:" + _PHONE_N + r"|number|address)\b|\bwrong\s+(?:" + _PHONE_N + r"|number)\b"
    r"|\b" + _PHONE_N + r"\b[^.\n]{0,25}\b(?:chang\w*|updat\w*|wrong|incorrect|not\s+(?:working|reachable|active|in\s+use)|inactive|switched\s+off|new|different)\b"
    r"|\baddress\b[^.\n]{0,25}\b(?:chang\w*|updat\w*|new|different)\w*|\b(?:chang\w*|updat\w*|edit\w*|modif\w*)\s+(?:my\s+|the\s+|our\s+)?number\b"
    r"|\bsim\b[^.\n]{0,20}\b(?:not|inactive|dead|block)\w*|\botp\b[^.\n]{0,30}\b(?:not|nahi|didn)\w*|\bcall\s+(?:me\s+)?(?:on|at)\b|\bmy\s+(?:new\s+)?" + _PHONE_N + r"\s*(?:is|:)", re.I)
ORIG_ORDER_RX = re.compile(r"\b(original|orignal|genuine|oem)\b", re.I)
MOBILE_RX = re.compile(r"(?<![\d-])(?:\+?91[ -]?|0)?([6-9]\d{9})(?![\d-])")
PIN_RX = re.compile(r"(?<![\d-])([1-9]\d{5})(?![\d-])")
PICKED_RX = re.compile(r"picked ?up|pickup (done|complete)|manifested|out ?scan|in ?scan|in transit|\bhub\b|arrived|reached", re.I)


def contact_details(text: str, exclude=()) -> dict:
    """Phone / address the buyer typed (verbatim, ASCII-safe, capped). Never a guess: two different phones or two PIN codes = ambiguous (no autonomous Nimbus update)."""
    t = text or ""
    ex = {re.sub(r"\D", "", str(x)) for x in exclude if x}
    phones = list(dict.fromkeys(p for p in (m.group(1) for m in MOBILE_RX.finditer(t)) if p not in ex))
    pins = list(dict.fromkeys(m.group(1) for m in PIN_RX.finditer(t)))
    addr = None
    if len(pins) == 1:
        a = MOBILE_RX.sub(" ", re.sub(r"[^A-Za-z0-9 ,./#()\-:\n]", " ", t))
        a = re.sub(r"\s+", " ", a).strip()
        addr = a[:200] if len(a) >= 15 else None
    return {"phone": phones[0] if len(phones) == 1 else None, "phones": phones, "pincode": pins[0] if len(pins) == 1 else None, "address": addr,
            "ambiguous": len(phones) > 1 or len(pins) > 1}


def contact_what(det: dict) -> str:
    ph, ad = bool(det.get("phone")), bool(det.get("address"))
    return "contact number and address" if ph and ad else ("address" if ad else "contact number")


def is_dispatched(op: dict | None, tr: dict | None) -> bool:
    """The parcel has physically left us: a courier AWB exists AND the tracker shows movement or a pickup scan (a shipment only 'booked' / 'pickup scheduled' is not dispatched)."""
    if not ((op or {}).get("tracking_id") or (tr or {}).get("awb")):
        return False
    if (tr or {}).get("state") in MOVING + RTO + ("EXCEPTION",):
        return True
    return bool(PICKED_RX.search(((tr or {}).get("latest") or {}).get("remark") or ""))


def ndr_open(facts: dict) -> bool:
    """The courier has marked this shipment undelivered AND Nimbus lists an open NDR we may act on (Sir 2026-12-05: the address / contact window only exists then).
    facts['ndr'] (Nimbus Partner API row, read by the inbox check) is the truth; without it the tracker's own NDR scan remark is the fallback."""
    row = facts.get("ndr")
    if row:
        return row.get("status") == "open" and "reattempt" in (row.get("available_actions") or [])
    return bool(ndr_remark(facts.get("tracking")))


def tags_of(text: str) -> set[str]:
    tags = {n for n, rx in (("cancel", CANCEL), ("refund", REFUND), ("returned", RETURNED), ("notrec", NOTREC), ("delay", DELAY), ("defect", DEFECT), ("abuse", ABUSE), ("changemind", CHANGEMIND), ("address", ADDRESS_RX), ("mismatch", MISMATCH), ("redeliver", REDELIVER), ("contact", CONTACT_RX), ("original", ORIG_ORDER_RX), ("window10", WINDOW10_RX), ("legal", LEGAL_RX), ("swear", SWEAR_RX), ("bigfile", BIGFILE_RX), ("wanoresp", WANORESP_RX)) if rx.search(text or "")}
    low = (text or "").lower()
    for ph, tg in learned_phrases():                           # self-improving: phrases the agent taught (samvaad_learn.py teach), data only
        if ph in low:
            tags |= tg
    if "bigfile" in tags:
        tags.discard("mismatch")                               # "video too large" is not a size / fit complaint
    if REFUND_NOTREC.search(text or ""):
        tags.discard("notrec")
        tags.add("refundq")                                    # a question about a refund's status, not a new product claim
    return tags


# ------------------------------------------------------------------ thread helpers (who wrote what)
def msg_by(m: dict) -> str:
    """'amazon' = Amazon CS forward (has 'Reason for contact'), 'seller' = our own reply, 'buyer' = the customer's own message."""
    if m.get("by"):
        return m["by"]
    raw = (m.get("raw") or "").strip()
    if m.get("reason") or raw.startswith("Dear Amazon Seller"):
        return "amazon"
    if raw.endswith("Badeja Enterprises"):
        return "seller"
    return "buyer"


def msg_text(m: dict) -> str:
    if m.get("text"):
        return m["text"]
    return (m.get("reason") or "") if msg_by(m) == "amazon" else (m.get("raw") or "")


LIST_DATE_RX = re.compile(r"^\d{1,2} [A-Za-z]{3,9} \d{4}$")


def parse_list_rows(listing: list) -> list:
    """Rows of the Response Needed list. A normal row is 4 lines (buyer name, date, subject, SLA); a forward with NO
    buyer name is 3 lines (date, subject, SLA). The old fixed 4-line chunking dropped the nameless row (the 4 Dec
    Moto E40 case, 'Order enquiry from Amazon customer', sat unseen over SLA for 3 runs)."""
    rows, k = [], 0
    while k < len(listing):
        if LIST_DATE_RX.match(listing[k]) and k + 2 < len(listing):
            rows.append({"name": "", "list_date": listing[k], "subject": listing[k + 1], "sla": listing[k + 2]}); k += 3
        elif k + 3 < len(listing):
            rows.append({"name": listing[k], "list_date": listing[k + 1], "subject": listing[k + 2], "sla": listing[k + 3]}); k += 4
        else:
            break
    return rows


def thread_order(msgs: list[dict]) -> str | None:
    """Buyer follow-ups carry no order number: use the newest one anywhere in the thread."""
    found = next((m.get("order_no") for m in reversed(msgs) if m.get("order_no")), None)
    if found:
        return found
    # Direct buyer contact (no Amazon forward) has no order_no field: the buyer types the order id in the text (Aniket 2026-11-28).
    # Only buyer-written text, newest first, and only when the thread names exactly one order id.
    ids = []
    for m in reversed(msgs):
        if msg_by(m) == "buyer":
            ids += re.findall(r"\b\d{3}-\d{7}-\d{7}\b", msg_text(m))
    uniq = list(dict.fromkeys(ids))
    return uniq[0] if len(uniq) == 1 else None


OUTCOMES_F = OUT / "outcomes.json"
_paused_override: set | None = None             # selftest only
NEVER_PAUSED = ("T22", "T21", "T19", "T15", "T5")


def paused_templates() -> set:
    """Templates the circuit breaker switched off because buyers keep answering them angrily / repeating themselves (samvaad_learn.py outcomes). Their cases go to Sir until the template is fixed."""
    if _paused_override is not None:
        return set(_paused_override)
    try:
        return {t for t in json.loads(OUTCOMES_F.read_text(encoding="utf-8")).get("paused", []) if t not in NEVER_PAUSED}
    except Exception:
        return set()


LEARNED_F = OUT / "learned_phrases.json"
_learned_cache: list | None = None


def learned_phrases() -> list:
    """[(phrase, {tags})] taught by samvaad_learn.py teach. Data only: a phrase can add a tag from VALID_TAGS (never abuse / legal / swear), so learning can never create a new action."""
    global _learned_cache
    if _learned_cache is None:
        try:
            raw = json.loads(LEARNED_F.read_text(encoding="utf-8")) if LEARNED_F.exists() else []
        except Exception:
            raw = []
        _learned_cache = [(str(r["phrase"]).lower(), {t for t in r.get("tags", []) if t in VALID_TAGS and t not in ("abuse", "legal", "swear")}) for r in raw if r.get("phrase")]
    return _learned_cache


INTENT_F = OUT / "intent_overrides.json"
VALID_TAGS = {"cancel", "refund", "refundq", "returned", "notrec", "delay", "defect", "changemind", "address", "abuse", "mismatch", "redeliver", "contact", "original", "window10", "legal", "swear", "bigfile", "wanoresp"}


def load_intents() -> dict:
    return json.loads(INTENT_F.read_text(encoding="utf-8")) if INTENT_F.exists() else {}


def rto_before_promise(op: dict, tr: dict) -> bool:
    """Courier-charge GATE (Sir 2026-10-28). Rs 100 applies only to an RTO (refused / unreachable / undelivered) whose FIRST out-for-delivery attempt
    (Nimbus tracking page) happened on or before Amazon's estimated delivery date (order page). First attempt AFTER that date (the delay was ours)
    = no charge. Any missing date or no attempt on record = no charge (never charge on a guess)."""
    return courier_gate(op, tr)[0]


def refund_fields(op: dict, charge: bool) -> str:
    """What to type in the Refund order form (Sir 2026-10-30): the Rs 100 courier charge comes off the item price, tax is refunded in full."""
    try:
        sub, tax = float(str(op.get("item_subtotal")).replace(",", "")), float(str(op.get("item_tax")).replace(",", ""))
    except (TypeError, ValueError):
        return "form fields: item price / tax breakup not read, check the order page"
    if charge:
        return f"FORM (type numbers WITHOUT commas): Product (excluding tax) {sub - RTO_COURIER_CHARGE:.2f} (Rs {sub:,.2f} minus Rs {RTO_COURIER_CHARGE}) + Product tax {tax:.2f}; the form may also list Cash On Delivery portion and Payment method fee tax (not on the order page): refund those in full, then check the form total = order total minus Rs {RTO_COURIER_CHARGE}"
    return f"FORM (type numbers WITHOUT commas): Product (excluding tax) {sub:.2f} + Product tax {tax:.2f}; refund any Cash On Delivery portion / Payment method fee tax lines in full"


def refund_breakdown(op: dict, tr: dict) -> dict:
    """The numbers Sir types in the Refund order form + the courier-charge status, plain strings WITHOUT thousands commas (Sir 2026-10-30)."""
    charge, why = courier_gate(op, tr)
    out = {"charge_applies": charge, "charge": f"{RTO_COURIER_CHARGE}", "charge_status": ("Rs %d courier charge LAGEGA (%s)" if charge else "Rs %d courier charge NAHI lagega (%s)") % (RTO_COURIER_CHARGE, why), "product": None, "tax": None}
    try:
        sub, tax = float(str(op.get("item_subtotal")).replace(",", "")), float(str(op.get("item_tax")).replace(",", ""))
        out["product"] = f"{sub - (RTO_COURIER_CHARGE if charge else 0):.2f}"
        out["tax"] = f"{tax:.2f}"
        out["order_product"] = f"{sub:.2f}"
    except (TypeError, ValueError):
        pass
    return out


def courier_gate(op: dict, tr: dict) -> tuple[bool, str]:
    if (tr or {}).get("state") not in RTO:
        return False, "not an RTO"
    try:
        a = datetime.strptime(fmt_date(tr.get("first_ofd_at")), "%d %b %Y").date()
    except (ValueError, TypeError):
        return False, "no first out-for-delivery attempt on the Nimbus tracking page: no charge"
    try:
        b = datetime.strptime(fmt_date(op.get("deliver_by")), "%d %b %Y").date()
    except (ValueError, TypeError):
        return False, "no Amazon delivery date on the order page: no charge"
    return (a <= b), f"first out-for-delivery {a:%d %b %Y} vs Amazon delivery date {b:%d %b %Y}: " + ("attempt inside the date, charge applies" if a <= b else "attempt AFTER the date, no charge")


def is_past(deliver_by: str | None) -> bool:
    """True when Amazon's deliver-by date is already behind us ('Thu, 15 Oct, 2026 IST')."""
    d = fmt_date(deliver_by)
    try:
        return bool(d) and datetime.strptime(d, "%d %b %Y").date() < datetime.now().date()
    except ValueError:
        return False


def days_past(deliver_by: str | None) -> float | None:
    """How many days ago Amazon's deliver-by date was (None when unreadable or still ahead)."""
    d = fmt_date(deliver_by)
    try:
        n = (datetime.now().date() - datetime.strptime(d, "%d %b %Y").date()).days if d else None
    except ValueError:
        return None
    return float(n) if n is not None and n > 0 else None


THANKS_OK = set("ok okay thanks thank thankyou thx you u received it got noted fine done great good nice sir mam madam welcome will do so much very for your help the product item order hello hi dear team regards customer now is working well perfect my and".split())
PHOTO_WORDS = re.compile(r"\b(photos?|images?|pics?|pictures?|videos?|screenshots?|attached|attachment)\b", re.I)


def is_thanks(text: str) -> bool:
    """A clean closing message: only polite / positive words (no 'not', 'no', 'but', refund, return ...). Short."""
    words = re.findall(r"[a-z]+", (text or "").lower())
    return 1 <= len(words) <= 14 and all(w in THANKS_OK for w in words) and any(w in ("ok", "okay", "thanks", "thank", "thankyou", "thx", "received", "noted", "done") for w in words)


RETURN_WINDOW_DAYS = 7                      # Sir 2026-10-20: return/replacement window, counted from the courier delivery date


def days_since(s: str | None) -> float | None:
    """'Oct 01, 2026 13:32' (Nimbus format, IST) -> days elapsed since then."""
    try:
        return (datetime.now() - datetime.strptime(s or "", "%b %d, %Y %H:%M")).total_seconds() / 86400
    except ValueError:
        return None


def fmt_time(s: str | None) -> str | None:
    m = re.search(r"(\d{1,2}):(\d{2})\s*$", s or "")
    return f"{int(m.group(1)):02d}:{m.group(2)}" if m else None


def clean_loc(s: str | None) -> str | None:
    """Courier facility name for the text: 'Jewar_SJRoad_D (Uttar Pradesh)' -> 'Jewar SJRoad D (Uttar Pradesh)'. ASCII only, no @ or links."""
    t = re.sub(r"[^A-Za-z0-9 ()\-,.]", " ", (s or "").replace("_", " "))
    t = re.sub(r"\s+", " ", t).strip()
    return t[:70] or None


def status_phrase(tr: dict) -> tuple[str, str]:
    st = tr.get("state")
    if st == "OUT_FOR_DELIVERY":
        return "out for delivery", "डिलीवरी के लिए निकल चुका है"
    d = fmt_date((tr.get("latest") or {}).get("at"))
    return (f"in transit, last updated on {d}" if d else "in transit"), (f"रास्ते में है, आखिरी अपडेट {d}" if d else "रास्ते में है")


def render(tid: str, lang: str, facts: dict) -> str:
    op, tr = facts.get("order_page") or {}, facts.get("tracking") or {}
    st = tr.get("state")
    f = {"order_no": facts.get("order_no"), "carrier": op.get("carrier") or tr.get("courier"), "awb": op.get("tracking_id") or tr.get("awb"),
         "deliver_by": fmt_date(op.get("deliver_by")), "amount": f"{max(op.get('refunds') or [0]):,.2f}", "delivered_date": fmt_date(tr.get("delivered_at"))}
    d_at = fmt_date(tr.get("delivered_at"))
    f["clause_en"] = {"DELIVERED": f" and was delivered on {d_at}", "OUT_FOR_DELIVERY": " and is out for delivery"}.get(st, " and is on its way" + ("" if is_past(op.get("deliver_by")) else f". Amazon's estimated delivery date is {f['deliver_by']}"))
    f["status_en"] = status_phrase(tr)[0]
    f["rto_en"] = "the shipment was returned to us and " if st in RTO else ""
    t_at = fmt_time(tr.get("delivered_at"))                                  # T7 proof fields
    loc = clean_loc((tr.get("latest") or {}).get("location")) if st == "DELIVERED" else None
    f["when_en"] = f"{d_at} at {t_at}" if t_at else f"{d_at}"
    f["loc_en"] = f", last scan location: {loc}" if loc else ""
    f["t1_tail"] = (" If you have a concern about the product, please share the details in this chat so that we can look into it." if st == "DELIVERED" else
                    " Please accept the shipment, or refuse it at the time of delivery. The refund will be processed once the return to origin (RTO) has been initiated and the shipment is in transit back to us." + ("" if is_past(op.get("deliver_by")) else f" If the shipment is refused or cannot be delivered before the estimated delivery date shown on Amazon, a courier charge of Rs {RTO_COURIER_CHARGE} will be deducted from the refund amount."))
    rto_d = fmt_date((tr.get("latest") or {}).get("at"))
    f["rto_charge_done"] = (f" A courier charge of Rs {RTO_COURIER_CHARGE} has been deducted from the refund amount, as the shipment was refused or could not be delivered before the estimated delivery date shown on Amazon."
                            if rto_before_promise(op, tr) else "")
    f["rto_charge"] = (f" As the shipment was refused or could not be delivered before the estimated delivery date shown on Amazon, a courier charge of Rs {RTO_COURIER_CHARGE} will be deducted from the refund amount."
                       if rto_before_promise(op, tr) else "")
    f["rto_verb"] = "was returned" if st == "RTO_RECEIVED" else "is being returned"
    f["rto_status"] = (f"returned to the seller on {rto_d}" if st == "RTO_RECEIVED" else f"in transit back to the seller, last updated on {rto_d}")
    past = is_past(op.get("deliver_by"))
    f["eta_clause"] = "" if past else f" The estimated delivery date shown by Amazon for this order is {f['deliver_by']}."
    f["t3_lead"] = "we apologise for the delay. The shipment is in transit with" if past else "your shipment is in transit with"
    rets = facts.get("returns") or []
    pick = next((r for r in rets if (r.get("tracking_status") or "").lower() == "delivered"), None) or (rets[0] if rets else None)
    if not pick:
        f["return_line"] = "we could not find a return request for this order in our records."
    elif (pick.get("tracking_status") or "").lower() == "delivered":
        f["return_line"] = f"your return shipment (tracking ID {pick.get('tracking_id')}) was delivered to us on {fmt_date(pick.get('last_event')) or 'the date shown in the tracking'}."
    else:
        f["return_line"] = f"your return shipment (tracking ID {pick.get('tracking_id')}) currently shows the status: {pick.get('tracking_status')}."
    f["photo_line"] = "" if (pick and (pick.get("tracking_status") or "").lower() == "delivered") else " To process your return request, please also share here clear photos of the product you are returning (all four sides) and of the shipping box."
    lt_, nd = tr.get("latest") or {}, fmt_date((tr.get("latest") or {}).get("at"))
    f["ndr_line"] = (f"The courier reported on {nd} that the delivery attempt was unsuccessful because the customer could not be reached. Please keep your phone reachable for the next delivery attempt."
                     if NDR_RX.search(lt_.get("remark") or "") and not re.search(r"address", lt_.get("remark") or "", re.I) else
                     f"The courier reported on {nd} that the delivery address is incomplete or incorrect. Please reply here with the complete delivery address, including house number, landmark and PIN code, so that it can be shared with the courier for the next delivery attempt.")
    cr = facts.get("contact_req") or {}                                       # R-23: set by make_item from the decision (details the buyer typed)
    f["contact_what"] = cr.get("what") or "contact number"
    f["details_line"] = (" The updated details you shared are on record and will be applied if the courier marks the shipment as undelivered." if cr.get("has_details")
                         else " Please share the updated details here so that they are on record.")
    f["whatsapp"] = support_number() or ""
    f["wa_line"] = f"on {support_number()}" if support_number() else "using the support number printed on the back of the product box"
    f["hold_lead"] = f"Regarding order {facts.get('order_no')}: we have" if facts.get("order_no") else "We have"
    f["ver_en"] = " The courier's record shows this delivery as verified." if tr.get("delivery_verified") else ""
    text = TEMPLATES[tid]["en"].format(**f)
    if tid == "T5" and not f["rto_en"] and lang == "en":
        text = text.replace(": a refund", ": A refund")
    return text


def is_holding(m: dict) -> bool:
    """Our own T22 holding reply. It only stops Amazon's SLA clock; it is NEVER an answer (Sir 2026-11-28, Aniket: T21 'position remains the same' was planned although his tracking question was never answered)."""
    return msg_by(m) == "seller" and any(mk in (m.get("raw") or m.get("text") or "") for mk in T22_MARKS)


def state_of(tr: dict | None) -> str | None:
    return (tr or {}).get("state")


def _decide_core(case: dict) -> dict:
    """Deterministic scenario choice. Returns {scenario, template, action, code, why}; action SEND or ESCALATE."""
    def esc(code, why, scenario="S11"):
        return {"scenario": scenario, "template": None, "action": "ESCALATE", "code": code, "why": why}
    msgs, facts = case.get("messages") or [], case.get("facts") or {}
    if case.get("error") or not msgs:
        return esc("FACTS_MISSING", "case could not be read")
    by = [msg_by(m) for m in msgs]
    if by[-1] == "seller":
        if any(mk in (msgs[-1].get("raw") or msgs[-1].get("text") or "") for mk in T22_MARKS):      # only a holding reply went out: Sir's work is still open
            stripped = [m for m in msgs if not is_holding(m)]
            if stripped and msg_by(stripped[-1]) != "seller":                                         # 2026-12-05 self-heal: a rule added after the holding reply may answer the case now (Moto E40 'original item')
                d2 = _decide_core({**case, "messages": stripped})
                if d2.get("action") in ("SEND", "RESOLVE"):
                    return {**d2, "why": "after the T22 holding reply a rule now answers this case: " + str(d2.get("why"))}
            return esc("HOLDING_SENT", "holding reply sent (SLA safe); Sir still has to answer this case", "S12")
        return {"scenario": "-", "template": None, "action": "SKIP", "code": "WAITING_BUYER", "why": "the last message in the thread is ours: waiting for the buyer"}
    msgs = [m for m in msgs if not is_holding(m)]                  # T22 holding replies are invisible to every rule below
    by = [msg_by(m) for m in msgs]
    buyer_msgs = [m for m, b in zip(msgs, by) if b != "seller"]
    intent = {t for t in (case.get("intent_tags") or []) if t in VALID_TAGS}       # set by the agent after reading a message the regexes cannot (other language, Devanagari)
    unanswered = []
    for m, b in zip(reversed(msgs), reversed(by)):
        if b == "seller":
            break
        unanswered.append(m)
    unanswered.reverse()
    last_text = " ".join(msg_text(m) for m in unanswered) or msg_text(buyer_msgs[-1])
    t_last, t_all = (set(intent), set(intent)) if intent else (tags_of(last_text), tags_of(" ".join(msg_text(m) for m in buyer_msgs)))
    last_amz = max((i for i, b in enumerate(by) if b == "amazon"), default=-1)
    seller_replied = "seller" in by[last_amz + 1:]               # we already answered the newest Amazon forward: this is a follow-up
    mine = " ".join(m.get("raw") or m.get("text") or "" for m, b in zip(msgs, by) if b == "seller")
    last_seller = max((i for i, b in enumerate(by) if b == "seller"), default=-1)
    DEMAND = {"refund", "refundq", "returned", "changemind"}
    prior_demands = sum(1 for m, b in zip(msgs[:last_seller], by[:last_seller]) if b != "seller" and tags_of(msg_text(m)) & DEMAND)
    if "swear" in t_last and not t_last & {"defect", "refund", "refundq", "cancel", "notrec", "delay", "returned", "changemind", "mismatch", "window10", "contact", "original", "bigfile"}:
        return {"scenario": "S8", "template": None, "action": "RESOLVE", "code": "ABUSE_IGNORED", "sir_action": None,
                "why": "abusive language only, no request in it: closed silently, no reply (Sir 2026-12-05)"}
    if t_last & {"abuse", "legal"} and not t_last & {"defect", "refund", "refundq", "cancel", "notrec", "delay", "returned", "changemind", "mismatch", "window10", "contact", "original", "bigfile"}:
        if not thread_order(msgs):                                                   # no order to talk about: ask for it once, then close silently
            if any(mk in mine for mk in T24_MARKS):
                return {"scenario": "S8", "template": None, "action": "RESOLVE", "code": "NO_ORDER_ID_CLOSE", "sir_action": None, "why": "legal / complaint wording, no order id, we asked once: closed silently"}
            return {"scenario": "S8", "template": "T24", "action": "SEND", "code": "ASK_ORDER_ID", "why": "legal / complaint wording without an order id: ask for the order number once (Sir 2026-12-05)"}
        if any(mk in mine for mk in T33_MARKS):
            return {"scenario": "S8", "template": None, "action": "RESOLVE", "code": "LEGAL_REPEAT_IGNORED", "sir_action": None,
                    "why": "the buyer repeats legal / complaint wording after our policy reply (T33): closed silently (Sir 2026-12-05)"}
        return {"scenario": "S8", "template": "T33", "action": "SEND", "code": "LEGAL_GUIDE", "sir_action": None,
                "why": "legal / complaint wording: one policy-bound reply (supplied as described, Amazon's policies, nothing beyond the policy) then resolve (Sir 2026-12-05)"}
    if seller_replied and by[-1] == "buyer" and is_thanks(last_text):         # Sir 2026-10-21: a clean closing message -> resolve silently
        return {"scenario": "S12", "template": None, "action": "RESOLVE", "code": "BUYER_THANKS", "why": "the buyer only said thanks / ok after our reply: resolve the case, no message"}
    if facts.get("language") not in ("English", "Hindi") and not intent:
        return esc("LANGUAGE", f"thread language {facts.get('language')}: the agent reads the message, translates the intent and records it with the `intent` command, then re-plans (reply stays English)")
    if not thread_order(msgs):
        subj = (case.get("subject") or "").lower()
        if seller_replied:
            if any(mk in mine for mk in T24_MARKS):                                                  # Sir 2026-11-28: asked for the order id once, the buyer still gives none -> close silently (photos without an order id too, 2026-12-05)
                return {"scenario": "S6", "template": None, "action": "RESOLVE", "code": "NO_ORDER_ID_CLOSE", "sir_action": None,
                        "why": "we asked for the order number (T24) and the buyer wrote again without one: closed silently (Sir 2026-11-28)"}
            pf = last_text                                                          # Sir 2026-12-05: a pre-sales follow-up gets the matching listing answer once, then it is closed silently
            if PRICE_Q.search(pf) and not ORIG_Q.search(pf) and not any(mk in mine for mk in T18_MARKS):
                return {"scenario": "S6", "template": "T18", "action": "SEND", "code": "PRESALES_PRICE", "why": "pre-sales follow-up about price / payment: as shown on the listing"}
            if ORIG_Q.search(pf) and not PRICE_Q.search(pf) and not any(mk in mine for mk in T17_MARKS):
                return {"scenario": "S6", "template": "T17", "action": "SEND", "code": "PRESALES_ORIGINAL", "why": "pre-sales follow-up about original / OEM: honest compatible-replacement answer"}
            if any(mk in mine for mk in T40_MARKS):
                return {"scenario": "S6", "template": None, "action": "RESOLVE", "code": "PRESALES_FOLLOWUP_CLOSE", "sir_action": None, "why": "pre-sales follow-up already answered with the listing reply: closed silently"}
            return {"scenario": "S6", "template": "T40", "action": "SEND", "code": "PRESALES_FOLLOWUP", "sir_action": None,
                    "why": "the buyer replied to our pre-sales answer: refer to the listing for compatibility and availability, order from the listing (Sir 2026-12-05)"}
        if not last_text.strip():
            return {"scenario": "S6", "template": None, "action": "RESOLVE", "code": "EMPTY_FORWARD_CLOSE", "sir_action": None, "why": "empty forward / nothing to answer: closed silently (Sir 2026-12-05)"}
        pt = last_text
        if POSTORDER.search(pt):                                                   # a complaint about an order that carries no order id (Alex): ask for it once
            return {"scenario": "S6", "template": "T24", "action": "SEND", "code": "ASK_ORDER_ID", "alert": True,
                    "why": "complaint about an order but no order id in the thread: ask for the order number and the phone model once (Sir 2026-11-28); a second message without it is closed silently"}
        is_price, is_orig = bool(PRICE_Q.search(pt)), bool(ORIG_Q.search(pt))
        if is_price and not is_orig:
            return {"scenario": "S6", "template": "T18", "action": "SEND", "code": "PRESALES_PRICE", "alert": True,
                    "why": "pre-sales price / discount / COD / bulk question (Sir 2026-10-22): price and payment are as shown on the listing, Sir is alerted"}
        if is_orig and not is_price:
            return {"scenario": "S6", "template": "T17", "action": "SEND", "code": "PRESALES_ORIGINAL", "alert": True,
                    "why": "pre-sales original / OEM / quality question (Sir 2026-10-22): honest compatible-replacement answer, Sir is alerted"}
        return {"scenario": "S6", "template": "T12", "action": "SEND", "code": "PRESALES_GENERIC", "alert": True,
                "why": "pre-sales question without an order (Sir 2026-10-21): generic reply, Sir is alerted to answer the specifics"}
    op, tr = facts.get("order_page"), facts.get("tracking")
    if not op:
        return esc("FACTS_MISSING", "order page not read")
    ret_req = any((m.get("return_requested") or "").lower().startswith("yes") for m in msgs)
    def final_refund_reply(why_tail: str = "") -> dict:
        return {"scenario": "S5", "template": "T19", "action": "SEND", "code": "REFUND_REPEAT_CLOSE", "alert": True, "sir_action": ret_card if (returned or ret_open) else None,
                "why": "the buyer keeps asking for a refund after our answer: final default message + resolve (Sir 2026-10-25). " + why_tail}
    ret_open = bool(facts.get("returns")) and bool(t_last & {"defect", "refund", "refundq"})       # a return request already exists for this order
    returned = "returned" in t_last or ret_req or ret_open                  # a customer-initiated return: NEVER refunded by us (SAFE-T), Sir is informed with the delivery facts
    delivery_note = f"tracker {state_of(tr)}, delivered {(tr or {}).get('delivered_at')}, code verified={(tr or {}).get('delivery_verified')}"
    rets = facts.get("returns") or []
    ret_note = " | ".join(f"return request {r.get('requested')} ({r.get('state')}; {r.get('reason')}{': ' + r['comment'] if r.get('comment') else ''}): {r.get('carrier')} {r.get('tracking_id')} = {r.get('tracking_status')} {r.get('last_event') or ''}".strip()
                          for r in rets) or "no return request found in Manage Returns"
    def customer_return(why_tail: str) -> dict:
        if any(mk in mine for mk in T16_MARKS) and seller_replied and not any(mk in mine for mk in T19_MARKS):
            return final_refund_reply(why_tail)
        if facts.get("returns") is not None and any(mk in mine for mk in T16_MARKS) and not seller_replied and not any(mk in mine for mk in T19_MARKS):
            return {"scenario": "S5", "template": "T16", "action": "SEND", "code": "CUSTOMER_RETURN_REPEAT", "alert": True, "sir_action": ret_card,
                    "why": "a new Amazon forward about a return we already answered: the same T16 response with the current status, then resolve (Sir 2026-10-30). " + why_tail}
        if facts.get("returns") is None or any(mk in mine for mk in T16_MARKS):
            return {"scenario": "S5", "template": None, "action": "ESCALATE", "code": "RETURN_CLAIM_UNVERIFIED", "sir_action": ret_card, "why": why_tail}
        return {"scenario": "S5", "template": "T16", "action": "SEND", "code": "CUSTOMER_RETURN_STATUS", "alert": True, "sir_action": ret_card,
                "why": "customer-initiated return (Sir 2026-10-21): return shipment status + the refund is processed ONLY by Amazon; Sir gets the inspection / SAFE-T card. " + why_tail}
    ret_card = (f"CUSTOMER RETURN: order {thread_order(msgs)} | {delivery_note} | {ret_note} | Do NOT click Issue refund (a refund we trigger forfeits SAFE-T). "
                "Inspect the returned item first; if it is not what was sent (wrong / damaged / used) the remedy is a SAFE-T claim.")
    state = (tr or {}).get("state")
    if re.search("cancel", op.get("status") or "", re.I) and tr and state in ("NOT_MOVING", "IN_TRANSIT", "OUT_FOR_DELIVERY", "DELIVERED", "EXCEPTION"):
        return {"scenario": "S1", "template": None, "action": "ESCALATE", "code": "CANCELLED_BUT_SHIPMENT_ACTIVE", "alert": True,
                "sir_action": f"STOP: order {thread_order(msgs)} is cancelled on Amazon but the Nimbus shipment {op.get('tracking_id')} is {state} (last scan {(tr.get('latest') or {}).get('at')}). Cancel the shipment in Nimbus NOW and make sure nothing is physically dispatched (Amazon cancel does not cancel Nimbus).",
                "why": f"order cancelled on Amazon but the shipment is still {state} in Nimbus"}
    if re.search("cancel", op.get("status") or "", re.I) and state == "CANCELLED":
        if any(mk in mine for mk in T15_MARKS) and "defect" not in t_last:
            return {"scenario": "S1", "template": None, "action": "RESOLVE", "code": "CANCEL_DONE_CLOSE", "sir_action": None, "why": "order already cancelled and confirmed (T15): the buyer wrote again, closed silently (Sir 2026-12-05)"}
        if "defect" in t_last:
            return esc("CANCEL_DONE", "order cancelled on Amazon and in Nimbus but the buyer reports a defect: Sir reads it", "S1")
        return {"scenario": "S1", "template": "T15", "action": "SEND", "code": "CANCEL_CONFIRMED", "why": "cancelled on Amazon AND in Nimbus (Sir's cancel flow done): confirmation reply, then resolve (Sir 2026-10-21)"}
    if op.get("refunds") and t_last & {"refund", "refundq", "cancel", "returned", "notrec", "delay"}:       # "delay" too (Sir 2026-10-30, Akum): where is my parcel on an order that is already refunded -> the refund answer
        if seller_replied and any(mk in mine for mk in T14_MARKS) and not any(mk in mine for mk in T11_MARKS + T5_MARKS):
            return {"scenario": "S5", "template": "T5", "action": "SEND", "code": "REFUND_PROCESSED", "why": f"we told the buyer about the RTO refund (T14) and Sir has issued it ({op['refunds']}): T5 with the courier-charge line"}
        if seller_replied:                                                          # Sir 2026-10-21: refund not seen -> Amazon Customer Support by phone (T11), once
            if any(mk in mine for mk in T11_MARKS):
                if any(mk in mine for mk in T19_MARKS):
                    return esc("REFUND_QUERY_REPEAT", "buyer writes again after the final default message: Sir checks", "S5")
                return {"scenario": "S5", "template": "T19", "action": "SEND", "code": "REFUND_REPEAT_CLOSE", "alert": True, "sir_action": None,
                        "why": "buyer asks about an issued refund again after T11: final default message + resolve (Sir 2026-10-25)"}
            return {"scenario": "S5", "template": "T11", "action": "SEND", "code": "REFUND_ISSUED_ASK_AMAZON", "why": f"refund {op['refunds']} is already on the order page; buyer asks again: Amazon Customer Support by phone"}
        return {"scenario": "S5", "template": "T5", "action": "SEND", "code": "REFUND_PROCESSED", "why": f"refund {op['refunds']} is on the order page"}
    if not tr or state in ("ERROR", "NOT_FOUND", "UNKNOWN", "ORDER_MISMATCH"):
        dp = days_past(op.get("deliver_by"))
        if (dp is not None and dp > RETURN_WINDOW_DAYS + 14 and state in (None, "ERROR", "NOT_FOUND", "UNKNOWN") and t_last & {"defect", "refund", "changemind", "mismatch"}
                and not t_last & {"notrec", "cancel", "refundq"} and not returned and not ret_open):          # an OLD order (Amazon date more than 3 weeks back): the 7-day window is over whatever the tracker says (swamy, Feb order)
            if not support_number():
                return esc("WINDOW_CROSSED", f"old order (Amazon delivery date {dp:.0f} days back), tracker has no data: window over, no support_whatsapp number is set: Sir answers", "S4")
            return {"scenario": "S4", "template": "T10", "action": "SEND", "code": "WINDOW_CROSSED_OLD_ORDER", "alert": True,
                    "why": f"old order (Amazon delivery date {dp:.0f} days back, window {RETURN_WINDOW_DAYS} days), the tracker has no data: WhatsApp-support guidance (Sir 2026-11-21 'check order date first'), Sir is alerted"}
        return esc("TRACKING_UNVERIFIED", f"tracker state {state}")
    if tr.get("notes"):
        return esc("TRACKING_CONFLICT", "; ".join(tr["notes"]))
    if state in RTO:
        lt = tr.get("latest") or {}
        card = (f"REFUND DUE (RTO, refund eligible): order {thread_order(msgs)} | Rs {op.get('grand_total') or '?'} | {op.get('carrier')} {op.get('tracking_id')} | RTO {state}, last scan {lt.get('at')} {lt.get('location')} ({lt.get('remark')}) | "
                "guardrails OK: tracker order id matches, no conflicting scans, no refund on the order page | " + refund_fields(op, rto_before_promise(op, tr)) + " | Sir: Seller Central > Manage Orders > open the order > Refund order (" + (f"refund = order total minus Rs {RTO_COURIER_CHARGE} courier charge (first delivery attempt within the Amazon delivery date)" if rto_before_promise(op, tr) else "full refund") + ", reason: customer refused / undelivered RTO)")
        if t_last & {"redeliver", "contact"} and not any(mk in mine for mk in T25_MARKS):      # Sir 2026-11-28 (Prinsi): no re-delivery after an RTO, a fresh order is placed, the refund goes against the RTO
            return {"scenario": "S5", "template": "T25", "action": "SEND", "code": "RTO_REDELIVER_FRESH_ORDER", "alert": True, "sir_action": card, "refund": refund_breakdown(op, tr),
                    "why": f"RTO {state} and the buyer asks for re-delivery: the same order is not re-delivered, a fresh order is placed, refund against the RTO (Sir 2026-11-28); refund card for Sir"}
        if any(mk in mine for mk in T14_MARKS):                                    # the buyer already has the status: only Sir's refund step is left
            return {"scenario": "S5", "template": None, "action": "ESCALATE", "code": "REFUND_PENDING", "sir_action": card, "refund": refund_breakdown(op, tr),
                    "why": f"RTO {state}, buyer already told (T14), no refund on the order page yet: Sir issues the refund"}
        return {"scenario": "S5", "template": "T14", "action": "SEND", "code": "RTO_STATUS_REFUND_DUE", "alert": True, "sir_action": card, "refund": refund_breakdown(op, tr),
                "why": f"RTO {state} (customer refused / undelivered): status to the buyer + refund card for Sir (Sir 2026-10-21; Samvaad never refunds)"}
    if "refundq" in t_last and not (t_last & {"defect"} or returned):
        return {"scenario": "S5", "template": "T36", "action": "SEND", "code": "REFUND_NOT_ISSUED", "sir_action": None,
                "why": "the buyer asks where a refund is, nothing is refunded and no RTO / return / cancel is open: no refund issued so far + policy + Amazon Customer Support (Sir 2026-12-05)"}
    if seller_replied and state == "DELIVERED" and "notrec" in t_last:             # delivery DISPUTE (Sir 2026-10-20): facts-only proof, once
        if any(mk in mine for mk in T7_MARKS):
            return esc("DELIVERY_DISPUTE_REPEAT", "buyer still says not received after our tracking-proof reply: Sir checks the carrier POD / handles the claim", "S11")
        if not tr.get("delivered_at"):
            return esc("DELIVERY_UNVERIFIED", "dispute but the tracker has no delivery time", "S11")
        return {"scenario": "S11", "template": "T7", "action": "SEND", "code": "DELIVERY_DISPUTE_PROOF", "alert": True, "proof": True,
                "why": "buyer disputes a delivered shipment: text-only courier facts, tracker screenshot saved for Sir (Sir 2026-10-20), Sir is alerted"}
    # ---- Sir 2026-12-05 R-23: address / contact number change on a DISPATCHED shipment. Only the courier's NDR (undelivered) window allows it.
    awb_now = op.get("tracking_id") or (tr or {}).get("awb")
    det = contact_details(last_text, exclude=[awb_now, (tr or {}).get("awb")])
    asked_details = any(mk in mine for mk in T26_MARKS + T27_MARKS + T31_MARKS)                      # we asked the buyer for the new details (T26 / T27 / T31)
    gave_details = by[-1] == "buyer" and bool(det["phones"] or det["address"]) and (len(last_text.strip()) <= 120 or asked_details)     # a bare number / address typed after we asked
    ndr_report = bool(facts.get("ndr")) and ndr_open(facts) and "address" in t_last                  # the courier / Amazon reports an address problem and Nimbus really lists the NDR as open: ask for the details
    if ("contact" in t_last or gave_details or ndr_report) and not t_last & {"cancel", "defect", "notrec", "refund", "refundq", "returned"} and state != "DELIVERED" and is_dispatched(op, tr):
        has_det = bool(det["phone"] or det["address"]) and not det["ambiguous"]
        job = {"order": thread_order(msgs), "awb": awb_now, "phone": det["phone"] if has_det else None, "address": det["address"] if has_det else None,
               "pincode": det["pincode"] if has_det else None, "has_details": has_det}
        cinfo = {"what": contact_what(det) if has_det else "contact number", "has_details": has_det}
        if ndr_open(facts):
            if has_det:
                if any(mk in mine for mk in T28_MARKS):
                    return {"scenario": "S11", "template": None, "action": "RESOLVE", "code": "NDR_UPDATE_REPEAT", "contact": cinfo, "ndr_job": {**job, "status": "READY"}, "sir_action": None,
                            "why": "NDR open and the buyer sends the details again after T28: details refreshed on the job, closed silently (R-23)"}
                return {"scenario": "S11", "template": "T28", "action": "SEND", "code": "NDR_UPDATE_NOTED", "alert": True, "contact": cinfo, "ndr_job": {**job, "status": "READY"}, "sir_action": None,
                        "why": "the courier marked the shipment undelivered (NDR open) and the buyer gave the new contact number / address: noted, ndr_followup.py applies it in Nimbus (Sir 2026-12-05)"}
            if any(mk in mine for mk in T31_MARKS):
                return {"scenario": "S11", "template": None, "action": "RESOLVE", "code": "NDR_ASK_REPEAT", "contact": cinfo, "ndr_job": {**job, "status": "NEEDS_DETAILS"}, "sir_action": None,
                        "why": "NDR open, we already asked for the details (T31) and the buyer wrote again without them: closed silently (R-23)"}
            return {"scenario": "S11", "template": "T31", "action": "SEND", "code": "NDR_ASK_DETAILS", "contact": cinfo, "ndr_job": {**job, "status": "NEEDS_DETAILS"}, "sir_action": None,
                    "why": "NDR open and the buyer asks for a change but gave no usable details: ask for the contact number and the complete address once (Sir 2026-12-05)"}
        if any(mk in mine for mk in T27_MARKS):
            return {"scenario": "S11", "template": None, "action": "RESOLVE", "code": "CONTACT_WAIT_NOTED", "contact": cinfo, "ndr_job": {**job, "status": "WAITING_NDR"}, "sir_action": None,
                    "why": "no NDR yet, T27 already sent: the new details (if any) are kept on the job, closed silently (R-23)"}
        return {"scenario": "S11", "template": "T27", "action": "SEND", "code": "CONTACT_CHANGE_WAIT", "contact": cinfo, "ndr_job": {**job, "status": "WAITING_NDR"}, "sir_action": None,
                "why": "address / contact number change asked on a dispatched shipment: it can be updated only after the courier marks it undelivered (NDR); details kept for ndr_followup.py (Sir 2026-12-05)"}
    # ---- Sir 2026-12-05 R-24: "send the original item" on an order (not delivered yet): one short answer, no OEM / original claim
    if "original" in t_last and not t_last & {"cancel", "defect", "notrec", "refund", "refundq", "returned", "contact"} and state != "DELIVERED" and not any(mk in mine for mk in T29_MARKS + T30_MARKS):
        if is_dispatched(op, tr):
            return {"scenario": "S3", "template": "T30", "action": "SEND", "code": "ORIGINAL_ITEM_DISPATCHED", "alert": True, "sir_action": None,
                    "why": "the buyer asks for the original item and the shipment is already dispatched: dispatched after a quality check, as described in the listing (Sir 2026-12-05)"}
        return {"scenario": "S2", "template": "T29", "action": "SEND", "code": "ORIGINAL_ITEM_NOT_DISPATCHED", "alert": True, "sir_action": None,
                "why": "the buyer asks for the original item and the shipment is not dispatched yet: the item is dispatched as described in the listing (Sir 2026-12-05)"}
    if "wanoresp" in t_last and not any(mk in mine for mk in T21_MARKS + T19_MARKS):      # Sir 2026-12-05 (Nilesh): "WhatsApp support did not respond, the window is running out": the short neutral final reply; Sir gets ONE line (our support gap)
        return {"scenario": "S4", "template": "T21", "action": "SEND", "code": "WHATSAPP_NO_RESPONSE", "alert": True,
                "sir_action": f"FYI: order {thread_order(msgs)}: the buyer says our WhatsApp support did not respond. The neutral final reply (T21) went out. Please check the WhatsApp support inbox for this order.",
                "why": "the buyer says WhatsApp support did not respond: short neutral final reply, one FYI line for Sir (Sir 2026-12-05)"}
    if "bigfile" in t_last and not t_last & {"cancel", "notrec"} and any(mk in mine for mk in T20_MARKS):
        return {"scenario": "S4", "template": None, "action": "RESOLVE", "code": "EVIDENCE_TOO_BIG_REPEAT", "sir_action": None, "why": "the buyer repeats the large-file problem after T20: closed silently (Sir 2026-12-05)"}
    if "bigfile" in t_last and not t_last & {"cancel", "notrec"}:          # evidence too large for chat (Rajat): WhatsApp support, now automatic
        return {"scenario": "S4", "template": "T20", "action": "SEND", "code": "EVIDENCE_TOO_BIG", "sir_action": None,
                "why": "the buyer cannot upload large photos / video in the chat: WhatsApp support (Sir 2026-10-30, automatic since 2026-12-05)"}
    if "window10" in t_last and not t_last & {"cancel", "notrec", "address", "contact"} and state == "DELIVERED" and not returned:
        dd = days_since(tr.get("delivered_at"))
        if dd is None or dd <= RETURN_WINDOW_DAYS:
            return {"scenario": "S4", "template": "T32", "action": "SEND", "code": "WINDOW_POLICY_CLARIFY", "sir_action": None,
                    "why": "the buyer says Amazon shows a 10-day return: this product has a 7-day replacement-only policy, no refund; WhatsApp support for a defect on arrival (Sir 2026-12-05)"}
    if ("address" in t_last or (t_last & {"delay", "notrec"} and ndr_remark(tr))) and not t_last & {"cancel", "defect"}:    # Sir 2026-10-22: NDR / address problems are Sir's (Nimbus NDR), no buyer reply; 2026-11-28: also when only the tracker shows it (Aniket asked for tracking, the scan said ADDRESS INCOMPLETE/INCORRECT)
        lt = (tr or {}).get("latest") or {}
        card = (f"ADDRESS / NDR: order {thread_order(msgs)} | {op.get('carrier')} {op.get('tracking_id')} tracker {state}, last scan {lt.get('at')} {lt.get('location')} ({lt.get('remark')}) | "
                f"the buyer / Amazon says: {msg_text(buyer_msgs[-1])[:170]} | Sir: Nimbus > NDR (ship.nimbuspost.com/ndr), open the AWB and re-attempt or update the address with the courier. No reply is sent to the buyer.")
        job2 = {"order": thread_order(msgs), "awb": awb_now, "phone": None, "address": None, "pincode": None, "has_details": False}
        if (ndr_remark(tr) or NDR_RX.search(last_text)) and not any(mk in mine for mk in T26_MARKS):               # the courier reports the problem: tracking + the reason + ask for the complete address (Sir 2026-11-28; automatic since 2026-12-05)
            return {"scenario": "S3", "template": "T26", "action": "SEND", "code": "NDR_TRACKING_REPLY", "sir_action": None, "ndr_job": {**job2, "status": "NEEDS_DETAILS"},
                    "why": "the courier scan reports an address / not-reachable problem: tracking + the reason + ask for the complete address; ndr_followup.py applies it when Nimbus lists the NDR (Sir 2026-12-05)"}
        if is_dispatched(op, tr) and not any(mk in mine for mk in T26_MARKS + T27_MARKS + T31_MARKS):
            return {"scenario": "S11", "template": "T27", "action": "SEND", "code": "CONTACT_CHANGE_WAIT", "contact": {"what": "contact number", "has_details": False}, "ndr_job": {**job2, "status": "WAITING_NDR"}, "sir_action": None,
                    "why": "address problem on a dispatched shipment: it can be updated only after the courier marks it undelivered (NDR) (Sir 2026-12-05)"}
        if any(mk in mine for mk in T26_MARKS) and not any(mk in mine for mk in T31_MARKS):          # the buyer answered T26 but the details are not usable yet (no PIN / no phone): ask once more
            return {"scenario": "S11", "template": "T31", "action": "SEND", "code": "NDR_ASK_DETAILS", "contact": {"what": "contact number", "has_details": False}, "ndr_job": {**job2, "status": "NEEDS_DETAILS"}, "sir_action": None,
                    "why": "the buyer answered T26 without usable details: ask once for the contact number and the complete address with PIN (Sir 2026-12-05)"}
        if any(mk in mine for mk in T26_MARKS + T27_MARKS + T31_MARKS):
            return {"scenario": "S11", "template": None, "action": "RESOLVE", "code": "ADDRESS_NDR_CLOSE", "sir_action": None,
                    "why": "address / NDR topic already answered (T26 / T27 / T31): closed silently, ndr_followup.py watches the NDR (Sir 2026-12-05)"}
        return {"scenario": "S11", "template": None, "action": "ESCALATE", "code": "ADDRESS_NDR", "alert": True, "sir_action": card,
                "why": "address problem on an order that is not dispatched: Sir decides (Sir 2026-10-22)"}
    if seller_replied and (buyer_msgs[-1].get("attachments") or PHOTO_WORDS.search(last_text)):
        if any(mk in mine for mk in T35_MARKS):
            return {"scenario": "S4", "template": None, "action": "RESOLVE", "code": "EVIDENCE_REPEAT_CLOSE", "sir_action": None,
                    "why": "the buyer sends more photos / video after we pointed to WhatsApp support: closed silently (Sir 2026-12-05)"}
        return {"scenario": "S4", "template": "T35", "action": "SEND", "code": "EVIDENCE_TO_WHATSAPP", "sir_action": None,
                "why": "photos / video in the chat: the proof is submitted on WhatsApp support, then the replacement request in Amazon (Sir 2026-12-05)"}
    if seller_replied and prior_demands >= 1 and t_last & DEMAND and not t_last & {"notrec", "address"}:        # Sir 2026-10-25: the buyer keeps demanding a refund
        if any(mk in mine for mk in T19_MARKS):
            return esc("REFUND_PRESSURE_REPEAT", "the buyer writes again after the final default message (case was resolved, it re-opened): Sir reads it", "S5")
        return final_refund_reply()
    if seller_replied:                                                              # Sir 2026-12-05: follow-ups are answered by the same rules; a repeated template turns into the final reply / silent close in decide()
        if returned:
            return customer_return(f"customer-initiated return (follow-up after our reply): do NOT refund (SAFE-T); {delivery_note}; {ret_note}: Sir decides")
        if not t_last & {"cancel", "changemind", "mismatch", "notrec", "delay", "defect", "refund", "refundq", "window10", "bigfile"}:
            if any(mk in mine for mk in T34_MARKS + T21_MARKS + T19_MARKS):
                return {"scenario": "S12", "template": None, "action": "RESOLVE", "code": "FOLLOWUP_CLOSE", "sir_action": None, "why": "the buyer wrote again with nothing new after our neutral / final reply (T34 / T21 / T19): closed silently (Sir 2026-12-05)"}
            return {"scenario": "S12", "template": "T34", "action": "SEND", "code": "FOLLOWUP_GENERIC", "sir_action": None,
                    "why": "follow-up with no topic the rules know: neutral policy-bound reply, then resolve (Sir 2026-12-05)"}
    if ret_open:                                                                    # a return request already exists: this is a customer return (T16, refunds only by Amazon)
        return customer_return(f"defect / refund claim while a return request is open: do NOT refund (SAFE-T); {delivery_note}; {ret_note}: Sir decides")
    if "mismatch" in t_last and state == "DELIVERED" and not t_last & {"defect", "notrec", "cancel"} and not returned:      # Sir 2026-11-28 (Ramkumar): we delivered what the listing says
        return {"scenario": "S4", "template": "T23", "action": "SEND", "code": "DELIVERED_AS_LISTED",
                "why": "delivered order, the buyer chose the wrong model / size or says it does not fit: policy reply, no replacement or refund (Sir 2026-11-28)"}
    if "cancel" in t_last or (t_last & {"changemind", "mismatch"} and state != "DELIVERED"):
        if state in MOVING:
            return {"scenario": "S1", "template": "T1", "action": "SEND", "code": "CANCEL_SHIPPED", "why": f"tracker {state}"}
        card = (f"CANCEL ORDER (not moving): order {thread_order(msgs)} | {op.get('carrier')} {op.get('tracking_id')} tracker {state}, last scan {((tr or {}).get('latest') or {}).get('at')} | "
                "STEP 1 Nimbus: cancel the shipment FIRST (confirm it has not been picked up) | STEP 2 Amazon: cancel the order | "
                "WARNING: cancelling on Amazon does NOT cancel Nimbus (this caused physical dispatches before). Samvaad guides, Sir executes; if the order page already shows Canceled while the Nimbus shipment is active, Samvaad raises a STOP alert.")
        return {"scenario": "S2", "template": None, "action": "ESCALATE", "code": "CANCEL_NOT_SHIPPED", "sir_action": card, "why": f"cancel asked while tracker is {state}: Sir cancels Nimbus first, then Amazon"}
    if "changemind" in t_last and state == "DELIVERED" and not t_last & {"defect", "notrec"}:      # Sir 2026-10-21: change of mind -> policy reply
        return {"scenario": "S4", "template": "T13", "action": "SEND", "code": "CHANGE_OF_MIND_POLICY", "why": "change of mind on a delivered order: return policy reply"}
    if t_last & {"notrec", "delay"} and "defect" not in t_last:
        if state in ("IN_TRANSIT", "OUT_FOR_DELIVERY"):
            return {"scenario": "S3", "template": "T3", "action": "SEND", "code": "ETA", "why": f"tracker {state}"}
        if state == "NOT_MOVING":
            return {"scenario": "S2", "template": "T2", "action": "SEND", "code": "DELAY_NOT_MOVING", "why": "shipment has not started moving"}
        if state != "DELIVERED":
            return esc("TRACKING_UNVERIFIED", f"buyer asks about the parcel but the tracker state is {state}: Sir reads it", "S11")
        if "notrec" in t_last:
            return {"scenario": "S11", "template": "T6", "action": "SEND", "code": "DELIVERED_NOT_RECEIVED", "alert": True,
                    "why": "tracker says delivered, buyer says not received: delivery facts + check with family/neighbours (Sir 2026-10-17), Sir is alerted"}
        return {"scenario": "S11", "template": "T6", "action": "SEND", "code": "DELIVERED_TRACKING_ANSWER", "sir_action": None,
                "why": "buyer asks about tracking / status and the tracker says delivered: delivery facts + check with family / neighbours (Sir 2026-12-05)"}
    if "defect" in t_last or "window10" in t_last or ("refund" in t_last and not returned):
        if (state == "DELIVERED") or (state in ("IN_TRANSIT", "OUT_FOR_DELIVERY") and RECEIPT_ACK.search(last_text)):       # Sir 2026-12-05: the proof is checked on WhatsApp, so no delivery-code wall here
            days = days_since(tr.get("delivered_at"))
            if days is None:
                days = days_past(op.get("deliver_by"))
            if days is None:
                days = 0.0                                                          # no date at all: the WhatsApp team checks the window with the proof
            if days > RETURN_WINDOW_DAYS:                                           # Sir 2026-10-21: window over -> WhatsApp support guidance (T10), automatic
                if not support_number():
                    return esc("WINDOW_CROSSED", f"defect/refund asked {days:.0f} days after delivery (window {RETURN_WINDOW_DAYS} days) and no support_whatsapp number is set: Sir answers", "S4")
                return {"scenario": "S4", "template": "T10", "action": "SEND", "code": "WINDOW_CROSSED_WHATSAPP", "alert": True,
                        "why": f"defect/refund asked {days:.0f} days after delivery (window {RETURN_WINDOW_DAYS} days): WhatsApp-support guidance (Sir 2026-10-21), Sir is alerted"}
            return {"scenario": "S4", "template": "T9", "action": "SEND", "code": "DEFECT_IN_WINDOW", "why": f"delivered {days:.0f} days ago: replacement-only policy, proof on WhatsApp support, then a replacement request in Amazon (Sir 2026-12-05)"}
        return esc("DELIVERY_UNVERIFIED", f"defect/refund asked but delivery state is {state}, verified={tr.get('delivery_verified')}", "S4")
    if returned:
        return customer_return(f"customer-initiated return / return requested, no RTO: do NOT refund (SAFE-T); {delivery_note}; {ret_note}: Sir decides")
    return esc("UNKNOWN", "no rule matched")


# ------------------------------------------------------------------ railguard: repeated buyer messages (Sir 2026-10-30)
LOOP_CODES = {"FOLLOWUP_NEEDS_SIR", "UNKNOWN", "REFUND_QUERY_REPEAT", "REFUND_PRESSURE_REPEAT", "RETURN_CLAIM_UNVERIFIED"}   # codes that would otherwise land on Sir only because the buyer wrote again
LOOP_CAP = 5                                                                                  # seller messages in one thread: from here every further auto-reply becomes the final one
FINAL_TEMPLATES = ("T21", "T19", "T15")


UNRESOLVED_RX = re.compile(r"issue remains unresolved|issue (is )?(still )?not resolved|still not resolved|not satisfied", re.I)


def is_repeat(new_text: str, earlier: list[str]) -> bool:
    """The newest unanswered buyer text says the same thing as something said before (same topic tags, or near-identical wording)."""
    nt = (new_text or "").strip().lower()
    if not nt or not earlier:
        return False
    if UNRESOLVED_RX.search(nt):
        return True                                                               # Amazon's "the buyer expressed that their issue remains unresolved" banner after our answer
    nt_tags = tags_of(nt) - {"abuse"}
    old_tags: set[str] = set()
    for e in earlier:
        old_tags |= tags_of(e)
        if difflib.SequenceMatcher(None, nt, (e or "").strip().lower()).ratio() >= 0.72:
            return True
    return bool(nt_tags) and nt_tags <= old_tags


TEMPLATE_MARKS = {"T1": T1_MARKS, "T7": T7_MARKS, "T9": T9_MARKS, "T10": T10_MARKS, "T12": T12_MARKS, "T13": T13_MARKS, "T17": T17_MARKS, "T18": T18_MARKS, "T20": T20_MARKS, "T23": T23_MARKS,
                  "T24": T24_MARKS, "T25": T25_MARKS, "T27": T27_MARKS, "T29": T29_MARKS, "T30": T30_MARKS, "T31": T31_MARKS, "T32": T32_MARKS, "T33": T33_MARKS, "T34": T34_MARKS,
                  "T35": T35_MARKS, "T36": T36_MARKS, "T40": T40_MARKS}          # templates that are never sent twice in one thread (status templates T2 / T3 / T5 / T6 / T14 / T16 / T26 may repeat with fresh facts)


def decide(case: dict) -> dict:
    """_decide_core + the railguards. (1) A rule that would send a template already used in this thread = the buyer repeats himself: ONE neutral final message (T21), then silent close.
    (2) Formal legal wording is answered by the normal policy reply and Sir gets a one-line FYI. (3) The older repeat railguard below."""
    d = _decide_core(case)
    msgs = case.get("messages") or []
    if not msgs or msg_by(msgs[-1]) == "seller":
        return d
    msgs = [m for m in msgs if not is_holding(m)]                                 # T22 holding replies are not answers (R-19)
    by0 = [msg_by(m) for m in msgs]
    mine0 = " ".join(m.get("raw") or m.get("text") or "" for m, b in zip(msgs, by0) if b == "seller")
    last_s0 = max((i for i, b in enumerate(by0) if b == "seller"), default=-1)
    new0 = " ".join(msg_text(m) for m in msgs[last_s0 + 1:])
    if d.get("action") == "SEND" and d.get("template") in TEMPLATE_MARKS and any(mk in mine0 for mk in TEMPLATE_MARKS[d["template"]]) and d.get("code") not in ("SIR_FORCED_TEMPLATE",):
        if any(mk in mine0 for mk in T21_MARKS + T19_MARKS):
            d = {"scenario": d.get("scenario", "S12"), "template": None, "action": "RESOLVE", "code": "REPEAT_AFTER_FINAL", "sir_action": None,
                 "why": f"the answer for this topic ({d.get('template')}) was already given and the final message went out: closed silently"}
        else:
            d = {"scenario": d.get("scenario", "S12"), "template": "T21", "action": "SEND", "code": "REPEAT_CLOSE", "sir_action": None,
                 "why": f"the answer for this topic ({d.get('template')}) was already given in this thread: one neutral final message + resolve (Sir 2026-12-05)"}
    if d.get("action") in ("SEND", "RESOLVE") and "legal" in tags_of(new0) and d.get("code") != "LEGAL_REPEAT_IGNORED":
        d = {**d, "alert": True, "sir_action": ((d.get("sir_action") + " | ") if d.get("sir_action") else "") + f"FYI formal legal wording in the buyer's message (order {thread_order(msgs)}); the policy-bound reply went out, nothing else is needed unless a real notice arrives."}
    by = [msg_by(m) for m in msgs]
    if "seller" not in by or not thread_order(msgs):
        return d                                                                  # no order id = pre-sales thread: the templates need an order, Sir answers
    last_seller = max(i for i, b in enumerate(by) if b == "seller")
    unanswered = msgs[last_seller + 1:]
    new_text = " ".join(msg_text(m) for m in unanswered)
    if any((m.get("attachments") or 0) for m in unanswered):
        return d                                                                  # photos / video are evidence: Sir looks at them
    n_seller = sum(1 for b in by if b == "seller")
    mine = " ".join(m.get("raw") or m.get("text") or "" for m, b in zip(msgs, by) if b == "seller")
    closed = any(mk in mine for mk in T21_MARKS + T19_MARKS)
    earlier = [msg_text(m) for m, b in zip(msgs[:last_seller], by[:last_seller]) if b != "seller"]
    if d["action"] == "SEND" and d.get("template") not in FINAL_TEMPLATES and n_seller >= LOOP_CAP and not closed:
        return {"scenario": d.get("scenario", "S12"), "template": "T21", "action": "SEND", "code": "LOOP_CAP_CLOSE", "alert": True, "sir_action": None,
                "why": f"{n_seller} messages of ours already in this thread (cap {LOOP_CAP}): neutral final message + resolve"}
    if not ((d["action"] == "ESCALATE" and d.get("code") in LOOP_CODES) or d.get("code") == "FOLLOWUP_GENERIC") or not is_repeat(new_text, earlier):
        return d
    if closed:
        return {"scenario": d.get("scenario", "S12"), "template": None, "action": "RESOLVE", "code": "REPEAT_AFTER_FINAL", "sir_action": None,
                "why": "the buyer repeats the same request after our final message: closed silently (counted in the Telegram summary)"}
    return {"scenario": d.get("scenario", "S12"), "template": "T21", "action": "SEND", "code": "REPEAT_CLOSE", "alert": True, "sir_action": None,
            "why": "the buyer repeats the same request after our answer: one neutral final message + resolve (Sir 2026-10-30 railguard)"}


def make_item(case: dict, sent_keys: set[str]) -> dict:
    d = decide(case)
    msgs = case.get("messages") or []
    order_no = (case.get("facts") or {}).get("order_no") or thread_order(msgs)
    facts = {**(case.get("facts") or {}), "order_no": order_no}
    buyer_msgs = [m for m in msgs if msg_by(m) != "seller"]
    tr, op = facts.get("tracking") or {}, facts.get("order_page") or {}
    it = {"name": case.get("name"), "click_text": case.get("click_text") or case.get("name"), "order_no": order_no, "key": case.get("key"), "language": facts.get("language"), "sla": case.get("sla"),
          "reason": (msg_text(buyer_msgs[-1]) if buyer_msgs else "")[:300], **d, "text": None, "lint": [], "resolve_after": False}
    if d.get("proof"):
        it["proof_awb"] = op.get("tracking_id") or tr.get("awb")
    if d.get("ndr_job"):                                                         # R-23: the job ndr_followup.py applies once Nimbus lists the NDR; saved only after a verified send / resolve
        it["ndr_job"] = {**d["ndr_job"], "msg_key": case.get("key"), "buyer": case.get("name")}
        facts["contact_req"] = d.get("contact")
    if d["action"] == "SEND":
        lang = "en"
        it["text"] = render(d["template"], lang, facts)
        it["lint"] = lint(it["text"], facts, d["template"], lang)
        it["resolve_after"] = TEMPLATES[d["template"]]["resolve"]
        if it["lint"]:
            it.update(action="ESCALATE", code="LINT_FAILED", why="; ".join(it["lint"]))
        elif d["template"] in paused_templates():
            it.update(action="ESCALATE", code="TEMPLATE_PAUSED", text=None, resolve_after=False, why=f"circuit breaker: template {d['template']} is paused (buyers keep repeating / escalating after it): Sir decides")
    if it["key"] in sent_keys and it["action"] == "SEND":
        it.update(action="SKIP", code="ALREADY_REPLIED", why="sent_log has this message key")
    add_holding(it, case, sent_keys)
    return it


HOLD_SKIP_CODES = ("WAITING_BUYER", "HOLDING_SENT", "ALREADY_REPLIED", "FACTS_MISSING", "LINT_FAILED")   # nothing to hold / the case could not be read (no blind send)
HOLD_MAX_PER_THREAD = 2


def add_holding(it: dict, case: dict, sent_keys: set[str]) -> dict:
    """Sir 2026-10-31: an item that would reach Sir without any reply gets the T22 holding reply so the SLA clock stops. The item stays ESCALATE (Sir's card and summary are unchanged);
    `holding` + `text` make `send` post T22 for it. Once per buyer message (sent_log key), at most HOLD_MAX_PER_THREAD per thread."""
    msgs = case.get("messages") or []
    if it.get("action") != "ESCALATE" or it.get("code") in HOLD_SKIP_CODES or it.get("holding") or not msgs or case.get("error"):
        return it
    by = [msg_by(m) for m in msgs]
    if by[-1] == "seller" or it.get("key") in sent_keys:
        return it
    mine = " ".join(m.get("raw") or m.get("text") or "" for m, b in zip(msgs, by) if b == "seller")
    if sum(mine.count(mk) for mk in T22_MARKS) >= HOLD_MAX_PER_THREAD:
        return it
    facts = {**(case.get("facts") or {}), "order_no": it.get("order_no")}
    text = render("T22", "en", facts)
    errs = lint(text, facts, "T22", "en")
    if errs:
        it["hold_lint"] = errs; return it
    it.update(holding=True, text=text, lint=[], resolve_after=False)
    return it


# ------------------------------------------------------------------ state / log
_support_override: str | None = None            # selftest only


def support_number() -> str | None:
    """WhatsApp support number for T10, from samvaad_state.json ("support_whatsapp"); None = T10 off (case escalates as WINDOW_CROSSED)."""
    n = _support_override if _support_override is not None else load_state().get("support_whatsapp")
    return n if n and re.fullmatch(r"[6-9][0-9]{9}", str(n)) else None


def load_state() -> dict:
    base = {"auto_send": False, "auto_resolve": False, "max_per_run": 12, "max_per_day": 25, "support_whatsapp": None}
    if STATE_F.exists():
        base.update(json.loads(STATE_F.read_text(encoding="utf-8")))
    return base


def read_log() -> list[dict]:
    if not SENT_LOG.exists():
        return []
    return [json.loads(x) for x in SENT_LOG.read_text(encoding="utf-8").splitlines() if x.strip()]


def sha16(t: str) -> str:
    return hashlib.sha256(t.replace("\r\n", "\n").strip("\n ").encode("utf-8")).hexdigest()[:16]


def answered_keys() -> set[str]:
    """Keys of buyer messages we really ANSWERED. A T22 holding reply is not an answer (R-19), so it does not use the key up: a rule added later can still answer the message (2026-12-05)."""
    return {x["key"] for x in read_log() if x.get("sent") and not x.get("dry") and x.get("template") != "T22"}


HOLDS_F = OUT / "holds.json"


def load_holds() -> dict:
    return json.loads(HOLDS_F.read_text(encoding="utf-8")) if HOLDS_F.exists() else {}


def build_items() -> tuple[dict, list[dict]]:
    """latest.json -> decided items (intents + holds applied). Used by BOTH `plan` and `send`, so editing plan.json by hand can never change what is sent."""
    d = json.loads((OUT / "latest.json").read_text(encoding="utf-8"))
    sent = answered_keys()
    intents, holds = load_intents(), load_holds()
    items = []
    for c in d["cases"]:
        if intents.get(c.get("key")):
            c["intent_tags"] = intents[c["key"]]
        it = make_item(c, sent)
        if c.get("key") in holds and it["action"] in ("SEND", "RESOLVE"):               # the agent / Sir held this item back
            it.update(action="ESCALATE", code="AGENT_HOLD", why="held back: " + holds[c["key"]], text=None, resolve_after=False)
            add_holding(it, c, sent)
        items.append(it)
    return d, items


def cmd_hold(args: list[str]) -> int:
    """hold --case <name|order> --reason "why" : downgrade a SEND / RESOLVE item to ESCALATE (the ONLY way an agent may hold an item back; never edit plan.json)."""
    if "--case" not in args or "--reason" not in args:
        print('usage: hold --case <name|order> --reason "why"'); return 2
    who, why = args[args.index("--case") + 1], args[args.index("--reason") + 1]
    d = json.loads((OUT / "latest.json").read_text(encoding="utf-8"))
    case = next((c for c in d["cases"] if who.lower() in (c.get("name") or "").lower() or who == thread_order(c.get("messages") or [])), None)
    if not case:
        print("NOT_FOUND: no such case in latest.json"); return 4
    cur = load_holds(); cur[case["key"]] = why[:300]
    HOLDS_F.write_text(json.dumps(cur, ensure_ascii=False, indent=1), encoding="utf-8")
    print(f"held {case['name']} ({case['key']}): {why[:80]}; run `plan` again and check the action column"); return 0


def cmd_unhold(args: list[str]) -> int:
    """unhold --case <name|order> : release a hold set by `hold` (after the rule that caused it was fixed)."""
    if "--case" not in args:
        print("usage: unhold --case <name|order>"); return 2
    who = args[args.index("--case") + 1]
    d = json.loads((OUT / "latest.json").read_text(encoding="utf-8"))
    case = next((c for c in d["cases"] if who.lower() in (c.get("name") or "").lower() or who == thread_order(c.get("messages") or [])), None)
    cur = load_holds()
    if not case or case["key"] not in cur:
        print("NOT_HELD: nothing to release"); return 4
    cur.pop(case["key"]); HOLDS_F.write_text(json.dumps(cur, ensure_ascii=False, indent=1), encoding="utf-8")
    print(f"released {case['name']} ({case['key']}); run `plan` again"); return 0


def cmd_plan() -> int:
    d, items = build_items()
    st = load_state()
    (OUT / "plan.json").write_text(json.dumps({"generated_at": datetime.now().isoformat(timespec="seconds"), "checked_at": d.get("checked_at"), "state": st, "items": items}, ensure_ascii=False, indent=1), encoding="utf-8")
    for it in items:
        print(f"{it['name']:11s} | {it['order_no']} | {it['action']:8s} | {it['scenario']} {it['template'] or '--'} | {it['code']} | {it['why'][:90]}")
        if it.get("holding"):
            print("    >> HOLDING REPLY T22 will go out for this escalated case (SLA safety, case stays open for Sir)")
        elif it["action"] == "ESCALATE" and it.get("sla") and it["code"] not in ("WAITING_BUYER", "HOLDING_SENT"):
            print(f"    >> SLA RISK ({it['sla']}): no holding reply possible for this case ({it['code']}); Sir must answer it himself")
        if it.get("sir_action"):
            print("    >> SIR ACTION: " + it["sir_action"])
        if it["text"]:
            print("    " + it["text"].replace("\n", "\n    "))
    print(f"mode: auto_send={st['auto_send']} auto_resolve={st['auto_resolve']} | SEND={sum(i['action']=='SEND' for i in items)} ESCALATE={sum(i['action']=='ESCALATE' for i in items)} SKIP={sum(i['action']=='SKIP' for i in items)} RESOLVE={sum(i['action']=='RESOLVE' for i in items)}")
    return 0


def cmd_templates() -> int:
    for tid, t in TEMPLATES.items():
        print(f"== {tid}: {t['name']} (resolve after send: {t['resolve']})\n{t['en']}\n")
    return 0


def cmd_intent(args: list[str]) -> int:
    """intent --case <name|order> --tags cancel,delay : the agent records the buyer's intent for a message the regexes cannot read (other language, Devanagari).
    Only the scenario choice changes; the reply is still an English template + facts + lint. Tags: """ + ", ".join(sorted(VALID_TAGS)) + """."""
    if "--case" not in args or "--tags" not in args:
        print("usage: intent --case <name|order> --tags tag1,tag2   (tags: " + ", ".join(sorted(VALID_TAGS)) + ")"); return 2
    who, tags = args[args.index("--case") + 1], [t for t in args[args.index("--tags") + 1].split(",") if t]
    bad = [t for t in tags if t not in VALID_TAGS]
    if bad or not tags:
        print("INVALID tags:", bad or "none given"); return 2
    d = json.loads((OUT / "latest.json").read_text(encoding="utf-8"))
    case = next((c for c in d["cases"] if who.lower() in (c.get("name") or "").lower() or who == thread_order(c.get("messages") or [])), None)
    if not case:
        print("NOT_FOUND: no such case in latest.json"); return 4
    cur = load_intents(); cur[case["key"]] = tags
    INTENT_F.write_text(json.dumps(cur, ensure_ascii=False, indent=1), encoding="utf-8")
    print(f"intent saved for {case['name']} ({case['key']}): {tags}; run `plan` again"); return 0


def capture_proof(ctx, awb: str, order_no: str) -> tuple[str | None, str | None]:
    """Screenshot of the public Nimbus tracking page (evidence for Sir; never sent to the buyer). Returns (path, error)."""
    d = OUT / "proof"
    d.mkdir(parents=True, exist_ok=True)
    path = d / f"{order_no}_{awb}_{datetime.now():%Y%m%d-%H%M}.png"
    pg = ctx.new_page()
    try:
        pg.goto(f"https://ship.nimbuspost.com/trk/{awb}", wait_until="domcontentloaded", timeout=45000)
        pg.wait_for_timeout(5000)
        if str(awb) not in pg.evaluate("() => document.body.innerText"):
            return None, "tracker page does not show the tracking id"
        pg.screenshot(path=str(path), full_page=True)
        return str(path), None
    except Exception as e:
        return None, str(e)[:150]
    finally:
        pg.close()


# ------------------------------------------------------------------ send (Playwright)
def cmd_send(args: list[str]) -> int:
    from playwright.sync_api import sync_playwright
    sys.path.insert(0, str(ROOT / "agent" / "src"))
    from mahika.playwright.session import CHROMIUM_PROFILE_DIR
    dry, approve, resolve_flag = "--dry" in args, "--approve" in args, "--resolve" in args
    only = args[args.index("--only") + 1] if "--only" in args else None
    st = load_state()
    if not dry and not (st["auto_send"] or (only and approve)):
        print("BLOCKED: auto_send is false. Sir must approve: use --only <case> --approve for a single case, or set auto_send=true in samvaad_state.json."); return 4
    _, all_items = build_items()
    do_resolve = resolve_flag or st["auto_resolve"]
    all_items = [{**i, "action": "SEND", "template": "T22", "resolve_after": False, "code": "HOLDING_REPLY"} if i.get("holding") else i for i in all_items]      # Sir 2026-10-31: SLA holding reply for escalated cases
    items = [i for i in all_items if (i["action"] == "SEND" or (i["action"] == "RESOLVE" and do_resolve)) and (not only or only.lower() in (i["name"] or "").lower() or only == i["order_no"])]
    force = args[args.index("--force-template") + 1] if "--force-template" in args else None
    if force:                                       # Sir picks the template for ONE case (still template + facts + lint, never free text)
        if not (only and approve) or force not in TEMPLATES:
            print("BLOCKED: --force-template <T#> needs --only <case> --approve and an existing template"); return 4
        latest = json.loads((OUT / "latest.json").read_text(encoding="utf-8"))
        case = next((c for c in latest["cases"] if only.lower() in (c.get("name") or "").lower() or only == thread_order(c.get("messages") or [])), None)
        if not case:
            print("NOT_FOUND: no such case in latest.json"); return 4
        it = make_item(case, answered_keys())
        if it["action"] == "SKIP":
            print(f"SKIPPED: {it['code']} ({it['why']})"); return 0
        facts = {**(case.get("facts") or {}), "order_no": it["order_no"]}
        lang = "en"
        text = render(force, lang, facts)
        errs = lint(text, facts, force, lang)
        if errs:
            print("LINT_FAILED:", "; ".join(errs)); return 6
        it.update(action="SEND", template=force, text=text, lint=[], code="SIR_FORCED_TEMPLATE", why=f"Sir approved template {force} for this case", resolve_after=False)
        items = [it]
    if not items:
        print("NOTHING_TO_SEND"); return 0
    today = datetime.now().strftime("%Y-%m-%d")
    done_today = sum(1 for x in read_log() if x.get("sent") and not x.get("dry") and str(x.get("at", "")).startswith(today))
    budget = min(st["max_per_run"], max(0, st["max_per_day"] - done_today)) if not dry else len(items)
    if budget <= 0:
        print("CAP_REACHED: daily cap hit"); return 5
    (OUT / "shots").mkdir(parents=True, exist_ok=True); OUT.mkdir(parents=True, exist_ok=True)
    results = []
    with sync_playwright() as pw:
        try:
            ctx = pw.chromium.launch_persistent_context(user_data_dir=str(CHROMIUM_PROFILE_DIR), headless=False, viewport={"width": 1500, "height": 1000}, args=["--disable-blink-features=AutomationControlled"])
        except Exception as e:
            print("PROFILE_BUSY", str(e)[:150]); return 3
        p = ctx.pages[0] if ctx.pages else ctx.new_page()
        for it in items[:budget]:
            rec = {"at": datetime.now().isoformat(timespec="seconds"), "key": it["key"], "order_no": it["order_no"], "name": it["name"], "template": it["template"],
                   "sha16": sha16(it["text"]) if it.get("text") else None, "text": it.get("text"), "dry": dry, "sent": False, "verified": False, "resolved": False}
            if it.get("proof_awb"):                                   # dispute proof: tracker screenshot saved for Sir (non-fatal if it fails)
                rec["proof_path"], rec["proof_error"] = capture_proof(ctx, it["proof_awb"], it["order_no"])
            try:
                p.goto(INBOX, wait_until="domcontentloaded", timeout=60000); p.wait_for_timeout(12000)
                if "/ap/signin" in p.url:
                    rec["error"] = "LOGIN_REQUIRED"; results.append(rec); break
                ct = it.get("click_text") or it["name"]
                if ct == it["name"]:
                    p.get_by_text(ct, exact=True).first.click(timeout=8000); p.wait_for_timeout(3000)
                else:                                                 # nameless forward: rows can share the subject text, so open each until the pane shows THIS order number
                    loc = p.get_by_text(ct, exact=True)
                    for i in range(min(loc.count(), 6)):
                        loc.nth(i).click(timeout=8000); p.wait_for_timeout(4000)
                        if it["order_no"] and it["order_no"] in p.evaluate("() => document.body.innerText"):
                            break
                pane = p.evaluate("() => document.body.innerText")
                anchor = it["order_no"] or it["name"]                  # pre-sales threads have no order number: the buyer's name is the anchor
                for _ in range(8):                                    # the pane can take a few seconds to render the clicked case
                    if anchor in pane:
                        break
                    p.wait_for_timeout(2000); pane = p.evaluate("() => document.body.innerText")
                if anchor not in pane:
                    rec["error"] = "case pane does not show the expected order number / buyer name: not sending"; results.append(rec); continue
                if it["action"] == "RESOLVE":                         # the buyer's closing message ("ok thanks"): resolve silently, no reply (Sir 2026-10-21)
                    if dry:
                        p.screenshot(path=str(OUT / "shots" / f"{(it['order_no'] or it['name'])}_RESOLVE_dry.png")); rec["verified"] = True; results.append(rec); continue
                    p.locator("kat-button[label='Resolve case']").first.click(); p.wait_for_timeout(5000)
                    rec["resolved"] = bool(re.search(r"Resolved on " + chr(92) + "d", p.evaluate("() => document.body.innerText")))
                    rec["verified"] = rec["resolved"]
                    p.screenshot(path=str(OUT / "shots" / f"{(it['order_no'] or it['name'])}_RESOLVE.png"))
                    if not rec["resolved"]:
                        rec["error"] = "Resolve case clicked but the case does not show Resolved: stopping"; results.append(rec); break
                    results.append(rec); continue
                ta = p.locator("textarea[placeholder^='Please limit your text']")
                if ta.count() == 0:                                   # topic cases (e.g. Cancel Order) show Amazon templates + a "Write Message" button first
                    wm = p.locator("kat-button[label='Write Message']")
                    if wm.count():
                        wm.first.click(); p.wait_for_timeout(3000)
                if ta.count() == 0:
                    rec["error"] = "no reply composer on this case (no textarea, no Write Message button)"; results.append(rec); continue
                send_btn = p.locator("kat-button[label='Send']")
                ta.click(); ta.fill(it["text"]); p.wait_for_timeout(600)
                if send_btn.get_attribute("disabled") is not None:      # Katal wants real key events
                    ta.press_sequentially(" "); ta.press("Backspace"); p.wait_for_timeout(600)
                if sha16(ta.input_value()) != rec["sha16"]:
                    rec["error"] = "composer text hash mismatch: not sending"; ta.fill(""); results.append(rec); break
                if dry:
                    p.screenshot(path=str(OUT / "shots" / f"{it['order_no']}_{it['template']}_dry.png")); ta.fill("")
                    rec["verified"] = True; results.append(rec); continue
                if send_btn.get_attribute("disabled") is not None:
                    rec["error"] = "Send stayed disabled"; results.append(rec); break
                send_btn.click(); p.wait_for_timeout(7000)
                after = re.sub(r"\s+", " ", p.evaluate("() => document.body.innerText"))
                rec["sent"] = True; rec["verified"] = re.sub(r"\s+", " ", it["text"])[:60] in after
                p.screenshot(path=str(OUT / "shots" / f"{it['order_no']}_{it['template']}_sent.png"))
                if rec["verified"] and it["resolve_after"] and (resolve_flag or st["auto_resolve"]):
                    p.locator("kat-button[label='Resolve case']").click(); p.wait_for_timeout(5000)
                    rec["resolved"] = bool(re.search(r"Resolved on " + chr(92) + "d", p.evaluate("() => document.body.innerText")))
                if not rec["verified"]:
                    rec["error"] = "sent but the message text was not found in the thread afterwards: stopping"; results.append(rec); break
            except Exception as e:
                rec["error"] = str(e)[:200]; results.append(rec); break
            results.append(rec)
        ctx.close()
    with SENT_LOG.open("a", encoding="utf-8") as f:
        for r in results:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    if not dry:                                                       # R-23: keep the NDR job of every item that really went out (verified send / resolve)
        try:
            import ndr_followup
            by_key = {i["key"]: i for i in items}
            for r in results:
                it = by_key.get(r["key"])
                if it and it.get("ndr_job") and not r.get("error") and (r["verified"] or r.get("resolved")):
                    ndr_followup.save_job(it["ndr_job"])
        except Exception as e:
            print("NDR_JOB_SAVE_FAILED", str(e)[:120])
    for r in results:
        print(f"{r['name']:11s} {r['order_no']} {r['template'] or 'RESOLVE'} dry={r['dry']} sent={r['sent']} verified={r['verified']} resolved={r['resolved']} {r.get('error', '')}"
              + (f" proof={r.get('proof_path') or 'MISSING ' + str(r.get('proof_error'))}" if r["template"] == "T7" else ""))
    return 0


# ------------------------------------------------------------------ tests
def cmd_selftest() -> int:
    global _support_override
    _support_override = ""                      # tests never depend on the live samvaad_state.json
    good_facts = {"order_no": "402-1292244-5057153", "buyer_names": ["Himani", "Tushar"], "order_page": {"tracking_id": "4218630821242", "carrier": "Delhivery", "deliver_by": "Mon, 28 Sept, 2026 IST", "refunds": [3149.8]},
                  "tracking": {"awb": "4218630821242", "state": "DELIVERED", "delivered_at": "Sep 22, 2026 17:24", "delivery_verified": True, "latest": {"at": "Sep 22, 2026 17:24"}}}
    ok_text = render("T1", "en", good_facts)
    cases = [("good T1 passes", ok_text, [], True), ("url", ok_text.replace("Regards,", "Visit https://x.com\nRegards,"), [], False), ("domain repairfully.com", ok_text.replace("Regards,", "repairfully.com\nRegards,"), [], False),
             ("phone", ok_text.replace("Regards,", "Call 9876543210\nRegards,"), [], False), ("email", ok_text.replace("Regards,", "a@b.com\nRegards,"), [], False), ("emoji", ok_text.replace("Dear Customer,", "Dear 😊,"), [], False),
             ("refund promise", ok_text.replace("Regards,", "We will refund you.\nRegards,"), [], False), ("unknown number", ok_text.replace("Regards,", "Delivery in 5 days.\nRegards,"), [], False),
             ("customer name", ok_text.replace("Dear Customer,", "Dear Himani,"), [], False), ("triple newline", ok_text.replace("Regards,", "\n\nRegards,"), [], False),
             ("review request", ok_text.replace("Regards,", "Please leave a review.\nRegards,"), [], False),              ("no sign-off", ok_text.replace("Badeja Enterprises", "Team"), [], False)]
    fails = 0
    for name, text, _, expect_ok in cases:
        errs = lint(text, good_facts, "T1")
        passed = (not errs) == expect_ok
        fails += not passed
        print(("PASS " if passed else "FAIL ") + name + ("" if not errs else f"  <- {errs[0]}"))
    t5 = render("T5", "en", good_facts)
    e5 = lint(t5, good_facts, "T5"); print(("PASS " if not e5 else "FAIL ") + "T5 passes with refund on page" + (f" <- {e5}" if e5 else "")); fails += bool(e5)
    e5b = lint(t5, {**good_facts, "order_page": {**good_facts["order_page"], "refunds": []}}, "T5"); print(("PASS " if e5b else "FAIL ") + "T5 blocked without a refund on the page"); fails += not e5b
    for tid in TEMPLATES:
        for lang in ("en",):
            e = lint(render(tid, lang, good_facts), good_facts, tid)
            print(("PASS " if not e else "FAIL ") + f"{tid}/{lang} renders and lints" + (f" <- {e}" if e else "")); fails += bool(e)
    # decision tests (synthetic cases)
    def case(reason, state, refunds=(), notes=(), lang="English", verified=True, order_page=True, subject="Order enquiry from Amazon customer Test", ago=2):
        tr = {"awb": "111111111111", "state": state, "courier": "Delhivery", "delivery_verified": verified, "notes": list(notes), "delivered_at": (datetime.now() - timedelta(days=ago)).strftime("%b %d, %Y %H:%M"), "latest": {"at": "Oct 12, 2026 18:03"}}
        op = {"carrier": "Delhivery", "tracking_id": "111111111111", "deliver_by": "Mon, 28 Sept, 2026 IST", "refunds": list(refunds), "status": "Sent"}
        return {"name": "Test", "key": "1|1", "subject": subject, "messages": [{"order_no": "400-0000000-0000000", "reason": reason}],
                "facts": {"order_no": "400-0000000-0000000", "language": lang, "order_page": op if order_page else None, "tracking": tr, "buyer_names": ["Test"]}}
    dec = [("cancel + in transit -> T1", case("cx want to cancel", "IN_TRANSIT"), "T1"), ("cancel + delivered -> T1", case("cancel the item", "DELIVERED"), "T1"),
           ("cancel + not moving -> escalate", case("cancel", "NOT_MOVING"), None), ("where is my order + in transit -> T3", case("when will I get my package", "IN_TRANSIT"), "T3"),
           ("delay + not moving -> T2", case("order is too delay", "NOT_MOVING"), "T2"), ("not received + delivered -> T6", case("customer not received order but showing delivered", "DELIVERED"), "T6"),
           ("defective + delivered verified, inside window -> T9", case("received a defective product", "DELIVERED"), "T9"), ("defective + delivered unverified (proof is checked on WhatsApp) -> T9", case("the display is dead", "DELIVERED", verified=False), "T9"), ("defective + delivered unverified but the buyer says it arrived -> T9", case("received a defective product", "DELIVERED", verified=False), "T9"),
           ("refund + RTO, no refund yet -> T14 (status + refund card for Sir)", case("want refund", "RTO_RECEIVED"), "T14"), ("refund + refund on page -> T5", case("want refund", "RTO_RECEIVED", refunds=[999.0]), "T5"),
           ("legal wording -> T33 policy reply", case("customer will send a lawyer notice", "DELIVERED"), "T33"), ("A to Z claim -> T33 policy reply", case("A to Z claim filed", "DELIVERED"), "T33"),
           ("tracking conflict -> escalate", case("cancel", "DELIVERED", notes=["refusal scan"]), None), ("Hindi-locale cancel + in transit -> English T1", case("cancel", "IN_TRANSIT", lang="Hindi"), "T1"),
           ("language Tamil -> escalate", case("cancel", "IN_TRANSIT", lang="Tamil"), None), ("no order page -> escalate", case("cancel", "IN_TRANSIT", order_page=False), None),
           ("returned claim, no refund, delivered -> escalate", case("customer already returned the item", "DELIVERED"), None),
           ("defective + window crossed (20 days) -> escalate", case("received a defective product", "DELIVERED", ago=20), None),
           ("Hindi-locale defective inside window -> English T9", case("product kharab hai defective", "DELIVERED", lang="Hindi"), "T9")]
    for name, c, want in dec:
        it = make_item(c, set())
        okd = (it["action"] == "SEND" and it["template"] == want) if want else it["action"] == "ESCALATE"
        if want and "Hindi" in name:
            okd = okd and it["text"].startswith("Dear Customer")
        fails += not okd
        print(("PASS " if okd else "FAIL ") + "decide: " + name + f"  [{it['action']} {it['template']} {it['code']}]")
    # thread tests: follow-ups, delivery dispute (T7), repeats, tracking-status queries
    def thread(msgs, state="DELIVERED", lang="English", verified=True, refunds=()):
        tr = {"awb": "222222222222", "state": state, "courier": "Bluedart", "delivery_verified": verified, "notes": [], "delivered_at": "Oct 01, 2026 12:34",
              "latest": {"at": "Oct 01, 2026 12:34", "location": "Jewar_SJRoad_D (Uttar Pradesh)", "remark": "Delivered"}}
        op = {"carrier": "Bluedart", "tracking_id": "222222222222", "deliver_by": "Mon, 12 Oct, 2026 IST", "refunds": list(refunds), "status": "Sent"}
        return {"name": "Test", "key": "408-0000000-0000000|x", "subject": "Order enquiry from Amazon customer Test", "messages": msgs,
                "facts": {"order_no": "408-0000000-0000000", "language": lang, "order_page": op, "tracking": tr, "buyer_names": ["Test"]}}
    def AMZ(reason): return {"order_no": "408-0000000-0000000", "reason": reason, "raw": "Dear Amazon Seller,\nReason for contact: " + reason}
    ME = {"order_no": None, "reason": None, "raw": "Hello,\nRegarding your order 408-0000000-0000000: our records show delivered.\nRegards,\nBadeja Enterprises"}
    ME7 = {"order_no": None, "reason": None, "raw": "Hello,\nRegarding your order 408-0000000-0000000: Delivery was recorded on 1 Oct 2026.\nRegards,\nBadeja Enterprises"}
    def BUY(t): return {"order_no": None, "reason": None, "raw": "Hello,\n" + t}
    NR = AMZ("customer not received order but showing delivered")
    tests = [("dispute after T6 -> T7 (proof, alert)", thread([NR, ME, BUY("still not received the parcel, please check")]), "SEND", "T7", "DELIVERY_DISPUTE_PROOF"),
             ("dispute repeats after T7 -> escalate", thread([NR, ME, BUY("not received"), ME7, BUY("I did not receive it")]), "ESCALATE", None, "DELIVERY_DISPUTE_REPEAT"),
             ("tracking-status query on a delivered order -> T6 delivery facts (2026-12-05 autonomous)", thread([AMZ("Customer receive the item on 1 Oct but the tracking still didnt updated, kindly update the tracking")]), "SEND", "T6", "DELIVERED_TRACKING_ANSWER"),
             ("follow-up that is not a dispute -> T34 neutral policy reply", thread([AMZ("want refund"), ME, BUY("what is the next step now")]), "SEND", "T34", "FOLLOWUP_GENERIC"),
             ("follow-up returned claim -> escalate", thread([AMZ("issue"), ME, BUY("i already returned the item but not received refund")]), "ESCALATE", None, "RETURN_CLAIM_UNVERIFIED"),
             ("last message is ours -> skip", thread([NR, ME]), "SKIP", None, "WAITING_BUYER"),
             ("'did not receive my refund' is not a not-received parcel -> T36 (no refund issued so far)", thread([AMZ("I did not receive my refund")]), "SEND", "T36", "REFUND_NOT_ISSUED"),
             ("fresh Amazon forward after our reply is a new first answer", thread([AMZ("old"), ME, AMZ("cancel the order")]), "SEND", "T1", None),
             ("not received + tracker EXCEPTION -> escalate", thread([AMZ("order not received")], state="EXCEPTION"), "ESCALATE", None, "TRACKING_UNVERIFIED"),
             ("T7 with a Hindi-locale buyer is answered in English", thread([NR, ME, BUY("abhi tak nahi mila, not received")], lang="Hindi"), "SEND", "T7", None)]
    for name, c, want_action, want_tpl, want_code in tests:
        it = make_item(c, set())
        okd = it["action"] == want_action and (want_tpl is None or it["template"] == want_tpl) and (want_code is None or it["code"] == want_code)
        if want_tpl == "T7":
            okd = okd and it.get("proof") and it.get("alert") and it["proof_awb"] == "222222222222" and it["order_no"] == "408-0000000-0000000" and not it["lint"]
            okd = okd and "http" not in it["text"] and "12:34" in it["text"] and "Jewar SJRoad D" in it["text"] and any(mk in it["text"] for mk in T7_MARKS)
            okd = okd and it["text"].startswith("Dear Customer")
        fails += not okd
        print(("PASS " if okd else "FAIL ") + "thread: " + name + f"  [{it['action']} {it['template']} {it['code']}]")
    it = make_item(case("received a defective product", "DELIVERED", ago=20), set())
    okd = it["action"] == "ESCALATE" and it["code"] == "WINDOW_CROSSED"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"window crossed -> WINDOW_CROSSED [{it['action']} {it['code']}]")
    it = make_item(case("received a defective product", "DELIVERED"), set())
    okd = it["template"] == "T9" and not it["lint"] and "replacement request" in it["text"] and "photos" in it["text"] and "http" not in it["text"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "T9 text: photos here + replacement request, lint clean")
    bad = lint(it["text"].replace("Regards,", "We will replace it.\nRegards,"), {"order_no": "400-0000000-0000000"}, "T9")
    okd = any("banned wording" in e for e in bad)
    fails += not okd; print(("PASS " if okd else "FAIL ") + "T9 still blocks a replacement promise")
    for lang_name, lang_tag in (("English", "en"), ("Hindi", "hi")):                # T10 WhatsApp guidance (Sir 2026-10-21), only with a number set
        _support_override = "9876501234"
        it = make_item(case("received a defective product", "DELIVERED", ago=20, lang=lang_name), set())
        okd = it["action"] == "SEND" and it["template"] == "T10" and it.get("alert") and not it["lint"] and "9876501234" in it["text"] and it["code"] == "WINDOW_CROSSED_WHATSAPP"
        fails += not okd; print(("PASS " if okd else "FAIL ") + f"window crossed + number set -> T10 {lang_tag} [{it['action']} {it['template']} {it['code']}] {it['lint']}")
        e_other = lint(it["text"], {"order_no": "400-0000000-0000000"}, "T3", lang_tag)
        okd = any(("phone" in e) or ("whatsapp" in e.lower()) or ("व्हाट्सएप" in e) for e in e_other)
        fails += not okd; print(("PASS " if okd else "FAIL ") + f"the number / WhatsApp wording is blocked outside the WhatsApp templates ({lang_tag})")
    _support_override = ""
    it = make_item(case("want refund asap", "DELIVERED"), set())
    okd = it["template"] == "T9" and "efund" not in it["text"] and "replacement request" in it["text"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "refund asked first, inside the window -> T9 asks for a replacement request only")
    t8 = render("T8", "en", {**thread([])["facts"]})
    e8 = lint(t8, thread([])["facts"], "T8")
    okd = not e8 and "1 Oct 2026" in t8 and "Bluedart" in t8
    fails += not okd; print(("PASS " if okd else "FAIL ") + "T8 renders and lints" + (f" <- {e8}" if e8 else ""))
    ME11 = {"order_no": None, "reason": None, "raw": "A refund of Rs 3,011.00 has already been issued for this order. Regards, Badeja Enterprises"}
    r_tests = [("refund issued, buyer says not received after our reply -> T11 (Amazon Customer Support)", thread([AMZ("refund issue"), ME, BUY("I did not receive my refund yet")], refunds=[3011.0]), "SEND", "T11", "REFUND_ISSUED_ASK_AMAZON"),
               ("T11 already sent, buyer asks again -> T19 final message + resolve", thread([AMZ("refund issue"), ME, BUY("no refund yet"), ME11, BUY("still no refund")], refunds=[3011.0]), "SEND", "T19", "REFUND_REPEAT_CLOSE"),
               ("refund asked first and a refund is on the page -> T5", thread([AMZ("want refund")], refunds=[3011.0]), "SEND", "T5", "REFUND_PROCESSED"),
               ("refund status asked, nothing issued -> T36", thread([AMZ("refund issue"), ME, BUY("my refund is not received")]), "SEND", "T36", "REFUND_NOT_ISSUED")]
    for name, c, want_action, want_tpl, want_code in r_tests:
        it = make_item(c, set())
        okd = it["action"] == want_action and (want_tpl is None or it["template"] == want_tpl) and (want_code is None or it["code"] == want_code)
        if want_tpl:
            okd = okd and not it["lint"] and "Amazon Customer Support" in it["text"] and (want_tpl in ("T19", "T36") or "Rs 3,011.00" in it["text"])
        fails += not okd; print(("PASS " if okd else "FAIL ") + "refund: " + name + f"  [{it['action']} {it['template']} {it['code']}] {it['lint']}")
    # Sir 2026-10-21 round-1 answers: T1 rejection wording, pre-sales T12, change of mind T13, refund policy (never refund a customer return)
    e_x = lint(ok_text.replace("Regards,", "Refund later." + chr(10) + "Regards,"), good_facts, "T3")
    fails += not e_x; print(("PASS " if e_x else "FAIL ") + "refund wording is blocked outside T1 / T13 / T5 / T11")
    ship = [(n, make_item(c, set())) for n, c in (("cancel in transit", case("cancel", "IN_TRANSIT")), ("cancel delivered", case("cancel", "DELIVERED")))]
    okd = ("accept the shipment, or refuse it" in ship[0][1]["text"] and "return to origin (RTO)" in ship[0][1]["text"] and not ship[0][1]["lint"]
           and "accept the shipment" not in ship[1][1]["text"] and "concern about the product" in ship[1][1]["text"] and not ship[1][1]["lint"])
    fails += not okd; print(("PASS " if okd else "FAIL ") + "T1: in transit = accept or refuse + RTO refund line; delivered = product concern line")
    def PRE(t, subject="Enquiry from Amazon customer X"): return {"name": "Test", "key": "k", "subject": subject, "messages": [{"order_no": None, "reason": None, "raw": t, "by": "buyer"}],
                                                                  "facts": {"order_no": None, "language": "English", "order_page": None, "tracking": None, "buyer_names": []}}
    for name, c, want_action, want_tpl, want_code in [("pre-sales without order -> T12 + alert", PRE("Kya aapke pass oppo reno 10 pro ki display available hai"), "SEND", "T12", "PRESALES_GENERIC"),
                                                      ("empty seller-initiated update -> closed silently", PRE("", "Update from Seller on Order ID 403-1"), "RESOLVE", None, "EMPTY_FORWARD_CLOSE"),
                                                      ("Telugu pre-sales -> escalate", {**PRE("hello"), "facts": {"order_no": None, "language": "Telugu", "order_page": None, "tracking": None, "buyer_names": []}}, "ESCALATE", None, "LANGUAGE")]:
        it = make_item(c, set())
        okd = it["action"] == want_action and (want_tpl is None or it["template"] == want_tpl) and (want_code is None or it["code"] == want_code) and (not want_tpl or (not it["lint"] and it.get("alert")))
        fails += not okd; print(("PASS " if okd else "FAIL ") + "pre-sales: " + name + f"  [{it['action']} {it['template']} {it['code']}] {it['lint']}")
    c2 = PRE("what is the price"); c2["messages"] = [{"order_no": None, "reason": None, "raw": "what is the price", "by": "buyer"}, {"order_no": None, "reason": None, "raw": "Dear Customer, thanks. Regards, Badeja Enterprises", "by": "seller"}, {"order_no": None, "reason": None, "raw": "and cod?", "by": "buyer"}]
    it = make_item(c2, set()); okd = it["action"] == "SEND" and it["template"] == "T18" and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"pre-sales follow-up about price / COD after our generic reply -> T18 [{it['action']} {it['template']} {it['code']}]")
    c2b = PRE("what is the price"); c2b["messages"] = [{"order_no": None, "reason": None, "raw": "what is the price", "by": "buyer"}, {"order_no": None, "reason": None, "raw": "Dear Customer, thanks. Regards, Badeja Enterprises", "by": "seller"}, {"order_no": None, "reason": None, "raw": "my phone is oppo reno 10", "by": "buyer"}]
    it = make_item(c2b, set()); okd = it["action"] == "SEND" and it["template"] == "T40" and not it["lint"] and it["resolve_after"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"pre-sales follow-up with a phone model -> T40 refer to the listing [{it['action']} {it['template']} {it['code']}]")
    c2b["messages"] += [{"order_no": None, "reason": None, "raw": render("T40", "en", {"order_no": None}), "by": "seller"}, {"order_no": None, "reason": None, "raw": "so is it available or not", "by": "buyer"}]
    it = make_item(c2b, set()); okd = it["action"] == "RESOLVE" and it["code"] == "PRESALES_FOLLOWUP_CLOSE"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"a second pre-sales follow-up after T40 -> closed silently [{it['action']} {it['code']}]")
    it = make_item(case("I no longer want the item", "DELIVERED"), set())
    okd = it["template"] == "T13" and not it["lint"] and "7 days" in it["text"] and "warranty protection film" in it["text"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"change of mind, delivered -> T13 policy reply [{it['action']} {it['template']} {it['code']}] {it['lint']}")
    it = make_item(case("I no longer want the item", "IN_TRANSIT"), set()); okd = it["template"] == "T1"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "change of mind, still in transit -> T1 (shipped, accept or refuse)")
    ret = make_item(case("Item return kindly refund asap", "DELIVERED"), set())
    okd = ret["action"] == "ESCALATE" and ret["code"] == "RETURN_CLAIM_UNVERIFIED" and "SAFE-T" in ret["why"] and "code verified" in ret["why"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "customer return: escalate with delivery facts, never refund (SAFE-T)")
    c3 = case("want refund", "DELIVERED"); c3["messages"][0]["return_requested"] = "Yes"
    it = make_item(c3, set()); okd = it["action"] == "ESCALATE" and it["code"] == "RETURN_CLAIM_UNVERIFIED"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "'Return requested: Yes' on the Amazon forward -> customer return, escalate")
    rto = make_item(case("want refund", "RTO_IN_TRANSIT"), set())
    okd = (rto["action"] == "SEND" and rto["template"] == "T14" and rto["code"] == "RTO_STATUS_REFUND_DUE" and rto.get("alert") and not rto["lint"]
           and "REFUND DUE" in rto["sir_action"] and "Refund order" in rto["sir_action"] and "in transit back to the seller" in rto["text"] and "Samvaad" not in rto["text"])
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"RTO in transit -> T14 + refund card [{rto['action']} {rto['template']} {rto['code']}] {rto['lint']}")
    rto2 = make_item(case("want refund", "RTO_RECEIVED"), set()); okd = "returned to the seller on" in rto2["text"] and not rto2["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "RTO received -> T14 says returned to the seller on <date>")
    ce = case("want refund", "RTO_RECEIVED"); ce["facts"]["order_page"]["deliver_by"] = "Mon, 30 Nov, 2026 IST"; ce["facts"]["tracking"]["first_ofd_at"] = "Oct 05, 2026 11:32"; ie = make_item(ce, set())
    cl = case("want refund", "RTO_RECEIVED"); cl["facts"]["order_page"]["deliver_by"] = "Mon, 5 Oct, 2026 IST"; cl["facts"]["tracking"]["first_ofd_at"] = "Oct 07, 2026 11:32"; il = make_item(cl, set())
    cn = case("want refund", "RTO_RECEIVED"); cn["facts"]["order_page"]["deliver_by"] = "Mon, 30 Nov, 2026 IST"; inn = make_item(cn, set())
    okd = ("courier charge of Rs 100" in ie["text"] and not ie["lint"] and "minus Rs 100" in ie["sir_action"] and "courier charge" not in il["text"] and "full refund" in il["sir_action"] and not il["lint"] and "courier charge" not in inn["text"])
    fails += not okd; print(("PASS " if okd else "FAIL ") + "courier-charge gate: first OFD attempt inside Amazon's date -> Rs 100 in T14 + card; attempt after it, or no OFD scan -> no charge (Sir 2026-10-28)")
    c4 = case("want refund", "RTO_RECEIVED"); c4["messages"] += [{"order_no": None, "reason": None, "raw": "Dear Customer, the shipment could not be delivered and was returned to the seller. Regards, Badeja Enterprises", "by": "seller"},
                                                              {"order_no": None, "reason": None, "raw": "where is my refund", "by": "buyer"}]
    it = make_item(c4, set()); okd = it["action"] == "ESCALATE" and it["code"] == "REFUND_PENDING" and "REFUND DUE" in it["sir_action"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "RTO already told (T14) and the buyer asks again -> escalate with the refund card only")
    it = make_item(case("want refund", "RTO_RECEIVED", notes=["conflicting scan"]), set()); okd = it["action"] == "ESCALATE" and it["code"] == "TRACKING_CONFLICT"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "guardrail: RTO with a conflicting scan is never auto-answered")
    it = make_item(case("The package arrived but an item is missing", "DELIVERED"), set())
    okd = it["template"] == "T9" and "unboxing video" in it["text"] and "warranty protection film" in it["text"] and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"missing item inside the window -> T9 with unboxing video + warranty conditions [{it['action']} {it['template']} {it['code']}] {it['lint']}")
    # Sir 2026-10-21 round 3: EDD missed, cancel flow (Nimbus first), other languages via the agent's intent
    fut = (datetime.now() + timedelta(days=5)).strftime("%a, %d %b, %Y IST")
    def ship(ago_deliver_by, state="IN_TRANSIT", reason="where is my order", status="Sent", lang="English", tags=None, notes=()):
        c = case(reason, state, lang=lang, notes=notes); c["facts"]["order_page"]["deliver_by"] = ago_deliver_by; c["facts"]["order_page"]["status"] = status
        if tags: c["intent_tags"] = tags
        return c
    it = make_item(ship("Mon, 28 Sept, 2026 IST"), set()); okd = it["template"] == "T3" and "apologise for the delay" in it["text"] and "estimated delivery date" not in it["text"] and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"EDD missed (deliver-by in the past) -> T3 apology + courier status, no stale date [{it['code']}] {it['lint']}")
    it = make_item(ship(fut), set()); okd = it["template"] == "T3" and "estimated delivery date shown by Amazon" in it["text"] and "apologise" not in it["text"] and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"deliver-by in the future -> T3 shows the date [{it['code']}] {it['lint']}")
    it = make_item(ship("Mon, 28 Sept, 2026 IST", state="NOT_MOVING", reason="order is too delay"), set()); okd = it["template"] == "T2" and "estimated delivery date" not in it["text"] and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"T2 with a past deliver-by drops the date [{it['code']}] {it['lint']}")
    it = make_item(ship(fut, state="NOT_MOVING", reason="kindly cancel this order"), set())
    okd = it["action"] == "ESCALATE" and it["code"] == "CANCEL_NOT_SHIPPED" and "STEP 1 Nimbus" in it["sir_action"] and "STEP 2 Amazon" in it["sir_action"] and "does NOT cancel Nimbus" in it["sir_action"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "cancel on a not-moving order -> escalate with the Nimbus-first cancel card")
    it = make_item(ship(fut, state="NOT_MOVING", reason="kindly cancel this order", status="Canceled"), set())
    okd = it["action"] == "ESCALATE" and it["code"] == "CANCELLED_BUT_SHIPMENT_ACTIVE" and it.get("alert") and it["sir_action"].startswith("STOP")
    fails += not okd; print(("PASS " if okd else "FAIL ") + "guardrail: cancelled on Amazon but the Nimbus shipment is still active -> STOP alert")
    it = make_item(ship(fut, state="CANCELLED", reason="kindly cancel this order", status="Canceled"), set())
    okd = (it["action"] == "SEND" and it["template"] == "T15" and it["code"] == "CANCEL_CONFIRMED" and it["resolve_after"] and not it["lint"]
           and "has been cancelled" in it["text"] and "refunded by Amazon" in it["text"])
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"cancelled on Amazon AND in Nimbus -> T15 confirmation + resolve [{it['action']} {it['template']} {it['code']}] {it['lint']}")
    it = make_item(thread([AMZ("kindly cancel this order"), {"order_no": None, "reason": None, "raw": "Dear Customer, your order has been cancelled. Regards, Badeja Enterprises", "by": "seller"}, BUY("but I want a refund now")]), set())
    okd = it["action"] != "SEND" or it["template"] != "T15"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "T15 is sent once: a follow-up after it is not answered with T15 again")
    it = make_item(ship("Mon, 28 Sept, 2026 IST", lang="Telugu", reason="telugu text the regexes cannot read"), set())
    okd = it["action"] == "ESCALATE" and it["code"] == "LANGUAGE" and "intent" in it["why"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "Telugu without an intent -> LANGUAGE escalate (agent must read it)")
    it = make_item(ship("Mon, 28 Sept, 2026 IST", lang="Telugu", reason="telugu text the regexes cannot read", tags=["delay"]), set())
    okd = it["action"] == "SEND" and it["template"] == "T3" and it["text"].startswith("Dear Customer") and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "Telugu + the agent's intent [delay] -> English T3")
    it = make_item(ship("Mon, 28 Sept, 2026 IST", lang="Telugu", reason="x", tags=["abuse"]), set())
    okd = it["code"] == "LEGAL_GUIDE" and it["template"] == "T33" and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"intent [abuse] -> T33 policy-bound reply [{it['action']} {it['code']}]")
    # Sir 2026-10-21 round 4: thanks -> silent resolve, evidence received -> Sir, cancel confirmation
    for txt, want in [("ok thanks", True), ("Thank you sir, product is working now", True), ("Received, thank you", True), ("ok but it is not working", False), ("thanks, refund please", False),
                      ("no thanks", False), ("ok", True), ("", False), ("thanks for nothing, still no refund", False)]:
        okd = is_thanks(txt) == want
        fails += not okd; print(("PASS " if okd else "FAIL ") + f"is_thanks({txt!r}) == {want}")
    it = make_item(thread([NR, ME, BUY("ok thanks")]), set())
    okd = it["action"] == "RESOLVE" and it["code"] == "BUYER_THANKS" and it["text"] is None
    fails += not okd; print(("PASS " if okd else "FAIL ") + "buyer says thanks after our reply -> RESOLVE silently, no text")
    it = make_item(thread([NR, ME, BUY("ok but still not received")]), set())
    okd = it["action"] != "RESOLVE"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "thanks mixed with a complaint is never resolved silently")
    it = make_item(thread([AMZ("ok thanks")]), set())
    okd = it["action"] != "RESOLVE"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "a first contact (Amazon forward) is never auto-resolved")
    c5 = PRE("what is the price"); c5["messages"] = [{"order_no": None, "reason": None, "raw": "what is the price", "by": "buyer"}, {"order_no": None, "reason": None, "raw": "Dear Customer, thanks. Regards, Badeja Enterprises", "by": "seller"}, {"order_no": None, "reason": None, "raw": "ok thank you", "by": "buyer"}]
    it = make_item(c5, set()); okd = it["action"] == "RESOLVE"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "pre-sales thread: thanks after our generic reply -> RESOLVE")
    it = make_item(thread([AMZ("display not working"), ME, BUY("Here are the photos and the video of the problem")]), set())
    okd = it["action"] == "SEND" and it["template"] == "T35" and it["code"] == "EVIDENCE_TO_WHATSAPP" and not it["lint"] and "WhatsApp" in it["text"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"buyer sends photos / video after our request -> T35 submit the proof on WhatsApp support [{it['action']} {it['code']}]")
    c6 = thread([AMZ("display not working"), ME, {"order_no": None, "reason": None, "raw": "", "by": "buyer", "attachments": 2}])
    it = make_item(c6, set()); okd = it["code"] == "EVIDENCE_TO_WHATSAPP"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "a message with attachments and no text -> T35 (WhatsApp)")
    c7 = case("Item return kindly refund asap", "DELIVERED")
    c7["facts"]["returns"] = [{"requested": "24 Sep 2026", "state": "Pending refund", "reason": "CR-SWITCHEROO", "comment": "looks used", "carrier": "ATS", "tracking_id": "515245263825", "tracking_status": "Delivered", "last_event": "Oct 06, 2026 09:04:27 PM Pataudi"}]
    it = make_item(c7, set())
    okd = (it["action"] == "SEND" and it["template"] == "T16" and it["code"] == "CUSTOMER_RETURN_STATUS" and it.get("alert") and not it["lint"]
           and "CUSTOMER RETURN" in it["sir_action"] and "515245263825 = Delivered" in it["sir_action"] and "Do NOT click Issue refund" in it["sir_action"]
           and "515245263825" in it["text"] and "6 Oct 2026" in it["text"] and "processed by Amazon" in it["text"] and "Amazon Customer Support" in it["text"] and "SAFE" not in it["text"] and "fake" not in it["text"].lower())
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"customer return with Manage Returns facts -> T16 (return status + Amazon refunds only) + Sir's card [{it['action']} {it['template']} {it['code']}] {it['lint']}")
    c8 = case("Item return kindly refund asap", "DELIVERED"); c8["facts"]["returns"] = []
    it = make_item(c8, set()); okd = it["template"] == "T16" and "could not find a return request" in it["text"] and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "customer return, no return request found in Manage Returns -> T16 says so")
    c9 = thread([AMZ("item return kindly refund"), {"order_no": None, "reason": None, "raw": "Dear Customer, Refunds for customer returns are processed by Amazon in line with policy. Regards, Badeja Enterprises", "by": "seller"}, BUY("I already returned the item, still no refund")])
    c9["facts"]["returns"] = c7["facts"]["returns"]
    it = make_item(c9, set()); okd = it["action"] == "SEND" and it["template"] == "T19" and "CUSTOMER RETURN" in (it["sir_action"] or "")
    fails += not okd; print(("PASS " if okd else "FAIL ") + "T16 is sent once: a repeated demand after it gets T19 (final message + resolve) with the card for Sir")
    c10 = thread([AMZ("issue"), ME, BUY("i already returned the item but no refund")]); c10["facts"]["returns"] = c7["facts"]["returns"]
    it = make_item(c10, set()); okd = it["template"] == "T16"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "Himani-style follow-up (already returned, no refund) with return facts -> T16")
    # Sir 2026-10-22 round 5
    for txt, tpl, code in [("Kya aapke pass oppo reno 10 pro ki display original available h", "T17", "PRESALES_ORIGINAL"), ("looking for J7 Max OG display, the copy display is small", "T17", "PRESALES_ORIGINAL"),
                           ("COD at my pincode please", "T18", "PRESALES_PRICE"), ("pehle price 3000 thi ab badha di, wapis same price kijiye", "T18", "PRESALES_PRICE"), ("bulk order discount do", "T18", "PRESALES_PRICE"),
                           ("original display ka price kya hai", "T12", "PRESALES_GENERIC"), ("do you have Redmi Note 10 display", "T12", "PRESALES_GENERIC")]:
        it = make_item(PRE(txt), set())
        okd = it["template"] == tpl and it["code"] == code and it.get("alert") and not it["lint"]
        fails += not okd; print(("PASS " if okd else "FAIL ") + f"pre-sales {txt[:44]!r} -> {tpl} [{it['template']} {it['code']}] {it['lint']}")
    it = make_item(PRE("is it original"), set()); okd = "compatible replacement display" in it["text"] and "do not describe it as an OEM" in it["text"] and "http" not in it["text"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "T17 text is honest: compatible replacement, not OEM")
    it = make_item(PRE("discount"), set()); okd = "unable to change them through messages" in it["text"] and "discount" not in it["text"].lower().replace("price and payment", "")
    fails += not okd; print(("PASS " if okd else "FAIL ") + "T18 text promises no discount / COD")
    cn = thread([AMZ("BLUE DART unable to deliver customer product as you have given incorrect address, kindly contact the courier")], state="EXCEPTION")
    it = make_item(cn, set()); okd = it["action"] == "SEND" and it["template"] == "T26" and it["code"] == "NDR_TRACKING_REPLY" and it["ndr_job"]["status"] == "NEEDS_DETAILS" and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"courier says incorrect address -> T26 asks for the complete address, NDR job kept [{it['action']} {it['template']} {it['code']}]")
    it = make_item(thread([AMZ("The entire package is missing and my address has changed")], state="IN_TRANSIT"), set()); okd = it["code"] == "CONTACT_CHANGE_WAIT" and it["template"] == "T27"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"'my address has changed' on a dispatched shipment -> T27 wait for the NDR (R-23, was ADDRESS_NDR before 2026-12-05) [{it['code']}]")
    it = make_item(thread([AMZ("please cancel, wrong address given")], state="NOT_MOVING"), set()); okd = it["code"] != "ADDRESS_NDR"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "a cancel request that mentions the address stays a cancel (not NDR)")
    cr = case("Item return kindly refund asap", "DELIVERED"); cr["facts"]["returns"] = [{"requested": "24 Sep 2026", "state": "Pending refund", "reason": "x", "carrier": "ATS", "tracking_id": "515245263825", "tracking_status": "Package delayed in transit", "last_event": "Sep 28, 2026 10:30:00 PM"}]
    it = make_item(cr, set()); okd = it["template"] == "T16" and "all four sides" in it["text"] and "shipping box" in it["text"] and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"T16 asks for 4-side photos + shipping box while the return parcel is not back [{it['template']}] {it['lint']}")
    cr2 = case("Item return kindly refund asap", "DELIVERED"); cr2["facts"]["returns"] = [{"requested": "24 Sep 2026", "state": "Pending refund", "reason": "x", "carrier": "ATS", "tracking_id": "515245263825", "tracking_status": "Delivered", "last_event": "Oct 06, 2026 09:04:27 PM Pataudi"}]
    it = make_item(cr2, set()); okd = it["template"] == "T16" and "all four sides" not in it["text"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "T16 does not ask for photos once the return parcel was delivered back")
    # 2026-10-25: open return request -> customer return (T16); an unverified code is fine when the buyer says it arrived
    cr3 = case("package arrived but an item is missing", "DELIVERED", verified=False)
    cr3["facts"]["returns"] = [{"requested": "09 Oct 2026", "state": "Pending refund", "reason": "CR-DEFECTIVE", "carrier": "ATS", "tracking_id": "515288164790", "tracking_status": "Returning to seller", "last_event": "Oct 23, 2026 04:36:00 PM Mainpuri"}]
    it = make_item(cr3, set()); okd = it["template"] == "T16" and it["code"] == "CUSTOMER_RETURN_STATUS" and "Returning to seller" in it["text"] and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"defect / missing claim while a return request is open -> T16 customer return, not T9 [{it['template']} {it['code']}] {it['lint']}")
    cr4 = case("package arrived but an item is missing", "DELIVERED", verified=False)
    it = make_item(cr4, set()); okd = it["template"] == "T9"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "no open return and the buyer says it arrived -> T9 even with an unverified delivery code")
    # Sir 2026-10-25: repeated refund demand -> final default message + resolve
    c11 = case("Item return kindly refund asap", "DELIVERED"); c11["facts"]["returns"] = c7["facts"]["returns"]
    c11["messages"] += [{"order_no": None, "reason": None, "raw": "Dear Customer, Refunds for customer returns are processed by Amazon in line with Amazon's return policy. Regards, Badeja Enterprises", "by": "seller"},
                        {"order_no": None, "reason": None, "raw": "But Amazon could not initiate my refund, please refund me", "by": "buyer"}]
    it = make_item(c11, set())
    okd = it["action"] == "SEND" and it["template"] == "T19" and it["code"] == "REFUND_REPEAT_CLOSE" and it["resolve_after"] and it.get("alert") and not it["lint"] and "unable to help you further" in it["text"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"customer return, buyer demands a refund again after T16 -> T19 + resolve [{it['action']} {it['template']} {it['code']}] {it['lint']}")
    c12 = case("Item return kindly refund asap", "DELIVERED"); c12["facts"]["returns"] = c7["facts"]["returns"]
    c12["messages"] += [{"order_no": None, "reason": None, "raw": "Dear Customer, Refunds for customer returns are processed by Amazon in line with Amazon's return policy. We are unable to help you further on this request. Regards, Badeja Enterprises", "by": "seller"},
                        {"order_no": None, "reason": None, "raw": "refund me now", "by": "buyer"}]
    it = make_item(c12, set()); okd = it["action"] == "RESOLVE" and it["code"] == "REPEAT_AFTER_FINAL" and it["text"] is None
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"T19 is sent once per order: the same demand again is closed silently [{it['action']} {it['code']}]")
    c12b = thread([AMZ("defective product, want refund"), ME, BUY("my display is dead")], state="DELIVERED"); c12b["messages"] += [{"order_no": None, "reason": None, "raw": "Dear Customer, We are unable to help you further on this request. Regards, Badeja Enterprises", "by": "seller"}, {**BUY("also the box was damaged and the glass is cracked, see attached"), "attachments": 1}]
    it = make_item(c12b, set()); okd = it["action"] == "SEND" and it["template"] == "T35"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"after the final message, a new message with photos -> T35 (WhatsApp) [{it['action']} {it['code']}]")
    # Sir 2026-10-30 railguard: repeated messages
    def RM(t): return {"order_no": None, "reason": None, "raw": "Dear Customer,\nSome answer.\nRegards,\nBadeja Enterprises", "by": "seller"}
    cl1 = thread([AMZ("what about the pixel colours on the panel"), RM(1), BUY("what about the pixel colours on the panel?")], state="IN_TRANSIT")
    it = make_item(cl1, set()); okd = it["action"] == "SEND" and it["template"] == "T21" and it["code"] == "REPEAT_CLOSE" and it["resolve_after"] and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"same message repeated after our answer -> T21 final message + resolve [{it['action']} {it['template']} {it['code']}] {it['lint']}")
    cl2 = thread([AMZ("what about the pixel colours on the panel"), RM(1), BUY("what about the pixel colours on the panel?"), {"order_no": None, "reason": None, "raw": render("T21", "en", {"order_no": "408-0000000-0000000"}), "by": "seller"}, BUY("what about the pixel colours on the panel??")], state="IN_TRANSIT")
    it = make_item(cl2, set()); okd = it["action"] == "RESOLVE" and it["code"] in ("REPEAT_AFTER_FINAL", "FOLLOWUP_CLOSE")
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"repeat after T21 -> closed silently, no third message [{it['action']} {it['code']}]")
    cl3 = thread([AMZ("what about the pixel colours on the panel"), RM(1), BUY("ok tell me the warranty period of this display")], state="IN_TRANSIT")
    it = make_item(cl3, set()); okd = it["action"] == "SEND" and it["template"] == "T34"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"a NEW question is not swallowed by the railguard: neutral T34, not the final T21 [{it['action']} {it['code']}]")
    cl4 = thread([AMZ("what about the pixel colours on the panel"), RM(1), {**BUY("what about the pixel colours on the panel"), "attachments": 1}], state="IN_TRANSIT")
    it = make_item(cl4, set()); okd = it["action"] == "SEND" and it["template"] == "T35"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "a repeat that carries photos / video is evidence: T35 (submit it on WhatsApp)")
    cl5 = thread([AMZ("when will I get my package")] + [RM(i) if i % 2 == 0 else BUY("where is my package") for i in range(1, 12)] + [BUY("where is my package")], state="IN_TRANSIT")
    it = make_item(cl5, set()); okd = it["template"] == "T21" and it["action"] == "SEND"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"a thread with {LOOP_CAP}+ messages of ours ends with the final message [{it['action']} {it['template']} {it['code']}]")
    cl7 = thread([AMZ("cx wants refund"), {"order_no": None, "reason": None, "raw": "Dear Customer,\nthe shipment could not be delivered and was returned to the seller. Regards,\nBadeja Enterprises", "by": "seller"}, BUY("Plz refund money")], state="RTO_RECEIVED", refunds=[4027.0])
    it = make_item(cl7, set()); okd = it["template"] == "T5" and it["code"] == "REFUND_PROCESSED" and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"RTO: T14 told the buyer, Sir refunded -> T5 (not T11) [{it['template']} {it['code']}] {it['lint']}")
    cl8 = thread([AMZ("cx wants refund"), RM(1), BUY("amazon denied.\nThe buyer expressed that their issue remains unresolved. Continue the conversation, or resolve the case if you believe that the issue has been addressed.\nRate this feature")], state="DELIVERED")
    it = make_item(cl8, set()); okd = it["code"] != "ADDRESS_NDR" and it["template"] == "T21"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"Amazon's 'issue remains unresolved' banner is not an address problem and counts as a repeat -> T21 [{it['action']} {it['template']} {it['code']}]")
    cl6 = thread([AMZ("I will go to consumer court and file an A to Z claim"), RM(1), BUY("I will go to consumer court and file an A to Z claim")], state="IN_TRANSIT")
    it = make_item(cl6, set()); okd = it["code"] == "LEGAL_GUIDE" and it["template"] == "T33" and it["resolve_after"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"legal wording -> T33 once (policy-bound) + resolve [{it['action']} {it['code']}]")
    cl6b = thread([AMZ("I will go to consumer court"), {"order_no": None, "reason": None, "raw": render("T33", "en", {"order_no": "408-0000000-0000000"}), "by": "seller"}, BUY("I will file a case in consumer court")], state="IN_TRANSIT")
    it = make_item(cl6b, set()); okd = it["action"] == "RESOLVE" and it["code"] == "LEGAL_REPEAT_IGNORED" and it["text"] is None
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"legal wording again after T33 -> closed silently [{it['action']} {it['code']}]")
    cl6c = thread([AMZ("I will send a legal notice through my advocate")], state="IN_TRANSIT")
    it = make_item(cl6c, set()); okd = it["template"] == "T33" and it.get("alert") and "FYI" in (it.get("sir_action") or "")
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"formal legal wording (advocate / notice) -> T33 + one FYI line for Sir [{it['template']} {it.get('alert')}]")
    cs = thread([AMZ("you are a bastard"), ME, BUY("you bastard reply me")], state="IN_TRANSIT")
    it = make_item(cs, set()); okd = it["action"] == "RESOLVE" and it["code"] == "ABUSE_IGNORED" and it["text"] is None
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"abusive language with no request -> ignored silently [{it['action']} {it['code']}]")
    c13 = thread([AMZ("want refund"), ME, BUY("I will file an A to Z claim, refund me")], refunds=())
    it = make_item(c13, set()); okd = it["template"] in ("T19", "T33") and it["action"] == "SEND"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"A-to-z threat that also demands a refund -> the policy-bound refund answer, no accusation [{it['template']} {it['code']}]")
    c14 = thread([AMZ("customer wants refund"), ME, BUY("please refund quickly")], state="RTO_RECEIVED")
    it = make_item(c14, set()); okd = it["template"] != "T19"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"RTO refund we owe is never closed with the default message [{it['template']} {it['code']}]")
    c15 = thread([AMZ("refund issue"), ME, BUY("I did not receive my refund yet")], refunds=[3011.0]); c15["messages"] += [{"order_no": None, "reason": None, "raw": "A refund of Rs 3,011.00 has already been issued for this order. Regards, Badeja Enterprises", "by": "seller"}, BUY("still no refund")]
    it = make_item(c15, set()); okd = it["template"] == "T19" and it["action"] == "SEND"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"issued refund asked about a third time -> T19 + resolve [{it['template']} {it['code']}]")
    c16 = thread([AMZ("defective product, want refund"), {"order_no": None, "reason": None, "raw": "Dear Customer, share photos here. Regards, Badeja Enterprises", "by": "seller"}, BUY("here are the photos, please refund")])
    it = make_item(c16, set()); okd = it["code"] == "EVIDENCE_TO_WHATSAPP"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "photos after our evidence request -> T35 (WhatsApp), not the default message")
    # Sir 2026-10-31: holding reply T22 so an escalated case never runs out of SLA
    h1 = thread([AMZ("please cancel my order")], state="NOT_MOVING")
    it = make_item(h1, set()); okd = it["action"] == "ESCALATE" and it["code"] == "CANCEL_NOT_SHIPPED" and it.get("holding") and it["text"].startswith("Dear Customer,\nRegarding order ") and not lint(it["text"], h1["facts"], "T22")
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"escalated (cancel not shipped) case gets the T22 holding reply and stays ESCALATE [{it['action']} {it['code']} holding={it.get('holding')}]")
    it = make_item(h1, {h1["key"]}); okd = not it.get("holding")
    fails += not okd; print(("PASS " if okd else "FAIL ") + "holding reply is once per buyer message (sent_log key)")
    h2 = thread([AMZ("hello"), {"order_no": None, "reason": None, "raw": render("T22", "en", {"order_no": "408-0000000-0000000"}), "by": "seller"}], state="IN_TRANSIT")
    it = make_item(h2, set()); okd = it["code"] == "HOLDING_SENT" and it["action"] == "ESCALATE" and not it.get("holding")
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"after T22 the case stays in Sir's open list, no second holding reply [{it['action']} {it['code']}]")
    h3 = thread([AMZ("hello")] + [{"order_no": None, "reason": None, "raw": render("T22", "en", {"order_no": "408-0000000-0000000"}), "by": "seller"}, BUY("update?")] * 2, state="IN_TRANSIT")
    it = make_item(h3, set()); okd = not it.get("holding")
    fails += not okd; print(("PASS " if okd else "FAIL ") + "at most 2 holding replies per thread (no ping-pong)")
    h4 = {**h1, "messages": [], "error": "x"}
    it = make_item(h4, set()); okd = not it.get("holding") and it["code"] == "FACTS_MISSING"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "an unreadable case gets no blind holding reply")
    h5 = dict(thread([AMZ("when will I get my package")], state="IN_TRANSIT")); it = make_item(h5, set()); okd = it["action"] == "SEND" and not it.get("holding")
    fails += not okd; print(("PASS " if okd else "FAIL ") + "a normal SEND case is not touched by the holding rule")
    # Sir 2026-11-28 training: T22 is not an answer, direct-contact order ids, as-listed policy, ask-order-id, RTO re-delivery, NDR tracking reply, old orders
    HOLD = {"order_no": None, "reason": None, "raw": render("T22", "en", {"order_no": "408-0000000-0000000"}), "by": "seller"}
    def DIRECT(t): return {"order_no": None, "reason": None, "raw": t, "text": t, "by": "buyer"}
    def nothread(msgs, **kw):
        c = thread(msgs, **kw); c["facts"]["order_no"] = None; return c
    n1 = thread([DIRECT("ORDER # 408-0000000-0000000 Moto edge send courier"), HOLD, DIRECT("Share me tracking number")], state="IN_TRANSIT")
    it = make_item(n1, set()); okd = it["action"] == "SEND" and it["template"] == "T3" and it["code"] == "ETA" and not lint(it["text"], n1["facts"], "T3")
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"direct buyer thread: order id read from the text, T22 holding is NOT an answer -> T3 tracking [{it['action']} {it['template']} {it['code']}]")
    n2 = thread([DIRECT("ORDER # 408-0000000-0000000 send courier"), DIRECT("Share me tracking number")], state="EXCEPTION")
    n2["facts"]["tracking"]["latest"] = {"at": "Nov 28, 2026 16:00", "location": "SHRIGONDA SHG", "remark": "ADDRESS INCOMPLETE/ INCORRECT"}
    it = make_item(n2, set()); okd = it["action"] == "SEND" and it["template"] == "T26" and it["code"] == "NDR_TRACKING_REPLY" and "complete delivery address" in it["text"] and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"tracking asked, courier scan says address incorrect -> T26 tracking + reason + ask the address, no card for Sir [{it['action']} {it['template']} {it['code']}] {it['lint']}")
    n2b = thread([DIRECT("ORDER # 408-0000000-0000000 send courier"), DIRECT("Share me tracking number"), {"order_no": None, "reason": None, "raw": render("T26", "en", n2["facts"]), "by": "seller"}, DIRECT("my address is flat 4 near temple")], state="EXCEPTION")
    n2b["facts"]["tracking"]["latest"] = n2["facts"]["tracking"]["latest"]
    it = make_item(n2b, set()); okd = it["action"] == "SEND" and it["template"] == "T31" and it["ndr_job"]["status"] == "NEEDS_DETAILS" and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"the buyer answers T26 without a PIN / phone -> T31 asks once more [{it['action']} {it['template']} {it['code']}]")
    n3 = thread([AMZ("size issue, want to return")], state="DELIVERED")
    it = make_item(n3, set()); okd = it["action"] == "SEND" and it["template"] == "T23" and it["code"] == "DELIVERED_AS_LISTED" and not it["lint"] and it["resolve_after"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"delivered, size issue / wrong model chosen -> T23 as listed, no replacement or refund [{it['action']} {it['template']} {it['code']}] {it['lint']}")
    n3b = thread([AMZ("size issue, the display is dead and cracked")], state="DELIVERED")
    n3b["facts"]["tracking"]["delivered_at"] = (datetime.now() - timedelta(days=2)).strftime("%b %d, %Y %H:%M")
    it = make_item(n3b, set()); okd = it["template"] == "T9"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"a real defect claim is never answered with the as-listed policy [{it['template']}]")
    n3c = thread([AMZ("size issue, want to return")], state="IN_TRANSIT")
    it = make_item(n3c, set()); okd = it["template"] == "T1"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"size issue before delivery -> T1 (accept or refuse the shipment) [{it['template']}]")
    n4 = nothread([DIRECT("I ordered the OPPO A57, but it does not match the OPPO 75A")])
    it = make_item(n4, set()); okd = it["action"] == "SEND" and it["template"] == "T24" and it["code"] == "ASK_ORDER_ID" and not it["lint"] and it["resolve_after"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"complaint about an order without an order id -> T24 asks for the order number [{it['action']} {it['template']} {it['code']}] {it['lint']}")
    n4b = nothread([DIRECT("I ordered the OPPO A57, but it does not match the OPPO 75A"), {"order_no": None, "reason": None, "raw": render("T24", "en", {"order_no": None}), "by": "seller"}, DIRECT("hello reply me")])
    it = make_item(n4b, set()); okd = it["action"] == "RESOLVE" and it["code"] == "NO_ORDER_ID_CLOSE" and it["text"] is None
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"second message without an order id after T24 -> closed silently [{it['action']} {it['code']}]")
    n4c = nothread([DIRECT("I ordered the OPPO A57, but it does not match the OPPO 75A"), {"order_no": None, "reason": None, "raw": render("T24", "en", {"order_no": None}), "by": "seller"}, {**DIRECT("here is the photo"), "attachments": 1}])
    it = make_item(n4c, set()); okd = it["action"] == "RESOLVE" and it["code"] == "NO_ORDER_ID_CLOSE"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"photos after T24 without an order id -> closed silently [{it['action']} {it['code']}]")
    n4d = nothread([DIRECT("Do you have a screen for OPPO A57? what is the price")])
    it = make_item(n4d, set()); okd = it["template"] in ("T12", "T18")
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"a real pre-sales question is not mistaken for an order complaint [{it['template']}]")
    n5 = thread([AMZ("customer wants delivery again"), {"order_no": None, "reason": None, "raw": render("T14", "en", {**thread([AMZ("x")], state="RTO_RECEIVED")["facts"]}), "by": "seller"}, DIRECT("please deliver it again, I will pay the courier charge")], state="RTO_RECEIVED")
    n5["facts"]["tracking"]["latest"] = {"at": "Nov 23, 2026 10:00"}
    it = make_item(n5, set()); okd = it["action"] == "SEND" and it["template"] == "T25" and it["code"] == "RTO_REDELIVER_FRESH_ORDER" and it.get("sir_action") and "fresh order" in it["text"] and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"RTO and the buyer asks for re-delivery -> T25 fresh order + refund card [{it['action']} {it['template']} {it['code']}] {it['lint']}")
    n5b = thread([AMZ("customer wants delivery again"), {"order_no": None, "reason": None, "raw": render("T25", "en", n5["facts"]), "by": "seller"}, DIRECT("please deliver it again")], state="RTO_RECEIVED")
    it = make_item(n5b, set()); okd = it["code"] == "REFUND_PENDING" and it["action"] == "ESCALATE"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"T25 is sent once; the refund card stays for Sir [{it['action']} {it['code']}]")
    n6 = thread([AMZ("help with my refund")], state="NOT_FOUND")
    n6["facts"]["order_page"]["deliver_by"] = "Fri, 27 Feb, 2026 IST"
    _support_override = "9876543210"
    it = make_item(n6, set()); okd = it["action"] == "SEND" and it["template"] == "T10" and it["code"] == "WINDOW_CROSSED_OLD_ORDER"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"old order (months back), tracker has no data, refund asked -> T10 window ended [{it['action']} {it['template']} {it['code']}]")
    _support_override = ""
    it = make_item(n6, set()); okd = it["action"] == "ESCALATE" and it["code"] == "WINDOW_CROSSED"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "old order without a support number -> Sir")
    n7 = thread([AMZ("help with my refund")], state="NOT_FOUND")
    n7["facts"]["order_page"]["deliver_by"] = (datetime.now() - timedelta(days=3)).strftime("%a, %d %b, %Y IST")
    it = make_item(n7, set()); okd = it["code"] == "TRACKING_UNVERIFIED"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "a recent order with no tracker data still goes to Sir")
    h6 = thread([AMZ("when will I get my package"), HOLD, DIRECT("update please")], state="IN_TRANSIT")
    it = make_item(h6, set()); okd = it["action"] == "SEND" and it["template"] == "T3"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"T22 holding reply does not count as an answer: the follow-up still gets the real answer, not T21 [{it['template']} {it['code']}]")
    pr = parse_list_rows(                                                                    # 2026-12-05: a Response Needed row with NO buyer name (3 lines) was dropped by the old 4-line chunking
["Aniket", "29 Nov 2026", "Enquiry from Amazon customer Aniket", "Over SLA", "4 Dec 2026", "Order enquiry from Amazon customer", "Over SLA"])
    okd = len(pr) == 2 and pr[0]["name"] == "Aniket" and pr[1]["name"] == "" and pr[1]["subject"] == "Order enquiry from Amazon customer" and pr[1]["sla"] == "Over SLA"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "inbox list: a nameless row (date, subject, SLA) is read, not dropped")
    pr = parse_list_rows(["4 Dec 2026", "Order enquiry from Amazon customer", "SLA Due 18 hrs", "Aniket", "29 Nov 2026", "Enquiry from Amazon customer Aniket", "Over SLA"])
    okd = [x["name"] for x in pr] == ["", "Aniket"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "inbox list: nameless row first, named row after it")
    # Sir 2026-12-05 R-23 (address / contact change only after the courier's NDR) and R-24 ("send the original item")
    def ndr_on(c, status="open", actions=("reattempt", "rto")):
        c["facts"]["ndr"] = {"awb": c["facts"]["tracking"]["awb"], "order_number": c["facts"]["order_no"], "status": status, "available_actions": list(actions), "attempt_count": 1}; return c
    def SELLER(tid, facts): return {"order_no": None, "reason": None, "raw": render(tid, "en", facts), "by": "seller"}
    def chk(name, it, **want):
        nonlocal fails
        okd = all((it.get(k) == v) for k, v in want.items()) and not it.get("lint")
        fails += not okd; print(("PASS " if okd else "FAIL ") + f"{name} [{it['action']} {it['template']} {it['code']}]" + ("" if okd else f" want {want} lint {it.get('lint')}"))
    c = thread([AMZ("customer wants to change the contact number")], state="IN_TRANSIT"); it = make_item(c, set())
    chk("change of contact number on a dispatched shipment -> T27, no change now", it, action="SEND", template="T27", code="CONTACT_CHANGE_WAIT", resolve_after=True)
    okd = "cannot be changed at this stage" in it["text"] and "marks the shipment as undelivered" in it["text"] and "Please share the updated details" in it["text"] and (it.get("ndr_job") or {}).get("status") == "WAITING_NDR"
    fails += not okd; print(("PASS " if okd else "FAIL ") + "T27 is short, says the NDR condition, asks for the details; job WAITING_NDR")
    c = thread([AMZ("please update my phone number to 9123456780")], state="IN_TRANSIT"); it = make_item(c, set())
    okd = it["template"] == "T27" and (it.get("ndr_job") or {}).get("phone") == "9123456780" and "9123456780" not in it["text"] and "are on record" in it["text"] and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"T27 with the new phone given: kept on the job, never echoed in the text [{it['code']}]")
    c = ndr_on(thread([AMZ("where is my order"), SELLER("T27", {"order_no": "408-0000000-0000000"}), DIRECT("my new number is 9123456780")], state="EXCEPTION")); it = make_item(c, set())
    chk("NDR open + the buyer gives the new number -> T28 noted, job READY", it, action="SEND", template="T28", code="NDR_UPDATE_NOTED", resolve_after=True)
    okd = (it.get("ndr_job") or {}).get("status") == "READY" and it["ndr_job"]["phone"] == "9123456780" and "9123456780" not in it["text"] and "contact number" in it["text"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "T28 names the detail type, not the number; job READY with the phone")
    c = ndr_on(thread([AMZ("please change my address")], state="EXCEPTION")); it = make_item(c, set())
    chk("NDR open + change asked without details -> T31 asks once", it, action="SEND", template="T31", code="NDR_ASK_DETAILS")
    c = ndr_on(thread([AMZ("please change my address"), SELLER("T31", {"order_no": "408-0000000-0000000"}), DIRECT("please change my address fast")], state="EXCEPTION")); it = make_item(c, set())
    chk("NDR open, T31 already sent, still no details -> closed silently", it, action="RESOLVE", code="NDR_ASK_REPEAT")
    c = ndr_on(thread([AMZ("BLUE DART unable to deliver customer product as you have given incorrect address, kindly contact the courier")], state="EXCEPTION")); it = make_item(c, set())
    chk("courier reports a bad address and Nimbus lists the NDR as open -> T31 asks for the details", it, action="SEND", template="T31", code="NDR_ASK_DETAILS")
    c = ndr_on(thread([AMZ("change my address"), SELLER("T31", {"order_no": "408-0000000-0000000"}), DIRECT("Flat 4, Shivaji Nagar, near Ram temple, Pune 411001")], state="EXCEPTION")); it = make_item(c, set())
    okd = it["template"] == "T28" and (it.get("ndr_job") or {}).get("pincode") == "411001" and (it["ndr_job"].get("address") or "").startswith("Flat 4") and "address" in it["text"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"NDR open + a full address with PIN typed after T31 -> T28, address + PIN on the job [{it['template']} {it['code']}]")
    c = thread([AMZ("change my number"), SELLER("T27", {"order_no": "408-0000000-0000000"}), DIRECT("please change my number")], state="IN_TRANSIT"); it = make_item(c, set())
    chk("T27 already sent, the buyer repeats, no NDR yet -> closed silently, nothing sent", it, action="RESOLVE", code="CONTACT_WAIT_NOTED")
    c = thread([AMZ("please change my phone number")], state="DELIVERED"); it = make_item(c, set())
    okd = it["code"] != "CONTACT_CHANGE_WAIT" and it["template"] != "T27"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"a delivered shipment is not a 'wait for NDR' case [{it['code']}]")
    c = thread([AMZ("please change my phone number")], state="RTO_IN_TRANSIT"); it = make_item(c, set())
    okd = it["template"] != "T27"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"an RTO shipment keeps its RTO flow, not T27 [{it['template']} {it['code']}]")
    c = thread([AMZ("please change my phone number, 9123456780 or 9811122233")], state="IN_TRANSIT"); it = make_item(c, set())
    okd = it["template"] == "T27" and not (it.get("ndr_job") or {}).get("phone") and not it["ndr_job"]["has_details"] and "Please share the updated details" in it["text"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "two different phone numbers = ambiguous: no number is kept, the buyer is asked again")
    c = thread([AMZ("give me the tracking number")], state="IN_TRANSIT"); it = make_item(c, set())
    okd = it["template"] == "T3"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"'tracking number' is not a contact change [{it['template']} {it['code']}]")
    d1 = contact_details("my number 9123456780 and AWB 90745176620 pin 411001 Flat 4 Shivaji Nagar Pune", exclude=["90745176620"])
    okd = d1["phone"] == "9123456780" and d1["pincode"] == "411001" and d1["address"] and "9123456780" not in d1["address"] and not d1["ambiguous"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "contact_details: phone, PIN, address (phone removed from the address text)")
    okd = contact_details("order 408-0000000-0000000 where is it")["phone"] is None and contact_details("9811122233 and 9123456780")["ambiguous"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "contact_details: an order id is no phone, two phones are ambiguous")
    c = case("as soon as send original item", "NOT_MOVING"); it = make_item(c, set())
    chk("'send original item', shipment not dispatched -> T29", it, action="SEND", template="T29", code="ORIGINAL_ITEM_NOT_DISPATCHED", resolve_after=True)
    okd = "we will dispatch the item as described in the product listing" in it["text"] and "original" not in it["text"].lower() and "oem" not in it["text"].lower()
    fails += not okd; print(("PASS " if okd else "FAIL ") + "T29 never claims original / OEM")
    c = case("customer wants the original item", "IN_TRANSIT"); it = make_item(c, set())
    chk("'original item', shipment in transit -> T30 already dispatched after a quality check", it, action="SEND", template="T30", code="ORIGINAL_ITEM_DISPATCHED", resolve_after=True)
    okd = "dispatched after a quality check, as described in the product listing" in it["text"] and "original" not in it["text"].lower() and "111111111111" in it["text"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "T30 has carrier + tracking ID, never claims original / OEM")
    c = case("send original item", "NOT_MOVING"); c["facts"]["tracking"]["latest"]["remark"] = "Picked up"; it = make_item(c, set())
    chk("'send original item', not moving but the courier already picked it up -> T30", it, action="SEND", template="T30")
    c = case("send original item", "NOT_MOVING"); c["facts"]["tracking"]["latest"]["remark"] = "Pickup scheduled"; it = make_item(c, set())
    chk("a pickup that is only scheduled is not dispatched -> T29", it, action="SEND", template="T29")
    c = case("the original display is dead", "DELIVERED"); it = make_item(c, set())
    okd = it["template"] not in ("T29", "T30")
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"a defect claim that says 'original' is never answered with T29 / T30 [{it['template']} {it['code']}]")
    c = case("not original product", "DELIVERED"); it = make_item(c, set())
    okd = it["template"] not in ("T29", "T30")
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"'not original' on a delivered order stays out of T29 / T30 (A-to-z risk, Sir) [{it['action']} {it['code']}]")
    c = thread([AMZ("send original item"), SELLER("T30", {"order_no": "408-0000000-0000000", "order_page": {"carrier": "Bluedart", "tracking_id": "222222222222"}, "tracking": {"awb": "222222222222", "state": "IN_TRANSIT", "latest": {"at": "Oct 01, 2026 12:34"}}}), DIRECT("send original item only")], state="IN_TRANSIT"); it = make_item(c, set())
    okd = it["template"] != "T30"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"T30 is sent once; a repeat goes to the railguard, not T30 again [{it['action']} {it['template']} {it['code']}]")
    c = thread([AMZ("send original item"), HOLD], state="IN_TRANSIT"); it = make_item(c, set())
    chk("self-heal: only a T22 holding reply went out, a rule now answers -> the real answer (T30)", it, action="SEND", template="T30", code="ORIGINAL_ITEM_DISPATCHED")
    c = thread([AMZ("some unreadable thing xyz"), HOLD], state="IN_TRANSIT"); it = make_item(c, set())
    chk("self-heal: still no rule -> stays HOLDING_SENT for Sir, no second holding reply", it, action="ESCALATE", code="HOLDING_SENT")
    # ------------------------------------------------------------------ Sir 2026-12-05: fully autonomous mode
    c = case("amazon shows 10 days return, I want to return", "DELIVERED"); it = make_item(c, set())
    chk("buyer says 10 days, delivered inside the window -> T32 (7-day replacement-only)", it, action="SEND", template="T32", code="WINDOW_POLICY_CLARIFY", resolve_after=True)
    okd = not it["lint"] and "7-day replacement policy" in it["text"] and "10 days is not applicable" in it["text"] and "refunds are not offered" in it["text"] and "printed on the back of the product box" in it["text"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"T32 text: 7-day, no refund, WhatsApp support, lint clean {it['lint']}")
    _support_override = "9876501234"
    it = make_item(case("amazon shows 10 days return, I want to return", "DELIVERED"), set())
    okd = "WhatsApp support on 9876501234" in it["text"] and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"with a support number set T32 names it [{it['lint']}]")
    it = make_item(case("received a defective product", "DELIVERED"), set())
    okd = it["template"] == "T9" and "WhatsApp support on 9876501234" in it["text"] and "Please submit your proof there" in it["text"] and "replacement request" in it["text"] and "warranty protection film" in it["text"] and not it["lint"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"T9: WhatsApp support for the proof, then a replacement request in Amazon, warranty conditions [{it['lint']}]")
    it = make_item(case("amazon shows 10 days return, want refund", "DELIVERED", ago=20), set())
    chk("buyer says 10 days but the 7-day window is over -> T10 (window ended)", it, action="SEND", template="T10")
    it = make_item(case("send me link, video is too large to upload", "DELIVERED"), set())
    chk("video too large for the chat -> T20 (WhatsApp support), automatic", it, action="SEND", template="T20", code="EVIDENCE_TOO_BIG")
    _support_override = ""
    c = thread([AMZ("display not working"), SELLER("T20", {"order_no": "408-0000000-0000000"}), BUY("video is still too large to upload")]); it = make_item(c, set())
    chk("large-file problem repeated after T20 -> closed silently", it, action="RESOLVE", code="EVIDENCE_TOO_BIG_REPEAT")
    c = thread([AMZ("display not working"), SELLER("T35", {"order_no": "408-0000000-0000000"}), {**BUY("more photos attached"), "attachments": 2}]); it = make_item(c, set())
    chk("more photos after T35 -> closed silently", it, action="RESOLVE", code="EVIDENCE_REPEAT_CLOSE")
    c = thread([AMZ("product issue"), ME, BUY("whatsapp support is not responding, my window is running out")], state="DELIVERED"); it = make_item(c, set())
    okd = it["template"] == "T21" and it["code"] == "WHATSAPP_NO_RESPONSE" and "WhatsApp support" in (it.get("sir_action") or "") and it.get("alert")
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"'WhatsApp support did not respond' -> short T21 + ONE FYI line for Sir [{it['template']} {it['code']}]")
    c = thread([AMZ("want to return"), SELLER("T32", {"order_no": "408-0000000-0000000"}), BUY("amazon shows 10 days return so I will return")]); c["facts"]["tracking"]["delivered_at"] = (datetime.now() - timedelta(days=2)).strftime("%b %d, %Y %H:%M"); it = make_item(c, set())
    okd = it["template"] == "T21" and it["code"] == "REPEAT_CLOSE"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"the 10-day claim again after T32 -> the final T21, never T32 twice [{it['template']} {it['code']}]")
    c = thread([AMZ("hello"), SELLER("T34", {"order_no": "408-0000000-0000000"}), BUY("ok what next")]); it = make_item(c, set())
    chk("after T34 another topic-less message -> closed silently", it, action="RESOLVE", code="FOLLOWUP_CLOSE")
    c = thread([AMZ("cancel"), SELLER("T15", {"order_no": "408-0000000-0000000"}), BUY("ok noted")], state="CANCELLED"); c["facts"]["order_page"]["status"] = "Canceled"; it = make_item(c, set())
    okd = it["action"] == "RESOLVE"
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"a message after the cancel confirmation (T15) -> closed silently [{it['action']} {it['code']}]")
    okd = all(TEMPLATES[t]["resolve"] for t in TEMPLATES if t != "T22") and not TEMPLATES["T22"]["resolve"]
    fails += not okd; print(("PASS " if okd else "FAIL ") + "every auto template resolves the case once answered (T22 holding stays open)")
    for bad_txt in ("It was our mistake.", "We will give you a full refund.", "We sent you a defective item."):
        e = lint(ok_text.replace("Regards,", bad_txt + chr(10) + "Regards,"), good_facts, "T1")
        okd = any("banned wording" in x or "refund" in x for x in e)
        fails += not okd; print(("PASS " if okd else "FAIL ") + f"seller-favour lint blocks: {bad_txt}")
    # self-improving: taught phrases are data, can only add safe tags
    import tempfile
    global LEARNED_F, _learned_cache
    _old_f, _old_c = LEARNED_F, _learned_cache
    with tempfile.TemporaryDirectory() as td:
        LEARNED_F = Path(td) / "learned.json"; _learned_cache = None
        LEARNED_F.write_text(json.dumps([{"phrase": "Screen Kharab Hai", "tags": ["defect", "abuse", "legal"]}, {"phrase": "kab milega", "tags": ["delay"]}]), encoding="utf-8")
        okd = tags_of("mera SCREEN kharab hai yaar") == {"defect"} and "delay" in tags_of("order kab milega")
        fails += not okd; print(("PASS " if okd else "FAIL ") + "taught phrases add only safe tags (abuse / legal / swear can never be taught)")
    LEARNED_F, _learned_cache = _old_f, None
    # circuit breaker
    global _paused_override
    _paused_override = {"T9"}
    it = make_item(case("received a defective product", "DELIVERED"), set())
    okd = it["action"] == "ESCALATE" and it["code"] == "TEMPLATE_PAUSED" and (it.get("holding") or it["text"] is None)
    fails += not okd; print(("PASS " if okd else "FAIL ") + f"a paused template is not sent: the case goes to Sir [{it['action']} {it['code']}]")
    _paused_override = None
    _support_override = None
    return 1 if fails else 0


def main() -> int:
    a = sys.argv[1:]
    if not a or a[0] in ("-h", "--help"):
        print(__doc__); return 0
    if a[0] == "plan":
        return cmd_plan()
    if a[0] == "send":
        rc = cmd_send(a[1:])
        if "--dry" not in a:                                           # R-23: after every send run, act on the NDR jobs (read-only unless an admin key exists); never blocks or fails the send
            try:
                import ndr_followup
                ndr_followup.run()
            except Exception as e:
                print("NDR_FOLLOWUP_FAILED", str(e)[:160])
        return rc
    if a[0] == "intent":
        return cmd_intent(a[1:])
    if a[0] == "hold":
        return cmd_hold(a[1:])
    if a[0] == "unhold":
        return cmd_unhold(a[1:])
    if a[0] == "templates":
        return cmd_templates()
    if a[0] == "selftest":
        return cmd_selftest()
    if a[0] == "lint":
        errs = lint(a[1].replace("\\n", "\n")); print("OK" if not errs else "\n".join(errs)); return 1 if errs else 0
    print("unknown command", a[0]); return 2


if __name__ == "__main__":
    sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace", line_buffering=True)
    sys.exit(main())
