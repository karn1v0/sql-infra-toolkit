/*
===============================================================================
 Script:        check_ag_sync_health.sql
 Descripció:    Monitoratge d'estat dels Always On Availability Groups:
                  - Rol de rèplica (PRIMARY / SECONDARY) i estat de sincronització.
                  - Cua d'enviament (log_send_queue_size) i taxa d'enviament.
                  - Cua de redo (redo_queue_size) i taxa de redo.
                  - Estimació en segons del retard real (RPO i RTO).
 Compatibilitat: SQL Server 2016 a 2022
 Permisos:      VIEW SERVER STATE
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @AgName SYSNAME = NULL; -- NULL = tots els Availability Groups

;WITH PrimaryCommit AS (
    SELECT
        drs.group_id,
        drs.database_id,
        drs.last_commit_time AS primary_last_commit_time
    FROM sys.dm_hadr_database_replica_states AS drs
    INNER JOIN sys.dm_hadr_availability_replica_states AS ars
        ON drs.replica_id = ars.replica_id
       AND drs.group_id   = ars.group_id
    WHERE ars.role_desc = N'PRIMARY'
)
SELECT
    ag.name                                                      AS ag_name,
    ar.replica_server_name,
    ars.role_desc                                                AS replica_role,
    ar.availability_mode_desc                                    AS availability_mode,
    ar.failover_mode_desc                                        AS failover_mode,
    ars.connected_state_desc                                     AS connected_state,
    DB_NAME(drs.database_id)                                     AS database_name,
    drs.synchronization_state_desc                               AS sync_state,
    drs.synchronization_health_desc                              AS sync_health,
    drs.is_suspended,
    drs.suspend_reason_desc,
    ISNULL(drs.log_send_queue_size, 0)                           AS log_send_queue_kb,
    CAST(ISNULL(drs.log_send_queue_size, 0) / 1024.0 AS DECIMAL(18, 2)) AS log_send_queue_mb,
    ISNULL(drs.log_send_rate, 0)                                 AS log_send_rate_kb_sec,
    ISNULL(drs.redo_queue_size, 0)                               AS redo_queue_kb,
    CAST(ISNULL(drs.redo_queue_size, 0) / 1024.0 AS DECIMAL(18, 2))     AS redo_queue_mb,
    ISNULL(drs.redo_rate, 0)                                     AS redo_rate_kb_sec,
    -- Estimació RPO (segons de dades pendents d'enviar o diferència de last_commit_time)
    CASE
        WHEN ars.role_desc = N'PRIMARY' THEN 0
        WHEN pc.primary_last_commit_time IS NOT NULL AND drs.last_commit_time IS NOT NULL
            THEN CASE
                     WHEN DATEDIFF(SECOND, drs.last_commit_time, pc.primary_last_commit_time) < 0 THEN 0
                     ELSE DATEDIFF(SECOND, drs.last_commit_time, pc.primary_last_commit_time)
                 END
        WHEN ISNULL(drs.log_send_queue_size, 0) = 0 THEN 0
        WHEN ISNULL(drs.log_send_rate, 0) > 0
            THEN CAST(CEILING(drs.log_send_queue_size * 1.0 / drs.log_send_rate) AS INT)
        ELSE NULL
    END                                                          AS estimated_rpo_sec,
    -- Estimació RTO de redo (segons per aplicar la cua de redo pendent)
    CASE
        WHEN ars.role_desc = N'PRIMARY' THEN 0
        WHEN ISNULL(drs.redo_queue_size, 0) = 0 THEN 0
        WHEN ISNULL(drs.redo_rate, 0) > 0
            THEN CAST(CEILING(drs.redo_queue_size * 1.0 / drs.redo_rate) AS INT)
        ELSE NULL
    END                                                          AS estimated_rto_redo_sec,
    drs.last_commit_time,
    drs.last_hardened_time,
    drs.last_redone_time
FROM sys.availability_groups AS ag
INNER JOIN sys.availability_replicas AS ar
    ON ag.group_id = ar.group_id
INNER JOIN sys.dm_hadr_availability_replica_states AS ars
    ON ar.replica_id = ars.replica_id
   AND ar.group_id   = ars.group_id
INNER JOIN sys.dm_hadr_database_replica_states AS drs
    ON ar.replica_id = drs.replica_id
   AND ar.group_id   = drs.group_id
LEFT JOIN PrimaryCommit AS pc
    ON drs.group_id    = pc.group_id
   AND drs.database_id = pc.database_id
WHERE (@AgName IS NULL OR ag.name = @AgName)
ORDER BY
    ag.name,
    CASE ars.role_desc WHEN N'PRIMARY' THEN 1 ELSE 2 END,
    ar.replica_server_name,
    DB_NAME(drs.database_id);
