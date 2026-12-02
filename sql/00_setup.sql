-- =====================================================================
-- 00_setup.sql
-- Creates the four schemas (one per pipeline layer) and the run/quality
-- log objects used by every later step. Safe to run repeatedly.
--
--   raw      source records exactly as delivered (text / JSONB, no cleaning)
--   staging  typed, validated, one table per source (cleaning happens here)
--   mart     integrated, analysis-ready tables and views (serving layer)
--   ops      pipeline runs and the data-quality log
-- =====================================================================

CREATE SCHEMA IF NOT EXISTS raw;
CREATE SCHEMA IF NOT EXISTS staging;
CREATE SCHEMA IF NOT EXISTS mart;
CREATE SCHEMA IF NOT EXISTS ops;

CREATE TABLE IF NOT EXISTS ops.pipeline_run (
    run_id       bigserial PRIMARY KEY,
    started_at   timestamptz NOT NULL DEFAULT now(),
    finished_at  timestamptz,
    status       text        NOT NULL DEFAULT 'running',
    note         text
);

-- One row per quality check per run. Severity rules:
--   critical    : the data cannot be trusted; the pipeline stops (see ops.assert_no_critical)
--   recoverable : the problem is handled by a documented rule (NULL, flag, exclude) and the run continues
--   info        : a fact worth recording that needs no fix
CREATE TABLE IF NOT EXISTS ops.quality_log (
    run_id         bigint      NOT NULL REFERENCES ops.pipeline_run (run_id),
    source         text        NOT NULL,
    layer          text        NOT NULL,
    check_name     text        NOT NULL,
    severity       text        NOT NULL CHECK (severity IN ('critical', 'recoverable', 'info')),
    affected_rows  bigint      NOT NULL,
    handling       text        NOT NULL,
    logged_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (run_id, source, check_name)
);

CREATE OR REPLACE FUNCTION ops.current_run() RETURNS bigint
LANGUAGE sql STABLE AS $$
    SELECT max(run_id) FROM ops.pipeline_run
$$;

CREATE OR REPLACE FUNCTION ops.log_check(
    p_source text, p_layer text, p_check text, p_severity text,
    p_affected bigint, p_handling text
) RETURNS void
LANGUAGE sql AS $$
    INSERT INTO ops.quality_log (run_id, source, layer, check_name, severity, affected_rows, handling)
    VALUES (ops.current_run(), p_source, p_layer, p_check, p_severity, COALESCE(p_affected, 0), p_handling)
    ON CONFLICT (run_id, source, check_name) DO UPDATE
        SET layer = EXCLUDED.layer, severity = EXCLUDED.severity,
            affected_rows = EXCLUDED.affected_rows, handling = EXCLUDED.handling,
            logged_at = now();
$$;

-- Stops the pipeline with a clear message if any critical check of this
-- source failed in the current run. Called after each cleaning step.
CREATE OR REPLACE FUNCTION ops.assert_no_critical(p_source text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    failures text;
BEGIN
    SELECT string_agg(check_name || ' = ' || affected_rows, ', ' ORDER BY check_name)
      INTO failures
      FROM ops.quality_log
     WHERE run_id = ops.current_run()
       AND source = p_source
       AND severity = 'critical'
       AND affected_rows > 0;
    IF failures IS NOT NULL THEN
        RAISE EXCEPTION 'Critical data-quality check failed for %: %', p_source, failures
            USING HINT = 'Inspect ops.v_quality_latest; downstream steps were not run.';
    END IF;
END;
$$;

CREATE OR REPLACE VIEW ops.v_quality_latest AS
SELECT source, layer, check_name, severity, affected_rows, handling, logged_at
  FROM ops.quality_log
 WHERE run_id = ops.current_run()
 ORDER BY CASE source WHEN 'zillow' THEN 1 WHEN 'acs' THEN 2 WHEN 'bls' THEN 3 ELSE 4 END,
          CASE severity WHEN 'critical' THEN 1 WHEN 'recoverable' THEN 2 ELSE 3 END,
          check_name;
