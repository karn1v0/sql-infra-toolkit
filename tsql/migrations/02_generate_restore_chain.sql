/*
===============================================================================
 Script:        02_generate_restore_chain.sql
 Descripció:    Genera en mode només lectura la seqüència completa de restauració
                per a una base de dades a partir de l'historial de msdb:
                  1. Últim backup FULL (no copy-only).
                  2. Últim backup DIFF posterior al FULL (si existeix).
                  3. Tots els backups de LOG posteriors ordenats estrictament
                     per first_lsn / last_lsn.
                  4. Plantilles comentades per al Tail-Log Backup final i
                     RESTORE DATABASE ... WITH RECOVERY.
                Admet rutes opcionals @NewDataPath i @NewLogPath per generar
                clàusules MOVE automàticament.
 Compatibilitat: SQL Server 2016 a 2022
 Permisos:      Lectura a msdb.dbo.backupset, backupmediafamily i backupfile
 Seguretat:     Només lectura. Genera ordres com a text; no executa restauracions.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @DatabaseName  SYSNAME       = DB_NAME(); -- Substituir pel nom de la BD objectiu
DECLARE @NewDataPath   NVARCHAR(260) = NULL;      -- Ex: N'D:\SQLData\' (NULL = manté ruta original)
DECLARE @NewLogPath    NVARCHAR(260) = NULL;      -- Ex: N'L:\SQLLogs\' (NULL = manté ruta original)
DECLARE @StatsInterval INT           = 5;

-- Normalitza el separador final de ruta si s'ha informat
IF @NewDataPath IS NOT NULL AND RIGHT(@NewDataPath, 1) NOT IN (N'\', N'/')
    SET @NewDataPath = @NewDataPath + N'\';

IF @NewLogPath IS NOT NULL AND RIGHT(@NewLogPath, 1) NOT IN (N'\', N'/')
    SET @NewLogPath = @NewLogPath + N'\';

DECLARE @FullBackupSetId INT;
DECLARE @FullCheckpointLsn NUMERIC(25, 0);
DECLARE @FullLastLsn NUMERIC(25, 0);
DECLARE @DiffBackupSetId INT;
DECLARE @BaseLastLsn NUMERIC(25, 0);
DECLARE @MoveClauses NVARCHAR(MAX) = N'';

-- 1. Localitza l'últim backup FULL vàlid (no copy-only)
SELECT TOP (1)
    @FullBackupSetId   = bs.backup_set_id,
    @FullCheckpointLsn = bs.checkpoint_lsn,
    @FullLastLsn       = bs.last_lsn
FROM msdb.dbo.backupset AS bs
WHERE bs.database_name = @DatabaseName
  AND bs.type = 'D'
  AND bs.is_copy_only = 0
ORDER BY bs.backup_finish_date DESC, bs.backup_set_id DESC;

IF @FullBackupSetId IS NULL
BEGIN
    SELECT
        @DatabaseName AS database_name,
        N'NO_FULL_BACKUP_FOUND' AS step_type,
        N'-- No s''ha trobat cap backup FULL (no copy-only) a msdb.dbo.backupset per a aquesta base de dades.' AS restore_command;
    RETURN;
END;

-- 2. Localitza l'últim DIFF posterior vinculat al FULL (si existeix)
SELECT TOP (1)
    @DiffBackupSetId = bs.backup_set_id,
    @BaseLastLsn     = bs.last_lsn
FROM msdb.dbo.backupset AS bs
WHERE bs.database_name = @DatabaseName
  AND bs.type = 'I'
  AND bs.is_copy_only = 0
  AND bs.database_backup_lsn = @FullCheckpointLsn
  AND bs.backup_set_id > @FullBackupSetId
ORDER BY bs.backup_finish_date DESC, bs.backup_set_id DESC;

IF @BaseLastLsn IS NULL
    SET @BaseLastLsn = @FullLastLsn;

-- 3. Construeix clàusules MOVE si s'han especificat rutes noves
IF @NewDataPath IS NOT NULL OR @NewLogPath IS NOT NULL
BEGIN
    SELECT @MoveClauses = (
        SELECT
            N', MOVE ' + QUOTENAME(bf.logical_name, '''')
            + N' TO '
            + QUOTENAME(
                CASE
                    WHEN bf.file_type = 'L' AND @NewLogPath IS NOT NULL
                        THEN @NewLogPath + RIGHT(bf.physical_name, CHARINDEX(N'\', REVERSE(bf.physical_name) + N'\') - 1)
                    WHEN bf.file_type <> 'L' AND @NewDataPath IS NOT NULL
                        THEN @NewDataPath + RIGHT(bf.physical_name, CHARINDEX(N'\', REVERSE(bf.physical_name) + N'\') - 1)
                    ELSE bf.physical_name
                END,
                ''''
            )
        FROM msdb.dbo.backupfile AS bf
        WHERE bf.backup_set_id = @FullBackupSetId
        ORDER BY bf.file_number
        FOR XML PATH(''), TYPE
    ).value('.', 'NVARCHAR(MAX)');
END;

-- 4. Retorna la cadena completa de restauració ordenada per LSN
;WITH BackupChain AS (
    -- FULL
    SELECT
        1                   AS step_order,
        N'FULL'             AS backup_type,
        bs.backup_set_id,
        bs.media_set_id,
        bs.backup_start_date,
        bs.backup_finish_date,
        bs.first_lsn,
        bs.last_lsn
    FROM msdb.dbo.backupset AS bs
    WHERE bs.backup_set_id = @FullBackupSetId

    UNION ALL

    -- DIFF (opcional)
    SELECT
        2                   AS step_order,
        N'DIFF'             AS backup_type,
        bs.backup_set_id,
        bs.media_set_id,
        bs.backup_start_date,
        bs.backup_finish_date,
        bs.first_lsn,
        bs.last_lsn
    FROM msdb.dbo.backupset AS bs
    WHERE bs.backup_set_id = @DiffBackupSetId

    UNION ALL

    -- LOGs posteriors al FULL/DIFF en ordre estricte d'LSN
    SELECT
        3                   AS step_order,
        N'LOG'              AS backup_type,
        bs.backup_set_id,
        bs.media_set_id,
        bs.backup_start_date,
        bs.backup_finish_date,
        bs.first_lsn,
        bs.last_lsn
    FROM msdb.dbo.backupset AS bs
    WHERE bs.database_name = @DatabaseName
      AND bs.type = 'L'
      AND bs.is_copy_only = 0
      AND bs.database_backup_lsn = @FullCheckpointLsn
      AND bs.last_lsn > @BaseLastLsn
),
MediaDevices AS (
    SELECT
        bc.step_order,
        bc.backup_type,
        bc.backup_set_id,
        bc.backup_start_date,
        bc.backup_finish_date,
        bc.first_lsn,
        bc.last_lsn,
        STUFF((
            SELECT N', DISK = ' + QUOTENAME(bmf.physical_device_name, '''')
            FROM msdb.dbo.backupmediafamily AS bmf
            WHERE bmf.media_set_id = bc.media_set_id
            ORDER BY bmf.family_sequence_number
            FOR XML PATH(''), TYPE
        ).value('.', 'NVARCHAR(MAX)'), 1, 2, N'') AS disk_list
    FROM BackupChain AS bc
)
SELECT
    ROW_NUMBER() OVER (ORDER BY md.step_order, md.first_lsn, md.last_lsn, md.backup_set_id) AS seq_no,
    @DatabaseName                                                                           AS database_name,
    md.backup_type,
    md.backup_finish_date,
    md.first_lsn,
    md.last_lsn,
    CASE
        WHEN md.backup_type = N'FULL' THEN
            N'RESTORE DATABASE ' + QUOTENAME(@DatabaseName)
            + N' FROM ' + md.disk_list
            + N' WITH NORECOVERY, STATS = ' + CAST(@StatsInterval AS NVARCHAR(10))
            + ISNULL(@MoveClauses, N'') + N';'
        WHEN md.backup_type = N'DIFF' THEN
            N'RESTORE DATABASE ' + QUOTENAME(@DatabaseName)
            + N' FROM ' + md.disk_list
            + N' WITH NORECOVERY, STATS = ' + CAST(@StatsInterval AS NVARCHAR(10)) + N';'
        ELSE
            N'RESTORE LOG ' + QUOTENAME(@DatabaseName)
            + N' FROM ' + md.disk_list
            + N' WITH NORECOVERY, STATS = ' + CAST(@StatsInterval AS NVARCHAR(10)) + N';'
    END                                                                                     AS restore_command
FROM MediaDevices AS md

UNION ALL

SELECT
    999997 AS seq_no,
    @DatabaseName AS database_name,
    N'TAIL_LOG_TEMPLATE' AS backup_type,
    NULL AS backup_finish_date,
    NULL AS first_lsn,
    NULL AS last_lsn,
    N'-- [ORIGEN - TALL] BACKUP LOG ' + QUOTENAME(@DatabaseName)
    + N' TO DISK = N''<RUTA_TAIL_LOG>.trn'' WITH NO_TRUNCATE, NORECOVERY, COMPRESSION, STATS = '
    + CAST(@StatsInterval AS NVARCHAR(10)) + N';' AS restore_command

UNION ALL

SELECT
    999998 AS seq_no,
    @DatabaseName AS database_name,
    N'TAIL_LOG_RESTORE_TEMPLATE' AS backup_type,
    NULL AS backup_finish_date,
    NULL AS first_lsn,
    NULL AS last_lsn,
    N'-- [DESTI - TALL] RESTORE LOG ' + QUOTENAME(@DatabaseName)
    + N' FROM DISK = N''<RUTA_TAIL_LOG>.trn'' WITH NORECOVERY, STATS = '
    + CAST(@StatsInterval AS NVARCHAR(10)) + N';' AS restore_command

UNION ALL

SELECT
    999999 AS seq_no,
    @DatabaseName AS database_name,
    N'FINAL_RECOVERY_TEMPLATE' AS backup_type,
    NULL AS backup_finish_date,
    NULL AS first_lsn,
    NULL AS last_lsn,
    N'-- [DESTI - POSADA EN PRODUCCIO] RESTORE DATABASE ' + QUOTENAME(@DatabaseName)
    + N' WITH RECOVERY;' AS restore_command
ORDER BY seq_no;
