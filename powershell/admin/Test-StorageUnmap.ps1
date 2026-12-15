<#
.SYNOPSIS
    Audita la configuració d'emmagatzematge Windows per a SQL Server (UNMAP/TRIM, mida de clúster i tipus de disc).

.DESCRIPTION
    Script de només lectura que valida:
      1. Clau de registre DisableDeleteNotify per a NTFS i ReFS (0 = TRIM/UNMAP habilitat).
      2. Mida d'unitat d'assignació (BlockSize) dels volums via CIM (Win32_Volume), alertant
         si els volums de dades no estan formatats a 64 KB (65536 bytes).
      3. Tipus de disc físic i bus via CIM (MSFT_PhysicalDisk / Win32_DiskDrive).

.PARAMETER ComputerName
    Equip Windows a auditar. Per defecte: equip local ($env:COMPUTERNAME).

.PARAMETER ExpectedBlockSizeBytes
    Mida de clúster esperada per a volums de dades SQL Server. Per defecte: 65536 (64 KB).

.EXAMPLE
    .\Test-StorageUnmap.ps1 | Format-Table -AutoSize

.EXAMPLE
    .\Test-StorageUnmap.ps1 -ComputerName "sql-node01.contoso.local" | Format-Table -AutoSize
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$ComputerName = $env:COMPUTERNAME,

    [Parameter(Mandatory = $false)]
    [ValidateRange(4096, 2097152)]
    [int]$ExpectedBlockSizeBytes = 65536
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Format-StorageFinding {
    param(
        [string]$Category,
        [string]$Target,
        [ValidateSet('PASS', 'WARN', 'INFO', 'FAIL')]
        [string]$Status,
        [string]$Details
    )

    [PSCustomObject]@{
        Timestamp    = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        ComputerName = $ComputerName
        Category     = $Category
        Target       = $Target
        Status       = $Status
        Details      = $Details
    }
}

$isLocal = (
    $ComputerName -ieq 'localhost' -or
    $ComputerName -eq '.' -or
    $ComputerName -ieq $env:COMPUTERNAME
)

$cimCommon = @{ ErrorAction = 'Stop' }
if (-not $isLocal) {
    $cimCommon['ComputerName'] = $ComputerName
}

$findings = [System.Collections.Generic.List[object]]::new()

# -----------------------------------------------------------------------------
# 1. Validació del registre DisableDeleteNotify (NTFS i ReFS)
# -----------------------------------------------------------------------------
$regSubKey = 'SYSTEM\CurrentControlSet\Control\FileSystem'
$regValues = @(
    @{ Name = 'NtfsDisableDeleteNotify'; Label = 'NTFS UNMAP/TRIM' },
    @{ Name = 'RefsDisableDeleteNotify'; Label = 'ReFS UNMAP/TRIM' }
)

foreach ($rv in $regValues) {
    try {
        $val = $null
        if ($isLocal) {
            $item = Get-ItemProperty -Path "HKLM:\$regSubKey" -Name $rv.Name -ErrorAction SilentlyContinue
            if ($null -ne $item) {
                $val = $item.($rv.Name)
            }
        }
        else {
            $hklm = [uint32]2147483650
            $res = Invoke-CimMethod @cimCommon -Namespace 'root\default' -ClassName 'StdRegProv' -MethodName 'GetDWORDValue' -Arguments @{
                hDefKey     = $hklm
                sSubKeyName = $regSubKey
                sValueName  = $rv.Name
            }
            if ($res.ReturnValue -eq 0) {
                $val = $res.uValue
            }
        }

        if ($null -eq $val) {
            $findings.Add((Format-StorageFinding -Category 'UNMAP Registry' -Target $rv.Label -Status 'INFO' -Details "$($rv.Name) no definit explícitament (Windows aplica 0 = habilitat per defecte)."))
        }
        elseif ($val -eq 0) {
            $findings.Add((Format-StorageFinding -Category 'UNMAP Registry' -Target $rv.Label -Status 'PASS' -Details "$($rv.Name) = 0 (TRIM/UNMAP habilitat)."))
        }
        else {
            $findings.Add((Format-StorageFinding -Category 'UNMAP Registry' -Target $rv.Label -Status 'WARN' -Details "$($rv.Name) = $val (TRIM/UNMAP DESHABILITAT; pot impedir alliberament de blocs a SAN/SSD)."))
        }
    }
    catch {
        $findings.Add((Format-StorageFinding -Category 'UNMAP Registry' -Target $rv.Label -Status 'FAIL' -Details "Error llegint $($rv.Name): $($_.Exception.Message)"))
    }
}

