CREATE INDEX IF NOT EXISTS idx_wa_inbox_pending
    ON wa_inbox (status, next_attempt_at, received_at);

CREATE INDEX IF NOT EXISTS idx_wa_messages_conversation
    ON wa_messages (conversation_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_wa_outbox_pending
    ON wa_outbox (status, created_at);

CREATE INDEX IF NOT EXISTS idx_wa_conversations_updated
    ON wa_conversations (updated_at DESC);
