/*
===============================================================================
 Script:        03_modern_features_and_2025_readiness.sql
 Descripció:    Auditoria de funcions modernes (SQL Server 2019 / 2022) i
                avaluació de preparació (readiness) per al salt a SQL Server 2025:
                  1. Estat de versió, cicle de vida (2016 EOL -> 2022 operacional
                     -> 2025 objectiu), TempDB Metadata Memory-Optimized i
                     algorisme de compressió de backups (ZSTD a 2025).
                  2. Matriu per base de dades: compatibility_level, Query Store,
                     RCSI, ADR (prerequisit d'Optimized Locking) i Optimized Locking.
                  3. Configuracions d'IQP i optimització a la BD actual
                     (sys.database_scoped_configurations: PSP, DOP/CE Feedback,
                     OPPO, etc.).
                  4. Configuració de Resource Governor per a TempDB (SQL 2025+).
 Compatibilitat: SQL Server 2016 a 2025 (SQL dinàmic segur per versió)
 Permisos:      VIEW SERVER STATE, VIEW DATABASE STATE
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

DECLARE @MajorVersion INT = TRY_CAST(SERVERPROPERTY('ProductMajorVersion') AS INT);

/* ============================================================================
   1. ESTAT D'INSTÀNCIA, CICLE DE VIDA I FUNCIONS DE MOTOR (2019 / 2022 / 2025)
   ============================================================================ */
;WITH Cfg AS (
    SELECT
        MAX(CASE WHEN name = N'backup compression default' THEN CAST(value_in_use AS INT) END)   AS backup_compression_default,
        MAX(CASE WHEN name = N'backup compression algorithm' THEN CAST(value_in_use AS INT) END) AS backup_compression_algorithm_id
    FROM sys.configurations
)
SELECT
    CAST(SERVERPROPERTY('ServerName') AS NVARCHAR(128))          AS server_name,
    CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(128))      AS product_version,
    @MajorVersion                                                AS major_version,
    CAST(SERVERPROPERTY('Edition') AS NVARCHAR(128))             AS edition,
    CASE @MajorVersion
        WHEN 13 THEN N'SQL 2016 - EOL (14/07/2026) -> MIGRACIÓ PRIORITÀRIA'
        WHEN 14 THEN N'SQL 2017 - EXTENDED SUPPORT (fins Oct 2027)'
        WHEN 15 THEN N'SQL 2019 - EXTENDED SUPPORT (candidat a salt 2022/2025)'
        WHEN 16 THEN N'SQL 2022 - MAINSTREAM OPERACIONAL (base òptima cap a 2025)'
        WHEN 17 THEN N'SQL 2025 - VERSIÓ OBJECTIU (Compat Level 170)'
        ELSE N'ALTRA VERSIÓ'
    END                                                          AS lifecycle_status,
    CASE
        WHEN @MajorVersion < 15 THEN N'N/A (requereix SQL 2019+)'
        WHEN CAST(SERVERPROPERTY('IsTempDbMetadataMemoryOptimized') AS INT) = 1 THEN N'ENABLED'
        ELSE N'DISABLED'
    END                                                          AS tempdb_metadata_memory_optimized,
    CASE cfg.backup_compression_default
        WHEN 1 THEN N'ENABLED'
        ELSE N'DISABLED'
    END                                                          AS backup_compression_default,
    CASE
        WHEN @MajorVersion < 16 THEN N'MS_XPRESS (únic natiu a <=2019)'
        WHEN cfg.backup_compression_algorithm_id = 3 THEN N'ZSTD (SQL 2025)'
        WHEN cfg.backup_compression_algorithm_id = 2 THEN N'QAT_DEFLATE'
        WHEN cfg.backup_compression_algorithm_id IN (0, 1) THEN N'MS_XPRESS'
        ELSE ISNULL(CAST(cfg.backup_compression_algorithm_id AS NVARCHAR(20)), N'DEFAULT')
    END                                                          AS backup_compression_algorithm,
    CASE
        WHEN @MajorVersion >= 17 THEN N'DISPONIBLE (Standard i Enterprise)'
        ELSE N'PENDENT DE SALT A SQL 2025'
    END                                                          AS tempdb_resource_governor_support,
    CASE
        WHEN @MajorVersion >= 17 THEN N'DISPONIBLE (requereix ADR)'
        ELSE N'PENDENT DE SALT A SQL 2025'
    END                                                          AS optimized_locking_support
FROM Cfg AS cfg;

/* ============================================================================
   2. MATRIU DE PREPARACIÓ PER BASE DE DADES (COMPAT LEVEL, QS, RCSI, ADR, OL)
   ============================================================================ */
DECLARE @HasAdr BIT = CASE WHEN COL_LENGTH('sys.databases', 'is_accelerated_database_recovery_on') IS NOT NULL THEN 1 ELSE 0 END;
DECLARE @HasOptLock BIT = CASE WHEN COL_LENGTH('sys.databases', 'is_optimized_locking_on') IS NOT NULL THEN 1 ELSE 0 END;

