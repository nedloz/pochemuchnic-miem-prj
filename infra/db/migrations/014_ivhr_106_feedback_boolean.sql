-- IVHR-106: переход на бинарную оценку.
-- Старые непустые данные требуют отдельного решения о преобразовании шкалы 1–5.
BEGIN;
SET LOCAL ROLE app_owner;
LOCK TABLE chat.feedback IN ACCESS EXCLUSIVE MODE;

DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'chat' AND table_name = 'feedback'
          AND column_name = 'helpful' AND data_type = 'boolean'
    ) THEN
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM chat.feedback) THEN
        RAISE EXCEPTION 'Feedback table is not empty; preserve and explicitly map legacy ratings before migration';
    END IF;
    ALTER TABLE chat.feedback DROP CONSTRAINT IF EXISTS feedback_helpful_check;
    ALTER TABLE chat.feedback ALTER COLUMN helpful TYPE BOOLEAN USING (helpful = 5);
END
$$;
COMMIT;
