# Runbook: Migració SQL Server via Distributed Availability Groups (DAG)

> [!CAUTION]
> **PUNT DE NO RETORN EN UPGRADES DE VERSIÓ (SQL Server 2016 → 2022):**  
> Un Distributed Availability Group permet replicar d'una versió inferior (ex. SQL 2016) cap a una versió superior (ex. SQL 2022), **però MAI a la inversa**. Un cop el *Forwarder* (SQL 2022) passa a rol `PRIMARY`, la base de dades actualitza la seva estructura interna a la versió 2022 i **no és possible fer *failback* cap a SQL 2016 via DAG**. Abans d'executar el tall, confirma que el pla de contingència està aprovat per negoci.

> **Àmbit:** Migració amb temps de tall mínim (segons/minuts) entre dos clústers/instàncies independents amb Always On Availability Groups.  
> **Script de monitoratge associat:** `tsql/migrations/03_monitor_dag_sync_and_lsn.sql`.

---

## 1. Prerequisits d'Arquitectura

1. **Availability Groups subjacents:**
   - **AG1 (Origen):** AG existent a SQL 2016 amb el seu *Listener* (`<LISTENER_AG1>`) operatiu.
   - **AG2 (Destí):** AG nou a SQL 2022 amb el seu *Listener* (`<LISTENER_AG2>`), inicialment **sense bases de dades** (es poblà via seeding del DAG).
2. **Endpoints de Mirroring / Always On (Port TCP `5022`):**
   - Verificats en estat `STARTED` a tots els nodes d'ambdós AGs (`03_monitor_dag_sync_and_lsn.sql`).
   - Connectivitat bidireccional oberta per firewall al port `5022` entre els *Listeners* / nodes primaris d'AG1 i AG2 (validar amb `powershell/diagnostics/Test-SqlNodeReadiness.ps1`).
3. **Autenticació i permisos `CONNECT` entre Endpoints:**
   - **Mateix domini AD:** garanteix comptes de servei amb SPNs vàlids i atorga permís `GRANT CONNECT ON ENDPOINT::[Hadr_endpoint] TO [<DOMINI\compte_servei>];` en sentit creuat.
   - **Dominis diferents / sense relació de confiança:** utilitza autenticació basada en certificats als endpoints d'ambdós AGs.
