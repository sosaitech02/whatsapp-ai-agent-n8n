-- Migración aditiva e idempotente para cola duradera de alertas formales de handover (Fase 9)
CREATE TABLE IF NOT EXISTS wa_handover_alerts (
    id BIGSERIAL PRIMARY KEY,
    conversation_id UUID NOT NULL
        REFERENCES wa_conversations(id)
        ON DELETE CASCADE,
    wamid_inbound TEXT NOT NULL UNIQUE,
    phone_number TEXT NOT NULL,
    contact_name TEXT,
    handover_reason TEXT NOT NULL,
    last_user_message TEXT,
    assistant_reply TEXT,
    status TEXT NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'sending', 'sent', 'failed')),
    attempts INTEGER NOT NULL DEFAULT 0,
    next_attempt_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_error TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    sent_at TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_wa_handover_alerts_dispatch
    ON wa_handover_alerts (next_attempt_at, created_at)
    WHERE status IN ('pending', 'sending');

-- RLS activado sin políticas públicas (acceso exclusivo del rol postgres desde n8n)
ALTER TABLE wa_handover_alerts ENABLE ROW LEVEL SECURITY;
