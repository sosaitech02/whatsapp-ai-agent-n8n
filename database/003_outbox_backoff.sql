-- Migración aditiva e idempotente para backoff exponencial y lease de wa_outbox (Fase 7)
ALTER TABLE wa_outbox
    ADD COLUMN IF NOT EXISTS next_attempt_at TIMESTAMPTZ NOT NULL DEFAULT NOW();

CREATE INDEX IF NOT EXISTS idx_wa_outbox_dispatch
    ON wa_outbox (next_attempt_at, created_at)
    WHERE status IN ('pending', 'sending');
