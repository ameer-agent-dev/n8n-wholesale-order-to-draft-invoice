# Unstructured Email & WhatsApp Wholesale Order-to-Draft-Invoice Pipeline (n8n + Postgres)

Converts messy email, PDF, and WhatsApp wholesale orders into AP-routed QuickBooks Online draft invoices for a boutique wholesaler serving 60–100 stockists (10–18 orders/day). Combines a 90-second WhatsApp burst debounce, pre-LLM stockist allowlist, Whisper voice-note HITL hold, PostgreSQL `SELECT ... FOR UPDATE` 24-hour soft stock reservations, and Slack rep approval before finalizing any ambiguous or partial-PO draft.

## The Problem This Solves

A boutique wholesaler with 60 to 100 independent stockists receives 10 to 18 orders every day in every format imaginable: three rapid-fire WhatsApp texts from a shop floor, a 30-second voice note, a forwarded email thread, or an attached PDF purchase order. Re-keying those into QuickBooks or Xero burns 12 to 18 hours a week and causes four costly operational mistakes:
- **Case-vs-unit picking errors:** A stockist writes `"send 12 oat granola"` on a SKU packed 12 per case. Shipping 12 cases instead of 12 units wrecks inventory and triggers return freight.
- **Overselling fast-moving SKUs:** Two stockists order the last 20 units within the same hour before anyone creates an invoice.
- **Invoices sent to the wrong inbox:** Shop managers place the order, but the accounts payable team pays the bill. Sending the invoice to the sender's email delays payment by weeks.
- **Voice-note transcription mistakes:** Auto-booking a Whisper transcript without a human listening to the audio leads to misheard quantities and wrong SKUs.

B2B wholesale portals ($350–$800/month) fail because independent shop owners refuse to log into another portal when WhatsApp and email already work. This pipeline meets stockists where they already order while putting strict transactional guardrails between unstructured text and your ledger.

## System Architecture

![Wholesale Order Orchestrator Architecture Overview](assets/01-architecture-overview.png)

| Workflow | Role | Trigger / Invocation |
|---|---|---|
| `SW01` — `SW01-multi-channel-ingestion-90s-debounce-dedupe.json` | Polls Gmail (2m), handles Meta `GET` verification and raw-body `X-Hub-Signature-256` `POST` webhooks, drops WhatsApp status callbacks, coalesces 90-second WhatsApp bursts in Postgres, enforces the `stockist_allowlist` pre-LLM gate, transcribes voice notes / extracts PDFs, dedupes by SHA-256 `content_hash`, and invokes `MW00`. | Gmail Trigger (2m) + Webhook `GET/POST /webhook/whatsapp-cloud-orders` + 1m Schedule |
| `MW00` — `MW00-wholesale-order-orchestrator.json` | Coordinates `SW02` extraction (routing empty/garbled messages to a `Needs-Manual-Keying` Gmail label + Slack alert), `SW03` SKU/stock/credit evaluation, `SW04` draft/HITL dispatch, and final Postgres status sync. | Sub-workflow (`SW01`) |
| `SW02` — `SW02-ai-wholesale-order-extractor.json` | Strips AP billing emails and credit metadata before prompting, then extracts raw product phrases, quantities, units, and delivery notes (`temp: 0`, 25s timeout, 2 retries). | Sub-workflow (`MW00`) |
| `SW03` — `SW03-deterministic-sku-transactional-stock-credit.json` | Queries live QuickBooks open AR, locks `inventory_stock` via `SELECT ... FOR UPDATE` with 24-hour soft reservations, resolves SKU aliases, flags case-vs-unit ambiguity and credit overages, allocates partial-PO quantities, and computes integer-cents tier pricing (delegating tax 100% to QBO customer tax codes). | Sub-workflow (`MW00`) |
| `SW04` — `SW04-rep-hitl-draft-invoice-ap-routing.json` | Creates QBO Draft Invoices (`Status: DRAFT`, `AutoSend: false`, `BillEmail: ap_billing_email`, deterministic `DocNumber`) for clean `AUTO_DRAFT` orders, posts Slack Block Kit cards for `VOICE_HITL_HOLD` / `PARTIAL_PO_HOLD` / `EXCEPTION_HOLD`, verifies signed Slack callbacks, syncs backorders to Sheets (`PUT values.update`), and expires stale 24h reservations hourly. | Sub-workflow (`MW00`) + Webhook `POST /webhook/slack-order-actions` + Hourly Schedule |
| `SW05` — `SW05-global-error-handler-stalled-order-heartbeat.json` | Captures errors with 60-minute SHA-256 cooldown and runs a `08:30 Mon–Fri` check for any order stuck in `AWAITING_REP > 4h`. | Error Trigger + Mon–Fri 08:30 Schedule |

## Where AI Stops & Deterministic Code Takes Over

