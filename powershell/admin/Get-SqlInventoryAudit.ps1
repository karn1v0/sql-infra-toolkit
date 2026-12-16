<#
.SYNOPSIS
    Audita la configuració clau d'una instància SQL Server sense dependre de dbatools.

.DESCRIPTION
    Connecta en mode només lectura a una instància SQL Server (2016 a 2022 i preparat per a 2025) mitjançant
    Microsoft.Data.SqlClient o System.Data.SqlClient i retorna un [PSCustomObject] exportable amb:
      - Versió, edició, ProductLevel, nivell de CU i estat de cicle de vida (EOL 2016 / 2022 operacional / 2025 target).
      - Max Server Memory, MAXDOP, Cost Threshold for Parallelism i Backup Compression Default.
      - Estat d'Instant File Initialization (IFI), Lock Pages in Memory (LPIM) i TempDB Metadata Memory-Optimized (2019+).

.PARAMETER SqlInstance
    Nom de la instància SQL Server (ex. "sql-node01" o "sql-node01\INST01,1433").

.PARAMETER Credential
    Credencial SQL opcional (PSCredential). Si s'omet, s'utilitza autenticació integrada (Windows/Kerberos).

.PARAMETER ConnectTimeout
    Temps màxim de connexió en segons. Per defecte: 15.

.PARAMETER TrustServerCertificate
    Indica si s'ha de confiar en el certificat TLS del servidor (útil en laboratoris o certificats interns).

.EXAMPLE
    .\Get-SqlInventoryAudit.ps1 -SqlInstance "sql-node01.contoso.local"

.EXAMPLE
    .\Get-SqlInventoryAudit.ps1 -SqlInstance "sql-node01,1433" -Credential (Get-Credential) | Export-Csv -NoTypeInformation .\tmp\audit.csv
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$SqlInstance,

    [Parameter(Mandatory = $false)]
    [System.Management.Automation.PSCredential]$Credential,

    [Parameter(Mandatory = $false)]
    [ValidateRange(5, 120)]
    [int]$ConnectTimeout = 15,

    [Parameter(Mandatory = $false)]
    [switch]$TrustServerCertificate
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$auditQuery = @'
SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

;WITH Cfg AS (
    SELECT
        MAX(CASE WHEN name = N'max server memory (MB)' THEN CAST(value_in_use AS BIGINT) END)          AS max_server_memory_mb,
        MAX(CASE WHEN name = N'max degree of parallelism' THEN CAST(value_in_use AS INT) END)          AS maxdop,
        MAX(CASE WHEN name = N'cost threshold for parallelism' THEN CAST(value_in_use AS INT) END)     AS cost_threshold_for_parallelism,
        MAX(CASE WHEN name = N'backup compression default' THEN CAST(value_in_use AS INT) END)         AS backup_compression_default
    FROM sys.configurations
),
IfiInfo AS (
    SELECT TOP (1)
        instant_file_initialization_enabled AS ifi_enabled
    FROM sys.dm_server_services
    WHERE servicename LIKE N'SQL Server (%'
)
SELECT
    CAST(SERVERPROPERTY('ServerName') AS NVARCHAR(128))              AS ServerName,
    CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(128))          AS ProductVersion,
    CAST(SERVERPROPERTY('ProductLevel') AS NVARCHAR(128))            AS ProductLevel,
    ISNULL(CAST(SERVERPROPERTY('ProductUpdateLevel') AS NVARCHAR(128)), N'RTM') AS CumulativeUpdate,
    CAST(SERVERPROPERTY('Edition') AS NVARCHAR(128))                 AS Edition,
    CASE TRY_CAST(SERVERPROPERTY('ProductMajorVersion') AS INT)
        WHEN 13 THEN N'SQL 2016 - EOL (14/07/2026)'
        WHEN 14 THEN N'SQL 2017 - Extended Support'
        WHEN 15 THEN N'SQL 2019 - Extended Support'
        WHEN 16 THEN N'SQL 2022 - Mainstream Operational'
        WHEN 17 THEN N'SQL 2025 - Target'
        ELSE N'Other'
    END                                                              AS LifecycleStatus,
    si.cpu_count                                                     AS LogicalCPUs,
    CAST(om.total_physical_memory_kb / 1024.0 AS DECIMAL(18, 2))     AS PhysicalMemoryMB,
    cfg.max_server_memory_mb                                         AS MaxServerMemoryMB,
    cfg.maxdop                                                       AS MaxDOP,
    cfg.cost_threshold_for_parallelism                               AS CostThresholdForParallelism,
    ISNULL(ifi.ifi_enabled, N'UNKNOWN')                              AS InstantFileInitialization,
    si.sql_memory_model_desc                                         AS SqlMemoryModel,
    CASE
        WHEN si.sql_memory_model_desc = N'LOCK_PAGES' THEN N'ENABLED'
        ELSE N'DISABLED'
    END                                                              AS LockPagesInMemory,
    CASE
        WHEN TRY_CAST(SERVERPROPERTY('ProductMajorVersion') AS INT) < 15 THEN N'N/A'
        WHEN CAST(SERVERPROPERTY('IsTempDbMetadataMemoryOptimized') AS INT) = 1 THEN N'ENABLED'
        ELSE N'DISABLED'
    END                                                              AS TempDbMetadataMemoryOptimized,
    CASE cfg.backup_compression_default
        WHEN 1 THEN N'ENABLED'
        ELSE N'DISABLED'
    END                                                              AS BackupCompressionDefault
