# sql-infra-toolkit

Conjunt d'scripts de diagnòstic, automatització i *runbooks* operatius per a **SQL Server (2016–2022, amb SQL Server 2022 com a estàndard operatiu actual, i preparat per al salt a SQL Server 2025)**, **Windows Server** i **RHEL**, pensats per a entorns crítics 24x7.

## Principis de Seguretat

- **Zero dades sensibles o *hardcodejades*:** tots els scripts són parametritzats. No incloguis mai contrasenyes, tokens, IPs privades ni dades de producció en aquest repositori.
- **Execució no bloquejant:** tots els scripts T-SQL de diagnòstic operen en mode només lectura i estableixen `SET NOCOUNT ON;` i `SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;` per evitar bloquejos en producció.
- **Control de qualitat automatitzat (CI):** `.github/workflows/lint.yml` valida automàticament `PSScriptAnalyzer`, `sqlfluff` (dialecte `tsql`) i escaneja secrets o IPs privades RFC 1918 (`10.x.x.x`, `172.16-31.x.x`, `192.168.x.x`).
- **Fitxers exclosos:** `.gitignore` exclou `.env`, `*.log`, `*.csv`, `*.json`, `*.bak`, `*.trn`, `*.xel` i `tmp/`.

---

## Índex Complet del Toolkit

