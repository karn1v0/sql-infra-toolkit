/*
===============================================================================
 Script:        01_kerberos_and_connections.sql
 Descripció:    Auditoria de connexions actives a SQL Server:
                  1. Resum agrupat per auth_scheme (KERBEROS/NTLM/SQL),
                     net_transport, encrypt_option i client_net_address.
                  2. Detall de connexions destacant autenticació NTLM o
                     connexions sense xifrat TLS (encrypt_option = 'FALSE').
 Compatibilitat: SQL Server 2016 a 2022
 Permisos:      VIEW SERVER STATE
 Seguretat:     Només lectura. Usa READ UNCOMMITTED per evitar bloquejos.
===============================================================================
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

-- Paràmetres configurables
DECLARE @OnlyAlerts BIT = 0; -- 1 = mostra només connexions NTLM o sense xifrat

/* ============================================================================
   1. RESUM AGRUPAT PER AUTH_SCHEME, TRANSPORT, XIFRAT I ORIGEN
   ============================================================================ */
SELECT
    c.auth_scheme,
    c.net_transport,
    c.encrypt_option,
    c.client_net_address,
    COUNT(*)                                       AS active_connections,
    CASE
        WHEN c.auth_scheme = N'NTLM' AND c.encrypt_option = N'FALSE' THEN N'ALERT_NTLM_AND_UNENCRYPTED'
        WHEN c.auth_scheme = N'NTLM'                                 THEN N'ALERT_NTLM_FALLBACK'
        WHEN c.encrypt_option = N'FALSE' AND c.net_transport <> N'Shared memory' THEN N'ALERT_UNENCRYPTED'
        ELSE N'OK'
    END                                            AS security_status
FROM sys.dm_exec_connections AS c
INNER JOIN sys.dm_exec_sessions AS s
    ON c.session_id = s.session_id
WHERE s.is_user_process = 1
GROUP BY
    c.auth_scheme,
    c.net_transport,
    c.encrypt_option,
    c.client_net_address
ORDER BY
    CASE
        WHEN c.auth_scheme = N'NTLM' THEN 1
        WHEN c.encrypt_option = N'FALSE' THEN 2
        ELSE 3
    END,
    active_connections DESC;

/* ============================================================================
   2. DETALL DE CONNEXIONS ACTIVES (DESTACANT NTLM I SENSE XIFRAT)
   ============================================================================ */
SELECT
    c.session_id,
    s.login_name,
    s.nt_domain,
    s.nt_user_name,
    s.host_name,
    s.program_name,
    DB_NAME(s.database_id)                         AS database_name,
    c.auth_scheme,
    c.net_transport,
    c.protocol_type,
    c.encrypt_option,
    c.client_net_address,
    c.local_net_address,
    c.local_tcp_port,
    c.connect_time,
    CASE
        WHEN c.auth_scheme = N'NTLM' AND c.encrypt_option = N'FALSE' THEN N'ALERT_NTLM_AND_UNENCRYPTED'
        WHEN c.auth_scheme = N'NTLM'                                 THEN N'ALERT_NTLM_FALLBACK'
        WHEN c.encrypt_option = N'FALSE' AND c.net_transport <> N'Shared memory' THEN N'ALERT_UNENCRYPTED'
        ELSE N'OK'
    END                                            AS security_status
FROM sys.dm_exec_connections AS c
INNER JOIN sys.dm_exec_sessions AS s
    ON c.session_id = s.session_id
WHERE s.is_user_process = 1
  AND (
        @OnlyAlerts = 0
        OR c.auth_scheme = N'NTLM'
        OR (c.encrypt_option = N'FALSE' AND c.net_transport <> N'Shared memory')
      )
ORDER BY
    CASE
        WHEN c.auth_scheme = N'NTLM' AND c.encrypt_option = N'FALSE' THEN 1
        WHEN c.auth_scheme = N'NTLM'                                 THEN 2
        WHEN c.encrypt_option = N'FALSE'                             THEN 3
        ELSE 4
    END,
    c.connect_time DESC;
