-- Migración aditiva e idempotente para almacenar bases de conocimiento verificadas (Fase 8)
CREATE TABLE IF NOT EXISTS wa_knowledge_base (
    key TEXT PRIMARY KEY,
    source_url TEXT NOT NULL,
    content JSONB NOT NULL,
    version TEXT NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- RLS activado sin políticas públicas (bloquea Data API anon/authenticated; acceso exclusivo del rol postgres desde n8n)
ALTER TABLE wa_knowledge_base ENABLE ROW LEVEL SECURITY;