4. **Estratègia de Seeding (`SEEDING_MODE = MANUAL` recomanat per a BDs grans):**
   - Per a bases de dades grans (> 200 GB) o enllaços WAN, utilitza **`SEEDING_MODE = MANUAL`** (pre-restauració `FULL` + `LOG` `WITH NORECOVERY` al *Forwarder* abans d'unir el DAG) per evitar saturar la xarxa, el log de transaccions a origen i el *TempDB* / E/S durant un *Automatic Seeding* prolongat.
5. **Certificats TDE i Logins:** importa certificats TDE (si aplica) i executa `tsql/migrations/01_export_logins_and_sids.sql` a totes les rèpliques d'AG2 abans del tall.

---

## 2. Creació i Unió del Distributed Availability Group

### 2.1 Crear el DAG al Global Primary (Primary d'AG1 — Origen)
```sql
-- [GLOBAL PRIMARY - AG1 (SQL 2016)]
CREATE AVAILABILITY GROUP [<DAG_NAME>]
WITH (DISTRIBUTED)
AVAILABILITY GROUP ON
    '<AG1_NAME>' WITH (
        LISTENER_URL = 'TCP://<LISTENER_AG1_FQDN>:5022',
        AVAILABILITY_MODE = ASYNCHRONOUS_COMMIT,
        FAILOVER_MODE = MANUAL,
        SEEDING_MODE = MANUAL -- Canviar a AUTOMATIC només per a BDs petites/mitjanes
    ),
    '<AG2_NAME>' WITH (
        LISTENER_URL = 'TCP://<LISTENER_AG2_FQDN>:5022',
        AVAILABILITY_MODE = ASYNCHRONOUS_COMMIT,
        FAILOVER_MODE = MANUAL,
        SEEDING_MODE = MANUAL
    );
```

### 2.2 Unir el Forwarder al DAG (Primary d'AG2 — Destí)
```sql
-- [FORWARDER - AG2 (SQL 2022)]
ALTER AVAILABILITY GROUP [<DAG_NAME>]
JOIN
AVAILABILITY GROUP ON
    '<AG1_NAME>' WITH (
        LISTENER_URL = 'TCP://<LISTENER_AG1_FQDN>:5022',
        AVAILABILITY_MODE = ASYNCHRONOUS_COMMIT,
        FAILOVER_MODE = MANUAL,
        SEEDING_MODE = MANUAL
    ),
    '<AG2_NAME>' WITH (
        LISTENER_URL = 'TCP://<LISTENER_AG2_FQDN>:5022',
        AVAILABILITY_MODE = ASYNCHRONOUS_COMMIT,
        FAILOVER_MODE = MANUAL,
        SEEDING_MODE = MANUAL
    );
```

> **Si fas `SEEDING_MODE = MANUAL`:** restaura el backup `FULL` i els `LOG` `WITH NORECOVERY` al *Forwarder* (AG2) i, si AG2 té secundàries, uneix-les també; tot seguit el DAG començarà a rebre blocs de log automàticament. Monitora l'estat i les cues amb `tsql/migrations/03_monitor_dag_sync_and_lsn.sql`.

---

## 3. Seqüència Exacta de Tall amb Zero Pèrdua de Dades (RPO = 0)

Executa els passos següents **en ordre estricte**:

### Pas 1: Canviar el DAG a `SYNCHRONOUS_COMMIT`
Executa a **ambdós** (*Global Primary* i *Forwarder*):
```sql
-- [GLOBAL PRIMARY i FORWARDER]
ALTER AVAILABILITY GROUP [<DAG_NAME>]
MODIFY AVAILABILITY GROUP ON
    '<AG1_NAME>' WITH (
        LISTENER_URL = 'TCP://<LISTENER_AG1_FQDN>:5022',
        AVAILABILITY_MODE = SYNCHRONOUS_COMMIT,
        FAILOVER_MODE = MANUAL,
        SEEDING_MODE = MANUAL
    ),
    '<AG2_NAME>' WITH (
        LISTENER_URL = 'TCP://<LISTENER_AG2_FQDN>:5022',
        AVAILABILITY_MODE = SYNCHRONOUS_COMMIT,
        FAILOVER_MODE = MANUAL,
        SEEDING_MODE = MANUAL
    );
```

### Pas 2: Validar sincronització d'LSN abans d'aturar el trànsit
Executa `tsql/migrations/03_monitor_dag_sync_and_lsn.sql` al *Global Primary* i al *Forwarder*.  
Confirma que:
- `log_send_queue_kb = 0`
- `last_hardened_lsn` coincideix entre *Global Primary* i *Forwarder* (`LSN_SYNCED_ZERO_DATA_LOSS_READY`).

### Pas 3: Aturar escriptures i degradar el Global Primary a `SECONDARY`
1. Atura els serveis aplicatius / *jobs* que escriuen contra `<LISTENER_AG1>`.
2. Executa al **Global Primary (AG1)**:
   ```sql
   -- [GLOBAL PRIMARY - AG1]
   ALTER AVAILABILITY GROUP [<DAG_NAME>] SET (ROLE = SECONDARY);
   ```
   Aquesta ordre bloqueja noves transaccions d'escriptura a AG1 i buida qualsevol bloc pendent cap al *Forwarder*.

### Pas 4: Reverificació obligatòria d'LSN idèntics
Torna a executar `tsql/migrations/03_monitor_dag_sync_and_lsn.sql` en ambdós nodes i verifica que **`last_hardened_lsn`** i **`end_of_log_lsn`** són **exactament idèntics** a *Global Primary* i *Forwarder*, i que `log_send_queue_kb = 0`.  
*No avancis al Pas 5 si hi ha cap diferència d'LSN.*

### Pas 5: Promocionar el Forwarder (AG2) a Primary
Executa al **Forwarder (AG2 — SQL 2022)**:
```sql
-- [FORWARDER - AG2 (SQL 2022)]
ALTER AVAILABILITY GROUP [<DAG_NAME>] FORCE_FAILOVER_ALLOW_DATA_LOSS;
```

> [!NOTE]
> **Per què és obligatòria la sintaxi `FORCE_FAILOVER_ALLOW_DATA_LOSS` tot i tenir pèrdua zero?**  
> En els Distributed Availability Groups, SQL Server no implementa un *failover* planificat automàtic (`FAILOVER`) perquè el DAG no està controlat per un únic clúster WSFC comú entre AG1 i AG2. L'única comanda suportada per Microsoft per promocionar el *Forwarder* és `FORCE_FAILOVER_ALLOW_DATA_LOSS`. La garantia real de **pèrdua zero (RPO = 0)** l'obtenim gràcies als passos 1–4 (`SYNCHRONOUS_COMMIT` + `SET (ROLE = SECONDARY)` a origen + verificació d'igualtat exacta de `last_hardened_lsn`).

### Pas 6: Tasques Post-Tall
1. **Eliminar el DAG** un cop AG2 és `PRIMARY` i estable (executar a **AG2** i després a **AG1**):
   ```sql
   -- [AG2 i AG1]
   DROP AVAILABILITY GROUP [<DAG_NAME>];
   ```
2. **Reapuntar aplicacions i DNS:** actualitza àlies DNS / cadenes de connexió cap a `<LISTENER_AG2>` i verifica connexions Kerberos amb `tsql/security/01_kerberos_and_connections.sql`.
3. **Actualitzar estadístiques** (crític després del salt de versió SQL 2016 → 2022):
   ```sql
   USE [<DATABASE_NAME>];
   EXEC sp_updatestats;
   ```
4. **Validar Query Store i nivell de compatibilitat:**
   - Comprova que Query Store està en mode `READ_WRITE` i monitora regressions amb `tsql/performance/01_query_store_regressions.sql`.
   - Mantén temporalment el `compatibility_level` original durant l'estabilització inicial i planifica la pujada a `160` (SQL 2022) un cop capturada la línia base de plans.
5. **Habilitar backups i SQL Agent Jobs** sobre AG2 i confirmar salut de sincronització interna d'AG2 amb `tsql/alwayson/check_ag_sync_health.sql`.
