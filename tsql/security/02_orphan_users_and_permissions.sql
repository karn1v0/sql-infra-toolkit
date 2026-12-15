/*
===============================================================================
 Script:        02_orphan_users_and_permissions.sql
 Descripció:    Auditoria de seguretat a la base de dades actual i a la instància:
                  1. Detecció d'usuaris orfes a la BD actual, excloent usuaris
                     de sistema (dbo, guest, INFORMATION_SCHEMA, sys), usuaris
                     sense login intencionats (authentication_type = 0) i
                     usuaris de bases de dades contingudes.
                  2. Membres de rols d'alt privilegi a nivell de servidor
                     (sysadmin, securityadmin, serveradmin) i BD (db_owner).
 Compatibilitat: SQL Server 2016 a 2022
 Permisos:      VIEW SERVER STATE, VIEW ANY DEFINITION (o membre de securityadmin)
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

/* ============================================================================
   1. USUARIS ORFES A LA BASE DE DADES ACTUAL
   ============================================================================ */
SELECT
    DB_NAME()                                      AS database_name,
    dp.principal_id,
    dp.name                                        AS orphan_user_name,
    dp.type_desc                                   AS user_type,
    dp.authentication_type_desc,
    dp.default_schema_name,
    dp.create_date,
    dp.modify_date,
    dp.sid                                         AS user_sid,
    CASE
        WHEN EXISTS (
            SELECT 1
            FROM sys.server_principals AS sp_name
            WHERE sp_name.name = dp.name
              AND sp_name.type IN ('S', 'U', 'G')
        ) THEN N'LOGIN_EXISTS_WITH_DIFFERENT_SID'
        ELSE N'NO_MATCHING_SERVER_LOGIN'
    END                                            AS orphan_diagnosis
FROM sys.database_principals AS dp
LEFT JOIN sys.server_principals AS sp
    ON dp.sid = sp.sid
WHERE dp.type IN ('S', 'U', 'G')
  AND dp.name NOT IN (N'dbo', N'guest', N'INFORMATION_SCHEMA', N'sys')
  AND dp.authentication_type = 1   -- Només usuaris vinculats a login d'instància (exclou 0=NONE i 2/3=Contained)
  AND dp.sid IS NOT NULL
  AND sp.sid IS NULL
ORDER BY dp.name;

/* ============================================================================
   2. MEMBRES DE ROLS D'ALT PRIVILEGI (SERVIDOR I BASE DE DADES ACTUAL)
   ============================================================================ */
SELECT
    N'SERVER'                                      AS privilege_scope,
    N'INSTANCE'                                    AS target_name,
    sr.name                                        AS role_name,
    mp.name                                        AS member_name,
    mp.type_desc                                   AS member_type,
    mp.is_disabled,
    mp.create_date,
    mp.modify_date
FROM sys.server_role_members AS srm
INNER JOIN sys.server_principals AS sr
    ON srm.role_principal_id = sr.principal_id
INNER JOIN sys.server_principals AS mp
    ON srm.member_principal_id = mp.principal_id
WHERE sr.name IN (N'sysadmin', N'securityadmin', N'serveradmin')

UNION ALL

SELECT
    N'DATABASE'                                    AS privilege_scope,
    DB_NAME()                                      AS target_name,
    dr.name                                        AS role_name,
    mp.name                                        AS member_name,
    mp.type_desc                                   AS member_type,
    CAST(ISNULL(sp.is_disabled, 0) AS BIT)         AS is_disabled,
    mp.create_date,
    mp.modify_date
FROM sys.database_role_members AS drm
INNER JOIN sys.database_principals AS dr
    ON drm.role_principal_id = dr.principal_id
INNER JOIN sys.database_principals AS mp
    ON drm.member_principal_id = mp.principal_id
LEFT JOIN sys.server_principals AS sp
    ON mp.sid = sp.sid
WHERE dr.name = N'db_owner'
  AND mp.name <> N'dbo'
ORDER BY
    privilege_scope DESC,
    role_name,
    member_name;
