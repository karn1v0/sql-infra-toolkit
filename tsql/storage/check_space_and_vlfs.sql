/*
===============================================================================
 Script:        check_space_and_vlfs.sql
 Descripció:    Auditoria d'espai intern per fitxer (dades i log) i recompte
                de Virtual Log Files (VLFs) per base de dades:
                  1. Espai assignat, usat i lliure intern via FILEPROPERTY(..., 'SpaceUsed')
                     per avaluar creixement o necessitat d'alliberament de blocs (UNMAP).
                  2. Recompte de VLFs, VLFs actius i alerta de fragmentació
                     mitjançant sys.dm_db_log_info.
 Compatibilitat: SQL Server 2016 SP2 a 2022 (requereix sys.dm_db_log_info)
 Permisos:      VIEW SERVER STATE i accés de lectura a metadades de les BDs
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @DatabaseName        SYSNAME = NULL; -- NULL = totes les bases de dades ONLINE
DECLARE @VlfWarningThreshold INT     = 500;  -- Llindar d'alerta de VLFs
DECLARE @UnmapFreePctAlert   INT     = 40;   -- % d'espai lliure intern per avaluar UNMAP/reclaim

IF OBJECT_ID('tempdb..#FileSpaceMetrics') IS NOT NULL
    DROP TABLE #FileSpaceMetrics;

CREATE TABLE #FileSpaceMetrics (
    database_name         SYSNAME        NOT NULL,
    file_id               INT            NOT NULL,
    logical_name          SYSNAME        NOT NULL,
    file_type             NVARCHAR(60)   NOT NULL,
    physical_name         NVARCHAR(260)  NOT NULL,
    size_mb               DECIMAL(18, 2) NOT NULL,
    used_mb               DECIMAL(18, 2) NOT NULL,
    free_mb               DECIMAL(18, 2) NOT NULL,
    free_pct              DECIMAL(5, 2)  NOT NULL,
    growth_setting        NVARCHAR(64)   NOT NULL,
    max_size_setting      NVARCHAR(64)   NOT NULL
);

DECLARE @CurrentDb SYSNAME;
DECLARE @Sql       NVARCHAR(MAX);

DECLARE db_cursor CURSOR LOCAL FAST_FORWARD FOR
    SELECT name
    FROM sys.databases
    WHERE state_desc = N'ONLINE'
      AND is_read_only = 0
      AND (@DatabaseName IS NULL OR name = @DatabaseName)
    ORDER BY database_id;

OPEN db_cursor;
FETCH NEXT FROM db_cursor INTO @CurrentDb;

WHILE @@FETCH_STATUS = 0
BEGIN
    SET @Sql = N'
    USE ' + QUOTENAME(@CurrentDb) + N';
    INSERT INTO #FileSpaceMetrics (
        database_name,
        file_id,
        logical_name,
        file_type,
        physical_name,
        size_mb,
        used_mb,
        free_mb,
        free_pct,
        growth_setting,
        max_size_setting
    )
    SELECT
        DB_NAME()                                                            AS database_name,
        df.file_id,
        df.name                                                              AS logical_name,
        df.type_desc                                                         AS file_type,
        df.physical_name,
        CAST(df.size * 8.0 / 1024.0 AS DECIMAL(18, 2))                       AS size_mb,
        CAST(FILEPROPERTY(df.name, ''SpaceUsed'') * 8.0 / 1024.0 AS DECIMAL(18, 2)) AS used_mb,
        CAST((df.size - FILEPROPERTY(df.name, ''SpaceUsed'')) * 8.0 / 1024.0 AS DECIMAL(18, 2)) AS free_mb,
        CAST(
            CASE WHEN df.size = 0 THEN 0.0
                 ELSE ((df.size - FILEPROPERTY(df.name, ''SpaceUsed'')) * 100.0 / df.size)
            END AS DECIMAL(5, 2)
        )                                                                    AS free_pct,
        CASE
            WHEN df.growth = 0 THEN N''NO_AUTOGROWTH''
            WHEN df.is_percent_growth = 1 THEN CAST(df.growth AS NVARCHAR(20)) + N''%''
            ELSE CAST(CAST(df.growth * 8.0 / 1024.0 AS DECIMAL(18, 2)) AS NVARCHAR(20)) + N'' MB''
        END                                                                  AS growth_setting,
        CASE
            WHEN df.max_size = -1 THEN N''UNLIMITED''
            WHEN df.max_size = 0  THEN N''FIXED''
            ELSE CAST(CAST(df.max_size * 8.0 / 1024.0 AS DECIMAL(18, 2)) AS NVARCHAR(20)) + N'' MB''
        END                                                                  AS max_size_setting
    FROM sys.database_files AS df;';

    EXEC sys.sp_executesql @Sql;

    FETCH NEXT FROM db_cursor INTO @CurrentDb;
END;

CLOSE db_cursor;
DEALLOCATE db_cursor;

/* ============================================================================
   1. ESPAI INTERN PER FITXER DE DADES I LOG (AVALUACIÓ DE CREIXEMENT / UNMAP)
   ============================================================================ */
SELECT
    database_name,
    file_id,
    logical_name,
    file_type,
    physical_name,
    size_mb,
    used_mb,
    free_mb,
    free_pct,
    growth_setting,
    max_size_setting,
    CASE
        WHEN free_pct < 10.0 THEN N'LOW_INTERNAL_FREE_SPACE'
        WHEN free_pct >= @UnmapFreePctAlert AND free_mb >= 1024.0 THEN N'EVALUATE_RECLAIM_OR_UNMAP'
        ELSE N'OK'
    END AS storage_recommendation
FROM #FileSpaceMetrics
ORDER BY free_mb DESC, database_name, file_id;

/* ============================================================================
   2. RECOMPTE DE VIRTUAL LOG FILES (VLFs) PER BASE DE DADES
   ============================================================================ */
SELECT
    d.name                                                         AS database_name,
    d.recovery_model_desc                                          AS recovery_model,
    d.log_reuse_wait_desc                                          AS log_reuse_wait,
    COUNT(li.vlf_begin_offset)                                     AS total_vlf_count,
    SUM(CASE WHEN li.vlf_active = 1 THEN 1 ELSE 0 END)             AS active_vlf_count,
    CAST(SUM(li.vlf_size_mb) AS DECIMAL(18, 2))                    AS total_log_size_mb,
    CAST(AVG(li.vlf_size_mb) AS DECIMAL(18, 2))                    AS avg_vlf_size_mb,
    CASE
        WHEN COUNT(li.vlf_begin_offset) >= (@VlfWarningThreshold * 2) THEN N'CRITICAL_HIGH_VLF'
        WHEN COUNT(li.vlf_begin_offset) >= @VlfWarningThreshold       THEN N'WARNING_HIGH_VLF'
        ELSE N'OK'
    END                                                            AS vlf_health_status
FROM sys.databases AS d
CROSS APPLY sys.dm_db_log_info(d.database_id) AS li
WHERE d.state_desc = N'ONLINE'
  AND (@DatabaseName IS NULL OR d.name = @DatabaseName)
GROUP BY
    d.name,
    d.recovery_model_desc,
    d.log_reuse_wait_desc
ORDER BY total_vlf_count DESC, d.name;

DROP TABLE #FileSpaceMetrics;
