function Get-HorizonValue($Object,[string]$Name) {
    if ($null -eq $Object) {return $null}
    if ($Object -is [Collections.IDictionary]) {return $Object[$Name]}
    $property=$Object.PSObject.Properties[$Name]
    if ($property) {return $property.Value}
    return $null
}
function Get-HorizonId($Object) {
    if ($Object -is [string]) {return $Object}
    return [string](Get-HorizonValue $Object 'id')
}
function Find-HorizonMachine($Hv,[string]$DnsName,[switch]$Registered) {
    $entity='MachineSummaryView';$field='base.dnsName'
    if ($Registered) {$entity='RegisteredPhysicalMachineInfo';$field='machineBase.dnsName'}
    $filter=Get-HVQueryFilter -MemberName $field -Eq -MemberValue $DnsName
    $matches=@(Get-HVQueryResult -EntityType $entity -Filter $filter -Limit 2 -HvServer $Hv -ErrorAction Stop)
    if ($matches.Count -gt 1) {throw "Duplicate Horizon DNS identity: $DnsName"}
    if ($matches.Count) {return $matches[0]}
}
function Invoke-HorizonPoolEntry {
    param($Hv,$Pool,$Row,[scriptblock]$Save,[bool]$Execute,[int]$TimeoutSeconds=600,[int]$PollSeconds=5,[bool]$RetryUncertain=$false)
    $deadline=[datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    $submitted=$Row.Phase -in @('Submitted','Uncertain')
    $lastNotice=[datetime]::MinValue
    do {
        $machine=Find-HorizonMachine $Hv $Row.DnsName
        if ($machine) {
            $owner=Get-HorizonId (Get-HorizonValue (Get-HorizonValue $machine 'base') 'desktop')
            if ($owner -eq (Get-HorizonId $Pool.id)) {
                $Row.Phase='Completed';$Row.Error='';$Row.MachineId=Get-HorizonId $machine.id
                if ($Execute) {& $Save}
                Write-Host "$($Row.DnsName): already confirmed in target pool."
                return
            }
            if ($owner) {throw "Machine already belongs to another pool: $($Row.DnsName). No move was attempted."}
        }
        $registered=Find-HorizonMachine $Hv $Row.DnsName -Registered
        $status=[string](Get-HorizonValue $registered 'status')
        if (-not $Execute) {
            $Row.Phase=if ($registered -and $status -eq 'AVAILABLE') {'Ready'} else {'WaitingForRegistration'}
            Write-Host "$($Row.DnsName): preview=$($Row.Phase); registration=$status"
            return
        }
        if ($Row.Phase -eq 'Completed') {throw "Previously completed membership is missing: $($Row.DnsName). Inspect Horizon before retrying."}
        if ($registered -and $status -eq 'AVAILABLE' -and (-not $submitted -or $RetryUncertain)) {
            # Save intent before the mutation. Never retry a remote mutation within this run.
            $Row.Phase='Submitted';$Row.Error='';& $Save
            $submitted=$true;$RetryUncertain=$false
            try {Add-HVDesktop -PoolName $Pool.base.name -Machines @($Row.DnsName) -HvServer $Hv -Confirm:$false -ErrorAction Stop | Out-Null}
            catch {
                $Row.Phase='Uncertain';& $Save
                throw "Add result uncertain for $($Row.DnsName). Inspect Horizon, then rerun to reconcile membership. Automatic resubmission is blocked."
            }
        }
        if ([datetime]::UtcNow -ge $lastNotice) {
            Write-Host "$($Row.DnsName): waiting for registration or pool membership; registration=$status; phase=$($Row.Phase)."
            $lastNotice=[datetime]::UtcNow.AddSeconds(30)
        }
        if ([datetime]::UtcNow -ge $deadline) {break}
        Start-Sleep -Seconds $PollSeconds
    } while ($true)
    if ($submitted) {$Row.Phase='Uncertain'} else {$Row.Phase='WaitingForRegistration'}
    & $Save
    throw "Horizon wait timed out for $($Row.DnsName). Registration=$status. Inspect Console; use -RetryUncertain only after verifying that no add operation is pending."
}
