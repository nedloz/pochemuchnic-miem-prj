-- =============================================================
-- 001_init.sql (combined)
-- Runs automatically from /docker-entrypoint-initdb.d/ on FIRST init (empty data volume).
-- =============================================================

\set ON_ERROR_STOP on

-- ============================================================
-- 0) КОНСТАНТЫ
--    Имена и пароли ролей сервисов здесь не задаются: они приходят из окружения контейнера
--    postgres (см. roles/vars.sql), чтобы пароль был один и лежал только в .env.
-- ============================================================

-- Сид-администратор. Создаётся при первой инициализации базы, чтобы вход в админ-панель
-- был возможен сразу после `docker compose up`: роль admin ставится только в БД, а до БД
-- добираются через саму панель — без сида это замкнутый круг (см. services/db-svc/README.md).
-- ВАЖНО: пароль ниже — для локальной разработки. Перед выкладкой наружу смените его
-- или удалите этого пользователя.
-- Домен обязан быть @edu.hse.ru: фронтенд проверяет его в isValidEmail() ДО отправки запроса
-- (main/frontend/src/shared/lib/validators.js) и на отказ показывает тот же текст, что и на
-- неверный пароль. С любым другим адресом форма входа молча не отправляет запрос вообще.
-- Служебные TLD (.local, .test, .example, localhost) отпадают и по второй причине: auth-svc
-- валидирует адрес через pydantic EmailStr, который их отвергает.
\set seed_admin_email     admin@edu.hse.ru
\set seed_admin_password  admin

-- Размерность векторов модели эмбеддингов (multilingual-e5-base → 768): чанки, быстрые ответы
-- и ссылки в схеме library. Должна совпадать с EMBEDDING_DIM в корневом .env: ingest-worker и
-- graph-rag-svc сверяют это значение с фактическим типом колонки при запуске и не стартуют при
-- расхождении. Смена модели эмбеддингов требует пересчёта всех чанков.
\set embedding_dim  768
-- Эмбеддинги имён сущностей графа остались на прежней модели (bge-m3, 1024) и не пересчитываются.
\set graph_embedding_dim  1024


-- =============================================================
-- FULL SCHEMA INIT (core + auth + chat + library)
-- - Creates required schemas
-- - Loads required extensions (pgcrypto, citext, vector)
-- - Uses gen_random_uuid() (no uuid-ossp dependency)
-- - pgvector tables/indexes ENABLED (IVFFlat, since HNSW may be unavailable)
-- =============================================================

-- -------------------------
-- Extensions
-- -------------------------
CREATE EXTENSION IF NOT EXISTS pgcrypto;  -- gen_random_uuid()
CREATE EXTENSION IF NOT EXISTS citext;    -- CITEXT type
CREATE EXTENSION IF NOT EXISTS vector;    -- pgvector

-- -------------------------
-- Роли
-- Создаются до схем: объекты принадлежат NOLOGIN-роли app_owner, а не суперпользователю,
-- под которым выполняется init. Права выдаются в самом конце (roles/grants.sql).
-- -------------------------
\i /docker-entrypoint-initdb.d/roles/create_roles.sql

-- Дальше и до RESET ROLE все объекты создаёт владелец. Без этого они достались бы
-- суперпользователю, и default privileges владельца на них бы не действовали.
SET ROLE app_owner;

-- -------------------------
-- Schemas
-- -------------------------
CREATE SCHEMA IF NOT EXISTS core;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE SCHEMA IF NOT EXISTS chat;
CREATE SCHEMA IF NOT EXISTS library;
CREATE SCHEMA IF NOT EXISTS graph;

-- Размерность pgvector-колонки из схемы БД. Одна реализация для ingest-worker и graph-rag-svc
-- (раньше у каждого была своя копия запроса, и копии разошлись). Та же функция для уже
-- поднятых баз — migrations/007_vector_column_dimension.sql; держать в синхроне.
CREATE OR REPLACE FUNCTION core.vector_column_dimension(schema_table text, col text)
RETURNS integer
LANGUAGE sql
STABLE
AS $$
    SELECT substring(format_type(atttypid, atttypmod) FROM '\((\d+)\)')::integer
    FROM pg_attribute
    WHERE attrelid = to_regclass(schema_table)
      AND attname = col
      AND NOT attisdropped
$$;

-- =============================================================
-- CORE
-- =============================================================

CREATE TABLE IF NOT EXISTS core.universities (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL,
    short_name TEXT,
    timezone TEXT,
    website_url TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT universities_name_unique UNIQUE (name),
    CONSTRAINT universities_short_name_unique UNIQUE (short_name)
);