| AI / Whisper Responsibility (`SW01` Media & `SW02`) | Deterministic Code + PostgreSQL (`SW01`, `SW03`, `SW04`, `MW00`) |
|---|---|
| Transcribing WhatsApp audio via Whisper (always tagged for mandatory human review) | Enforcing `stockist_allowlist` before any Whisper or LLM call runs |
| Extracting raw product phrases, quantities, unit words, and delivery notes from unstructured prose | Coalescing 90-second multi-message WhatsApp bursts and deduplicating via SHA-256 `content_hash` |
| — | Unconditionally forcing **all** Whisper voice notes to `VOICE_HITL_HOLD` with audio + transcript links |
| — | Running `SELECT ... FOR UPDATE` 24-hour soft inventory locks, partial-PO splits (`allocated_units` / `backorder_units`), and case-vs-unit ambiguity checks |
| — | Checking live credit exposure (`qbo_open_ar + postgres_pending_drafts + current_order`), computing integer-cents tier pricing, and routing `BillEmail` strictly to `ap_billing_email` |

## Walkthrough With Workflow Overviews

### 1. AI Wholesale Order Extractor (`SW02`)

![AI Wholesale Order Extractor Overview](assets/02-stage-intake-guardrail.png)

Upstream, `SW01` verifies Meta's raw-body `X-Hub-Signature-256`, coalesces 90-second WhatsApp message bursts in `wa_debounce_buffer`, and enforces `stockist_allowlist` before any AI call runs. `SW02` then strips billing and credit metadata from the payload and runs a `temp: 0` structured extractor (`25s` timeout, 2 retries, dedicated error output) to pull only raw product phrases, quantities, units, and delivery notes—routing empty or failed parses directly to manual keying.

### 2. Deterministic SKU, Transactional Stock Lock & Credit Engine (`SW03`)

![Deterministic SKU, Transactional Stock and Credit Engine](assets/03-stage-deterministic-engine.png)

`SW03` fetches live open AR from QuickBooks, locks `inventory_stock` rows inside PostgreSQL (`SELECT ... FOR UPDATE`), and writes 24-hour soft reservations so concurrent orders cannot oversell the same SKU. Any unitless quantity that matches `case_pack_qty` (such as `"12"` on a 12-pack case), any short-stock partial PO, or any credit-limit breach immediately routes to rep HITL instead of creating an unchecked draft.

### 3. Signed Slack Callback, Atomic Lock & Backorder Sync (`SW04`)

![Rep HITL, Draft Invoice and AP Routing Overview](assets/04-stage-hitl-approval.png)

When a sales rep clicks Approve on a voice-note or partial-PO Slack card, `SW04` verifies the raw-body Slack HMAC signature, returns `200 OK` immediately, acquires an atomic Postgres decision lock, creates the QBO Draft Invoice (`AutoSend: false`, `BillEmail: ap_billing_email`), updates the backorder tracker in Google Sheets via `PUT values.update`, and marks the Slack card resolved.

## Setup & Safe Testing (Mock Data First)

1. **Apply the PostgreSQL schema:**
   ```bash
   psql "$DATABASE_URL" -f sql/schema.sql
   ```
   Creates `stockist_allowlist`, `wa_debounce_buffer`, `order_intake_dedupe`, `inventory_stock`, `inventory_reservations`, `pending_rep_approvals`, and `alert_cooldowns`.
2. **Import sub-workflows first, then `MW00`:**
   Import `workflows/SW01-*.json` through `workflows/SW05-*.json`, record their n8n workflow IDs, then import `workflows/MW00-*.json`. Note that `SW01` invokes `MW00`, so update `SW01`'s `Invoke Order Orchestrator (MW00)` node with `MW00`'s real ID as well.
3. **Wire workflow IDs and Error Workflow:**
   Replace all `REPLACE_WITH_S3_*_WORKFLOW_ID` placeholders across `SW01` and `MW00`, and attach `S3-SW05` as the Error Workflow for `MW00` and `SW01`–`SW04`.
4. **Bind credentials:**
   Connect PostgreSQL, Gmail OAuth2, QuickBooks OAuth2 (sandbox company first), Slack API, OpenAI API, and SMTP credentials. Leave `MW00` and `SW01`–`SW04` **inactive**.
5. **Run safe mock-data dry runs:**
   - **Clean email repeat order:** `"2 cases oat granola"` from an allowlisted stockist -> routes to `AUTO_DRAFT` with `ap_billing_email` separated from the sender's email.
   - **Adversarial ambiguous unit + short stock:** `"12"` on a `case_pack_qty: 12` SKU with insufficient stock -> forces `EXCEPTION_HOLD` / `PARTIAL_PO_HOLD`.
   - **Whisper voice note:** Any `media_type: "voice_note"` -> unconditionally routes to `VOICE_HITL_HOLD`.

## Notes

- Built for n8n (`executionOrder: "v1"`) and PostgreSQL 14+.
- Tax calculation is intentionally delegated 100% to QuickBooks/Xero customer tax codes; no hardcoded sales-tax math runs in JavaScript.
- MIT License.
