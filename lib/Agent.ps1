$script:GuestVerify = {
    param($TargetName,$DomainName,$DisableFirewall)
    $ErrorActionPreference='Stop'
    $cs=Get-CimInstance Win32_ComputerSystem
    if ($env:COMPUTERNAME -ine $TargetName -or -not $cs.PartOfDomain -or $cs.Domain -ine $DomainName) {
        throw 'Final hostname/domain validation failed.'
    }
    if (-not (Test-ComputerSecureChannel)) { throw 'Final AD secure channel validation failed.' }
    if ($DisableFirewall -and @(Get-NetFirewallProfile | Where-Object Enabled -eq True).Count -gt 0) {
        throw 'Firewall was re-enabled, possibly by domain GPO.'
    }
    # Service health is the acceptance criterion; no version or uninstall-entry check.
    try {$service=Get-Service -Name 'wsnm' -ErrorAction Stop}
    catch {throw 'Horizon Agent service wsnm was not found or could not be queried.'}
    if ($service.Status -ne 'Running') {
        Write-Host 'Waiting up to 180 seconds for Horizon Agent service wsnm to reach Running.'
        try {$service.WaitForStatus('Running',[TimeSpan]::FromSeconds(180))}
        catch {throw 'Horizon Agent service wsnm did not reach Running within 180 seconds after reboot. Inspect Agent logs and Windows service events.'}
    }
    $service.Refresh()
    if ($service.Status -ne 'Running') {throw 'Horizon Agent service wsnm is not running after the startup wait.'}
    [pscustomobject]@{Name=$env:COMPUTERNAME;Domain=$cs.Domain;Service=$service.Status.ToString()}
}