CREATE TABLE IF NOT EXISTS core.campuses (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    university_id UUID NOT NULL REFERENCES core.universities(id) ON DELETE CASCADE,
    city TEXT,
    is_active BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_campuses_university_id
    ON core.campuses(university_id);

CREATE TABLE IF NOT EXISTS core.faculties (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    university_id UUID NOT NULL REFERENCES core.universities(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    short_name TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT faculties_university_id_name_key UNIQUE (university_id, name)
);

CREATE INDEX IF NOT EXISTS idx_faculties_university_id
    ON core.faculties(university_id);

CREATE TABLE IF NOT EXISTS core.buildings (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    campus_id UUID NOT NULL REFERENCES core.campuses(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    address TEXT,
    map_url TEXT,
    is_active BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()

);

CREATE INDEX IF NOT EXISTS idx_buildings_campus_id
    ON core.buildings(campus_id);

CREATE TABLE IF NOT EXISTS core.programs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    faculty_id UUID NOT NULL REFERENCES core.faculties(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    short_name TEXT,
    code TEXT,
    degree_level TEXT,
    study_form TEXT,
    language TEXT,
    is_active BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT programs_faculty_id_name_key UNIQUE (faculty_id, name)
);

CREATE INDEX IF NOT EXISTS idx_programs_faculty_id
    ON core.programs(faculty_id);

-- =============================================================
-- AUTH
-- =============================================================

CREATE TABLE IF NOT EXISTS auth.users (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    email CITEXT NOT NULL,
    password_hash TEXT NOT NULL,
    is_email_verified BOOLEAN NOT NULL DEFAULT false,
    role TEXT NOT NULL DEFAULT 'student' CHECK (role IN ('student','curator','admin')),
    is_active BOOLEAN NOT NULL DEFAULT true,
    last_login_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT users_email_key UNIQUE (email)
);

CREATE INDEX IF NOT EXISTS idx_users_role
    ON auth.users(role);

CREATE INDEX IF NOT EXISTS idx_users_is_active
    ON auth.users(is_active);

CREATE TABLE IF NOT EXISTS auth.user_profiles (
    user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
    first_name TEXT,
    last_name TEXT,
    telegram_username TEXT,

    university_id UUID REFERENCES core.universities(id) ON DELETE SET NULL,
    campus_id UUID REFERENCES core.campuses(id) ON DELETE SET NULL,
    faculty_id UUID REFERENCES core.faculties(id) ON DELETE SET NULL,
    program_id UUID REFERENCES core.programs(id) ON DELETE SET NULL,

    year INT CHECK (year IS NULL OR (year >= 1 AND year <= 6)),
    group_name TEXT,
    preferences_json JSONB NOT NULL DEFAULT '{}'::jsonb,
    -- Аватар лежит в MinIO (бакет avatars): avatar_key — ключ объекта, avatar_url — путь API для <img src>.
    avatar_url TEXT,
    avatar_key TEXT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_profiles_university
    ON auth.user_profiles(university_id);

CREATE INDEX IF NOT EXISTS idx_profiles_campus
    ON auth.user_profiles(campus_id);

CREATE INDEX IF NOT EXISTS idx_profiles_faculty
    ON auth.user_profiles(faculty_id);

CREATE INDEX IF NOT EXISTS idx_profiles_program
    ON auth.user_profiles(program_id);

CREATE TABLE IF NOT EXISTS auth.refresh_tokens (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    token_hash TEXT NOT NULL,
    revoked_at TIMESTAMPTZ,
    replaced_by_token_id UUID REFERENCES auth.refresh_tokens(id) ON DELETE SET NULL,
    ip_address INET,
    user_agent TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT refresh_tokens_token_hash_key UNIQUE (token_hash)
);

CREATE INDEX IF NOT EXISTS idx_refresh_tokens_user
    ON auth.refresh_tokens(user_id);

CREATE INDEX IF NOT EXISTS idx_refresh_tokens_revoked_at
    ON auth.refresh_tokens(revoked_at);

CREATE TABLE IF NOT EXISTS auth.email_verifications (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    email CITEXT NOT NULL,
    token_hash TEXT NOT NULL,
    used_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT email_verifications_token_hash_key UNIQUE (token_hash)
);

CREATE INDEX IF NOT EXISTS idx_email_verifications_user
    ON auth.email_verifications(user_id);

CREATE INDEX IF NOT EXISTS idx_email_verifications_used_at
    ON auth.email_verifications(used_at);

CREATE TABLE IF NOT EXISTS auth.password_resets (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    token_hash TEXT NOT NULL,
    used_at TIMESTAMPTZ,
    requested_ip INET,
    requested_user_agent TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT password_resets_token_hash_key UNIQUE (token_hash)
);

CREATE INDEX IF NOT EXISTS idx_password_resets_user
    ON auth.password_resets(user_id);

CREATE INDEX IF NOT EXISTS idx_password_resets_used_at
    ON auth.password_resets(used_at);

-- =============================================================
-- CHAT
-- =============================================================

CREATE TABLE IF NOT EXISTS chat.chat_sessions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID REFERENCES auth.users(id) ON DELETE SET NULL,
    last_message_at TIMESTAMPTZ,
    last_message_id UUID,
    is_archived BOOLEAN NOT NULL DEFAULT false,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_chat_sessions_user_id
    ON chat.chat_sessions(user_id);

CREATE INDEX IF NOT EXISTS idx_chat_sessions_last_message_at
    ON chat.chat_sessions(last_message_at);

CREATE TABLE IF NOT EXISTS chat.chat_messages (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    session_id UUID NOT NULL REFERENCES chat.chat_sessions(id) ON DELETE CASCADE,
    user_id UUID REFERENCES auth.users(id),
    role TEXT NOT NULL CHECK (role IN ('user', 'assistant', 'system')),
    content TEXT NOT NULL,
    reply_to_message_id UUID REFERENCES chat.chat_messages(id) ON DELETE SET NULL,
    latency_ms INT CHECK (latency_ms IS NULL OR latency_ms >= 0),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_chat_messages_session_created_at
    ON chat.chat_messages(session_id, created_at);

CREATE INDEX IF NOT EXISTS idx_chat_messages_user_id
    ON chat.chat_messages(user_id);

CREATE INDEX IF NOT EXISTS idx_chat_messages_reply_to
    ON chat.chat_messages(reply_to_message_id);

CREATE TABLE IF NOT EXISTS chat.feedback (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    message_id UUID NOT NULL REFERENCES chat.chat_messages(id) ON DELETE CASCADE,
    user_id UUID NOT NULL REFERENCES auth.users(id),
    helpful INT NOT NULL CHECK (helpful >= 1 AND helpful <= 5),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE(message_id, user_id)
);

CREATE INDEX IF NOT EXISTS idx_feedback_message_id
    ON chat.feedback(message_id);

CREATE INDEX IF NOT EXISTS idx_feedback_user_id
    ON chat.feedback(user_id);

CREATE TABLE IF NOT EXISTS chat.rag_runs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    message_id UUID NOT NULL REFERENCES chat.chat_messages(id) ON DELETE CASCADE,
    query_text TEXT NOT NULL,
    query_embedding_model TEXT,
    filters_json JSONB NOT NULL DEFAULT '{}'::jsonb,
    retrieved_chunk_ids UUID[] NOT NULL DEFAULT ARRAY[]::uuid[],
    retrieved_doc_ids UUID[] NOT NULL DEFAULT ARRAY[]::uuid[],
    scores_json JSONB NOT NULL DEFAULT '[]'::jsonb,
    retrieval_ms INT CHECK (retrieval_ms IS NULL OR retrieval_ms >= 0),
    prompt_tokens INT CHECK (prompt_tokens IS NULL OR prompt_tokens >= 0),
    completion_tokens INT CHECK (completion_tokens IS NULL OR completion_tokens >= 0),
    total_tokens INT CHECK (total_tokens IS NULL OR total_tokens >= 0),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_rag_runs_message_id
    ON chat.rag_runs(message_id);

CREATE INDEX IF NOT EXISTS idx_rag_runs_created_at
    ON chat.rag_runs(created_at);

-- =============================================================
-- LIBRARY (RAG knowledge base)
-- =============================================================

CREATE TABLE IF NOT EXISTS library.topics (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    parent_id UUID REFERENCES library.topics(id) ON DELETE SET NULL,
    name TEXT NOT NULL,
    slug TEXT NOT NULL UNIQUE,
    description TEXT,
    order_index INT NOT NULL DEFAULT 0,
    is_active BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_topics_parent_id
    ON library.topics(parent_id);

CREATE TABLE IF NOT EXISTS library.documents (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    topic_id UUID REFERENCES library.topics(id) ON DELETE SET NULL,
    title TEXT NOT NULL,
    category TEXT NOT NULL,
    source_type TEXT NOT NULL,
    content_type TEXT NOT NULL,
    language TEXT NOT NULL DEFAULT 'ru',
    status TEXT NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','published','archived')),
    priority INT NOT NULL DEFAULT 0,

    origin_url TEXT,
    checksum TEXT,
    scope_json JSONB NOT NULL DEFAULT '{}'::jsonb,

    ingest_status TEXT NOT NULL DEFAULT 'pending',
    indexed_at TIMESTAMPTZ,
    ingest_error TEXT,
    content_version INT NOT NULL DEFAULT 1,
    ingest_attempts INT NOT NULL DEFAULT 0,
    ingest_next_attempt_at TIMESTAMPTZ,
    ingest_started_at TIMESTAMPTZ,

    created_by UUID REFERENCES auth.users(id) ON DELETE SET NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_docs_topic
    ON library.documents(topic_id);

CREATE INDEX IF NOT EXISTS idx_docs_status
    ON library.documents(status);

CREATE INDEX IF NOT EXISTS idx_docs_category
    ON library.documents(category);

-- Очередь индексации (ingest-worker). Раньше воркер опрашивал таблицу каждые 5 секунд, не
-- повторял упавшие документы и навсегда оставлял в processing документ, на котором упал.
-- ingest_attempts        — число начатых попыток; обнуляется после успешной индексации;
-- ingest_next_attempt_at — не раньше какого момента повторять (NULL — сразу);
-- ingest_started_at      — начало текущей попытки: по нему находится брошенный processing.
-- Та же логика для существующих баз — migrations/006_ingest_queue.sql; держать в синхроне.
CREATE INDEX IF NOT EXISTS idx_docs_ingest_queue
    ON library.documents(ingest_next_attempt_at)
    WHERE ingest_status IN ('pending', 'processing');

-- Документ, который вручную или новой версией вернули из indexed/failed в pending, получает
-- полный запас попыток. Отложенный повтор самого воркера идёт из processing — его не трогаем.
CREATE OR REPLACE FUNCTION library.documents_ingest_reset()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.ingest_status = 'pending' AND OLD.ingest_status IN ('indexed', 'failed') THEN
        NEW.ingest_attempts := 0;
        NEW.ingest_next_attempt_at := NULL;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_documents_ingest_reset ON library.documents;
CREATE TRIGGER trg_documents_ingest_reset
    BEFORE UPDATE OF ingest_status ON library.documents
    FOR EACH ROW EXECUTE FUNCTION library.documents_ingest_reset();

-- Уведомление воркеру о новой задаче. Шлёт сама БД, поэтому сервисы, создающие документы
-- (library-svc, db-svc, crawler-svc), об очереди не знают и не менялись. NOTIFY доставляется
-- при COMMIT, так что воркер не увидит незакоммиченную строку. Имя канала должно совпадать
-- с INGEST_NOTIFY_CHANNEL у ingest-worker.
CREATE OR REPLACE FUNCTION library.documents_ingest_notify()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.ingest_status = 'pending' THEN
        PERFORM pg_notify('ingest_jobs', NEW.id::text);
    END IF;
    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_documents_ingest_notify ON library.documents;
CREATE TRIGGER trg_documents_ingest_notify
    AFTER INSERT OR UPDATE OF ingest_status ON library.documents
    FOR EACH ROW EXECUTE FUNCTION library.documents_ingest_notify();

CREATE TABLE IF NOT EXISTS library.chunks (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    document_id UUID NOT NULL REFERENCES library.documents(id) ON DELETE CASCADE,
    chunk_index INT NOT NULL,
    section_path TEXT,
    start_offset INT,
    end_offset INT,
    text TEXT NOT NULL,
    token_count INT CHECK (token_count IS NULL OR token_count >= 0),
    metadata_json JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    UNIQUE(document_id, chunk_index)
);

CREATE INDEX IF NOT EXISTS idx_chunks_document_id
    ON library.chunks(document_id);

-- pgvector: embeddings table (ENABLED)
CREATE TABLE IF NOT EXISTS library.chunk_embeddings (
    chunk_id UUID PRIMARY KEY REFERENCES library.chunks(id) ON DELETE CASCADE,
    embedding VECTOR(:embedding_dim) NOT NULL,
    embedding_model TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Vector index:
-- Prefer HNSW if available (good recall even on small data).
-- If HNSW is not available, skip IVFFlat on empty/small tables to avoid low-recall index warnings.
DO $$
BEGIN
  -- Create vector index in a safe way:
  -- - Prefer HNSW when available (good even with small data).
  -- - Only create IVFFlat after the table has enough rows to avoid low-recall training.
  IF to_regclass('library.chunk_embeddings') IS NULL THEN
    RETURN;
  END IF;

  IF EXISTS (SELECT 1 FROM pg_am WHERE amname = 'hnsw') THEN
    EXECUTE 'CREATE INDEX IF NOT EXISTS idx_chunks_embedding_hnsw ' ||
            'ON library.chunk_embeddings USING hnsw (embedding vector_cosine_ops)';
  ELSE
    IF COALESCE(
         (SELECT reltuples::bigint
          FROM pg_class
          WHERE oid = to_regclass('library.chunk_embeddings')),
         0
       ) >= 10000 THEN
      EXECUTE 'CREATE INDEX IF NOT EXISTS idx_chunks_embedding_ivfflat ' ||
              'ON library.chunk_embeddings USING ivfflat (embedding vector_cosine_ops) WITH (lists = 100)';
    END IF;
  END IF;
END $$;

-- Быстрые ответы: готовый ответ на частый вопрос, минуя RAG. Вариант — формулировка вопроса
-- (основной вопрос и каждый вариант хранятся отдельными строками), по ней идёт векторный поиск.
-- embedding заполняет ingest-worker; пока он NULL, вариант не участвует в поиске.
-- Та же схема для существующих баз — migrations/011_notebook_pipeline.sql; держать в синхроне.
CREATE TABLE IF NOT EXISTS library.quick_answers (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    question TEXT NOT NULL UNIQUE,
    answer TEXT NOT NULL,
    source TEXT,
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS library.quick_answer_variants (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    quick_answer_id UUID NOT NULL REFERENCES library.quick_answers(id) ON DELETE CASCADE,
    text TEXT NOT NULL,
    embedding VECTOR(:embedding_dim),
    embedding_model TEXT,
    UNIQUE(quick_answer_id, text)
);

-- Полезные ссылки (описание → url), подмешиваются в ответ по близости описания к вопросу.
CREATE TABLE IF NOT EXISTS library.links (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    description TEXT NOT NULL,
    url TEXT NOT NULL UNIQUE,
    embedding VECTOR(:embedding_dim),
    embedding_model TEXT,
    is_active BOOLEAN NOT NULL DEFAULT TRUE
);

-- Уведомление воркеру: строка без вектора ждёт эмбеддинга. Канал тот же, что у документов
-- (INGEST_NOTIFY_CHANNEL у ingest-worker); в payload — таблица и id строки.
CREATE OR REPLACE FUNCTION library.embedding_pending_notify()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_notify('ingest_jobs', TG_TABLE_NAME || ':' || NEW.id::text);
    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_quick_answer_variants_ingest_notify ON library.quick_answer_variants;
CREATE TRIGGER trg_quick_answer_variants_ingest_notify
    AFTER INSERT OR UPDATE ON library.quick_answer_variants
    FOR EACH ROW WHEN (NEW.embedding IS NULL)
    EXECUTE FUNCTION library.embedding_pending_notify();

DROP TRIGGER IF EXISTS trg_links_ingest_notify ON library.links;
CREATE TRIGGER trg_links_ingest_notify
    AFTER INSERT OR UPDATE ON library.links
    FOR EACH ROW WHEN (NEW.embedding IS NULL)
    EXECUTE FUNCTION library.embedding_pending_notify();
CREATE TABLE IF NOT EXISTS library.document_files (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    document_id UUID NOT NULL REFERENCES library.documents(id) ON DELETE CASCADE,
    storage_backend TEXT NOT NULL DEFAULT 'local',
    bucket TEXT,
    storage_key TEXT,
    storage_path TEXT NOT NULL,
    file_name TEXT,
    mime_type TEXT,
    size_bytes BIGINT CHECK (size_bytes IS NULL OR size_bytes >= 0),
    sha256_hash TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_document_files_document_id
    ON library.document_files(document_id);

CREATE TABLE IF NOT EXISTS library.document_relations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    from_document_id UUID NOT NULL REFERENCES library.documents(id) ON DELETE CASCADE,
    to_document_id UUID NOT NULL REFERENCES library.documents(id) ON DELETE CASCADE,
    relation_type TEXT NOT NULL,
    label TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    UNIQUE(from_document_id, to_document_id, relation_type)
);

CREATE INDEX IF NOT EXISTS idx_doc_relations_from
    ON library.document_relations(from_document_id);

CREATE INDEX IF NOT EXISTS idx_doc_relations_to
    ON library.document_relations(to_document_id);

CREATE TABLE IF NOT EXISTS library.contacts (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL,
    role TEXT,
    email TEXT,
    phone TEXT,
    website_url TEXT,
    office_text TEXT,
    building_id UUID REFERENCES core.buildings(id) ON DELETE SET NULL,
    floor TEXT,
    room TEXT,
    hours_json JSONB NOT NULL DEFAULT '{}'::jsonb,
    description TEXT,
    notes TEXT,
    scope_json JSONB NOT NULL DEFAULT '{}'::jsonb,
    is_active BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_contacts_building_id
    ON library.contacts(building_id);

CREATE TABLE IF NOT EXISTS library.places (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL,
    place_type TEXT,
    building_id UUID REFERENCES core.buildings(id) ON DELETE SET NULL,
    address_text TEXT,
    floor TEXT,
    room TEXT,
    latitude DOUBLE PRECISION,
    longitude DOUBLE PRECISION,
    description TEXT,
    how_to_find TEXT,
    hours_json JSONB NOT NULL DEFAULT '{}'::jsonb,
    contacts_json JSONB NOT NULL DEFAULT '{}'::jsonb,
    map_url TEXT,
    scope_json JSONB NOT NULL DEFAULT '{}'::jsonb,
    is_active BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_places_building_id
    ON library.places(building_id);

CREATE INDEX IF NOT EXISTS idx_places_type
    ON library.places(place_type);

-- =============================================================
-- GRAPH (entity/relation knowledge graph for graph-rag-svc)
-- - Populated offline by graph-rag-svc's graph-builder CLI from library.chunks
-- - Read/queried online by graph-rag-svc's retrieval pipeline
-- =============================================================

CREATE TABLE IF NOT EXISTS graph.extraction_runs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    run_type TEXT NOT NULL,                  -- 'full_rebuild' | 'incremental' | 'bootstrap_jsonl'
    extraction_model TEXT,
    ontology_version TEXT NOT NULL,
    document_ids UUID[],                     -- NULL = all documents
    status TEXT NOT NULL DEFAULT 'running',  -- 'running' | 'completed' | 'failed'
    stats_json JSONB NOT NULL DEFAULT '{}'::jsonb,
    started_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    finished_at TIMESTAMPTZ
);

CREATE TABLE IF NOT EXISTS graph.entities (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    entity_type TEXT NOT NULL,             -- fixed ontology: Студент, Преподаватель, Учебный офис, Приказ, ...
    canonical_name TEXT NOT NULL,
    name_embedding VECTOR(:graph_embedding_dim), -- bge-m3 (1024), отдельно от library.chunk_embeddings; NULL until backfilled
    embedding_model TEXT,
    attributes_json JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    UNIQUE(entity_type, canonical_name)
);

CREATE TABLE IF NOT EXISTS graph.entity_aliases (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    entity_id UUID NOT NULL REFERENCES graph.entities(id) ON DELETE CASCADE,
    alias TEXT NOT NULL,
    alias_normalized TEXT NOT NULL,        -- lowercased/trimmed, indexed for fast exact lookup
    source TEXT NOT NULL DEFAULT 'extraction',  -- 'extraction' | 'manual' | 'llm_merge'
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    UNIQUE(entity_id, alias_normalized)
);

CREATE INDEX IF NOT EXISTS idx_entity_aliases_normalized
    ON graph.entity_aliases(alias_normalized);

CREATE TABLE IF NOT EXISTS graph.relations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    subject_entity_id UUID NOT NULL REFERENCES graph.entities(id) ON DELETE CASCADE,
    object_entity_id UUID NOT NULL REFERENCES graph.entities(id) ON DELETE CASCADE,
    relation TEXT NOT NULL,                -- infinitive verb, per ontology convention
    confidence REAL,
    extraction_run_id UUID REFERENCES graph.extraction_runs(id) ON DELETE SET NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    UNIQUE(subject_entity_id, object_entity_id, relation)
);

CREATE INDEX IF NOT EXISTS idx_relations_subject
    ON graph.relations(subject_entity_id);

CREATE INDEX IF NOT EXISTS idx_relations_object
    ON graph.relations(object_entity_id);

CREATE TABLE IF NOT EXISTS graph.entity_source_chunks (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    entity_id UUID REFERENCES graph.entities(id) ON DELETE CASCADE,
    relation_id UUID REFERENCES graph.relations(id) ON DELETE CASCADE,
    chunk_id UUID NOT NULL REFERENCES library.chunks(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    CHECK (entity_id IS NOT NULL OR relation_id IS NOT NULL)
);

CREATE INDEX IF NOT EXISTS idx_entity_source_chunks_chunk
    ON graph.entity_source_chunks(chunk_id);

-- =========================================================
-- Схема rag: нейтральная аналитика ретривала, общая для обоих проектов.
-- У соседнего проекта нет схемы chat, поэтому аналог chat.rag_runs нужен вне её.
-- Пишут оба экземпляра graph-rag-svc; колонка consumer разделяет трафик команд.
-- =========================================================
CREATE SCHEMA IF NOT EXISTS rag;

CREATE TABLE IF NOT EXISTS rag.retrieval_runs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    request_id TEXT NOT NULL,
    consumer TEXT,
    session_id TEXT,
    user_id TEXT,
    question TEXT NOT NULL,
    route_used TEXT,
    query_embedding_model TEXT,
    retrieved_chunk_ids UUID[],
    retrieved_doc_ids UUID[],
    scores_json JSONB,
    retrieval_ms DOUBLE PRECISION,
    prompt_tokens INTEGER,
    completion_tokens INTEGER,
    total_tokens INTEGER,
    status TEXT NOT NULL DEFAULT 'completed',
    error TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_retrieval_runs_created_at
    ON rag.retrieval_runs(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_retrieval_runs_consumer
    ON rag.retrieval_runs(consumer);

-- Стоп-лист ручного курирования: построение графа идёт через upsert, поэтому просто
-- удалённая сущность была бы заново создана следующей пересборкой. Проверяется в
-- app/graph/resolution.py::resolve_entity.
CREATE TABLE IF NOT EXISTS graph.curation_blocklist (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name_normalized TEXT NOT NULL UNIQUE,
    reason TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- pgvector index on entity name embeddings (same safe-creation pattern as library.chunk_embeddings)
DO $$
BEGIN
  IF to_regclass('graph.entities') IS NULL THEN
    RETURN;
  END IF;

  IF EXISTS (SELECT 1 FROM pg_am WHERE amname = 'hnsw') THEN
    EXECUTE 'CREATE INDEX IF NOT EXISTS idx_graph_entities_embedding_hnsw ' ||
            'ON graph.entities USING hnsw (name_embedding vector_cosine_ops)';
  ELSE
    IF COALESCE(
         (SELECT reltuples::bigint
          FROM pg_class
          WHERE oid = to_regclass('graph.entities')),
         0
       ) >= 10000 THEN
      EXECUTE 'CREATE INDEX IF NOT EXISTS idx_graph_entities_embedding_ivfflat ' ||
              'ON graph.entities USING ivfflat (name_embedding vector_cosine_ops) WITH (lists = 100)';
    END IF;
  END IF;
END $$;

-- =============================================================
-- Notes for IVFFlat
-- After inserting/updating a lot of rows in library.chunk_embeddings:
--   ANALYZE library.chunk_embeddings;
-- And for better recall (per session):
--   SET ivfflat.probes = 10;  -- tune 1..100
-- =============================================================

-- ============================================================
-- 1.9) СИД: администратор по умолчанию
--    Хеш пароля считается тем же bcrypt, что использует auth-svc (passlib/bcrypt
--    читает формат $2a$, который выдаёт pgcrypto), поэтому обычный логин через
--    POST /auth/login с этим паролем работает без дополнительных шагов.
--    Профиль создаётся сразу: GET /users/me отвечает 404, если строки профиля нет,
--    а фронтенд без него не покажет кнопку входа в админку.
-- ============================================================

INSERT INTO auth.users (email, password_hash, role, is_email_verified, is_active)
VALUES (
    :'seed_admin_email',
    crypt(:'seed_admin_password', gen_salt('bf', 12)),
    'admin',
    true,
    true
)
ON CONFLICT (email) DO NOTHING;

INSERT INTO auth.user_profiles (user_id, first_name, last_name)
SELECT id, 'Admin', 'Pochemuchnik'
FROM auth.users
WHERE email = :'seed_admin_email'
ON CONFLICT (user_id) DO NOTHING;

-- ============================================================
-- 2) СЛУЖЕБНЫЕ ОБЪЕКТЫ db-svc
--    Те же определения — в migrations/008_roles_and_audit.sql для уже поднятых баз;
--    держать в синхроне.
-- ============================================================

-- Журнал задач импорта. Раньше db-svc создавал его сам при старте под ролью-владельцем
-- базы; теперь у сервиса нет права на DDL, и таблица создаётся здесь.
CREATE TABLE IF NOT EXISTS public.dbsvc_jobs (
    id UUID PRIMARY KEY,
    job_type TEXT NOT NULL,
    status TEXT NOT NULL,
    stage TEXT,
    message TEXT,
    progress_current INTEGER NOT NULL DEFAULT 0,
    progress_total INTEGER NOT NULL DEFAULT 0,
    cancel_requested BOOLEAN NOT NULL DEFAULT FALSE,
    payload JSONB NOT NULL DEFAULT '{}'::jsonb,
    result JSONB,
    error TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    finished_at TIMESTAMPTZ,
    cancelled_at TIMESTAMPTZ
);

-- Журнал действий администратора в db-svc: кто, когда и что изменил. Только добавление:
-- у роли db-svc на таблицу есть лишь INSERT и SELECT, а триггер ниже запрещает UPDATE,
-- DELETE и TRUNCATE даже владельцу, пока он не отключит триггер осознанно.
-- actor_user_id без внешнего ключа: след должен пережить удаление пользователя.
CREATE SCHEMA IF NOT EXISTS audit;

CREATE TABLE IF NOT EXISTS audit.db_actions (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    occurred_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    actor_type TEXT NOT NULL CHECK (actor_type IN ('user', 'token', 'anonymous')),
    actor_user_id UUID,
    actor_role TEXT,
    client_ip TEXT,
    action TEXT NOT NULL,
    success BOOLEAN NOT NULL DEFAULT TRUE,
    target_schema TEXT,
    target_table TEXT,
    target_pk TEXT,
    object_key TEXT,
    details JSONB NOT NULL DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_db_actions_occurred_at ON audit.db_actions(occurred_at DESC);
CREATE INDEX IF NOT EXISTS idx_db_actions_actor ON audit.db_actions(actor_user_id);
CREATE INDEX IF NOT EXISTS idx_db_actions_target ON audit.db_actions(target_schema, target_table);

CREATE OR REPLACE FUNCTION audit.forbid_change()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'audit.db_actions допускает только добавление записей';
END;
$$;

DROP TRIGGER IF EXISTS trg_db_actions_immutable ON audit.db_actions;
CREATE TRIGGER trg_db_actions_immutable
    BEFORE UPDATE OR DELETE ON audit.db_actions
    FOR EACH ROW EXECUTE FUNCTION audit.forbid_change();

DROP TRIGGER IF EXISTS trg_db_actions_no_truncate ON audit.db_actions;
CREATE TRIGGER trg_db_actions_no_truncate
    BEFORE TRUNCATE ON audit.db_actions
    FOR EACH STATEMENT EXECUTE FUNCTION audit.forbid_change();

-- ============================================================
-- Тексты писем (HTML), которые редактируются в админке (db-svc, вкладка «Письма»)
-- и читаются auth-svc при отправке. Нет строки — auth-svc отправляет встроенный текст.
-- ============================================================

CREATE TABLE IF NOT EXISTS core.email_templates (
    event_type TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    subject_template TEXT NOT NULL,
    body_html TEXT NOT NULL,
    placeholders JSONB NOT NULL DEFAULT '{}'::jsonb,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO core.email_templates (event_type, title, subject_template, body_html, placeholders)
VALUES
    (
        'email_verification',
        'Подтверждение электронной почты',
        'Подтверждение электронной почты',
        '<h2>Подтверждение электронной почты</h2><p>Для подтверждения адреса электронной почты нажмите на кнопку ниже.</p><p><a href="{verification_url}" style="display:inline-block;padding:12px 20px;background:#2563eb;color:#ffffff;text-decoration:none;border-radius:6px;">Подтвердить почту</a></p><p>Если вы не регистрировались в системе, просто проигнорируйте это письмо.</p>',
        '{"verification_url": "Ссылка для подтверждения почты. Действует ограниченное время"}'
    ),
    (
        'password_reset',
        'Сброс пароля',
        'Сброс пароля',
        '<h2>Сброс пароля</h2><p>Для создания нового пароля нажмите на кнопку ниже.</p><p><a href="{reset_url}" style="display:inline-block;padding:12px 20px;background:#2563eb;color:#ffffff;text-decoration:none;border-radius:6px;">Сбросить пароль</a></p><p>Если вы не запрашивали сброс пароля, просто проигнорируйте это письмо.</p>',
        '{"reset_url": "Ссылка для установки нового пароля. Действует ограниченное время"}'
    )
ON CONFLICT (event_type) DO NOTHING;

-- -------------------------
-- Планировщик (календарь) и калькулятор оценок: данные пользователей library-svc
-- -------------------------

-- Теги пользователя. Название уникально у пользователя без учёта регистра.
CREATE TABLE IF NOT EXISTS library.planner_tags (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id     UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    name        TEXT NOT NULL CHECK (char_length(btrim(name)) BETWEEN 1 AND 30),
    color       TEXT NOT NULL CHECK (color ~ '^#[0-9A-Fa-f]{6}$'),
    position    INTEGER NOT NULL DEFAULT 0,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS planner_tags_user_name
    ON library.planner_tags (user_id, lower(name));

-- Записи. Даты без времени и часового пояса: запись «на 4 ноября» не должна уезжать на 3-е.
CREATE TABLE IF NOT EXISTS library.planner_notes (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id     UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    title       TEXT NOT NULL CHECK (char_length(btrim(title)) BETWEEN 1 AND 80),
    start_date  DATE NOT NULL,
    end_date    DATE NOT NULL,
    description TEXT NOT NULL DEFAULT '' CHECK (char_length(description) <= 500),
    color       TEXT NULL CHECK (color IS NULL OR color ~ '^#[0-9A-Fa-f]{6}$'),
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    CHECK (end_date >= start_date)
);
CREATE INDEX IF NOT EXISTS planner_notes_user_period
    ON library.planner_notes (user_id, start_date, end_date);

-- Теги записи по порядку: position 0 — главный тег, его цвет у записи.
-- Принадлежность тега и записи одному пользователю проверяет приложение.
CREATE TABLE IF NOT EXISTS library.planner_note_tags (
    note_id   UUID NOT NULL REFERENCES library.planner_notes(id) ON DELETE CASCADE,
    tag_id    UUID NOT NULL REFERENCES library.planner_tags(id) ON DELETE CASCADE,
    position  SMALLINT NOT NULL,
    PRIMARY KEY (note_id, tag_id),
    UNIQUE (note_id, position)
);

-- Шаблоны предметов из ПУД (наполняет парсер, правка через админку). Пока пустая.
CREATE TABLE IF NOT EXISTS library.grade_subject_templates (
    id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    subject        TEXT NOT NULL,
    course         SMALLINT NOT NULL CHECK (course BETWEEN 1 AND 6),
    program_id     UUID NULL REFERENCES core.programs(id),
    academic_year  TEXT NOT NULL CHECK (academic_year ~ '^\d{4}/\d{4}$'),
    source_url     TEXT NULL,
    rounding       TEXT NOT NULL DEFAULT 'half_up' CHECK (rounding IN ('half_up', 'floor')),
    components     JSONB NOT NULL,
    is_active      BOOLEAN NOT NULL DEFAULT TRUE,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS grade_subject_templates_unique
    ON library.grade_subject_templates
    (subject, course, coalesce(program_id, '00000000-0000-0000-0000-000000000000'), academic_year);

-- Исходные и нормализованные формулы отдельных аттестаций из ПУД.
CREATE TABLE IF NOT EXISTS library.grade_pud_formulas (
    source_key     TEXT NOT NULL CHECK (source_key ~ '^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,159}$'),
    academic_year  TEXT NOT NULL CHECK (academic_year ~ '^[0-9]{4}/[0-9]{4}$'),
    assessment_key TEXT NOT NULL CHECK (assessment_key ~ '^[a-z][a-z0-9_]{0,63}$'),
    subject        TEXT NOT NULL CHECK (char_length(btrim(subject)) BETWEEN 1 AND 240),
    teacher        TEXT NULL,
    source_url     TEXT NOT NULL CHECK (source_url ~ '^https?://'),
    source_text    TEXT NOT NULL CHECK (char_length(btrim(source_text)) BETWEEN 1 AND 20000),
    template_id    UUID NULL REFERENCES library.grade_subject_templates(id) ON DELETE SET NULL,
    status         TEXT NOT NULL CHECK (status IN ('normalized', 'needs_review')),
    issues         JSONB NOT NULL,
    formula        JSONB NOT NULL,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (source_key, academic_year, assessment_key),
    CHECK (formula @> '{"version": 1}'::jsonb AND jsonb_typeof(formula) = 'object'),
    CHECK (CASE
        WHEN jsonb_typeof(issues) <> 'array' THEN FALSE
        WHEN status = 'normalized' THEN issues = '[]'::jsonb
            AND jsonb_typeof(formula->'expression') IS NOT DISTINCT FROM 'object'
        ELSE jsonb_array_length(issues) > 0
    END)
);

CREATE INDEX IF NOT EXISTS grade_pud_formulas_template_id
    ON library.grade_pud_formulas (template_id) WHERE template_id IS NOT NULL;

-- Свои шаблоны пользователя.
CREATE TABLE IF NOT EXISTS library.grade_user_templates (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id     UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    name        TEXT NOT NULL CHECK (char_length(btrim(name)) BETWEEN 1 AND 60),
    components  JSONB NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS grade_user_templates_name
    ON library.grade_user_templates (user_id, lower(name));

-- Введённые оценки: строка на пользователя и шаблон (шаблон предмета или свой, поэтому без FK).
-- scores: { "activity": 8, "labs": [9, 7.5, null], "exam": null }
CREATE TABLE IF NOT EXISTS library.grade_user_scores (
    user_id      UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    template_id  UUID NOT NULL,
    scores       JSONB NOT NULL DEFAULT '{}',
    target       SMALLINT NULL CHECK (target BETWEEN 1 AND 10),
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, template_id)
);

-- ============================================================
-- 3) ПРАВА
--    Выдаются суперпользователем после того, как все объекты созданы.
-- ============================================================

RESET ROLE;

\i /docker-entrypoint-initdb.d/roles/grants.sql
