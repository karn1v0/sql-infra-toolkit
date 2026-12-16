/*
===============================================================================
 Script:        01_instance_health_overview.sql
 Descripció:    Resum executiu de salut de la instància SQL Server:
                  1. Versió, edició, memòria física vs Max Server Memory i PLE.
                  2. Top N Wait Stats filtrant esperes benignes del sistema.
                  3. Latència mitjana de lectura/escriptura per fitxer de BD
                     (sys.dm_io_virtual_file_stats).
 Compatibilitat: SQL Server 2016 a 2022 (i preparat per a SQL Server 2025)
 Permisos:      VIEW SERVER STATE
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @TopWaitCount INT     = 10;
DECLARE @DatabaseName SYSNAME = NULL; -- NULL = totes les bases de dades

/* ============================================================================
   1. RESUM D'INSTÀNCIA, MEMÒRIA I PAGE LIFE EXPECTANCY (PLE)
   ============================================================================ */
;WITH MemoryConfig AS (
    SELECT
        CAST(value AS BIGINT)        AS max_server_memory_configured_mb,
        CAST(value_in_use AS BIGINT) AS max_server_memory_in_use_mb
    FROM sys.configurations
    WHERE name = N'max server memory (MB)'
),
OsMemory AS (
    SELECT
        CAST(total_physical_memory_kb / 1024.0 AS DECIMAL(18, 2))     AS os_total_physical_memory_mb,
        CAST(available_physical_memory_kb / 1024.0 AS DECIMAL(18, 2)) AS os_available_physical_memory_mb,
        system_memory_state_desc
    FROM sys.dm_os_sys_memory
),
SqlMemory AS (
    SELECT
        CAST(physical_memory_in_use_kb / 1024.0 AS DECIMAL(18, 2)) AS sql_memory_in_use_mb,
        CAST(locked_page_allocations_kb / 1024.0 AS DECIMAL(18, 2)) AS locked_pages_mb,
        process_physical_memory_low,
        process_virtual_memory_low
    FROM sys.dm_os_process_memory
),
PleMetrics AS (
    SELECT
        MIN(cntr_value) AS min_ple_sec,
        AVG(cntr_value) AS avg_ple_sec
    FROM sys.dm_os_performance_counters
    WHERE counter_name = N'Page life expectancy'
      AND (
          object_name LIKE N'%Buffer Node%'
          OR object_name LIKE N'%Buffer Manager%'
      )
)
SELECT
    CAST(SERVERPROPERTY('ServerName') AS NVARCHAR(128))              AS server_name,
    CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(128))          AS product_version,
    CAST(SERVERPROPERTY('ProductLevel') AS NVARCHAR(128))            AS product_level,
    CAST(SERVERPROPERTY('ProductUpdateLevel') AS NVARCHAR(128))      AS cu_level,
    CAST(SERVERPROPERTY('Edition') AS NVARCHAR(128))                 AS edition,
    CASE TRY_CAST(SERVERPROPERTY('ProductMajorVersion') AS INT)
        WHEN 13 THEN N'SQL 2016 (EOL 14/07/2026 - ESU/Migrar)'
        WHEN 14 THEN N'SQL 2017 (Extended Support)'
        WHEN 15 THEN N'SQL 2019 (Extended Support)'
        WHEN 16 THEN N'SQL 2022 (Mainstream Operacional)'
        WHEN 17 THEN N'SQL 2025 (Target)'
        ELSE N'ALTRA'
    END                                                              AS lifecycle_status,
    si.cpu_count                                                     AS logical_cpus,
    si.sqlserver_start_time                                          AS sql_start_time,
    om.os_total_physical_memory_mb,
    om.os_available_physical_memory_mb,
    om.system_memory_state_desc,
    mc.max_server_memory_configured_mb,
    mc.max_server_memory_in_use_mb,
    sm.sql_memory_in_use_mb,
    sm.locked_pages_mb,
    pm.min_ple_sec                                                   AS ple_min_sec,
    pm.avg_ple_sec                                                   AS ple_avg_sec,
    -- Llindar orientatiu de PLE: (MaxServerMemory_GB / 4) * 300
    CAST(
        CASE
            WHEN mc.max_server_memory_in_use_mb >= om.os_total_physical_memory_mb
                THEN (om.os_total_physical_memory_mb / 1024.0 / 4.0) * 300.0
            ELSE (mc.max_server_memory_in_use_mb / 1024.0 / 4.0) * 300.0
        END AS INT
    )                                                                AS ple_recommended_threshold_sec,
    CASE
        WHEN pm.min_ple_sec < 300 THEN N'CRITICAL'
        WHEN pm.min_ple_sec < CAST(
                CASE
                    WHEN mc.max_server_memory_in_use_mb >= om.os_total_physical_memory_mb
                        THEN (om.os_total_physical_memory_mb / 1024.0 / 4.0) * 300.0
                    ELSE (mc.max_server_memory_in_use_mb / 1024.0 / 4.0) * 300.0
                END AS INT) THEN N'WARNING'
        ELSE N'OK'
    END                                                              AS ple_status
