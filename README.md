# sql-infra-toolkit

Conjunt d'scripts de diagnòstic, automatització i *runbooks* operatius per a **SQL Server (2016 a 2022)** i infraestructura Windows, preparats per a entorns de producció.

## Principis de Seguretat

- **Zero dades sensibles o *hardcodejades*:** tots els scripts són parametritzats. No incloguis mai contrasenyes, tokens, cadenes de connexió ni dades de producció en aquest repositori.
- **Execució no bloquejant:** tots els scripts T-SQL de diagnòstic operen en mode només lectura i estableixen `SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;` per minimitzar l'impacte en producció.
- **Fitxers exclosos:** `.gitignore` bloqueja automàticament `.env`, `*.log`, `*.csv`, `*.json`, `*.bak`, `*.trn`, `*.xel` i `tmp/`.

---

## Índex d'Estructura del Repositori

```text
sql-infra-toolkit/
├── .gitignore
├── README.md
├── tsql/
│   ├── diagnostics/
│   │   ├── 01_instance_health_overview.sql      # Salut d'instància, memòria, PLE, Wait Stats i latència E/S
│   │   └── 02_blocking_and_active_requests.sql  # Bloquejos (Head Blocker), SQL actiu, plans i TempDB
│   ├── alwayson/
│   │   └── check_ag_sync_health.sql             # Estat Always On AG, cues send/redo i RPO/RTO estimats
│   └── storage/
│       └── check_space_and_vlfs.sql             # Espai lliure intern (UNMAP) i recompte de VLFs
├── powershell/
│   └── diagnostics/
│       └── Test-SqlNodeReadiness.ps1            # Validació de node: DNS, TCP 1433/5022, SPN Kerberos i Power Plan
└── runbooks/
    └── sql_migration_checklist.md               # Checklist tècnic de migració (Pre, Tall i Post-migració)
```

---

## Guia Ràpida d'Execució Segura

### 1. Scripts T-SQL (`tsql/`)
- **Requisits:** SQL Server 2016 a 2022 (`check_space_and_vlfs.sql` requereix SQL Server 2016 SP2+ per `sys.dm_db_log_info`) i permís `VIEW SERVER STATE`.
- **Execució des de SSMS / Azure Data Studio:** obre l'script, ajusta les variables `DECLARE` a la capçalera si vols filtrar per base de dades o Availability Group, i executa'l sobre `master`.
- **Execució des de línia d'ordres (`sqlcmd`):**
  ```powershell
  sqlcmd -S "<INSTANCIA_SQL>" -E -d master -i ".\tsql\diagnostics\01_instance_health_overview.sql"
  ```

### 2. Script PowerShell (`powershell/diagnostics/Test-SqlNodeReadiness.ps1`)
- **Requisits:** PowerShell 5.1 o 7+, accés de xarxa al node objectiu, i `setspn.exe` (en un equip unit a domini) per validar SPNs d'Active Directory.
- **Execució bàsica:**
  ```powershell
  .\powershell\diagnostics\Test-SqlNodeReadiness.ps1 -ComputerName "<FQDN_NODE>" -SqlPort 1433 | Format-Table -AutoSize
  ```
- **Amb compte de servei SQL específic per validar SPNs:**
  ```powershell
  .\powershell\diagnostics\Test-SqlNodeReadiness.ps1 -ComputerName "<FQDN_NODE>" -SqlPort 1433 -ServiceAccount "<DOMINI\compte_servei>" | Format-Table -AutoSize
  ```

### 3. Runbooks (`runbooks/`)
- Revisa `runbooks/sql_migration_checklist.md` abans de qualsevol finestra de migració i marca cada punt en una còpia de treball fora del repositori (per exemple dins de `tmp/`, ignorat per Git).
