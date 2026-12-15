<#
.SYNOPSIS
    Valida la preparació d'un node Windows/SQL Server per a producció o Always On.

.DESCRIPTION
    Executa comprovacions no intrusives sobre un node SQL Server objectiu:
      1. Resolució DNS directa (A/AAAA) i inversa (PTR).
      2. Connectivitat TCP al port de SQL Server (per defecte 1433) i al port de mirroring/Always On (5022).
      3. Registre d'SPNs a Active Directory mitjançant `setspn -L` per validar Kerberos.
      4. Pla d'energia actiu de Windows, alertant si no correspon a High Performance.

.PARAMETER ComputerName
    Nom NetBIOS o FQDN del node SQL Server a validar.

.PARAMETER SqlPort
    Port TCP de la instància SQL Server. Per defecte: 1433.

.PARAMETER MirroringPort
    Port TCP de l'endpoint de Database Mirroring / Always On. Per defecte: 5022.

.PARAMETER ServiceAccount
    Compte de servei d'Active Directory opcional per consultar amb `setspn -L`.
    Si s'omet, es consulta contra el compte d'equip (`$ComputerName`).

.PARAMETER TcpTimeoutMs
    Temps màxim d'espera en mil·lisegons per a cada prova de connexió TCP. Per defecte: 3000.

.EXAMPLE
    .\Test-SqlNodeReadiness.ps1 -ComputerName "sql-node01.contoso.local"

.EXAMPLE
    .\Test-SqlNodeReadiness.ps1 -ComputerName "sql-node01.contoso.local" -SqlPort 1433 -ServiceAccount "CONTOSO\svc_sql"
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$ComputerName,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 65535)]
    [int]$SqlPort = 1433,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 65535)]
    [int]$MirroringPort = 5022,

    [Parameter(Mandatory = $false)]
    [string]$ServiceAccount,

    [Parameter(Mandatory = $false)]
    [ValidateRange(500, 30000)]
    [int]$TcpTimeoutMs = 3000
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Format-CheckResult {
    param(
        [string]$Check,
        [ValidateSet('PASS', 'WARN', 'FAIL')]
        [string]$Status,
        [string]$Details
    )

    [PSCustomObject]@{
        Timestamp    = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        ComputerName = $ComputerName
        Check        = $Check
        Status       = $Status
        Details      = $Details
    }
}

function Test-TcpPort {
    param(
        [string]$TargetHost,
        [int]$Port,
        [int]$TimeoutMs
    )

    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $asyncResult = $client.BeginConnect($TargetHost, $Port, $null, $null)
        $connected = $asyncResult.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
        if ($connected -and $client.Connected) {
            $client.EndConnect($asyncResult)
            return $true
        }
        return $false
    }
    catch {
        return $false
    }
    finally {
        $client.Close()
        $client.Dispose()
    }
}

$results = [System.Collections.Generic.List[object]]::new()
$resolvedIps = @()
$resolvedFqdn = $ComputerName

# -----------------------------------------------------------------------------
# 1. Resolució DNS directa i inversa
# -----------------------------------------------------------------------------
try {
    $forwardEntry = [System.Net.Dns]::GetHostEntry($ComputerName)
    $resolvedFqdn = $forwardEntry.HostName
    $resolvedIps = @($forwardEntry.AddressList | ForEach-Object { $_.IPAddressToString })

    if ($resolvedIps.Count -gt 0) {
        $results.Add((Format-CheckResult -Check 'DNS Forward' -Status 'PASS' -Details "FQDN: $resolvedFqdn | IPs: $($resolvedIps -join ', ')"))
    }
    else {
        $results.Add((Format-CheckResult -Check 'DNS Forward' -Status 'FAIL' -Details "No s'han retornat adreces IP per a $ComputerName"))
    }
}
catch {
    $results.Add((Format-CheckResult -Check 'DNS Forward' -Status 'FAIL' -Details "Error de resolució DNS directa: $($_.Exception.Message)"))
}

