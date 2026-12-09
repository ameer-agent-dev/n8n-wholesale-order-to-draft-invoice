-- Suite 3: Unstructured Email/WhatsApp Wholesale Order-to-Draft-Invoice & Partial-PO Pipeline
-- PostgreSQL DDL Schema (audit-hardened, transactional stock reservations, AP email separation)

CREATE TABLE IF NOT EXISTS stockist_allowlist (
    stockist_id         TEXT PRIMARY KEY,
    business_name       TEXT NOT NULL,
    allowed_email       TEXT,
    allowed_phone_e164  TEXT,
    ap_billing_email    TEXT NOT NULL,
    price_tier          TEXT NOT NULL DEFAULT 'STANDARD',
    credit_limit_cents  BIGINT NOT NULL DEFAULT 500000,
    qbo_customer_id     TEXT NOT NULL,
    active              BOOLEAN NOT NULL DEFAULT TRUE,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_stockist_allowlist_email ON stockist_allowlist (LOWER(allowed_email));
CREATE INDEX IF NOT EXISTS idx_stockist_allowlist_phone ON stockist_allowlist (allowed_phone_e164);

CREATE TABLE IF NOT EXISTS wa_debounce_buffer (
    id                  BIGSERIAL PRIMARY KEY,
    sender_phone        TEXT NOT NULL,
    payload_text        TEXT NOT NULL,
    media_id            TEXT,
    is_voice_note       BOOLEAN NOT NULL DEFAULT FALSE,
    received_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    flushed             BOOLEAN NOT NULL DEFAULT FALSE,
    flushed_at          TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_wa_debounce_pending ON wa_debounce_buffer (sender_phone, received_at) WHERE flushed = FALSE;

CREATE TABLE IF NOT EXISTS order_intake_dedupe (
    intake_id           TEXT PRIMARY KEY,
    sender_key          TEXT NOT NULL,
    message_id          TEXT,
    content_hash        TEXT NOT NULL UNIQUE,
    stockist_id         TEXT NOT NULL REFERENCES stockist_allowlist(stockist_id),
    channel             TEXT NOT NULL,
    is_voice_note       BOOLEAN NOT NULL DEFAULT FALSE,
    status              TEXT NOT NULL DEFAULT 'RECEIVED',
    qbo_draft_id        TEXT,
    total_cents         BIGINT NOT NULL DEFAULT 0,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS inventory_stock (
    sku_code            TEXT PRIMARY KEY,
    sku_name            TEXT NOT NULL,
    aliases_json        JSONB NOT NULL DEFAULT '[]'::jsonb,
    case_pack_qty       INTEGER NOT NULL DEFAULT 12,
    unit_price_cents    BIGINT NOT NULL,
    tier_discount_bps   INTEGER NOT NULL DEFAULT 0,
    available_units     INTEGER NOT NULL DEFAULT 0 CHECK (available_units >= 0),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS inventory_reservations (
    reservation_id      TEXT PRIMARY KEY,
    intake_id           TEXT NOT NULL REFERENCES order_intake_dedupe(intake_id),
    sku_code            TEXT NOT NULL REFERENCES inventory_stock(sku_code),
    reserved_units      INTEGER NOT NULL CHECK (reserved_units > 0),
    expires_at          TIMESTAMPTZ NOT NULL,
    status              TEXT NOT NULL DEFAULT 'ACTIVE',
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_inv_reservations_active ON inventory_reservations (sku_code, expires_at) WHERE status = 'ACTIVE';

CREATE TABLE IF NOT EXISTS pending_rep_approvals (
    intake_id           TEXT PRIMARY KEY REFERENCES order_intake_dedupe(intake_id),
    stockist_id         TEXT NOT NULL,
    ap_billing_email    TEXT NOT NULL,
    route_reason        TEXT NOT NULL,
    order_payload_json  JSONB NOT NULL,
    draft_total_cents   BIGINT NOT NULL DEFAULT 0,
    status              TEXT NOT NULL DEFAULT 'AWAITING_REP',
    slack_channel       TEXT,
    slack_ts            TEXT,
    resolved_by         TEXT,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS alert_cooldowns (
    fingerprint         TEXT PRIMARY KEY,
    last_alerted_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    occurrence_count    INTEGER NOT NULL DEFAULT 1,
    last_error_message  TEXT
);
