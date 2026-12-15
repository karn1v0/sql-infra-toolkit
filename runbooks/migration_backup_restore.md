# Runbook: Migració SQL Server via Backup / Restore (Cadena de Logs)

> **Àmbit:** Migració *side-by-side* de SQL Server 2016 a 2022 amb mínim temps d'indisponibilitat mitjançant pre-restauració `FULL` + `DIFF` + `LOG` (`WITH NORECOVERY`) i *Tail-Log Backup* al tall.  
> **Scripts associats:** `tsql/migrations/01_export_logins_and_sids.sql`, `tsql/migrations/02_generate_restore_chain.sql`, `tsql/maintenance/01_backup_and_restore_progress.sql`.

---

## 1. Pre-migració

### 1.1 Validació de Certificats TDE (si aplica)
Comprova si alguna base de dades fa servir *Transparent Data Encryption* abans d'iniciar cap restauració:

```sql
SELECT
    DB_NAME(dek.database_id) AS database_name,
    dek.encryption_state,
    dek.key_algorithm,
    dek.key_length,
    c.name AS cert_name,
    c.expiry_date
FROM sys.dm_database_encryption_keys AS dek
LEFT JOIN master.sys.certificates AS c
    ON dek.encryptor_thumbprint = c.thumbprint;
```

Si hi ha bases de dades xifrades amb TDE:
1. Exporta el certificat i la clau privada a origen (`BACKUP CERTIFICATE [CertName] TO FILE = N'<RUTA>.cer' WITH PRIVATE KEY (FILE = N'<RUTA>.pvk', ENCRYPTION BY PASSWORD = @CertPassword);`).
2. Crea la *Database Master Key* (DMK) a `master` del destí (si no existeix) i importa el certificat **abans** d'executar el primer `RESTORE DATABASE`.

### 1.2 Exportació de Logins, SIDs, Jobs i Linked Servers
- **Logins i SIDs:** executa `tsql/migrations/01_export_logins_and_sids.sql` a origen i aplica el resultat al destí.
- **Linked Servers:** documenta i replica `sys.servers` (`is_linked = 1`), proveïdors OLE DB/ODBC i mapatges de credencials.
- **SQL Agent Jobs:** exporta els *jobs* des d'SSMS o `dbatools` (`Export-DbaAgentJob`) i crea'ls **deshabilitats** al destí fins a completar el tall.

### 1.3 Optimització de Rendiment (`MAXTRANSFERSIZE` i `BUFFERCOUNT`)
Per accelerar backups i restores de bases de dades grans (> 200 GB), aplica *striping* en múltiples fitxers (ex. 4–8 fitxers) i ajusta:
- `MAXTRANSFERSIZE = 4194304` (4 MB — màxim suportat per SQL Server).
- `BUFFERCOUNT`: regla base segura per començar:
  $$\text{BUFFERCOUNT} = (\text{NumberOfBackupDevices} \times 3) + \text{NumberOfDatabaseVolumes} + 2$$
  *(Controla el consum de memòria fora del Buffer Pool: `BUFFERCOUNT * MAXTRANSFERSIZE`. Ex.: `32 * 4 MB = 128 MB`, o `64 * 4 MB = 256 MB` en servidors amb RAM abundant).*

Plantilla de Backup `FULL` optimitzat (origen):
```sql
BACKUP DATABASE [<DATABASE_NAME>]
TO
    DISK = N'<RUTA_COMPARTIDA>\<DATABASE_NAME>_FULL_01.bak',
    DISK = N'<RUTA_COMPARTIDA>\<DATABASE_NAME>_FULL_02.bak',
    DISK = N'<RUTA_COMPARTIDA>\<DATABASE_NAME>_FULL_03.bak',
    DISK = N'<RUTA_COMPARTIDA>\<DATABASE_NAME>_FULL_04.bak'
WITH
    COMPRESSION,
    CHECKSUM,
    MAXTRANSFERSIZE = 4194304,
    BUFFERCOUNT = 32,
    STATS = 5;
```

### 1.4 Pre-restauració i Protecció de la Cadena d'LSN
1. Executa `tsql/migrations/02_generate_restore_chain.sql` a origen informant `@DatabaseName`, `@NewDataPath` i `@NewLogPath`.
2. Restaura el `FULL`, l'últim `DIFF` i els `LOG` acumulats al destí **sempre `WITH NORECOVERY`**.
3. **CRÍTIC abans del tall:** deshabilita **tots** els *jobs* de backup de log externs (SQL Agent, Veeam, Commvault, Rubrik, NetBackup) sobre les bases de dades a migrar per evitar que un backup no controlat trenqui la cadena d'LSN entre l'últim log restaurat i el *Tail-Log Backup*.