if ($resolvedIps.Count -gt 0) {
    $ptrMatches = @()
    $ptrErrors = @()

    foreach ($ip in $resolvedIps) {
        try {
            $reverseEntry = [System.Net.Dns]::GetHostEntry($ip)
            $ptrMatches += "$ip -> $($reverseEntry.HostName)"
        }
        catch {
            $ptrErrors += "$ip (sense PTR)"
        }
    }

    if ($ptrErrors.Count -eq 0) {
        $results.Add((Format-CheckResult -Check 'DNS Reverse (PTR)' -Status 'PASS' -Details ($ptrMatches -join '; ')))
    }
    elseif ($ptrMatches.Count -gt 0) {
        $results.Add((Format-CheckResult -Check 'DNS Reverse (PTR)' -Status 'WARN' -Details "Parcial: $(($ptrMatches + $ptrErrors) -join '; ')"))
    }
    else {
        $results.Add((Format-CheckResult -Check 'DNS Reverse (PTR)' -Status 'FAIL' -Details "Resolució inversa fallida: $($ptrErrors -join '; ')"))
    }
}
else {
    $results.Add((Format-CheckResult -Check 'DNS Reverse (PTR)' -Status 'FAIL' -Details 'Omès perquè la resolució directa ha fallat.'))
}

# -----------------------------------------------------------------------------
# 2. Connectivitat TCP al port SQL i al port de Mirroring / Always On (5022)
# -----------------------------------------------------------------------------
$sqlOpen = Test-TcpPort -TargetHost $ComputerName -Port $SqlPort -TimeoutMs $TcpTimeoutMs
if ($sqlOpen) {
    $results.Add((Format-CheckResult -Check "TCP SQL Port ($SqlPort)" -Status 'PASS' -Details "Port $SqlPort accessible a $ComputerName"))
}
else {
    $results.Add((Format-CheckResult -Check "TCP SQL Port ($SqlPort)" -Status 'FAIL' -Details "No es pot connectar al port $SqlPort de $ComputerName (timeout ${TcpTimeoutMs}ms)"))
}

$mirrorOpen = Test-TcpPort -TargetHost $ComputerName -Port $MirroringPort -TimeoutMs $TcpTimeoutMs
if ($mirrorOpen) {
    $results.Add((Format-CheckResult -Check "TCP Mirroring Port ($MirroringPort)" -Status 'PASS' -Details "Port $MirroringPort accessible a $ComputerName"))
}
else {
    $results.Add((Format-CheckResult -Check "TCP Mirroring Port ($MirroringPort)" -Status 'WARN' -Details "Port $MirroringPort no accessible a $ComputerName (revisar si el node forma part d'Always On/Mirroring)"))
}

# -----------------------------------------------------------------------------
# 3. Validació d'SPNs a Active Directory (Kerberos) via setspn -L
# -----------------------------------------------------------------------------
$spnTarget = if (-not [string]::IsNullOrWhiteSpace($ServiceAccount)) { $ServiceAccount } else { $ComputerName }
$setspnCmd = Get-Command -Name 'setspn.exe' -ErrorAction SilentlyContinue

if ($null -eq $setspnCmd) {
    $results.Add((Format-CheckResult -Check 'Kerberos SPN (setspn -L)' -Status 'WARN' -Details 'setspn.exe no està disponible en aquest equip (executar des d''un equip unit a domini amb RSAT/AD).'))
}
else {
    try {
        $spnOutput = & $setspnCmd.Source -L $spnTarget 2>&1
        $spnExitCode = $LASTEXITCODE
        $spnLines = @($spnOutput | ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ -ne '' })

        if ($spnExitCode -ne 0) {
            $results.Add((Format-CheckResult -Check 'Kerberos SPN (setspn -L)' -Status 'FAIL' -Details "setspn -L $spnTarget ha fallat (codi $spnExitCode): $($spnLines -join ' | ')"))
        }
        else {
            $mssqlSpns = @($spnLines | Where-Object { $_ -match '^MSSQLSvc/' })
            $expectedPortPattern = "MSSQLSvc/.*:$SqlPort$"
            $matchingPortSpns = @($mssqlSpns | Where-Object { $_ -match $expectedPortPattern })

            if ($matchingPortSpns.Count -gt 0) {
                $results.Add((Format-CheckResult -Check 'Kerberos SPN (setspn -L)' -Status 'PASS' -Details "SPNs trobats per a $spnTarget`: $($matchingPortSpns -join ', ')"))
            }
            elseif ($mssqlSpns.Count -gt 0) {
                $results.Add((Format-CheckResult -Check 'Kerberos SPN (setspn -L)' -Status 'WARN' -Details "SPNs MSSQLSvc trobats però sense coincidència explícita amb el port $SqlPort`: $($mssqlSpns -join ', ')"))
            }
            else {
                $results.Add((Format-CheckResult -Check 'Kerberos SPN (setspn -L)' -Status 'FAIL' -Details "No s'ha trobat cap SPN MSSQLSvc registrat per a $spnTarget. Kerberos pot fer fallback a NTLM."))
            }
        }
    }
    catch {
        $results.Add((Format-CheckResult -Check 'Kerberos SPN (setspn -L)' -Status 'FAIL' -Details "Error executant setspn -L $spnTarget`: $($_.Exception.Message)"))
    }
}

