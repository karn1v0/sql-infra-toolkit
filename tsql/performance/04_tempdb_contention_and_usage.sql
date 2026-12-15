/*
===============================================================================
 Script:        04_tempdb_contention_and_usage.sql
 Descripció:    Diagnòstic integral de TempDB en temps real:
                  1. Detecció de contenció PAGELATCH_* en pàgines d'assignació
                     PFS / GAM / SGAM decodificant resource_description.
                  2. Estat d'espai de TempDB i Version Store
                     (tempdb.sys.dm_db_file_space_usage).
                  3. Top sessions consumidores d'espai intern i d'usuari.
 Compatibilitat: SQL Server 2016 a 2022
 Permisos:      VIEW SERVER STATE
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @TopSessions INT = 20;

/* ============================================================================
   1. CONTENCIÓ PAGELATCH_* EN PÀGINES PFS / GAM / SGAM DE TEMPDB
   ============================================================================ */
;WITH TempDbLatches AS (
    SELECT
        wt.session_id,
        wt.wait_type,
        wt.wait_duration_ms,
        wt.blocking_session_id,
        wt.resource_description,
        TRY_CAST(
            PARSENAME(REPLACE(wt.resource_description, N':', N'.'), 3) AS INT
        ) AS resource_db_id,
        TRY_CAST(
            PARSENAME(REPLACE(wt.resource_description, N':', N'.'), 2) AS INT
        ) AS resource_file_id,
        TRY_CAST(
            PARSENAME(REPLACE(wt.resource_description, N':', N'.'), 1) AS BIGINT
        ) AS resource_page_id
    FROM sys.dm_os_waiting_tasks AS wt
    WHERE wt.wait_type LIKE N'PAGELATCH_%'
      AND wt.resource_description LIKE N'2:%'
)
SELECT
    l.session_id,
    l.blocking_session_id,
    l.wait_type,
    l.wait_duration_ms,
    l.resource_description,
    l.resource_file_id,
    l.resource_page_id,
    CASE
        WHEN l.resource_page_id = 1 OR (l.resource_page_id % 8088) = 0         THEN N'PFS'
        WHEN l.resource_page_id = 2 OR (l.resource_page_id % 511232) = 0       THEN N'GAM'
        WHEN l.resource_page_id = 3 OR ((l.resource_page_id - 1) % 511232) = 0 THEN N'SGAM'
        ELSE N'DATA_OR_OTHER_PAGE'
    END                                            AS allocation_page_type,
    s.login_name,
    s.host_name,
    s.program_name,
    r.command,
    LEFT(st.text, 1000)                            AS sql_text
FROM TempDbLatches AS l
LEFT JOIN sys.dm_exec_sessions AS s
    ON l.session_id = s.session_id
LEFT JOIN sys.dm_exec_requests AS r
    ON l.session_id = r.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS st
WHERE l.resource_db_id = 2
ORDER BY l.wait_duration_ms DESC;

/* ============================================================================
   2. ESTAT DEL VERSION STORE I ÚS D'ESPAI DE TEMPDB
   ============================================================================ */
SELECT
    SUM(unallocated_extent_page_count) * 8.0 / 1024.0    AS unallocated_free_mb,
    SUM(version_store_reserved_page_count) * 8.0 / 1024.0 AS version_store_mb,
    SUM(user_object_reserved_page_count) * 8.0 / 1024.0   AS user_objects_mb,
    SUM(internal_object_reserved_page_count) * 8.0 / 1024.0 AS internal_objects_mb,
    SUM(mixed_extent_page_count) * 8.0 / 1024.0           AS mixed_extents_mb,
    CAST(
        SUM(
            unallocated_extent_page_count
            + version_store_reserved_page_count
            + user_object_reserved_page_count
            + internal_object_reserved_page_count
            + mixed_extent_page_count
        ) * 8.0 / 1024.0 AS DECIMAL(18, 2)
    )                                                     AS total_tempdb_data_mb
FROM tempdb.sys.dm_db_file_space_usage;

/* ============================================================================
   3. TOP SESSIONS CONSUMIDORES D'ESPAI A TEMPDB (USUARI + INTERN)
   ============================================================================ */
;WITH TaskUsage AS (
    SELECT
        session_id,
        SUM(user_objects_alloc_page_count - user_objects_dealloc_page_count)         AS task_user_net_pages,
        SUM(internal_objects_alloc_page_count - internal_objects_dealloc_page_count) AS task_internal_net_pages
    FROM tempdb.sys.dm_db_task_space_usage
    GROUP BY session_id
),
SessionUsage AS (
    SELECT
        ssu.session_id,
        CAST(
            (
                (ssu.user_objects_alloc_page_count - ssu.user_objects_dealloc_page_count)
                + ISNULL(tu.task_user_net_pages, 0)
            ) * 8.0 / 1024.0 AS DECIMAL(18, 2)
        ) AS user_objects_mb,
        CAST(
            (
                (ssu.internal_objects_alloc_page_count - ssu.internal_objects_dealloc_page_count)
                + ISNULL(tu.task_internal_net_pages, 0)
            ) * 8.0 / 1024.0 AS DECIMAL(18, 2)
        ) AS internal_objects_mb
    FROM tempdb.sys.dm_db_session_space_usage AS ssu
    LEFT JOIN TaskUsage AS tu
        ON ssu.session_id = tu.session_id
    WHERE ssu.session_id > 50
)
SELECT TOP (@TopSessions)
    su.session_id,
    s.login_name,
    s.host_name,
    s.program_name,
    s.status                                       AS session_status,
    su.user_objects_mb,
    su.internal_objects_mb,
    su.user_objects_mb + su.internal_objects_mb    AS total_tempdb_mb,
    r.command,
    r.wait_type,
    LEFT(COALESCE(st.text, ib.event_info), 1000)   AS sql_text
FROM SessionUsage AS su
INNER JOIN sys.dm_exec_sessions AS s
    ON su.session_id = s.session_id
LEFT JOIN sys.dm_exec_requests AS r
    ON su.session_id = r.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS st
OUTER APPLY sys.dm_exec_input_buffer(s.session_id, r.request_id) AS ib
WHERE (su.user_objects_mb + su.internal_objects_mb) > 0
ORDER BY total_tempdb_mb DESC;
