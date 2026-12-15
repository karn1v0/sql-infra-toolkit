/*
===============================================================================
 Script:        01_query_store_regressions.sql
 Descripció:    Detecció de regressions de rendiment a Query Store comparant
                una finestra recent (@RecentHours) contra una línia base
                (@BaselineDays) en durada mitjana, CPU i lectures lògiques.
                Verifica primer si Query Store està actiu a la BD actual.
 Compatibilitat: SQL Server 2016 a 2022
 Permisos:      VIEW DATABASE STATE
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @RecentHours   INT = 24; -- Finestra recent a avaluar (hores)
DECLARE @BaselineDays  INT = 7;  -- Finestra base prèvia a la finestra recent (dies)
DECLARE @MinExecutions INT = 5;  -- Mínim d'execucions per evitar soroll estadístic
DECLARE @TopN          INT = 25; -- Nombre màxim de regressions a mostrar

-- 1. Verificació d'estat de Query Store a la base de dades actual
IF NOT EXISTS (
    SELECT 1
    FROM sys.database_query_store_options
    WHERE actual_state IN (1, 2) -- 1 = READ_ONLY, 2 = READ_WRITE
)
BEGIN
    SELECT
        DB_NAME()           AS database_name,
        actual_state_desc   AS query_store_state,
        readonly_reason,
        N'Query Store no està actiu (OFF) en aquesta base de dades. Executa l''script sobre una BD amb Query Store habilitat.' AS status_message
    FROM sys.database_query_store_options;
    RETURN;
END;

DECLARE @NowUtc        DATETIMEOFFSET = SYSUTCDATETIME();
DECLARE @RecentStart   DATETIMEOFFSET = DATEADD(HOUR, -@RecentHours, @NowUtc);
DECLARE @BaselineStart DATETIMEOFFSET = DATEADD(DAY, -@BaselineDays, @RecentStart);

;WITH BasePlanStats AS (
    SELECT
        p.query_id,
        p.plan_id,
        SUM(rs.count_executions) AS total_executions,
        SUM(rs.avg_duration * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0)       AS avg_duration_us,
        SUM(rs.avg_cpu_time * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0)       AS avg_cpu_us,
        SUM(rs.avg_logical_io_reads * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0) AS avg_logical_reads,
        ROW_NUMBER() OVER (PARTITION BY p.query_id ORDER BY SUM(rs.count_executions) DESC)     AS rn
    FROM sys.query_store_runtime_stats AS rs
    INNER JOIN sys.query_store_runtime_stats_interval AS rsi
        ON rs.runtime_stats_interval_id = rsi.runtime_stats_interval_id
    INNER JOIN sys.query_store_plan AS p
        ON rs.plan_id = p.plan_id
    WHERE rsi.end_time >= @BaselineStart
      AND rsi.start_time < @RecentStart
    GROUP BY p.query_id, p.plan_id
),
BaselineSummary AS (
    SELECT
        query_id,
        plan_id           AS baseline_plan_id,
        total_executions  AS baseline_executions,
        avg_duration_us   AS baseline_avg_duration_us,
        avg_cpu_us        AS baseline_avg_cpu_us,
        avg_logical_reads AS baseline_avg_logical_reads
    FROM BasePlanStats
    WHERE rn = 1
      AND total_executions >= @MinExecutions
),
RecentPlanStats AS (
    SELECT
        p.query_id,
        p.plan_id,
        p.is_forced_plan,
        SUM(rs.count_executions) AS total_executions,
        SUM(rs.avg_duration * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0)       AS avg_duration_us,
        SUM(rs.avg_cpu_time * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0)       AS avg_cpu_us,
        SUM(rs.avg_logical_io_reads * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0) AS avg_logical_reads,
        ROW_NUMBER() OVER (PARTITION BY p.query_id ORDER BY SUM(rs.count_executions) DESC)     AS rn
    FROM sys.query_store_runtime_stats AS rs
    INNER JOIN sys.query_store_runtime_stats_interval AS rsi
        ON rs.runtime_stats_interval_id = rsi.runtime_stats_interval_id
    INNER JOIN sys.query_store_plan AS p
        ON rs.plan_id = p.plan_id
    WHERE rsi.end_time >= @RecentStart
    GROUP BY p.query_id, p.plan_id, p.is_forced_plan
),
RecentSummary AS (
    SELECT
        query_id,
        plan_id           AS recent_plan_id,
        is_forced_plan,
        total_executions  AS recent_executions,
        avg_duration_us   AS recent_avg_duration_us,
        avg_cpu_us        AS recent_avg_cpu_us,
        avg_logical_reads AS recent_avg_logical_reads
    FROM RecentPlanStats
    WHERE rn = 1
      AND total_executions >= @MinExecutions
)
SELECT TOP (@TopN)
    DB_NAME()                                                                  AS database_name,
    r.query_id,
    b.baseline_plan_id,
    r.recent_plan_id,
    CASE WHEN b.baseline_plan_id <> r.recent_plan_id THEN 1 ELSE 0 END         AS plan_changed,
    r.is_forced_plan,
    b.baseline_executions,
    r.recent_executions,
    CAST(b.baseline_avg_duration_us / 1000.0 AS DECIMAL(18, 2))                AS baseline_avg_duration_ms,
    CAST(r.recent_avg_duration_us / 1000.0 AS DECIMAL(18, 2))                  AS recent_avg_duration_ms,
    CAST(
        ((r.recent_avg_duration_us - b.baseline_avg_duration_us) * 100.0)
        / NULLIF(b.baseline_avg_duration_us, 0) AS DECIMAL(18, 2)
    )                                                                          AS duration_regression_pct,
    CAST(b.baseline_avg_cpu_us / 1000.0 AS DECIMAL(18, 2))                     AS baseline_avg_cpu_ms,
    CAST(r.recent_avg_cpu_us / 1000.0 AS DECIMAL(18, 2))                       AS recent_avg_cpu_ms,
    CAST(
        ((r.recent_avg_cpu_us - b.baseline_avg_cpu_us) * 100.0)
        / NULLIF(b.baseline_avg_cpu_us, 0) AS DECIMAL(18, 2)
    )                                                                          AS cpu_regression_pct,
    CAST(b.baseline_avg_logical_reads AS DECIMAL(18, 2))                       AS baseline_avg_logical_reads,
    CAST(r.recent_avg_logical_reads AS DECIMAL(18, 2))                         AS recent_avg_logical_reads,
    CAST(
        ((r.recent_avg_logical_reads - b.baseline_avg_logical_reads) * 100.0)
        / NULLIF(b.baseline_avg_logical_reads, 0) AS DECIMAL(18, 2)
    )                                                                          AS reads_regression_pct,
    OBJECT_NAME(q.object_id)                                                   AS object_name,
    LEFT(qt.query_sql_text, 4000)                                              AS query_sql_text
FROM RecentSummary AS r
INNER JOIN BaselineSummary AS b
    ON r.query_id = b.query_id
INNER JOIN sys.query_store_query AS q
    ON r.query_id = q.query_id
INNER JOIN sys.query_store_query_text AS qt
    ON q.query_text_id = qt.query_text_id
WHERE r.recent_avg_duration_us > b.baseline_avg_duration_us
   OR r.recent_avg_cpu_us > b.baseline_avg_cpu_us
   OR r.recent_avg_logical_reads > b.baseline_avg_logical_reads
ORDER BY
    (r.recent_avg_duration_us - b.baseline_avg_duration_us) * r.recent_executions DESC;
