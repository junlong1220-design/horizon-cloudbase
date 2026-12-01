#requires -Version 7.2
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ConnectionServer,
    [ValidateNotNullOrEmpty()][string[]]$Names,
    [switch]$Execute
)
$ErrorActionPreference = 'Stop'
Import-Module Omnissa.VimAutomation.HorizonView
Import-Module Omnissa.Horizon.Helper

$credential = Get-Credential -Message "Horizon administrator for $ConnectionServer (DOMAIN\username)"
$hv = Connect-HVServer -Server $ConnectionServer -Credential $credential
try {
    $targets = @(Get-HVQueryResult -EntityType RegisteredPhysicalMachineInfo -HvServer $hv -Limit 0 |
        Where-Object {
            $_.status -eq 'AGENT_UNREACHABLE' -and $_.id.id -and $_.machineBase.dnsName -and
            ($null -eq $Names -or $_.machineBase.dnsName -in $Names)
        })
    Write-Host "$ConnectionServer - matched registrations: $($targets.Count)"
    $targets | Select-Object @{n='DnsName';e={$_.machineBase.dnsName}},Status,
        @{n='MachineId';e={$_.id.id}} | Format-Table -AutoSize | Out-Host
    if (-not $Execute -or $targets.Count -eq 0) { return }
    if ((Read-Host "Type DELETE to remove these $($targets.Count) Horizon registrations") -cne 'DELETE') { return }

    $api = $hv.ExtensionData.RegisteredPhysicalMachine
    $failed = 0
    foreach ($target in $targets) {
        $name = $target.machineBase.dnsName
        try {
            $live = $api.RegisteredPhysicalMachine_Get($target.id)
            if ($live.id.id -cne $target.id.id -or $live.machineBase.dnsName -ine $name -or
                $live.status -ne 'AGENT_UNREACHABLE') {
                Write-Host "Skipped $name (registration changed)."
                continue
            }
            $api.RegisteredPhysicalMachine_Delete($live.id)
            Write-Host "Removed registration: $name"
        } catch {
            $failed++
            Write-Warning "${name}: removal unconfirmed. $($_.Exception.Message)"
        }
    }
    if ($failed) { throw "$failed removal(s) unconfirmed. Preview current registrations before retrying." }
} finally {
    Disconnect-HVServer -Server $hv -Confirm:$false
}
