/*
===============================================================================
 Script:        02_agent_jobs_and_dbmail.sql
 Descripció:    Auditoria de SQL Server Agent i Database Mail:
                  1. Errors de jobs de SQL Agent en les últimes @LookbackHours
                     hores (per defecte 48h).
                  2. Jobs en execució actual que superin la seva durada mitjana
                     històrica.
                  3. Resum de la cua de Database Mail dels últims 7 dies
                     (msdb.dbo.sysmail_allitems).
 Compatibilitat: SQL Server 2016 a 2022
 Permisos:      Lectura a msdb (SQLAgentReaderRole / DatabaseMailUserRole)
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @LookbackHours    INT = 48; -- Finestra d'errors de SQL Agent (hores)
DECLARE @MailLookbackDays INT = 7;  -- Finestra de resum de Database Mail (dies)

DECLARE @AgentCutoff DATETIME = DATEADD(HOUR, -@LookbackHours, GETDATE());
DECLARE @MailCutoff  DATETIME = DATEADD(DAY, -@MailLookbackDays, GETDATE());

/* ============================================================================
   1. ERRORS DE JOBS DE SQL SERVER AGENT (ÚLTIMES @LookbackHours HORES)
   ============================================================================ */
SELECT
    j.name                                                         AS job_name,
    jh.step_id,
    jh.step_name,
    msdb.dbo.agent_datetime(jh.run_date, jh.run_time)              AS run_datetime,
    ((jh.run_duration / 10000) * 3600)
        + (((jh.run_duration % 10000) / 100) * 60)
        + (jh.run_duration % 100)                                  AS run_duration_sec,
    CASE jh.run_status
        WHEN 0 THEN N'FAILED'
        WHEN 2 THEN N'RETRY'
        WHEN 3 THEN N'CANCELED'
        ELSE N'OTHER'
    END                                                            AS run_status_desc,
    LEFT(jh.message, 1000)                                         AS error_message
FROM msdb.dbo.sysjobhistory AS jh
INNER JOIN msdb.dbo.sysjobs AS j
    ON jh.job_id = j.job_id
WHERE jh.run_status IN (0, 3) -- 0 = Failed, 3 = Canceled
  AND msdb.dbo.agent_datetime(jh.run_date, jh.run_time) >= @AgentCutoff
ORDER BY run_datetime DESC, j.name, jh.step_id;

/* ============================================================================
   2. JOBS EN EXECUCIÓ ACTUAL QUE SUPEREN LA DURADA MITJANA HISTÒRICA
   ============================================================================ */
;WITH JobHistoricalAvg AS (
    SELECT
        job_id,
        COUNT(*) AS historical_runs,
        AVG(
            CAST(
                ((run_duration / 10000) * 3600)
                + (((run_duration % 10000) / 100) * 60)
                + (run_duration % 100) AS BIGINT
            )
        ) AS avg_duration_sec
    FROM msdb.dbo.sysjobhistory
    WHERE step_id = 0      -- Resum global del job
      AND run_status = 1   -- Només execucions reeixides
    GROUP BY job_id
),
LatestAgentSession AS (
    SELECT MAX(session_id) AS session_id
    FROM msdb.dbo.syssessions
)
SELECT
    j.name                                                         AS job_name,
    ja.start_execution_date,
    DATEDIFF(SECOND, ja.start_execution_date, GETDATE())           AS current_elapsed_sec,
    ISNULL(h.avg_duration_sec, 0)                                  AS historical_avg_sec,
    ISNULL(h.historical_runs, 0)                                   AS historical_runs,
    CASE
        WHEN ISNULL(h.avg_duration_sec, 0) > 0
            THEN CAST(
                (DATEDIFF(SECOND, ja.start_execution_date, GETDATE()) * 100.0)
                / h.avg_duration_sec AS DECIMAL(18, 2)
            )
        ELSE NULL
    END                                                            AS pct_of_historical_avg,
    js.step_name                                                   AS last_executed_step_name,
    CASE
        WHEN ISNULL(h.avg_duration_sec, 0) > 0
         AND DATEDIFF(SECOND, ja.start_execution_date, GETDATE()) > h.avg_duration_sec
            THEN N'LONG_RUNNING_ABOVE_AVG'
        ELSE N'RUNNING_NORMAL'
    END                                                            AS runtime_status
FROM msdb.dbo.sysjobactivity AS ja
INNER JOIN LatestAgentSession AS las
    ON ja.session_id = las.session_id
INNER JOIN msdb.dbo.sysjobs AS j
    ON ja.job_id = j.job_id
LEFT JOIN JobHistoricalAvg AS h
    ON ja.job_id = h.job_id
LEFT JOIN msdb.dbo.sysjobsteps AS js
    ON ja.job_id = js.job_id
   AND ja.last_executed_step_id = js.step_id
WHERE ja.start_execution_date IS NOT NULL
  AND ja.stop_execution_date IS NULL
ORDER BY
    CASE
        WHEN ISNULL(h.avg_duration_sec, 0) > 0
         AND DATEDIFF(SECOND, ja.start_execution_date, GETDATE()) > h.avg_duration_sec THEN 1
        ELSE 2
    END,
    current_elapsed_sec DESC;

/* ============================================================================
   3. RESUM DE LA CUA DE DATABASE MAIL (ÚLTIMS @MailLookbackDays DIES)
   ============================================================================ */
SELECT
    ISNULL(sent_status, N'unknown')                                AS mail_status,
    COUNT(*)                                                       AS item_count,
    MIN(send_request_date)                                         AS oldest_request_date,
    MAX(send_request_date)                                         AS latest_request_date
FROM msdb.dbo.sysmail_allitems
WHERE send_request_date >= @MailCutoff
GROUP BY ISNULL(sent_status, N'unknown')
ORDER BY item_count DESC;