---

## 2. Execució del Tall (Cutover)

### 2.1 Congelació d'Escriptures a Origen
1. Atura els serveis aplicatius i processos ETL que connectin a la base de dades origen.
2. Verifica que no queden transaccions actives (`tsql/diagnostics/02_blocking_and_active_requests.sql`).
3. Força el tancament de connexions residuals posant la BD en `SINGLE_USER` (o `RESTRICTED_USER`):
   ```sql
   USE master;
   ALTER DATABASE [<DATABASE_NAME>] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
   ```

### 2.2 Tail-Log Backup a Origen (`WITH NORECOVERY`)
Deixa la base de dades origen en estat `RESTORING`, garantint que ningú pot escriure-hi res més (*RPO = 0*):
```sql
BACKUP LOG [<DATABASE_NAME>]
TO DISK = N'<RUTA_COMPARTIDA>\<DATABASE_NAME>_TAILLOG.trn'
WITH
    NO_TRUNCATE,
    NORECOVERY,
    COMPRESSION,
    CHECKSUM,
    MAXTRANSFERSIZE = 4194304,
    BUFFERCOUNT = 16,
    STATS = 5;
```

### 2.3 Restauració Final i Posada en Producció al Destí
1. Aplica qualsevol log intermedi pendent + el *Tail-Log Backup*:
   ```sql
   RESTORE LOG [<DATABASE_NAME>]
   FROM DISK = N'<RUTA_COMPARTIDA>\<DATABASE_NAME>_TAILLOG.trn'
   WITH
       NORECOVERY,
       MAXTRANSFERSIZE = 4194304,
       BUFFERCOUNT = 16,
       STATS = 5;
   ```
2. Posa la base de dades `ONLINE` al destí:
   ```sql
   RESTORE DATABASE [<DATABASE_NAME>] WITH RECOVERY;
   ```
3. Monitora el progrés de recuperació amb `tsql/maintenance/01_backup_and_restore_progress.sql`.

### 2.4 Validació Post-Restauració Immediata al Destí
```sql
USE [<DATABASE_NAME>];

-- 1. Actualitza comptadors d'espai de pàgines (recomanat en salt de versió)
DBCC UPDATEUSAGE (0) WITH NO_INFOMSGS;

-- 2. Actualitza estadístiques (especialment crític en migració 2016 -> 2022)
EXEC sp_updatestats;

-- 3. Verifica el nivell de compatibilitat actual abans de decidir pujar-lo
SELECT name, state_desc, compatibility_level, recovery_model_desc
FROM sys.databases
WHERE name = DB_NAME();
```
- Valida usuaris orfes amb `tsql/security/02_orphan_users_and_permissions.sql`.
- Habilita els *jobs* de SQL Agent al destí, apunta les aplicacions/DNS al nou servidor i executa proves funcionals (*smoke tests*).

---

## 3. Pla de Rollback Pas a Pas

> **Condició d'activació:** si les proves funcionals al destí fallen **abans** d'obrir trànsit productiu d'escriptura al nou servidor.

1. **Bloqueja el destí** perquè cap aplicació hi escrigui:
   ```sql
   -- [DESTÍ]
   USE master;
   ALTER DATABASE [<DATABASE_NAME>] SET OFFLINE WITH ROLLBACK IMMEDIATE;
   ```
2. **Recupera la base de dades origen** (que es trobava intacta en estat `RESTORING` després del *Tail-Log Backup*):
   ```sql
   -- [ORIGEN]
   USE master;
   RESTORE DATABASE [<DATABASE_NAME>] WITH RECOVERY;
   ALTER DATABASE [<DATABASE_NAME>] SET MULTI_USER;
   ```
3. **Valida l'estat `ONLINE` a origen:**
   ```sql
   -- [ORIGEN]
   SELECT name, state_desc, user_access_desc
   FROM sys.databases
   WHERE name = N'<DATABASE_NAME>';
   ```
4. **Reactiva** els *jobs* de backup de log a origen i reverteix els canvis de DNS / cadenes de connexió cap a la instància origen.
5. Reinicia els serveis aplicatius i confirma operativa normal.
