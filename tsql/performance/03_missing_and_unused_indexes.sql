/*
===============================================================================
 Script:        03_missing_and_unused_indexes.sql
 Descripció:    Auditoria d'índexs a la base de dades actual:
                  0. Uptime de la instància (fiabilitat de les DMVs d'índexs).
                  1. Índexs faltants ordenats per impacte ponderat.
                  2. Índexs no utilitzats (excloent PKs, únics i heaps) amb
                     sobrecàrrega d'escriptura (user_updates > 0).
 Compatibilitat: SQL Server 2016 a 2022
 Permisos:      VIEW SERVER STATE, VIEW DATABASE STATE
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @TopMissing INT = 25;
DECLARE @MinUpdates INT = 1;

/* ============================================================================
   0. AVÍS DE FIABILITAT: UPTIME DE LA INSTÀNCIA
   ============================================================================ */
SELECT
    CAST(SERVERPROPERTY('ServerName') AS NVARCHAR(128))             AS server_name,
    DB_NAME()                                                       AS current_database,
    sqlserver_start_time,
    DATEDIFF(DAY, sqlserver_start_time, GETDATE())                  AS uptime_days,
    DATEDIFF(HOUR, sqlserver_start_time, GETDATE())                 AS uptime_hours,
    CASE
        WHEN DATEDIFF(DAY, sqlserver_start_time, GETDATE()) < 7
            THEN N'WARNING: Uptime < 7 dies. Les DMVs d''índexs poden no reflectir cicles complets de negoci.'
        ELSE N'OK: Uptime suficient per avaluar patrons d''ús d''índexs.'
    END                                                             AS stats_reliability_notice
FROM sys.dm_os_sys_info;

/* ============================================================================
   1. ÍNDEXS FALTANTS ORDENATS PER IMPACTE PONDERAT (BD ACTUAL)
   ============================================================================ */
SELECT TOP (@TopMissing)
    DB_NAME(mid.database_id)                                        AS database_name,
    OBJECT_SCHEMA_NAME(mid.object_id, mid.database_id)              AS schema_name,
    OBJECT_NAME(mid.object_id, mid.database_id)                     AS table_name,
    CAST(
        migs.avg_total_user_cost
        * migs.avg_user_impact
        * (migs.user_seeks + migs.user_scans) AS DECIMAL(18, 2)
    )                                                               AS weighted_impact_score,
    migs.user_seeks,
    migs.user_scans,
    CAST(migs.avg_total_user_cost AS DECIMAL(18, 4))                AS avg_total_user_cost,
    CAST(migs.avg_user_impact AS DECIMAL(5, 2))                     AS avg_user_impact_pct,
    migs.last_user_seek,
    migs.last_user_scan,
    mid.equality_columns,
    mid.inequality_columns,
    mid.included_columns
FROM sys.dm_db_missing_index_group_stats AS migs
INNER JOIN sys.dm_db_missing_index_groups AS mig
    ON migs.group_handle = mig.index_group_handle
INNER JOIN sys.dm_db_missing_index_details AS mid
    ON mig.index_handle = mid.index_handle
WHERE mid.database_id = DB_ID()
ORDER BY weighted_impact_score DESC;

/* ============================================================================
   2. ÍNDEXS NO UTILITZATS AMB SOBRECOST D'ESCRIPTURA (BD ACTUAL)
   ============================================================================ */
SELECT
    DB_NAME()                                                       AS database_name,
    SCHEMA_NAME(o.schema_id)                                        AS schema_name,
    o.name                                                          AS table_name,
    i.name                                                          AS index_name,
    i.type_desc                                                     AS index_type,
    ius.user_seeks,
    ius.user_scans,
    ius.user_lookups,
    ius.user_updates,
    ius.last_user_update,
    CAST(SUM(ps.used_page_count) * 8.0 / 1024.0 AS DECIMAL(18, 2))  AS index_size_mb
FROM sys.indexes AS i
INNER JOIN sys.objects AS o
    ON i.object_id = o.object_id
INNER JOIN sys.dm_db_index_usage_stats AS ius
    ON i.object_id = ius.object_id
   AND i.index_id  = ius.index_id
   AND ius.database_id = DB_ID()
LEFT JOIN sys.dm_db_partition_stats AS ps
    ON i.object_id = ps.object_id
   AND i.index_id  = ps.index_id
WHERE o.is_ms_shipped = 0
  AND i.type > 0                  -- Exclou Heaps
  AND i.is_primary_key = 0        -- Exclou Primary Keys
  AND i.is_unique = 0             -- Exclou índexs únics
  AND i.is_unique_constraint = 0  -- Exclou restriccions UNIQUE
  AND i.is_disabled = 0
  AND ius.user_updates >= @MinUpdates
  AND (ius.user_seeks + ius.user_scans + ius.user_lookups) = 0
GROUP BY
    SCHEMA_NAME(o.schema_id),
    o.name,
    i.name,
    i.type_desc,
    ius.user_seeks,
    ius.user_scans,
    ius.user_lookups,
    ius.user_updates,
    ius.last_user_update
ORDER BY
    ius.user_updates DESC,
    index_size_mb DESC;