FROM sys.dm_os_sys_info AS si
CROSS JOIN MemoryConfig AS mc
CROSS JOIN OsMemory     AS om
CROSS JOIN SqlMemory    AS sm
CROSS JOIN PleMetrics   AS pm;

/* ============================================================================
   2. TOP N WAIT STATS (FILTRANT ESPERES BENIGNES)
   ============================================================================ */
;WITH FilteredWaits AS (
    SELECT
        wait_type,
        waiting_tasks_count,
        wait_time_ms,
        max_wait_time_ms,
        signal_wait_time_ms,
        wait_time_ms - signal_wait_time_ms AS resource_wait_time_ms,
        100.0 * wait_time_ms / NULLIF(SUM(wait_time_ms) OVER (), 0) AS wait_pct
    FROM sys.dm_os_wait_stats
    WHERE waiting_tasks_count > 0
      AND wait_type NOT IN (
          N'BROKER_EVENTHANDLER',
          N'BROKER_RECEIVE_WAITFOR',
          N'BROKER_TASK_STOP',
          N'BROKER_TO_FLUSH',
          N'BROKER_TRANSMITTER',
          N'CHECKPOINT_QUEUE',
          N'CHKPT',
          N'CLR_AUTO_EVENT',
          N'CLR_MANUAL_EVENT',
          N'CLR_SEMAPHORE',
          N'DBMIRROR_DBM_EVENT',
          N'DBMIRROR_EVENTS_QUEUE',
          N'DBMIRROR_WORKER_QUEUE',
          N'DBMIRRORING_CMD',
          N'DIRTY_PAGE_POLL',
          N'DISPATCHER_QUEUE_SEMAPHORE',
          N'EXECSYNC',
          N'FSAGENT',
          N'FT_IFTS_SCHEDULER_IDLE_WAIT',
          N'FT_IFTSHC_MUTEX',
          N'HADR_CLUSAPI_CALL',
          N'HADR_FILESTREAM_IOMGR_IOCOMPLETION',
          N'HADR_LOGCAPTURE_WAIT',
          N'HADR_NOTIFICATION_DEQUEUE',
          N'HADR_TIMER_TASK',
          N'HADR_WORK_QUEUE',
          N'KSOURCE_WAKEUP',
          N'LAZYWRITER_SLEEP',
          N'LOGMGR_QUEUE',
          N'MEMORY_ALLOCATION_EXT',
          N'ONDEMAND_TASK_QUEUE',
          N'PARALLEL_REDO_DRAIN_WORKER',
          N'PARALLEL_REDO_LOG_CACHE',
          N'PARALLEL_REDO_TRAN_LIST',
          N'PARALLEL_REDO_WORKER_SYNC',
          N'PARALLEL_REDO_WORKER_WAIT_WORK',
          N'PREEMPTIVE_OS_FLUSHFILEBUFFERS',
          N'PREEMPTIVE_XE_GETTARGETSTATE',
          N'PWAIT_ALL_COMPONENTS_INITIALIZED',
          N'PWAIT_DIRECTLOGCONSUMER_GETNEXT',
          N'QDS_PERSIST_TASK_MAIN_LOOP_SLEEP',
          N'QDS_ASYNC_QUEUE',
          N'QDS_CLEANUP_STALE_QUERIES_TASK_MAIN_LOOP_SLEEP',
          N'QDS_SHUTDOWN_QUEUE',
          N'REDO_THREAD_PENDING_WORK',
          N'REQUEST_FOR_DEADLOCK_SEARCH',
          N'RESOURCE_QUEUE',
          N'SERVER_IDLE_CHECK',
          N'SLEEP_BPOOL_FLUSH',
          N'SLEEP_DBSTARTUP',
          N'SLEEP_DCOMSTARTUP',
          N'SLEEP_MASTERDBREADY',
          N'SLEEP_MASTERMDREADY',
          N'SLEEP_MASTERUPGRADED',
          N'SLEEP_MSDBSTARTUP',
          N'SLEEP_SYSTEMTASK',
          N'SLEEP_TASK',
          N'SLEEP_TEMPDBSTARTUP',
          N'SNI_HTTP_ACCEPT',
          N'SOS_WORK_DISPATCHER',
          N'SP_SERVER_DIAGNOSTICS_SLEEP',
          N'SQLTRACE_BUFFER_FLUSH',
          N'SQLTRACE_INCREMENTAL_FLUSH_SLEEP',
          N'SQLTRACE_WAIT_ENTRIES',
          N'VDI_CLIENT_OTHER',
          N'WAIT_FOR_RESULTS',
          N'WAITFOR',
          N'WAITFOR_TASKSHUTDOWN',
          N'WAIT_XTP_RECOVERY',
          N'WAIT_XTP_HOST_WAIT',
          N'WAIT_XTP_OFFLINE_CKPT_NEW_LOG',
          N'WAIT_XTP_CKPT_CLOSE',
          N'XE_DISPATCHER_JOIN',
          N'XE_DISPATCHER_WAIT',
          N'XE_TIMER_EVENT'
      )
)
SELECT TOP (@TopWaitCount)
    wait_type,
    waiting_tasks_count,
    CAST(wait_time_ms / 1000.0 AS DECIMAL(18, 2))          AS total_wait_sec,
    CAST(resource_wait_time_ms / 1000.0 AS DECIMAL(18, 2)) AS resource_wait_sec,
    CAST(signal_wait_time_ms / 1000.0 AS DECIMAL(18, 2))   AS signal_wait_sec,
    CAST(wait_time_ms * 1.0 / NULLIF(waiting_tasks_count, 0) AS DECIMAL(18, 2)) AS avg_wait_ms,
    CAST(wait_pct AS DECIMAL(5, 2))                        AS wait_pct