DECLARE @DbReadinessSql NVARCHAR(MAX) = N'
SELECT
    d.name                                              AS database_name,
    d.state_desc                                        AS db_state,
    d.recovery_model_desc                               AS recovery_model,
    d.compatibility_level,
    CASE
        WHEN d.compatibility_level < 150 THEN N''BAIX (<150): revisar regressions CE/IQP''
        WHEN d.compatibility_level = 150 THEN N''SQL 2019 (150): preparar baseline QS abans de 160/170''
        WHEN d.compatibility_level = 160 THEN N''SQL 2022 (160): alineat amb estàndard operatiu''
        WHEN d.compatibility_level >= 170 THEN N''SQL 2025 (170): compatibilitat màxima''
    END                                                 AS compat_assessment,
    CASE d.is_query_store_on
        WHEN 1 THEN N''ON''
        ELSE N''OFF (recomanat ON abans de pujar versió/compat)''
    END                                                 AS query_store_status,
    CASE d.is_read_committed_snapshot_on
        WHEN 1 THEN N''ON''
        ELSE N''OFF''
    END                                                 AS rcsi_status,
    ' + CASE
            WHEN @HasAdr = 1
                THEN N'CASE d.is_accelerated_database_recovery_on WHEN 1 THEN N''ON'' ELSE N''OFF (prerequisit Optimized Locking 2025)'' END'
            ELSE N'N''N/A (<2019)'''
        END + N'                                        AS adr_status,
    ' + CASE
            WHEN @HasOptLock = 1
                THEN N'CASE d.is_optimized_locking_on WHEN 1 THEN N''ON'' ELSE N''OFF'' END'
            ELSE N'N''N/A (<2025)'''
        END + N'                                        AS optimized_locking_status
FROM sys.databases AS d
WHERE d.database_id > 4
ORDER BY d.compatibility_level ASC, d.name ASC;';

EXEC sys.sp_executesql @DbReadinessSql;

/* ============================================================================
   3. CONFIGURACIONS D'IQP I OPTIMITZACIÓ DE LA BASE DE DADES ACTUAL
   ============================================================================ */
SELECT
    DB_NAME()                                           AS current_database,
    name                                                AS scoped_config_name,
    CAST(value AS NVARCHAR(64))                         AS primary_value,
    CAST(value_for_secondary AS NVARCHAR(64))           AS secondary_value,
    is_value_default
FROM sys.database_scoped_configurations
WHERE name IN (
    N'MAXDOP',
    N'LEGACY_CARDINALITY_ESTIMATION',
    N'PARAMETER_SNIFFING',
    N'QUERY_OPTIMIZER_HOTFIXES',
    N'BATCH_MODE_ON_ROWSTORE',
    N'ROW_MODE_MEMORY_GRANT_FEEDBACK',
    N'DEFERRED_COMPILATION_TV',
    N'PARAMETER_SENSITIVE_PLAN_OPTIMIZATION',
    N'DOP_FEEDBACK',
    N'CE_FEEDBACK',
    N'MEMORY_GRANT_FEEDBACK_PERSISTENCE',
    N'MEMORY_GRANT_FEEDBACK_PERCENTILE_GRANT',
    N'OPTIONAL_PARAMETER_PLAN_OPTIMIZATION',
    N'OPTIMIZED_LOCKING',
    N'ACCELERATED_PLAN_FORCING'
)
ORDER BY name;

/* ============================================================================
   4. RESOURCE GOVERNOR PER A TEMPDB (NOMÉS SQL SERVER 2025 / MAJOR >= 17)
   ============================================================================ */
IF @MajorVersion >= 17
   AND COL_LENGTH('sys.resource_governor_workload_groups', 'tempdb_data_space_kb') IS NOT NULL
BEGIN
    DECLARE @RgTempDbSql NVARCHAR(MAX) = N'
    SELECT
        wg.name                  AS workload_group_name,
        rp.name                  AS resource_pool_name,
        wg.tempdb_data_space_kb  AS tempdb_max_space_kb,
        wg.tempdb_data_percent   AS tempdb_max_percent,
        wg.importance,
        wg.request_max_memory_grant_percent,
        wg.max_dop
    FROM sys.resource_governor_workload_groups AS wg
    INNER JOIN sys.resource_governor_resource_pools AS rp
        ON wg.pool_id = rp.pool_id
    ORDER BY wg.name;';

    EXEC sys.sp_executesql @RgTempDbSql;
END
ELSE
BEGIN
    SELECT
        @MajorVersion AS major_version,
        N'Resource Governor per a TempDB (límit d''espai per workload group) requereix SQL Server 2025 (17.x).' AS tempdb_governance_note;
END;
