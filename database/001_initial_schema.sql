CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- 1. Conversaciones y control de Handover
CREATE TABLE IF NOT EXISTS wa_conversations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    phone_number TEXT NOT NULL UNIQUE,
    contact_name TEXT,
    business_type TEXT,
    need_summary TEXT,
    handover_reason TEXT,
    bot_paused_until TIMESTAMPTZ,
    last_message_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 2. Mensajes entrantes (Inbox + estado de procesamiento e idempotencia por wamid)
CREATE TABLE IF NOT EXISTS wa_inbox (
    id BIGSERIAL PRIMARY KEY,
    wamid TEXT NOT NULL UNIQUE,
    phone_number TEXT NOT NULL,
    phone_number_id TEXT,
    message_type TEXT NOT NULL,
    message_text TEXT,
    contact_name TEXT,
    payload JSONB NOT NULL,
    status TEXT NOT NULL DEFAULT 'received'
        CHECK (status IN ('received', 'processing', 'processed', 'failed', 'ignored')),
    attempts INTEGER NOT NULL DEFAULT 0,
    last_error TEXT,
    received_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    processed_at TIMESTAMPTZ,
    next_attempt_at TIMESTAMPTZ DEFAULT NOW()
);

-- 3. Memoria conversacional (ventana deslizante por conversación)
CREATE TABLE IF NOT EXISTS wa_messages (
    id BIGSERIAL PRIMARY KEY,
    conversation_id UUID NOT NULL
        REFERENCES wa_conversations(id)
        ON DELETE CASCADE,
    role TEXT NOT NULL CHECK (role IN ('user', 'assistant')),
    content TEXT NOT NULL,
    wamid TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_wa_messages_wamid UNIQUE (wamid)
);

-- 4. Respuestas salientes (Outbox)
CREATE TABLE IF NOT EXISTS wa_outbox (
    id BIGSERIAL PRIMARY KEY,
    wamid_inbound TEXT NOT NULL UNIQUE,
    phone_number TEXT NOT NULL,
    message_text TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'sending', 'sent', 'failed')),
    attempts INTEGER NOT NULL DEFAULT 0,
    meta_message_id TEXT,
    last_error TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    sent_at TIMESTAMPTZ
);