FROM sys.dm_os_sys_info AS si
CROSS JOIN sys.dm_os_sys_memory AS om
CROSS JOIN Cfg AS cfg
OUTER APPLY IfiInfo AS ifi;
'@

# Determina el proveïdor ADO.NET disponible (Microsoft.Data.SqlClient o System.Data.SqlClient)
$useMicrosoftClient = $null -ne ('Microsoft.Data.SqlClient.SqlConnection' -as [type])

$builder = if ($useMicrosoftClient) {
    New-Object Microsoft.Data.SqlClient.SqlConnectionStringBuilder
}
else {
    New-Object System.Data.SqlClient.SqlConnectionStringBuilder
}

$builder['Data Source'] = $SqlInstance
$builder['Initial Catalog'] = 'master'
$builder['Connect Timeout'] = $ConnectTimeout
$builder['Application Name'] = 'sql-infra-toolkit-InventoryAudit'
$builder['ApplicationIntent'] = 'ReadOnly'
$builder['Encrypt'] = $true
$builder['TrustServerCertificate'] = [bool]$TrustServerCertificate

$sqlCredential = $null
if ($null -eq $Credential) {
    $builder['Integrated Security'] = $true
}
else {
    $builder['Integrated Security'] = $false
    $secureCopy = $Credential.Password.Copy()
    $secureCopy.MakeReadOnly()
    $sqlCredential = if ($useMicrosoftClient) {
        New-Object Microsoft.Data.SqlClient.SqlCredential($Credential.UserName, $secureCopy)
    }
    else {
        New-Object System.Data.SqlClient.SqlCredential($Credential.UserName, $secureCopy)
    }
}

$connection = if ($useMicrosoftClient) {
    if ($null -ne $sqlCredential) {
        New-Object Microsoft.Data.SqlClient.SqlConnection($builder.ConnectionString, $sqlCredential)
    }
    else {
        New-Object Microsoft.Data.SqlClient.SqlConnection($builder.ConnectionString)
    }
}
else {
    if ($null -ne $sqlCredential) {
        New-Object System.Data.SqlClient.SqlConnection($builder.ConnectionString, $sqlCredential)
    }
    else {
        New-Object System.Data.SqlClient.SqlConnection($builder.ConnectionString)
    }
}

$command = $null
$reader = $null

try {
    $connection.Open()
    $command = $connection.CreateCommand()
    $command.CommandText = $auditQuery
    $command.CommandTimeout = $ConnectTimeout

    $reader = $command.ExecuteReader()
    if ($reader.Read()) {
        [PSCustomObject]@{
            AuditTimestamp              = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            TargetInstance              = $SqlInstance
            ServerName                  = [string]$reader['ServerName']
            ProductVersion              = [string]$reader['ProductVersion']
            ProductLevel                = [string]$reader['ProductLevel']
            CumulativeUpdate            = [string]$reader['CumulativeUpdate']
            Edition                     = [string]$reader['Edition']
            LifecycleStatus             = [string]$reader['LifecycleStatus']
            LogicalCPUs                 = [int]$reader['LogicalCPUs']
            PhysicalMemoryMB            = [decimal]$reader['PhysicalMemoryMB']
            MaxServerMemoryMB           = [int64]$reader['MaxServerMemoryMB']
            MaxDOP                      = [int]$reader['MaxDOP']
            CostThresholdForParallelism = [int]$reader['CostThresholdForParallelism']
            InstantFileInitialization   = [string]$reader['InstantFileInitialization']
            SqlMemoryModel              = [string]$reader['SqlMemoryModel']
            LockPagesInMemory           = [string]$reader['LockPagesInMemory']
            TempDbMetadataMemoryOpt     = [string]$reader['TempDbMetadataMemoryOptimized']
            BackupCompressionDefault    = [string]$reader['BackupCompressionDefault']
        }
    }
    else {
        Write-Warning "La consulta d'auditoria no ha retornat files per a $SqlInstance."
    }
}
finally {
    if ($null -ne $reader) { $reader.Dispose() }
    if ($null -ne $command) { $command.Dispose() }
    if ($null -ne $connection) {
        if ($connection.State -ne [System.Data.ConnectionState]::Closed) {
            $connection.Close()
        }
        $connection.Dispose()
    }
}
