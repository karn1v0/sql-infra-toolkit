/*
===============================================================================
 Script:        02_blocking_and_active_requests.sql
 Descripció:    Diagnòstic en temps real de peticions actives i bloquejos:
                  - Identificació de la sessió capçalera de bloqueig (Head Blocker).
                  - Cadena de bloqueig, temps d'espera i tipus d'espera.
                  - Text SQL exacte en execució (statement actual + batch complet).
                  - Pla d'execució en memòria (sys.dm_exec_query_plan).
                  - Consum d'espai a TempDB per sessió (usuari + intern).
 Compatibilitat: SQL Server 2016 a 2022
 Permisos:      VIEW SERVER STATE
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @OnlyBlocking BIT = 0;  -- 1 = mostra només sessions bloquejades o bloquejadores
DECLARE @MinElapsedMs INT = 0;  -- Filtra peticions amb temps transcorregut >= @MinElapsedMs

;WITH TempDbUsage AS (
    SELECT
        ssu.session_id,
        CAST(
            (
                (ssu.user_objects_alloc_page_count - ssu.user_objects_dealloc_page_count)
                + ISNULL(tsu.task_user_net_pages, 0)
            ) * 8.0 / 1024.0 AS DECIMAL(18, 2)
        ) AS tempdb_user_mb,
        CAST(
            (
                (ssu.internal_objects_alloc_page_count - ssu.internal_objects_dealloc_page_count)
                + ISNULL(tsu.task_internal_net_pages, 0)
            ) * 8.0 / 1024.0 AS DECIMAL(18, 2)
        ) AS tempdb_internal_mb
    FROM sys.dm_db_session_space_usage AS ssu
    LEFT JOIN (
        SELECT
            session_id,
            SUM(user_objects_alloc_page_count - user_objects_dealloc_page_count)         AS task_user_net_pages,
            SUM(internal_objects_alloc_page_count - internal_objects_dealloc_page_count) AS task_internal_net_pages
        FROM sys.dm_db_task_space_usage
        GROUP BY session_id
    ) AS tsu
        ON ssu.session_id = tsu.session_id
),
BlockingSessions AS (
    SELECT DISTINCT blocking_session_id AS session_id
    FROM sys.dm_exec_requests
    WHERE blocking_session_id > 0
),
ActiveData AS (
    SELECT
        s.session_id,
        ISNULL(r.blocking_session_id, 0) AS blocking_session_id,
        CASE
            WHEN bs.session_id IS NOT NULL AND ISNULL(r.blocking_session_id, 0) = 0 THEN N'HEAD_BLOCKER'
            WHEN bs.session_id IS NOT NULL AND ISNULL(r.blocking_session_id, 0) > 0 THEN N'BLOCKER_AND_BLOCKED'
            WHEN ISNULL(r.blocking_session_id, 0) > 0                              THEN N'BLOCKED'
            ELSE N'ACTIVE'
        END                              AS blocking_role,
        DB_NAME(COALESCE(r.database_id, s.database_id)) AS database_name,
        s.login_name,
        s.host_name,
        s.program_name,
        COALESCE(r.status, s.status)     AS session_status,
        r.command,
        r.wait_type,
        r.wait_time                      AS wait_time_ms,
        r.wait_resource,
        r.total_elapsed_time             AS elapsed_time_ms,
        r.cpu_time                       AS cpu_time_ms,
        r.logical_reads,
        r.writes,
        s.open_transaction_count,
        ISNULL(tdb.tempdb_user_mb, 0.00)     AS tempdb_user_mb,
        ISNULL(tdb.tempdb_internal_mb, 0.00) AS tempdb_internal_mb,
        ISNULL(tdb.tempdb_user_mb, 0.00) + ISNULL(tdb.tempdb_internal_mb, 0.00) AS tempdb_total_mb,
        CASE
            WHEN r.sql_handle IS NOT NULL THEN
                SUBSTRING(
                    st.text,
                    (r.statement_start_offset / 2) + 1,
                    (
                        (CASE r.statement_end_offset
                            WHEN -1 THEN DATALENGTH(st.text)
                            ELSE r.statement_end_offset
                         END - r.statement_start_offset) / 2
                    ) + 1
                )
            ELSE ib.event_info
        END                              AS current_sql_statement,
        COALESCE(st.text, ib.event_info) AS full_sql_batch,
        qp.query_plan                    AS execution_plan_xml
    FROM sys.dm_exec_sessions AS s
    LEFT JOIN sys.dm_exec_requests AS r
        ON s.session_id = r.session_id
    LEFT JOIN BlockingSessions AS bs
        ON s.session_id = bs.session_id
    LEFT JOIN TempDbUsage AS tdb
        ON s.session_id = tdb.session_id
    OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS st
    OUTER APPLY sys.dm_exec_query_plan(r.plan_handle) AS qp
    OUTER APPLY sys.dm_exec_input_buffer(s.session_id, r.request_id) AS ib
    WHERE s.is_user_process = 1
      AND s.session_id <> @@SPID
      AND (
            r.session_id IS NOT NULL
            OR bs.session_id IS NOT NULL
          )
)
SELECT
    session_id,
    blocking_session_id,
    blocking_role,
    database_name,
    login_name,
    host_name,
    program_name,
    session_status,
    command,
    wait_type,
    wait_time_ms,
    wait_resource,
    elapsed_time_ms,
    cpu_time_ms,
    logical_reads,
    writes,
    open_transaction_count,
    tempdb_user_mb,
    tempdb_internal_mb,
    tempdb_total_mb,
    current_sql_statement,
    full_sql_batch,
    execution_plan_xml
FROM ActiveData
WHERE (@OnlyBlocking = 0 OR blocking_role IN (N'HEAD_BLOCKER', N'BLOCKER_AND_BLOCKED', N'BLOCKED'))
  AND (ISNULL(elapsed_time_ms, 0) >= @MinElapsedMs OR blocking_role = N'HEAD_BLOCKER')
ORDER BY
    CASE blocking_role
        WHEN N'HEAD_BLOCKER'        THEN 1
        WHEN N'BLOCKER_AND_BLOCKED' THEN 2
        WHEN N'BLOCKED'             THEN 3
        ELSE 4
    END,
    wait_time_ms DESC,
    elapsed_time_ms DESC;
