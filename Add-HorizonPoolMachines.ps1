#requires -Version 7.2
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$StatePath,
    [string]$ConfigPath="$PSScriptRoot\horizon-pool.json",
    [string[]]$Names,
    [switch]$Execute,
    [switch]$RetryUncertain,
    [ValidateRange(1,7200)][int]$TimeoutSeconds=600,
    [ValidateRange(1,300)][int]$PollSeconds=5
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/lib/State.ps1"
. "$PSScriptRoot/lib/Config.ps1"
. "$PSScriptRoot/lib/HorizonPool.ps1"

if ($RetryUncertain -and -not $Execute) {throw '-RetryUncertain requires -Execute.'}
if ($RetryUncertain -and -not $Names) {throw '-RetryUncertain requires explicit -Names.'}
if ($PollSeconds -gt $TimeoutSeconds) {throw 'PollSeconds must not exceed TimeoutSeconds.'}

$stateFile=Resolve-DeploymentFilePath $StatePath
$configFile=Resolve-DeploymentFilePath $ConfigPath
$receiptFile=[IO.Path]::ChangeExtension($stateFile,'.horizon.json')
$cleanupFile=[IO.Path]::ChangeExtension($stateFile,'.cleanup.json')
$lock=$null;$hv=$null;$credential=$null
try {
    $lock=[IO.File]::Open("$stateFile.lock",'OpenOrCreate','ReadWrite','None')
    if (Test-Path -LiteralPath $cleanupFile) {throw 'Cleanup has started for this batch. Horizon enrollment is blocked.'}
    $state=Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json -AsHashtable
    $config=Get-Content -LiteralPath $configFile -Raw | ConvertFrom-Json -AsHashtable
    $domain=[string]$state.PublicConfig.DomainName
    $deploymentServer=[string]$state.PublicConfig.ConnectionServer
    $server=[string]$config.ConnectionServer
    $poolName=[string]$config.PoolName
    if ($domain -notmatch '^[A-Za-z0-9.-]+$' -or -not $deploymentServer -or -not $server) {
        throw 'The saved deployment domain and both ConnectionServer values are required.'
    }
    if ($server -ine $deploymentServer) {throw 'Enrollment ConnectionServer must match the deployment pod.'}
    if ([string]::IsNullOrWhiteSpace($poolName)) {$poolName=Read-Host 'Existing Horizon manual pool ID'}
    if ($poolName -notmatch '^[A-Za-z0-9_-]+$') {throw 'PoolName must be a valid, non-empty pool ID.'}
    $entries=@($state.Entries)
    if (-not $entries.Count) {throw 'The deployment batch has no entries.'}
    if ($Names) {
        if (@($Names | Select-Object -Unique).Count -ne $Names.Count) {throw 'Names contains duplicates.'}
        foreach ($name in $Names) {if ($name -notin $entries.Hostname) {throw "Name is not recorded in this batch: $name"}}
        $entries=@($entries | Where-Object { $_.Hostname -in $Names })
    } else {
        $entries=@($entries | Where-Object { $_.Phase -eq 'Verified' -and -not $_.Error })
    }
    if (-not $entries.Count) {throw 'No error-free Verified deployment entries were selected.'}
    foreach ($entry in $entries) {
        if ($entry.Phase -ne 'Verified' -or $entry.Error -or -not $entry.VmId -or -not $entry.Tag -or
            $entry.Hostname -notmatch '^[A-Za-z][A-Za-z0-9-]{0,14}$') {
            throw "Enrollment requires an error-free Verified deployment entry: $($entry.Hostname)"
        }
    }
    $receipt=$null
    if (Test-Path -LiteralPath $receiptFile) {
        $receipt=Get-Content -LiteralPath $receiptFile -Raw | ConvertFrom-Json -AsHashtable
        if ($receipt.StateFile -cne $stateFile -or $receipt.DomainName -ine $domain -or
            $receipt.ConnectionServer -ine $server -or $receipt.PoolName -cne $poolName) {
            throw 'Horizon receipt is bound to another batch or pool.'
        }
    } else {
        $receipt=@{StateFile=$stateFile;DomainName=$domain;ConnectionServer=$server;PoolName=$poolName;Entries=@()}
    }
    foreach ($entry in $entries) {
        $matching=@($receipt.Entries | Where-Object { $_.Hostname -ieq $entry.Hostname })
        if ($matching.Count -gt 1 -or ($matching.Count -eq 1 -and
            ($matching[0].Tag -cne $entry.Tag -or $matching[0].VmId -cne $entry.VmId -or
             $matching[0].DnsName -ine "$($entry.Hostname).$domain"))) {
            throw "Horizon receipt ownership mismatch: $($entry.Hostname)"
        }
        if (-not $matching.Count) {
            $receipt.Entries+=@{Hostname=$entry.Hostname;VmId=$entry.VmId;Tag=$entry.Tag;
                DnsName="$($entry.Hostname).$domain".ToLowerInvariant();Phase='New';MachineId='';Error=''}
        }
    }
    Import-Module Omnissa.VimAutomation.HorizonView -ErrorAction Stop
    Import-Module Omnissa.Horizon.Helper -ErrorAction Stop
    foreach ($command in @('Connect-HVServer','Get-HVPool','Get-HVQueryFilter','Get-HVQueryResult','Add-HVDesktop')) {
        if (-not (Get-Command $command -ErrorAction SilentlyContinue)) {throw "Required Horizon command is missing: $command"}
    }
    $credential=Get-Credential -Message "Horizon administrator for $server (DOMAIN\username)"
    if (-not $credential) {throw 'Horizon administrator credentials are required.'}
    $hv=Connect-HVServer -Server $server -Credential $credential -ErrorAction Stop
    $pools=@(Get-HVPool -PoolName $poolName -HvServer $hv -ErrorAction Stop)
    if ($pools.Count -ne 1 -or $pools[0].base.name -cne $poolName) {
        throw "Expected one existing Horizon pool with ID $poolName."
    }
    $pool=$pools[0]
    if ($Execute) {Write-DeploymentStateFile -Path $receiptFile -Value $receipt}
    $failed=0
    foreach ($entry in $entries) {
        $row=@($receipt.Entries | Where-Object { $_.Hostname -ieq $entry.Hostname })[0]
        $save={Write-DeploymentStateFile -Path $receiptFile -Value $receipt}
        try {
            Invoke-HorizonPoolEntry -Hv $hv -Pool $pool -Row $row -Save $save -Execute ([bool]$Execute) -TimeoutSeconds $TimeoutSeconds -PollSeconds $PollSeconds -RetryUncertain ([bool]$RetryUncertain)
        } catch {
            $failed++
            $row.Error=($_.Exception.Message -split '[\r\n]')[0]
            if ($Execute) {& $save}
            Write-Warning "$($entry.Hostname): $($row.Error)"
        }
    }
    if ($failed) {throw "$failed machine(s) were not confirmed in the target pool. Review the receipt and Horizon Console."}
} finally {
    if ($hv) {Disconnect-HVServer -Server $hv -Confirm:$false}
    if ($lock) {$lock.Dispose()}
    $credential=$null
}
