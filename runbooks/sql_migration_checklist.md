# Runbook: Checklist de Migració de SQL Server

> **Àmbit:** Migracions *side-by-side* o actualitzacions d'instàncies SQL Server (2016 a 2022) en entorns productius.  
> **Principi operatiu:** Cap pas destructiu sense còpia de seguretat verificada i pla de *rollback* documentat.

---

## 1. Pre-migració (Preparació i Auditoria)

### 1.1 Infraestructura i Sistema Destí
- [ ] Executar `powershell/diagnostics/Test-SqlNodeReadiness.ps1` contra tots els nodes destí (DNS directe/invers, ports SQL/Always On, SPNs Kerberos i pla d'energia *High Performance*).
- [ ] Validar configuració de memòria (`max server memory`), `MAXDOP`, `cost threshold for parallelism`, `Instant File Initialization` i `Lock Pages in Memory`.
- [ ] Verificar la configuració de `TempDB` (nombre de fitxers alineat amb nuclis, mides idèntiques i creixement fix).
- [ ] Comprovar espai lliure i rendiment d'emmagatzematge amb `tsql/storage/check_space_and_vlfs.sql`.

### 1.2 Seguretat, Logins i Usuaris Orfenats
- [ ] **Auditoria d'usuaris orfenats** a cada base de dades origen (`sys.database_principals` sense correspondència de SID a `sys.server_principals`).
- [ ] **Exportació de Logins i SIDs** (SQL i Windows), rols de servidor i permisos a nivell d'instància (ex. `sp_help_revlogin` o `dbatools` `Export-DbaLogin`).
- [ ] **Certificats, claus mestres (SMK/DMK) i TDE:** exportar certificats i claus privades amb contrasenya desada en gestor de secrets.
- [ ] **Linked Servers i credencials:** inventariar tots els `sys.servers` (`is_linked = 1`), proveïdors OLE DB/ODBC necessaris i mapatges d'autenticació.
- [ ] **SQL Server Agent:** inventariar *jobs*, operadors, alertes, *proxies* i configuració de *Database Mail*.

### 1.3 Base de Dades, Compatibilitat i Rendiment Base
- [ ] Documentar el **nivell de compatibilitat** (`compatibility_level`) actual de cada base de dades i decidir si es manté durant el tall inicial per evitar regressions sobtades del *Cardinality Estimator*.
- [ ] **Query Store:** verificar que està habilitat en mode `READ_WRITE` a origen (si aplica) o preparar-lo a destí per capturar la línia base de plans d'execució abans de pujar el nivell de compatibilitat.
- [ ] Capturar línia base de salut, *Wait Stats* i latència d'E/S amb `tsql/diagnostics/01_instance_health_overview.sql`.
- [ ] Verificar la integritat prèvia de les bases de dades origen (`DBCC CHECKDB`) i l'últim backup `FULL` vàlid.
- [ ] Validar el pla de *rollback* (temps màxim de retorn, procediment de reconnexió d'aplicacions i congelació d'escriptures).

---

## 2. Tall / Execució (Finestra de Migració)

- [ ] **Congelació d'aplicacions:** aturar serveis d'aplicació, *jobs* de SQL Agent i processos ETL que escriguin a les bases de dades origen.
- [ ] Verificar absència de transaccions actives o bloquejos pendents amb `tsql/diagnostics/02_blocking_and_active_requests.sql`.
- [ ] Posar les bases de dades origen en mode `READ_ONLY` o `RESTRICTED_USER` per garantir zero pèrdua de dades (*RPO = 0*).
- [ ] Executar el **Tail-Log Backup** (`BACKUP LOG ... WITH NORECOVERY`) o completar el *failover* controlat d'Always On / Log Shipping.
- [ ] Restaurar / recuperar les bases de dades a la instància destí (`WITH RECOVERY`) i verificar que passen a estat `ONLINE`.
- [ ] Si aplica Always On, unir les rèpliques secundàries i validar sincronització amb `tsql/alwayson/check_ag_sync_health.sql`.
- [ ] Aplicar logins, permisos, *Linked Servers*, *jobs* d'Agent i resoldre possibles usuaris orfenats (`ALTER USER ... WITH LOGIN = ...`).
- [ ] Confirmar el nivell de compatibilitat acordat i l'estat del **Query Store**.
- [ ] Actualitzar cadenes de connexió / àlies DNS / Listener i executar proves funcionals (*smoke tests*) amb l'equip d'aplicació.

---

## 3. Post-migració (Estabilització i Validació)

### 3.1 Integritat i Estadístiques
- [ ] Executar **`UPDATE STATISTICS`** (preferiblement amb `FULLSCAN` en taules crítiques o `sp_updatestats`) després d'un canvi de versió de motor SQL Server.
- [ ] Executar **`DBCC CHECKDB (...) WITH DATA_PURITY, NO_INFOMSGS, ALL_ERRORMSGS`** sobre totes les bases de dades migrades per validar integritat estructural i de dades.
- [ ] Reconstruir o reorganitzar índexs amb fragmentació crítica si la finestra ho permet, i revisar el recompte de VLFs amb `tsql/storage/check_space_and_vlfs.sql`.

### 3.2 Seguretat i Connectivitat (SPN / Kerberos)
- [ ] Validar l'autenticació **Kerberos** de les connexions entrants:
  ```sql
  SELECT auth_scheme, COUNT(*) AS connections
  FROM sys.dm_exec_connections
  GROUP BY auth_scheme;
  ```
- [ ] Confirmar que no hi ha fallades inesperades d'autenticació (`NTLM` en lloc de `KERBEROS`) ni errors de doble salt (*double-hop*) en *Linked Servers*.
- [ ] Reexecutar `Test-SqlNodeReadiness.ps1` si s'han modificat SPNs o registres DNS durant el tall.

### 3.3 Monitoratge de Rendiment i Regressions de Plans
- [ ] Monitorar regressions de plans d'execució a través de **Query Store** (*Regressed Queries* i *Top Resource Consuming Queries*); aplicar *Force Plan* temporalment si alguna consulta crítica empitjora.
- [ ] Revisar bloquejos i consum de TempDB en càrrega real amb `tsql/diagnostics/02_blocking_and_active_requests.sql`.
- [ ] Comparar *Wait Stats*, PLE i latència de disc respecte a la línia base pre-migració (`tsql/diagnostics/01_instance_health_overview.sql`).
- [ ] Habilitar i verificar la política de còpies de seguretat (`FULL`, `DIFF`, `LOG`) i les alertes de monitoratge a la nova instància.
- [ ] Documentar el tancament del tall, incidències detectades i planificar la pujada controlada del `compatibility_level` un cop estabilitzada la càrrega.
