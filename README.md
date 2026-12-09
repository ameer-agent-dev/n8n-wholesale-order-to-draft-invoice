# Wholesale Order-to-Draft-Invoice & Partial-PO Pipeline (n8n)

Unstructured email, PDF, and WhatsApp wholesale order processing built for a 60–100 stockist boutique wholesaler handling 10–18 orders/day. Connects Gmail, WhatsApp Business Cloud, OpenAI Whisper, QuickBooks Online, PostgreSQL, Slack, and Google Sheets to cut 12–18 hours/week of manual order re-keying while stopping overselling, case-vs-unit picking mistakes, and invoices emailed to store managers instead of Accounts Payable.

## Business Context

Independent retail stockists send orders however is fastest from the shop floor: four rapid-fire WhatsApp texts over a minute, a 30-second voice note from the stockroom, or a forwarded email with `"same as last month plus 12 oat granola"`. Re-keying those into QuickBooks burned hours every afternoon and caused three recurring failures: two reps allocating the same last 20 cases of inventory, `"12"` on a 12-pack SKU picked as 12 cases instead of 12 units, and QuickBooks emailing invoices to the shop buyer instead of `ap_billing_email`.

## Pipeline Architecture

![Wholesale Order Orchestrator](assets/01-order-orchestrator.png)

| Workflow File | Display Name | Purpose |
|---|---|---|
| `workflows/01-order-intake-email-whatsapp.json` | Order Intake: Email & WhatsApp Debounce | Polls Gmail (2m), verifies Meta webhooks, buffers 90s WhatsApp bursts, enforces `stockist_allowlist`, runs Whisper/PDF extraction, deduplicates via SHA-256 |
| `workflows/02-wholesale-order-orchestrator.json` | Wholesale Order Orchestrator | Coordinates extraction (`03`), stock/credit allocation (`04`), and QBO draft / Slack approval (`05`), labeling failed parses `Needs-Manual-Keying` |
| `workflows/03-order-line-extractor.json` | Wholesale Order Line Extractor | Strips billing/credit context and extracts raw product phrases, quantities, units, and delivery notes (`temp: 0`, 25s timeout, 2 retries) |
| `workflows/04-sku-stock-credit-allocator.json` | SKU, Stock Reservation & Credit Allocator | Pulls live QuickBooks open AR, locks `inventory_stock` (`SELECT ... FOR UPDATE`), flags case-vs-unit ambiguity & partial POs, writes 24h soft reservations |
| `workflows/05-qbo-draft-invoice-rep-approval.json` | QuickBooks Draft Invoice & Rep Approval | Creates `Status: DRAFT` (`AutoSend: false`, `BillEmail: ap_billing_email`) invoices, handles signed Slack rep approvals, updates backorder sheet, expires 24h holds hourly |
| `workflows/06-ops-error-handler-stalled-orders.json` | Ops Error Handler & Stalled-Order Monitor | Enforces 60-min error cooldown and runs a weekday 8:30 AM check for rep approvals stalled >4 hours |

## Where AI Stops & Transactional Code Takes Over

| OpenAI / Whisper Responsibilities | Deterministic JS & PostgreSQL Responsibilities |
|---|---|
| Transcribing WhatsApp voice notes (all voice notes unconditionally halt for Slack rep review with audio + transcript link) | Meta `X-Hub-Signature-256` verification, 90-second WhatsApp burst coalescing in `wa_debounce_buffer`, and pre-LLM `stockist_allowlist` gating |
| Extracting raw product phrases, quantities, units, and delivery notes from stripped order text | Alias SKU matching, case-vs-unit ambiguity detection (e.g., unitless `"12"` on `case_pack_qty: 12`), and partial-PO allocation (`allocated_units` / `backorder_units`) |
| — | Transactional `SELECT ... FOR UPDATE` 24-hour stock reservations, integer-cents tier pricing, and live credit check (`qbo_open_ar + pending_drafts + current_order`) |
| — | Creating QuickBooks Drafts (`AutoSend: false`) addressed strictly to `ap_billing_email`; sales tax delegated 100% to QuickBooks customer tax codes |

## Core Sub-Workflows

### Wholesale Order Line Extractor (`03-order-line-extractor.json`)

![Wholesale Order Line Extractor](assets/02-order-line-extractor.png)

Before any LLM call runs, `01-order-intake-email-whatsapp.json` verifies Meta signatures, coalesces 90-second WhatsApp bursts, checks `stockist_allowlist`, and deduplicates by SHA-256 content hash. Inside the extractor, billing and credit metadata are stripped so the model focuses purely on line-item parsing at temperature `0`, falling back to manual keying if zero lines are returned.

### SKU, Stock Reservation & Credit Allocator (`04-sku-stock-credit-allocator.json`)

![SKU, Stock Reservation and Credit Allocator](assets/03-stock-credit-allocator.png)

Pulls live open AR directly from QuickBooks Online, acquires row-level locks on `inventory_stock` inside PostgreSQL, and writes 24-hour soft reservations to `inventory_reservations` so concurrent orders cannot oversell the same SKU. Any ambiguous unit count, short-stock partial PO, voice note, or credit-limit breach routes straight to Slack rep review.

### QuickBooks Draft Invoice & Rep Approval (`05-qbo-draft-invoice-rep-approval.json`)

![QuickBooks Draft Invoice and Rep Approval](assets/04-draft-invoice-rep-approval.png)

Clean repeat orders create a QuickBooks Draft Invoice automatically with `BillEmail` locked to `ap_billing_email`. Held orders post a Slack Block Kit card; rep button clicks pass raw-body Slack HMAC verification, acquire an atomic PostgreSQL decision lock, create the QuickBooks Draft, update the Google Sheets backorder tracker, and mark the card resolved. An hourly schedule releases expired 24-hour reservations automatically.

## Rollout Guide

1. **Apply the PostgreSQL schema:**
   ```bash
   psql "$DATABASE_URL" -f sql/schema.sql
   ```
   Creates `stockist_allowlist`, `wa_debounce_buffer`, `order_intake_dedupe`, `inventory_stock`, `inventory_reservations`, `pending_rep_approvals`, and `alert_cooldowns`.
2. **Import order:**
   Import `03`, `04`, `05`, and `06` first, wire their IDs into `02-wholesale-order-orchestrator.json`, then wire `02`'s ID into `01-order-intake-email-whatsapp.json`. Assign `06-ops-error-handler-stalled-orders.json` as Error Workflow on `01`–`05`.
3. **Bind credentials & placeholders:**
   Replace `REPLACE_WITH_QBO_REALM_ID`, `REPLACE_WITH_SHEET_ID`, and ops alert emails, then bind Gmail, Meta WhatsApp, OpenAI, QuickBooks, Slack, Google Sheets, SMTP, and PostgreSQL credentials.
4. **Dry-run before go-live:**
   Test with pinned sample payloads (a clean repeat email order, an ambiguous unitless `"12"` short-stock order, and a Whisper voice note) while keeping production triggers inactive.

## Engineering Notes

- Sales tax is delegated entirely to QuickBooks customer tax codes—no hardcoded tax percentages live in n8n.
- Exported JSONs contain zero credentials, instance IDs, or webhook IDs.