| Ruta | Compatibilitat | Cas d'ús principal |
| :--- | :--- | :--- |
| `tsql/diagnostics/01_instance_health_overview.sql` | SQL Server 2016–2025 | Resum executiu: versió/edició, cicle de vida (EOL 2016 → 2022 operacional → 2025), memòria vs Max Server Memory, PLE, Wait Stats, latència E/S i `sys.dm_os_memory_history` (2025). |
| `tsql/diagnostics/02_blocking_and_active_requests.sql` | SQL Server 2016–2025 | Identificació de *Head Blocker*, cadena de bloquejos, SQL exacte, pla d'execució i consum de TempDB. |
| `tsql/diagnostics/03_modern_features_and_2025_readiness.sql` | SQL Server 2016–2025 | Auditoria de funcions 2019/2022 i *readiness* per a 2025: `compatibility_level`, Query Store, RCSI, ADR, Optimized Locking, IQP (`PSP`/`OPPO`/Feedback), ZSTD i TempDB Resource Governor. |
| `tsql/performance/01_query_store_regressions.sql` | SQL Server 2016–2022 | Detecció de regressions de durada, CPU i lectures lògiques a Query Store comparant finestra recent vs línia base. |
| `tsql/performance/02_top_resource_consumers.sql` | SQL Server 2016–2022 | Top consultes consumidores a la *plan cache* ordenables per `CPU`, `IO` o `DURATION` amb `query_hash`. |
| `tsql/performance/03_missing_and_unused_indexes.sql` | SQL Server 2016–2022 | Auditoria d'índexs faltants per impacte ponderat i índexs no utilitzats amb sobrecost d'escriptura (amb avís d'*uptime*). |
| `tsql/performance/04_tempdb_contention_and_usage.sql` | SQL Server 2016–2025 | Contenció `PAGELATCH_*` en pàgines PFS/GAM/SGAM, estat del Version Store, top sessions, layout de fitxers, Metadata Memory-Optimized (2019+) i governança TempDB (2025). |
| `tsql/alwayson/check_ag_sync_health.sql` | SQL Server 2016–2022 | Monitoratge Always On AG: rols, estat de sincronització, cues `log_send`/`redo` i estimació real d'RPO/RTO. |
| `tsql/storage/check_space_and_vlfs.sql` | SQL Server 2016 SP2–2022 | Espai lliure intern per fitxer (`FILEPROPERTY`) per avaluar creixement/UNMAP i recompte de VLFs (`sys.dm_db_log_info`). |
| `tsql/security/01_kerberos_and_connections.sql` | SQL Server 2016–2022 | Auditoria de connexions actives per `auth_scheme` (KERBEROS/NTLM), transport i xifrat TLS. |
| `tsql/security/02_orphan_users_and_permissions.sql` | SQL Server 2016–2022 | Detecció d'usuaris orfes (excloent sistema, *loginless* i BDs contingudes) i membres de rols d'alt privilegi. |
| `tsql/maintenance/01_backup_and_restore_progress.sql` | SQL Server 2016–2022 | Compliment d'últim backup `FULL`/`DIFF`/`LOG` (alerta >24h en mode `FULL`) i progrés/ETA de backups, restores i `DBCC`. |
| `tsql/maintenance/02_agent_jobs_and_dbmail.sql` | SQL Server 2016–2022 | Errors recents de SQL Agent, jobs actius per sobre de la seva durada mitjana històrica i resum de Database Mail. |
| `tsql/migrations/01_export_logins_and_sids.sql` | SQL Server 2016–2022 | Genera sentències `CREATE LOGIN` preservant SID, `password_hash`, BD/idioma per defecte i `CHECK_POLICY`/`CHECK_EXPIRATION`. |
| `tsql/migrations/02_generate_restore_chain.sql` | SQL Server 2016–2022 | Genera la cadena completa `RESTORE DATABASE`/`LOG` (`FULL` + `DIFF` + `LOG` per LSN) amb `MOVE` opcional i plantilla de *Tail-Log*. |
| `tsql/migrations/03_monitor_dag_sync_and_lsn.sql` | SQL Server 2016–2022 | Monitoratge de Distributed AG: endpoints, cues send/redo, paritat exacta de `last_hardened_lsn`/`end_of_log_lsn` i progrés de *seeding*. |
| `powershell/diagnostics/Test-SqlNodeReadiness.ps1` | Windows PS 5.1 / PS 7+ | Validació de node: DNS directe/invers, TCP 1433 i 5022, SPNs Kerberos (`setspn -L`) i pla d'energia *High Performance*. |
| `powershell/admin/Get-SqlInventoryAudit.ps1` | Windows PS 5.1 / PS 7+ | Inventari SQL Server sense `dbatools` (versió, CU, cicle de vida 2016–2025, memòria, MAXDOP, CTFP, IFI, LPIM, TempDB Metadata Opt. i Backup Compression) en `[PSCustomObject]`. |
| `powershell/admin/Test-StorageUnmap.ps1` | Windows PS 5.1 / PS 7+ | Auditoria d'emmagatzematge: `DisableDeleteNotify` (NTFS/ReFS), mida de clúster 64 KB dels volums i tipus de disc via CIM. |
| `linux/rhel/check_rhel_db_readiness.sh` | RHEL 8 / 9 (Bash) | Auditoria de només lectura: `tuned-adm`, `vm.swappiness`/`vm.dirty_*`, THP, `ulimit -n`, schedulers I/O i `iostat`. |
| `linux/rhel/cheatsheet_rhel_troubleshooting.md` | RHEL 8 / 9 | Referència ràpida de diagnòstic en calent: xarxa (`ss`, `tcpdump`, `nmcli`), CPU/I/O/RAM i `systemd`/`journalctl`. |
| `runbooks/sql_migration_checklist.md` | SQL Server 2016–2022 | Checklist tècnic general dividit en Pre-migració, Tall/Execució i Post-migració. |
| `runbooks/migration_backup_restore.md` | SQL Server 2016–2022 | Runbook detallat de migració per Backup/Restore amb cadena de logs, `MAXTRANSFERSIZE`/`BUFFERCOUNT`, *Tail-Log* i rollback. |
| `runbooks/migration_distributed_ag.md` | SQL Server 2016–2025 | Runbook detallat de migració via Distributed Availability Group (DAG): punt de no retorn, plantilles i seqüència de tall RPO = 0. |
| `runbooks/upgrade_2019_2022_to_2025.md` | SQL Server 2019/2022 → 2025 | Runbook de preparació i salt a SQL Server 2025: auditoria TLS/PBKDF2, pujada controlada a Compat Level 170, TempDB Resource Governor, ADR + Optimized Locking, OPPO i backups ZSTD/secundàries AG. |

---

## Guia Ràpida d'Execució Segura

### 1. Scripts T-SQL (`tsql/`)
- Ajusta les variables `DECLARE` a la capçalera segons la finestra o filtre desitjat i executa l'script en mode lectura.
- Els scripts d'àmbit de base de dades (`01_query_store_regressions.sql`, `03_missing_and_unused_indexes.sql`, `02_orphan_users_and_permissions.sql`) s'han d'executar en el context de la base de dades objectiu (`USE <DB>;`).
- Exemple amb `sqlcmd`:
  ```powershell
  sqlcmd -S "<INSTANCIA_SQL>" -E -d master -i ".\tsql\diagnostics\01_instance_health_overview.sql"
  ```

### 2. Scripts PowerShell (`powershell/`)
```powershell
# Validació de node SQL/Always On
.\powershell\diagnostics\Test-SqlNodeReadiness.ps1 -ComputerName "<FQDN_NODE>" -SqlPort 1433 | Format-Table -AutoSize

# Inventari d'instància SQL Server (exportable a CSV dins de tmp/)
.\powershell\admin\Get-SqlInventoryAudit.ps1 -SqlInstance "<INSTANCIA_SQL>" | Format-List

# Validació d'emmagatzematge (UNMAP/TRIM, clúster 64 KB i discs)
.\powershell\admin\Test-StorageUnmap.ps1 | Format-Table -AutoSize
```

### 3. Mòdul RHEL (`linux/rhel/`)
```bash
chmod +x ./linux/rhel/check_rhel_db_readiness.sh
./linux/rhel/check_rhel_db_readiness.sh
```

---

## Llicència

Aquest projecte es distribueix sota la llicència [MIT](LICENSE).
