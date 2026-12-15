/*
===============================================================================
 Script:        01_backup_and_restore_progress.sql
 Descripció:    Auditoria de còpies de seguretat i progrés en temps real:
                  1. Últim backup FULL, DIFF i LOG per base de dades, alertant
                     de BDs en model FULL sense backup de LOG en les últimes
                     @LogBackupMaxHours hores (per defecte 24h).
                  2. Progrés en temps real (percent_complete i ETA) d'operacions
                     actives de BACKUP, RESTORE, DBCC CHECKDB i DbccFilesCompact.
 Compatibilitat: SQL Server 2016 a 2022
 Permisos:      VIEW SERVER STATE i lectura a msdb.dbo.backupset
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @LogBackupMaxHours  INT = 24; -- Alerta per BDs FULL sense log backup en > 24h
DECLARE @FullBackupMaxDays  INT = 7;  -- Alerta per BDs sense backup FULL en > 7 dies

/* ============================================================================
   1. ÚLTIM BACKUP FULL, DIFF I LOG PER BASE DE DADES
   ============================================================================ */
;WITH LastBackups AS (
    SELECT
        database_name,
        MAX(CASE WHEN type = 'D' THEN backup_finish_date END) AS last_full_backup,
        MAX(CASE WHEN type = 'I' THEN backup_finish_date END) AS last_diff_backup,
        MAX(CASE WHEN type = 'L' THEN backup_finish_date END) AS last_log_backup
    FROM msdb.dbo.backupset
    WHERE is_copy_only = 0
    GROUP BY database_name
)
SELECT
    d.name                                                         AS database_name,
    d.state_desc                                                   AS database_state,
    d.recovery_model_desc                                          AS recovery_model,
    lb.last_full_backup,
    DATEDIFF(HOUR, lb.last_full_backup, GETDATE())                 AS hours_since_full,
    lb.last_diff_backup,
    lb.last_log_backup,
    DATEDIFF(HOUR, lb.last_log_backup, GETDATE())                  AS hours_since_log,
    CASE
        WHEN d.name = N'tempdb' THEN N'NOT_APPLICABLE'
        WHEN lb.last_full_backup IS NULL
            THEN N'CRITICAL_NO_FULL_BACKUP'
        WHEN DATEDIFF(DAY, lb.last_full_backup, GETDATE()) > @FullBackupMaxDays
            THEN N'WARNING_FULL_BACKUP_OLD'
        WHEN d.recovery_model_desc = N'FULL'
         AND (
                lb.last_log_backup IS NULL
                OR DATEDIFF(HOUR, lb.last_log_backup, GETDATE()) > @LogBackupMaxHours
             )
            THEN N'CRITICAL_NO_RECENT_LOG_BACKUP_24H'
        ELSE N'OK'
    END                                                            AS backup_compliance_status
FROM sys.databases AS d
LEFT JOIN LastBackups AS lb
    ON d.name = lb.database_name
WHERE d.name <> N'tempdb'
  AND d.source_database_id IS NULL -- Exclou snapshots de BD
ORDER BY
    CASE
        WHEN lb.last_full_backup IS NULL THEN 1
        WHEN d.recovery_model_desc = N'FULL'
         AND (lb.last_log_backup IS NULL OR DATEDIFF(HOUR, lb.last_log_backup, GETDATE()) > @LogBackupMaxHours) THEN 2
        ELSE 3
    END,
    d.name;

/* ============================================================================
   2. PROGRÉS EN TEMPS REAL DE BACKUP, RESTORE, DBCC CHECKDB I SHRINK
   ============================================================================ */
SELECT
    r.session_id,
    DB_NAME(r.database_id)                                         AS database_name,
    r.command,
    r.status,
    r.start_time,
    CAST(r.percent_complete AS DECIMAL(5, 2))                      AS percent_complete,
    CAST(r.total_elapsed_time / 1000.0 / 60.0 AS DECIMAL(18, 2))   AS elapsed_minutes,
    CAST(r.estimated_completion_time / 1000.0 / 60.0 AS DECIMAL(18, 2)) AS est_remaining_minutes,
    CASE
        WHEN r.estimated_completion_time > 0
            THEN DATEADD(MILLISECOND, r.estimated_completion_time, GETDATE())
        ELSE NULL
    END                                                            AS estimated_completion_eta,
    r.wait_type,
    r.wait_time                                                    AS wait_time_ms,
    s.login_name,
    LEFT(st.text, 1000)                                            AS sql_text
FROM sys.dm_exec_requests AS r
INNER JOIN sys.dm_exec_sessions AS s
    ON r.session_id = s.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS st
WHERE r.command LIKE N'BACKUP%'
   OR r.command LIKE N'RESTORE%'
   OR r.command LIKE N'DBCC%'
   OR r.command = N'DbccFilesCompact'
ORDER BY r.start_time ASC;
