-- IVHR-40. Формулы ПУД для существующих баз после 013_planner_grades.sql.
\set ON_ERROR_STOP on

BEGIN;
SET LOCAL ROLE app_owner;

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

COMMIT;

\i /docker-entrypoint-initdb.d/roles/grants.sql