# -----------------------------------------------------------------------------
# 4. Pla d'energia actiu de Windows (High Performance)
# -----------------------------------------------------------------------------
$highPerfGuid = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
$isLocalTarget = (
    $ComputerName -ieq 'localhost' -or
    $ComputerName -eq '.' -or
    $ComputerName -ieq $env:COMPUTERNAME -or
    $resolvedFqdn -ieq "$($env:COMPUTERNAME).$($env:USERDNSDOMAIN)"
)

try {
    $cimParams = @{
        Namespace   = 'root\cimv2\power'
        ClassName   = 'Win32_PowerPlan'
        Filter      = 'IsActive = TRUE'
        ErrorAction = 'Stop'
    }
    if (-not $isLocalTarget) {
        $cimParams['ComputerName'] = $ComputerName
    }

    $activePlan = Get-CimInstance @cimParams | Select-Object -First 1

    if ($null -ne $activePlan) {
        $planName = $activePlan.ElementName
        $planId = $activePlan.InstanceID
        $isHighPerf = ($planId -match $highPerfGuid) -or ($planName -match 'High performance|Alto rendimiento|Alt rendiment')

        if ($isHighPerf) {
            $results.Add((Format-CheckResult -Check 'Windows Power Plan' -Status 'PASS' -Details "Pla actiu: $planName ($planId)"))
        }
        else {
            $results.Add((Format-CheckResult -Check 'Windows Power Plan' -Status 'WARN' -Details "ALERTA: Pla actiu '$planName' ($planId). Recomanat: High Performance ($highPerfGuid)."))
        }
    }
    else {
        $results.Add((Format-CheckResult -Check 'Windows Power Plan' -Status 'WARN' -Details 'No s''ha pogut determinar el pla d''energia actiu via CIM.'))
    }
}
catch {
    if ($isLocalTarget) {
        try {
            $powerCfgOut = (& powercfg.exe /getactivescheme 2>&1) -join ' '
            if ($powerCfgOut -match $highPerfGuid -or $powerCfgOut -match 'High performance|Alto rendimiento|Alt rendiment') {
                $results.Add((Format-CheckResult -Check 'Windows Power Plan' -Status 'PASS' -Details "powercfg: $powerCfgOut"))
            }
            else {
                $results.Add((Format-CheckResult -Check 'Windows Power Plan' -Status 'WARN' -Details "ALERTA (powercfg): $powerCfgOut. Recomanat: High Performance ($highPerfGuid)."))
            }
        }
        catch {
            $results.Add((Format-CheckResult -Check 'Windows Power Plan' -Status 'FAIL' -Details "Error consultant el pla d'energia local: $($_.Exception.Message)"))
        }
    }
    else {
        $results.Add((Format-CheckResult -Check 'Windows Power Plan' -Status 'FAIL' -Details "Error consultant Win32_PowerPlan remot a $ComputerName (revisar WinRM/CIM): $($_.Exception.Message)"))
    }
}

# Retorna els resultats estructurats
$results
