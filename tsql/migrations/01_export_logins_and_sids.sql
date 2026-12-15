/*
===============================================================================
 Script:        01_export_logins_and_sids.sql
 Descripció:    Genera sentències CREATE LOGIN llestes per executar a la
                instància destí, preservant obligatòriament:
                  - SID (evita usuaris orfes després de la migració)
                  - password_hash (per a SQL Logins)
                  - DEFAULT_DATABASE i DEFAULT_LANGUAGE
                  - CHECK_POLICY i CHECK_EXPIRATION
                  - Estat DISABLED si el login està deshabilitat a origen
                Exclou logins de sistema (sa, ##%, NT SERVICE\%, NT AUTHORITY\%).
 Compatibilitat: SQL Server 2016 a 2022
 Permisos:      VIEW ANY DEFINITION / CONTROL SERVER (per llegir password_hash)
 Seguretat:     Només lectura. Genera ordres com a text; no executa canvis.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @LoginName SYSNAME = NULL; -- NULL = exporta tots els logins no de sistema

SELECT
    sp.name                                                         AS login_name,
    sp.type_desc                                                    AS login_type,
    sp.is_disabled,
    sp.default_database_name,
    sp.default_language_name,
    CASE
        WHEN sp.type = 'S' THEN
            N'IF SUSER_ID(' + QUOTENAME(sp.name, '''') + N') IS NULL '
            + N'CREATE LOGIN ' + QUOTENAME(sp.name)
            + N' WITH ' + N'PASSWORD' + N' = ' + CONVERT(NVARCHAR(MAX), sl.password_hash, 1) + N' HASHED'
            + N', SID = ' + CONVERT(NVARCHAR(MAX), sp.sid, 1)
            + N', DEFAULT_DATABASE = ' + QUOTENAME(ISNULL(sp.default_database_name, N'master'))
            + N', DEFAULT_LANGUAGE = ' + QUOTENAME(ISNULL(sp.default_language_name, N'us_english'))
            + N', CHECK_EXPIRATION = ' + CASE WHEN sl.is_expiration_checked = 1 THEN N'ON' ELSE N'OFF' END
            + N', CHECK_POLICY = ' + CASE WHEN sl.is_policy_checked = 1 THEN N'ON' ELSE N'OFF' END
            + N';'
            + CASE
                  WHEN sp.is_disabled = 1
                      THEN CHAR(13) + CHAR(10) + N'ALTER LOGIN ' + QUOTENAME(sp.name) + N' DISABLE;'
                  ELSE N''
              END
        WHEN sp.type IN ('U', 'G') THEN
            N'IF SUSER_ID(' + QUOTENAME(sp.name, '''') + N') IS NULL '
            + N'CREATE LOGIN ' + QUOTENAME(sp.name) + N' FROM WINDOWS'
            + N' WITH DEFAULT_DATABASE = ' + QUOTENAME(ISNULL(sp.default_database_name, N'master'))
            + N', DEFAULT_LANGUAGE = ' + QUOTENAME(ISNULL(sp.default_language_name, N'us_english'))
            + N';'
            + CASE
                  WHEN sp.is_disabled = 1
                      THEN CHAR(13) + CHAR(10) + N'ALTER LOGIN ' + QUOTENAME(sp.name) + N' DISABLE;'
                  ELSE N''
              END
    END                                                             AS create_login_tsql
FROM sys.server_principals AS sp
LEFT JOIN sys.sql_logins AS sl
    ON sp.principal_id = sl.principal_id
WHERE sp.type IN ('S', 'U', 'G')
  AND sp.name <> N'sa'
  AND sp.name NOT LIKE N'##%'
  AND sp.name NOT LIKE N'NT SERVICE\%'
  AND sp.name NOT LIKE N'NT AUTHORITY\%'
  AND (@LoginName IS NULL OR sp.name = @LoginName)
ORDER BY
    sp.type_desc,
    sp.name;
