#requires -Version 7.2
[CmdletBinding()]
param([string]$ConfigPath="$PSScriptRoot\init.json",[string]$StatePath="$PSScriptRoot\state.json",[switch]$ValidateOnly,[ValidateRange(1,30)][int]$Concurrency=20,[ValidateRange(1,30)][int]$FastPollSeconds=3)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/lib/Aoc.ps1"
. "$PSScriptRoot/lib/Agent.ps1"
. "$PSScriptRoot/lib/Cloudbase.ps1"
. "$PSScriptRoot/lib/Naming.ps1"
. "$PSScriptRoot/lib/Config.ps1"
. "$PSScriptRoot/lib/Credentials.ps1"
. "$PSScriptRoot/lib/Parallel.ps1"
. "$PSScriptRoot/lib/Performance.ps1"
$script:ParallelContext=$null
$script:ProvisionOnly=$false
$script:CloneGate=$null
$script:RuntimePollSeconds=$FastPollSeconds
function Save-State {
    if ($script:ParallelContext) {
        Save-ParallelEntry $script:ParallelContext $script:WorkerEntry
    } else {
        Write-DeploymentStateFile -Path $script:StateFile -Value $script:State
    }
}
function Phase($Entry,[string]$Name) { Update-PhaseTiming $Entry $Name;$Entry.Phase=$Name;$Entry.Error='';Save-State;Write-Host "[$(Get-Date -Format HH:mm:ss)] $($Entry.Hostname): $Name" }
$script:Identity={
    $values = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\SimpleVDI\CloudbaseDesktop' -ErrorAction SilentlyContinue
    $progress = @{Completed = 0; Stage = ''; StageStatus = ''}
    if ($null -ne $values) {
        foreach ($name in @('Completed','Stage','StageStatus')) {
            $property = $values.PSObject.Properties[$name]
            if ($null -ne $property) { $progress[$name] = $property.Value }
        }
    }
    [pscustomobject]@{
        Name = $env:COMPUTERNAME
        UUID = (Get-CimInstance Win32_ComputerSystemProduct).UUID
        Completed = $progress.Completed
        Stage = $progress.Stage
        StageStatus = $progress.StageStatus
    }
}
function Connect-Guest($Entry,[pscredential]$Cred) {
    # Guest initialization includes the installer budget plus time for networking, AD and reboots.
    $waitSeconds=[int]$Config.TimeoutSeconds
    if ($Entry.Phase -eq 'CloudbasePending') { $waitSeconds += [int]$Config.InstallTimeoutSeconds }
    $sessionOptions = New-PSSessionOption -MaxConnectionRetryCount 0 -OpenTimeout 10000 -OperationTimeout (($Config.InstallTimeoutSeconds+120)*1000)
    $deadline=[datetime]::UtcNow.AddSeconds($waitSeconds);$nextNotice=[datetime]::MinValue;$lastReason='No usable VMTools IP reported yet.'
    do {
        $vm=Get-AocVm $Entry.VmId
        $candidates=@(@($Entry.IP)+@(Get-GuestIPs $vm) | Where-Object {$_} | Select-Object -Unique)
        foreach ($ip in $candidates) {
            if (-not (Test-GuestTcpPort $ip)) {$lastReason="TCP 5985 is not reachable at $ip.";continue}
            $session=$null
            try {
                if ($script:ParallelContext) {[Threading.Monitor]::Enter($script:ParallelContext.Gate)}
                try {
                    $trusted=@(([string](Get-Item WSMan:\localhost\Client\TrustedHosts).Value -split ',') | Where-Object {$_})
                    if ($ip -notin $trusted) {Set-Item WSMan:\localhost\Client\TrustedHosts -Value (($trusted+$ip | Select-Object -Unique) -join ',') -Force}
                } finally {if ($script:ParallelContext) {[Threading.Monitor]::Exit($script:ParallelContext.Gate)}}
                $session=New-PSSession -ComputerName $ip -Authentication Negotiate -Credential $Cred -SessionOption $sessionOptions -ErrorAction Stop
                $identity=Invoke-Command -Session $session -ScriptBlock $script:Identity
                if ($identity.UUID -ine $vm.bios_uuid) { throw 'VM identity mismatch.' }
                $Entry.GuestComputerName=$identity.Name
                if ($Entry.Phase -in @('CloudbasePending','Verified')) {
                    if ($identity.Completed -ne 1) {
                        $detail = 'Cloudbase initialization is pending.'
                        if ($identity.Stage -match '^[A-Za-z -]{1,60}$' -and $identity.StageStatus -in @('Running','Failed','Completed')) {
                            $detail = "Cloudbase stage: $($identity.Stage) ($($identity.StageStatus))."
                        }
                        throw "$detail Check C:\Windows\Temp\cloudbase_init_run.log."
                    }
                }
                $Entry.IP=$ip;Save-State
                return $session
            } catch {
                $lastReason=($_.Exception.Message -split '[\r\n]')[0]
                foreach ($secret in @(Get-AocRequestSecrets $Config;foreach ($redactionCredential in @($ad,$horizon)) {if ($redactionCredential) {$redactionCredential.GetNetworkCredential().Password}})) {if ($secret) {$lastReason=$lastReason.Replace($secret,'[REDACTED]')}}
                if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue } }
        }
        if ([datetime]::UtcNow -ge $nextNotice) { Write-Host "$($Entry.Hostname): waiting for DHCP / VMTools IP / WinRM / reboot ($($Entry.Phase)); last check: $lastReason";$nextNotice=[datetime]::UtcNow.AddSeconds(30) }
        Start-Sleep -Seconds $script:RuntimePollSeconds
    } while ([datetime]::UtcNow -lt $deadline)
    throw "Guest verification timed out after $waitSeconds seconds. Last check: $lastReason"
}
function Invoke-EntryDeployment($entry) {
    $session=$null;$success=$true
        try {
            Write-Host "$($entry.Hostname): worker started at phase $($entry.Phase)."
            if ($entry.Phase -in @('New','CreateSubmitted')) {
                Write-Host "$($entry.Hostname): waiting for a clone slot."
                $queueWatch=[Diagnostics.Stopwatch]::StartNew()
                Enter-DeploymentGate $script:CloneGate
                try {
                    $entry.CloneQueueSeconds=[Math]::Round($queueWatch.Elapsed.TotalSeconds,1);Save-State
                    Write-Host "$($entry.Hostname): clone slot acquired after $($entry.CloneQueueSeconds) seconds."
            if ($entry.Phase -eq 'New') {
                $body=@{template_id=$template.id;cluster_id=$cluster.id;name=$entry.Hostname;description=$entry.Tag;is_full_copy=(Get-DeploymentFullCopy $Config);status='STOPPED';vcpu=[int]$Config.CpuCount;memory=[long]$Config.MemoryGB;memory_unit='GB'}
                $fields = New-CloudbaseCreateFields $Config $entry.Hostname $ad $horizon
                foreach ($key in $fields.Keys) {$body.Add($key,$fields[$key])}
                $entry.CloneFullCopy=$body.is_full_copy
                Write-Host "$($entry.Hostname): submitting clone with is_full_copy=$($body.is_full_copy)."
                Phase $entry 'CreateSubmitted'
                $response=@(Invoke-Aoc 'create-vm-from-content-library-template' @($body) -SensitiveBody)
                if ($response.Count -ne 1) {throw 'Unexpected create response; reconcile in AOC.'}
                $entry.VmId=$response[0].data.id;$entry.TaskId=$response[0].task_id;Save-State
            }
            if ($entry.Phase -eq 'CreateSubmitted') {
                if (-not $entry.VmId -or -not $entry.TaskId) {throw 'Create result uncertain. Reconcile VM/task in AOC; do not blindly resubmit.'}
                Wait-AocTask $entry.TaskId;Phase $entry 'Created'
            }
                } finally {Exit-DeploymentGate $script:CloneGate}
            }
            if ($entry.Phase -eq 'Created') {
                $vm=Get-AocVm $entry.VmId
                if ($vm.status -eq 'STOPPED') {
                    $entry.TaskId='';Phase $entry 'Starting'
                    $started=@(Invoke-Aoc 'start-vm' @{where=@{id=$entry.VmId}})
                    if ($started.Count -ne 1) {throw 'Unexpected start response.'}
                    $entry.TaskId=$started[0].task_id;Save-State
                } elseif ($vm.status -eq 'RUNNING') {Phase $entry 'Started'} else {throw 'Unexpected VM power status.'}
            }
            if ($entry.Phase -eq 'Starting') {Confirm-AocVmStarted $entry $cluster.id;Phase $entry 'Started'}
            if ($script:ProvisionOnly) {
                return [pscustomobject]@{Hostname=$entry.Hostname;Succeeded=$true;Entry=$entry}
            }
            if ($entry.Phase -notin @('Started','CloudbasePending','Verified')) {throw "Unsupported deployment phase: $($entry.Phase)"}
            if ($entry.Phase -eq 'Started') {Phase $entry 'CloudbasePending'}
            $session=Connect-Guest $entry $ad
            $verification=Invoke-Command -Session $session -ScriptBlock $script:GuestVerify -ArgumentList $entry.Hostname,$Config.DomainName,$false
            $entry.AgentService=$verification.Service
            Phase $entry 'Verified'
            return [pscustomobject]@{Hostname=$entry.Hostname;Succeeded=$true;Entry=$entry}
        } catch {
            $success=$false;$message=($_.Exception.Message -split '[\r\n]')[0]
            foreach ($secret in @(Get-AocRequestSecrets $Config;foreach ($redactionCredential in @($ad,$horizon)) {if ($redactionCredential) {$redactionCredential.GetNetworkCredential().Password}})) {if ($secret) {$message=$message.Replace($secret,'[REDACTED]')}}
            $entry.Error=$message;Save-State;Write-Warning "$($entry.Hostname): $message"
        } finally {if ($session) {Remove-PSSession $session -ErrorAction SilentlyContinue}}
    [pscustomobject]@{Hostname=$entry.Hostname;Succeeded=$success}
}
$interactiveCredentials=$null;$script:Config=$null
$script:AocToken='';$lock=$null;$originalTrusted=$null;$trustedSaved=$false
try {
    if (-not $IsWindows) { throw 'Use elevated PowerShell 7.2+ on the Windows controller.' }
    $principal=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {throw 'Run elevated.'}
    $script:Config=Get-Content $ConfigPath -Raw | ConvertFrom-Json -AsHashtable
    $interactiveCredentials=Set-InteractiveCredentials $Config @('Aoc','Domain','Horizon')
    $ad=$interactiveCredentials.Domain;$horizon=$interactiveCredentials.Horizon
    if ($Config.ContainsKey('CloneConcurrency')) {Write-Host 'CloneConcurrency is retired and ignored. Concurrency controls both pipeline stages.'}
    $runtime=Resolve-DeploymentRuntimeSettings $Config $PSBoundParameters
    foreach ($key in @('TimeoutSeconds','InstallTimeoutSeconds','PollSeconds')) {$Config[$key]=$runtime[$key]}
    $Concurrency=$runtime.Concurrency;$CloneConcurrency=$runtime.CloneConcurrency
    if ($Concurrency -gt 20) {Write-Warning 'Concurrency above 20 exceeds the engineering recommendation. Use 20 or less unless validated for your environment.'}
    $FastPollSeconds=$runtime.FastPollSeconds
    foreach ($key in @('AocUrl','AocUsername','TemplateName','ClusterName','DomainName','DomainControllerIP','DomainUsername','ConnectionServer','HorizonUsername','AgentSourcePath')) {if (-not $Config[$key]) {throw "Required configuration: $key"}}
    if ($Config.AocUrl -notmatch '^https://') {throw 'AocUrl must use HTTPS.'}
    foreach ($key in @('CpuCount','MemoryGB','TimeoutSeconds','InstallTimeoutSeconds','PollSeconds')) {if ([int]$Config[$key] -lt 1 -or [double]$Config[$key] -ne [int]$Config[$key]) {throw "Invalid positive integer: $key"}}
    $fullCopy=Get-DeploymentFullCopy $Config
    Write-Host "AOC clone is_full_copy: $fullCopy"
    $names=@(Get-DeploymentNames $Config)
    Write-Host "VM name = Windows hostname: $($names -join ', ')"
    if ($Config.DomainName -notmatch '^[A-Za-z0-9.-]+$' -or $Config.ConnectionServer -notmatch '^[A-Za-z0-9.-]+$' -or $Config.AgentFeatures -notmatch '^[A-Za-z0-9]+(,[A-Za-z0-9]+)*$') {throw 'Invalid domain / CS / feature list.'}
    if ($Config.HorizonUsername -match '["\r\n]' -or $horizon.GetNetworkCredential().Password -match '["\r\n]' -or $horizon.GetNetworkCredential().Password.EndsWith('\')) {throw 'Horizon credentials contain unsupported installer quoting characters.'}
    Assert-HorizonUsername $Config.HorizonUsername
    if ($Config.AgentSourcePath -notmatch '^C:\\[^\\/:*?"<>|]+\.exe$') {throw 'AgentSourcePath must be an EXE directly under C:\ inside the golden template, for example C:\HorizonAgent.exe.'}
    if ($null -ne (Get-AocOptionalProperty $Config 'CloudbaseCreateFields')) {
        if ($Config.CloudbaseCreateFields -isnot [System.Collections.IDictionary] -or -not $Config.CloudbaseCreateFields.Count) {
            throw 'CloudbaseCreateFields must be a non-empty object or null.'
        }
        $fields=New-CloudbaseCreateFields $Config $names[0] $ad $horizon
        foreach ($key in $fields.Keys) {
            if ($key -in @('template_id','cluster_id','name','description','is_full_copy','status','vcpu','memory','memory_unit')) {
                throw "CloudbaseCreateFields must not override deployment field: $key"
            }
        }
        $fields=$null
        $Config.CloudbaseScriptHash=(Get-FileHash -LiteralPath "$PSScriptRoot/Cloudbase-Desktop.ps1").Hash
    } else {
        throw 'CloudbaseCreateFields is required. See docs/cloudbase-deployment.md.'
    }
    $script:AocBase=($Config.AocUrl.TrimEnd('/') -replace '/v2/api$','')+'/v2/api'
    $login=Invoke-Aoc 'login' @{username=$Config.AocUsername;password=$interactiveCredentials.Aoc.GetNetworkCredential().Password;source=$Config.AocUserSource}
    $script:AocToken=$login.data.token
    $template=Get-AocOne 'get-content-library-vm-templates' @{name=$Config.TemplateName}
    $cluster=Get-AocOne 'get-clusters' @{name=$Config.ClusterName}
    $script:StateFile=Resolve-DeploymentFilePath $StatePath
    if (-not [IO.Path]::IsPathRooted($StatePath)) {
        $legacyPath=[IO.Path]::GetFullPath($StatePath)
        if ($legacyPath -ine $StateFile -and (Test-Path -LiteralPath $legacyPath)) {
            throw "A state file exists at the legacy process-relative path: $legacyPath. Intended PowerShell path: $StateFile. Inspect both files and pass the correct absolute StatePath; no deployment was started."
        }
    }
    Write-Host "Resolved batch state: $StateFile"
    $null=New-Item (Split-Path $StateFile) -ItemType Directory -Force
    $lock=[IO.File]::Open("$StateFile.lock",'OpenOrCreate','ReadWrite','None')
    if (Test-Path -LiteralPath ([IO.Path]::ChangeExtension($StateFile,'.cleanup.json'))) {throw 'Cleanup has started for this batch. Do not resume deployment with this StatePath; review the cleanup receipt and use a new batch for new VMs.'}
    $hash=Get-PublicConfigHash $Config
    if (Test-Path $StateFile) {
        $script:State=Get-Content $StateFile -Raw | ConvertFrom-Json -AsHashtable
        $savedCloudbase=Get-AocOptionalProperty (Get-AocOptionalProperty $State 'PublicConfig') 'CloudbaseCreateFields'
        $currentCloudbase=Get-AocOptionalProperty $Config 'CloudbaseCreateFields'
        if ([bool]$savedCloudbase -ne [bool]$currentCloudbase) {
            throw 'Deployment mode differs from the saved batch. Use the original configuration or a new StatePath.'
        }
        if ($State.ConfigHash -ne $hash) {
            throw 'Cloudbase batch configuration changed. Restore the original configuration and guest script.'
        }
    }
    else {$script:State=@{ConfigHash=$hash;Entries=@($names | ForEach-Object {@{Hostname=$_;Tag=('SimpleVDI:'+ [guid]::NewGuid());VmId='';TaskId='';Phase='New';IP='';Error=''}})}}
    foreach ($entry in $State.Entries) {
        $found=@(Invoke-Aoc 'get-vms' @{where=@{name=$entry.Hostname};first=2})
        if ($found.Count -and -not ($found.Count -eq 1 -and (Get-AocOptionalProperty $found[0] 'description') -eq $entry.Tag)) {throw "VM name conflict: $($entry.Hostname)"}
        if ($entry.VmId) {
            $savedVm=Get-AocVm $entry.VmId
            if ($savedVm.name -ine $entry.Hostname -or (Get-AocOptionalProperty $savedVm 'description') -ne $entry.Tag -or $savedVm.cluster.id -ne $cluster.id) {throw 'Saved VM ownership no longer matches.'}
        }
        if (-not $entry.VmId -and $found.Count -eq 1) {$entry.VmId=$found[0].id}
    }
    if ($ValidateOnly) {Write-Host 'AOC resources, config and VM names passed. No guests created. A clone test is required to verify AOC User Data delivery and guest initialization.';return}
    $publicSnapshot=@{}
    foreach ($key in $Config.Keys) {if ($key -notmatch 'Password$') {$publicSnapshot[$key]=$Config[$key]}}
    $State.PublicConfig=$publicSnapshot
    Save-State
    Start-Service WinRM
    $originalTrusted=[string](Get-Item WSMan:\localhost\Client\TrustedHosts).Value;$trustedSaved=$true
    Write-Host "Worker concurrency: $Concurrency; clone slots: $CloneConcurrency; Agent installation: no separate limit; polling: $FastPollSeconds seconds."
    if ($Concurrency -eq 1) {
        $results=@(foreach ($entry in $State.Entries) {Invoke-EntryDeployment $entry})
    } else {
        $definitions=@('Save-State','Phase','Connect-Guest','Invoke-EntryDeployment') | ForEach-Object {
            "function $_ {`n$((Get-Command $_ -CommandType Function).Definition)`n}"
        }
        $runner='param($context,$entry,[bool]$provisionOnly)'  + "`n" + @'
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$script:ParallelContext=$context
$script:ProvisionOnly=$provisionOnly
$script:WorkerEntry=$entry
$script:Config=$context.Config
$script:StateFile=$context.StateFile
$script:AocBase=$context.AocBase
$script:AocToken=$context.AocToken
$script:CloneGate=$context.CloneGate
$script:RuntimePollSeconds=$context.PollSeconds
foreach ($library in @('Aoc','Agent','Cloudbase','Parallel','Performance','Config')) { . (Join-Path $context.Root "lib/$library.ps1") }
$script:Identity=[scriptblock]::Create($context.Identity)
$ad=$context.DomainCredential;$horizon=$context.HorizonCredential
$template=$context.Template;$cluster=$context.Cluster
'@ + "`n" + ($definitions -join "`n") + "`nInvoke-EntryDeployment `$entry"
        $context=@{Gate=[object]::new();State=$State;StateFile=$StateFile;Root=$PSScriptRoot;Config=$Config;AocBase=$script:AocBase;AocToken=$script:AocToken;Identity=$script:Identity.ToString();DomainCredential=$ad;HorizonCredential=$horizon;Template=$template;Cluster=$cluster;CloneGate=[Threading.SemaphoreSlim]::new($CloneConcurrency,$CloneConcurrency);PollSeconds=$FastPollSeconds;PipelineProvisioning=$true;CloneConcurrency=$CloneConcurrency}
        try {$results=@(Invoke-ParallelDeployment $State.Entries $Concurrency $context $runner)}
        finally {$context.CloneGate.Dispose()}
    }
    $failed=@($results | Where-Object {-not $_.Succeeded}).Count
    $State.Entries | ForEach-Object {[pscustomobject]@{Hostname=$_.Hostname;VmId=$_.VmId;IP=$_.IP;Phase=$_.Phase;AgentService=(Get-AocOptionalProperty $_ 'AgentService');CloneFullCopy=(Get-AocOptionalProperty $_ 'CloneFullCopy');CloneQueueSeconds=(Get-AocOptionalProperty $_ 'CloneQueueSeconds');Error=$_.Error}} | Export-Csv ([IO.Path]::ChangeExtension($StateFile,'.csv')) -NoTypeInformation -Encoding utf8BOM
    $timings=@(foreach ($entry in $State.Entries) {
        $phases=Get-AocOptionalProperty $entry 'PhaseSeconds'
        if ($phases) {foreach ($phaseName in $phases.Keys) {
            [pscustomobject]@{Hostname=$entry.Hostname;Phase=$phaseName;ElapsedSeconds=$phases[$phaseName]}
        }}
    })
    $timingPath=[IO.Path]::ChangeExtension($StateFile,'timings.csv')
    $timings | Export-Csv $timingPath -NoTypeInformation -Encoding utf8BOM
    Write-Host "Phase timing report: $timingPath"
    if ($failed) {throw "$failed VM(s) failed. Fix the cause and rerun with the same config/state."}
} finally {
    Write-Progress -Activity 'Simple Horizon deployment' -Completed
    if ($trustedSaved) {Set-Item WSMan:\localhost\Client\TrustedHosts -Value $originalTrusted -Force}
    if ($lock) {$lock.Dispose()}
    $script:AocToken=''
    Clear-InteractiveCredentials $script:Config $interactiveCredentials
    $ad=$null;$horizon=$null;$context=$null
}