FROM FilteredWaits
ORDER BY wait_time_ms DESC;

/* ============================================================================
   3. LATÈNCIA MITJANA DE LECTURA / ESCRIPTURA PER FITXER DE BASE DE DADES
   ============================================================================ */
SELECT
    DB_NAME(vfs.database_id)                               AS database_name,
    mf.name                                                AS logical_file_name,
    mf.type_desc                                           AS file_type,
    LEFT(mf.physical_name, 3)                              AS drive_letter,
    mf.physical_name,
    vfs.num_of_reads,
    CAST(vfs.num_of_bytes_read / 1048576.0 AS DECIMAL(18, 2))    AS total_read_mb,
    CAST(
        CASE WHEN vfs.num_of_reads = 0 THEN 0.0
             ELSE (vfs.io_stall_read_ms * 1.0 / vfs.num_of_reads)
        END AS DECIMAL(18, 2)
    )                                                      AS avg_read_latency_ms,
    vfs.num_of_writes,
    CAST(vfs.num_of_bytes_written / 1048576.0 AS DECIMAL(18, 2)) AS total_written_mb,
    CAST(
        CASE WHEN vfs.num_of_writes = 0 THEN 0.0
             ELSE (vfs.io_stall_write_ms * 1.0 / vfs.num_of_writes)
        END AS DECIMAL(18, 2)
    )                                                      AS avg_write_latency_ms,
    CAST(
        CASE WHEN (vfs.num_of_reads + vfs.num_of_writes) = 0 THEN 0.0
             ELSE (vfs.io_stall * 1.0 / (vfs.num_of_reads + vfs.num_of_writes))
        END AS DECIMAL(18, 2)
    )                                                      AS avg_total_latency_ms,
    CASE
        WHEN mf.type_desc = N'LOG' AND (CASE WHEN vfs.num_of_writes = 0 THEN 0.0 ELSE vfs.io_stall_write_ms * 1.0 / vfs.num_of_writes END) > 15 THEN N'HIGH_LOG_WRITE_LATENCY'
        WHEN mf.type_desc = N'ROWS' AND (CASE WHEN vfs.num_of_reads = 0 THEN 0.0 ELSE vfs.io_stall_read_ms * 1.0 / vfs.num_of_reads END) > 20 THEN N'HIGH_DATA_READ_LATENCY'
        WHEN mf.type_desc = N'ROWS' AND (CASE WHEN vfs.num_of_writes = 0 THEN 0.0 ELSE vfs.io_stall_write_ms * 1.0 / vfs.num_of_writes END) > 20 THEN N'HIGH_DATA_WRITE_LATENCY'
        ELSE N'OK'
    END                                                    AS latency_status
FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS vfs
INNER JOIN sys.master_files AS mf
    ON vfs.database_id = mf.database_id
   AND vfs.file_id     = mf.file_id
WHERE (@DatabaseName IS NULL OR DB_NAME(vfs.database_id) = @DatabaseName)
ORDER BY avg_total_latency_ms DESC;

/* ============================================================================
   4. HISTÒRIC DE PRESSIÓ DE MEMÒRIA (NOMÉS SQL SERVER 2025 / MAJOR >= 17)
   ============================================================================ */
IF TRY_CAST(SERVERPROPERTY('ProductMajorVersion') AS INT) >= 17
   AND OBJECT_ID(N'sys.dm_os_memory_history') IS NOT NULL
BEGIN
    DECLARE @MemHistorySql NVARCHAR(MAX) = N'
    SELECT TOP (20) *
    FROM sys.dm_os_memory_history
    ORDER BY 1 DESC;';

    EXEC sys.sp_executesql @MemHistorySql;
END;
