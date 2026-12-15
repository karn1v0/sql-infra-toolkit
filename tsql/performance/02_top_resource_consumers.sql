/*
===============================================================================
 Script:        02_top_resource_consumers.sql
 Descripció:    Identifica les consultes més consumidores de recursos a la
                plan cache (sys.dm_exec_query_stats), ordenables per CPU, IO
                o DURATION, amb query_hash, mitjanes per execució i fragment
                exacte de la sentència executada.
 Compatibilitat: SQL Server 2016 a 2022
 Permisos:      VIEW SERVER STATE
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @TopN    INT          = 25;
DECLARE @OrderBy NVARCHAR(20) = N'CPU'; -- Valors vàlids: 'CPU', 'IO', 'DURATION'

IF UPPER(@OrderBy) NOT IN (N'CPU', N'IO', N'DURATION')
BEGIN
    SET @OrderBy = N'CPU';
END;

SELECT TOP (@TopN)
    DB_NAME(CAST(pa.value AS INT))                                                AS database_name,
    qs.query_hash,
    qs.query_plan_hash,
    qs.execution_count,
    qs.creation_time,
    qs.last_execution_time,
    CAST(qs.total_worker_time / 1000.0 AS DECIMAL(18, 2))                         AS total_cpu_ms,
    CAST((qs.total_worker_time / 1000.0) / NULLIF(qs.execution_count, 0) AS DECIMAL(18, 2)) AS avg_cpu_ms,
    qs.total_logical_reads,
    CAST(qs.total_logical_reads * 1.0 / NULLIF(qs.execution_count, 0) AS DECIMAL(18, 2))    AS avg_logical_reads,
    qs.total_physical_reads,
    qs.total_logical_writes,
    CAST(qs.total_elapsed_time / 1000.0 AS DECIMAL(18, 2))                        AS total_duration_ms,
    CAST((qs.total_elapsed_time / 1000.0) / NULLIF(qs.execution_count, 0) AS DECIMAL(18, 2)) AS avg_duration_ms,
    SUBSTRING(
        st.text,
        (qs.statement_start_offset / 2) + 1,
        (
            (CASE qs.statement_end_offset
                WHEN -1 THEN DATALENGTH(st.text)
                ELSE qs.statement_end_offset
             END - qs.statement_start_offset) / 2
        ) + 1
    )                                                                             AS statement_text,
    qp.query_plan                                                                 AS execution_plan_xml
FROM sys.dm_exec_query_stats AS qs
CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS st
OUTER APPLY sys.dm_exec_query_plan(qs.plan_handle) AS qp
OUTER APPLY (
    SELECT value
    FROM sys.dm_exec_plan_attributes(qs.plan_handle)
    WHERE attribute = N'dbid'
) AS pa
ORDER BY
    CASE UPPER(@OrderBy)
        WHEN N'CPU'      THEN qs.total_worker_time
        WHEN N'IO'       THEN qs.total_logical_reads
        WHEN N'DURATION' THEN qs.total_elapsed_time
        ELSE qs.total_worker_time
    END DESC;
