/*
===============================================================================
 Script:        03_monitor_dag_sync_and_lsn.sql
 Descripció:    Monitoratge específic per a Distributed Availability Groups (DAG):
                  1. Estat dels endpoints de mirroring/AG (port, estat, xifrat).
                  2. Estat de sincronització del DAG (is_distributed = 1), cues
                     log_send_queue_size / redo_queue_size i comparativa exacta
                     de last_hardened_lsn i end_of_log_lsn entre rèpliques per
                     validar pèrdua zero (RPO = 0) abans del tall.
                  3. Progrés de seeding automàtic i físic
                     (sys.dm_hadr_automatic_seeding / physical_seeding_stats).
 Compatibilitat: SQL Server 2016 a 2022
 Permisos:      VIEW SERVER STATE
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @DagName SYSNAME = NULL; -- NULL = tots els Distributed Availability Groups

/* ============================================================================
   1. ESTAT DELS ENDPOINTS DE MIRRORING / ALWAYS ON
   ============================================================================ */
SELECT
    dme.name                                                        AS endpoint_name,
    dme.state_desc                                                  AS endpoint_state,
    dme.role_desc                                                   AS endpoint_role,
    te.port                                                         AS tcp_port,
    te.is_dynamic_port,
    dme.connection_auth_desc                                        AS auth_method,
    dme.is_encryption_enabled,
    dme.encryption_algorithm_desc
FROM sys.database_mirroring_endpoints AS dme
INNER JOIN sys.tcp_endpoints AS te
    ON dme.endpoint_id = te.endpoint_id
ORDER BY dme.name;

/* ============================================================================
   2. SINCRONITZACIÓ DEL DAG, CUES I COMPARATIVA EXACTA D'LSN
   ============================================================================ */
;WITH DagStates AS (
    SELECT
        ag.name                                                     AS dag_name,
        ar.replica_server_name                                      AS underlying_ag_name,
        ar.endpoint_url,
        ar.availability_mode_desc,
        ar.seeding_mode_desc,
        ars.role_desc                                               AS dag_role,
        ars.connected_state_desc,
        ars.synchronization_health_desc                             AS replica_sync_health,
        DB_NAME(drs.database_id)                                    AS database_name,
        drs.is_local,
        drs.synchronization_state_desc                              AS db_sync_state,
        drs.synchronization_health_desc                             AS db_sync_health,
        ISNULL(drs.log_send_queue_size, 0)                          AS log_send_queue_kb,
        ISNULL(drs.log_send_rate, 0)                                AS log_send_rate_kb_sec,
        ISNULL(drs.redo_queue_size, 0)                              AS redo_queue_kb,
        ISNULL(drs.redo_rate, 0)                                    AS redo_rate_kb_sec,
        drs.last_sent_lsn,
        drs.last_received_lsn,
        drs.last_hardened_lsn,
        drs.last_redone_lsn,
        drs.end_of_log_lsn,
        drs.last_commit_time,
        MAX(drs.last_hardened_lsn) OVER (PARTITION BY ag.group_id, drs.database_id) AS max_hardened_lsn,
        MIN(drs.last_hardened_lsn) OVER (PARTITION BY ag.group_id, drs.database_id) AS min_hardened_lsn
    FROM sys.availability_groups AS ag
    INNER JOIN sys.availability_replicas AS ar
        ON ag.group_id = ar.group_id
    INNER JOIN sys.dm_hadr_availability_replica_states AS ars
        ON ar.replica_id = ars.replica_id
       AND ar.group_id   = ars.group_id
    LEFT JOIN sys.dm_hadr_database_replica_states AS drs
        ON ar.replica_id = drs.replica_id
       AND ar.group_id   = drs.group_id
    WHERE ag.is_distributed = 1
      AND (@DagName IS NULL OR ag.name = @DagName)
)
SELECT
    dag_name,
    underlying_ag_name,
    endpoint_url,
    dag_role,
    availability_mode_desc,
    seeding_mode_desc,
    connected_state_desc,
    replica_sync_health,
    database_name,
    is_local,
    db_sync_state,
    db_sync_health,
    log_send_queue_kb,
    log_send_rate_kb_sec,
    redo_queue_kb,
    redo_rate_kb_sec,
    last_hardened_lsn,
    end_of_log_lsn,
    last_received_lsn,
    last_redone_lsn,
    last_commit_time,
    CASE
        WHEN last_hardened_lsn IS NULL THEN N'NO_DB_STATE_ON_THIS_REPLICA'
        WHEN max_hardened_lsn = min_hardened_lsn
         AND ISNULL(log_send_queue_kb, 0) = 0
         AND (end_of_log_lsn IS NULL OR last_hardened_lsn = end_of_log_lsn)
            THEN N'LSN_SYNCED_ZERO_DATA_LOSS_READY'
        ELSE N'LSN_LAG_PENDING_DO_NOT_CUTOVER'
    END                                                             AS cutover_lsn_readiness
FROM DagStates
ORDER BY
    dag_name,
    CASE dag_role WHEN N'PRIMARY' THEN 1 ELSE 2 END,
    database_name;

/* ============================================================================
   3. PROGRÉS DE SEEDING AUTOMÀTIC I FÍSIC (ALWAYS ON / DAG)
   ============================================================================ */
SELECT
    ag.name                                                         AS ag_or_dag_name,
    ag.is_distributed,
    has.start_time,
    has.completion_time,
    has.current_state,
    has.performed_seeding,
    has.failure_state,
    has.failure_state_desc,
    has.number_of_attempts
FROM sys.dm_hadr_automatic_seeding AS has
INNER JOIN sys.availability_groups AS ag
    ON has.ag_id = ag.group_id
WHERE (@DagName IS NULL OR ag.name = @DagName)
ORDER BY has.start_time DESC;

SELECT
    local_database_name,
    role_desc,
    internal_state_desc,
    CAST(transfer_rate_bytes_per_second / 1048576.0 AS DECIMAL(18, 2)) AS transfer_rate_mb_sec,
    CAST(transferred_size_bytes / 1048576.0 AS DECIMAL(18, 2))         AS transferred_mb,
    CAST(database_size_bytes / 1048576.0 AS DECIMAL(18, 2))            AS total_db_mb,
    CAST(
        CASE WHEN ISNULL(database_size_bytes, 0) = 0 THEN 0.0
             ELSE (transferred_size_bytes * 100.0 / database_size_bytes)
        END AS DECIMAL(5, 2)
    )                                                                  AS percent_complete,
    start_time_utc,
    estimate_time_complete_utc,
    failure_message
FROM sys.dm_hadr_physical_seeding_stats
ORDER BY start_time_utc DESC;