# -----------------------------------------------------------------------------
# 2. Mida de clúster / unitat d'assignació dels volums (Win32_Volume)
# -----------------------------------------------------------------------------
try {
    $volumes = @(Get-CimInstance @cimCommon -ClassName 'Win32_Volume' -Filter 'DriveType = 3')
    foreach ($vol in $volumes) {
        if ([string]::IsNullOrWhiteSpace($vol.FileSystem)) {
            continue
        }

        $volTarget = if (-not [string]::IsNullOrWhiteSpace($vol.DriveLetter)) {
            "$($vol.DriveLetter) ($($vol.Label))"
        }
        else {
            "$($vol.Name) ($($vol.Label))"
        }

        $blockSize = [int64]$vol.BlockSize
        $blockSizeKb = [math]::Round($blockSize / 1024, 2)
        $isSystemDrive = ($vol.DriveLetter -ieq 'C:') -or ($vol.SystemVolume -eq $true) -or ($vol.BootVolume -eq $true)

        if ($blockSize -eq $ExpectedBlockSizeBytes) {
            $findings.Add((Format-StorageFinding -Category 'Volume Cluster Size' -Target $volTarget -Status 'PASS' -Details "FS: $($vol.FileSystem) | BlockSize: ${blockSizeKb} KB ($blockSize bytes)."))
        }
        elseif ($isSystemDrive) {
            $findings.Add((Format-StorageFinding -Category 'Volume Cluster Size' -Target $volTarget -Status 'INFO' -Details "Volum de sistema/arrencada. FS: $($vol.FileSystem) | BlockSize: ${blockSizeKb} KB."))
        }
        else {
            $expectedKb = [math]::Round($ExpectedBlockSizeBytes / 1024, 2)
            $findings.Add((Format-StorageFinding -Category 'Volume Cluster Size' -Target $volTarget -Status 'WARN' -Details "ALERTA: Volum de dades amb BlockSize ${blockSizeKb} KB (recomanat per SQL Server: ${expectedKb} KB). FS: $($vol.FileSystem)."))
        }
    }
}
catch {
    $findings.Add((Format-StorageFinding -Category 'Volume Cluster Size' -Target $ComputerName -Status 'FAIL' -Details "Error consultant Win32_Volume via CIM: $($_.Exception.Message)"))
}

# -----------------------------------------------------------------------------
# 3. Tipus de disc físic via CIM (MSFT_PhysicalDisk amb fallback a Win32_DiskDrive)
# -----------------------------------------------------------------------------
$mediaTypeMap = @{
    0 = 'Unspecified'
    3 = 'HDD'
    4 = 'SSD'
    5 = 'SCM'
}
$busTypeMap = @{
    0  = 'Unknown'
    1  = 'SCSI'
    3  = 'ATA'
    7  = 'USB'
    8  = 'RAID'
    9  = 'iSCSI'
    10 = 'SAS'
    11 = 'SATA'
    14 = 'Virtual'
    15 = 'FileBackedVirtual'
    16 = 'Spaces'
    17 = 'NVMe'
}

try {
    $physDisks = @(Get-CimInstance @cimCommon -Namespace 'root\Microsoft\Windows\Storage' -ClassName 'MSFT_PhysicalDisk')
    foreach ($disk in $physDisks) {
        $mediaName = if ($mediaTypeMap.ContainsKey([int]$disk.MediaType)) { $mediaTypeMap[[int]$disk.MediaType] } else { "Code($($disk.MediaType))" }
        $busName = if ($busTypeMap.ContainsKey([int]$disk.BusType)) { $busTypeMap[[int]$disk.BusType] } else { "Code($($disk.BusType))" }
        $sizeGb = [math]::Round(($disk.Size / 1GB), 2)
        $status = if ($disk.HealthStatus -eq 0) { 'PASS' } else { 'WARN' }

        $findings.Add((Format-StorageFinding -Category 'Physical Disk' -Target "Disk $($disk.DeviceId) ($($disk.FriendlyName))" -Status $status -Details "MediaType: $mediaName | Bus: $busName | Size: ${sizeGb} GB | HealthStatus: $($disk.HealthStatus)"))
    }
}
catch {
    try {
        $drives = @(Get-CimInstance @cimCommon -ClassName 'Win32_DiskDrive')
        foreach ($drv in $drives) {
            $sizeGb = [math]::Round(($drv.Size / 1GB), 2)
            $findings.Add((Format-StorageFinding -Category 'Physical Disk' -Target $drv.DeviceID -Status 'INFO' -Details "Model: $($drv.Model) | Interface: $($drv.InterfaceType) | MediaType: $($drv.MediaType) | Size: ${sizeGb} GB"))
        }
    }
    catch {
        $findings.Add((Format-StorageFinding -Category 'Physical Disk' -Target $ComputerName -Status 'FAIL' -Details "Error consultant discs físics via CIM: $($_.Exception.Message)"))
    }
}

$findings
