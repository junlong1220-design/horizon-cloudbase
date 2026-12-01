#ps1_sysnative
$ErrorActionPreference = 'Stop'

# Deploy.ps1 uses lib/Cloudbase.ps1 to fill these assignments before sending user data.
# For automated deployments, edit init.json and enter credentials on the controller.

# init.json: DomainName, DomainControllerIP, OUPath (optional), ConnectionServer
$domain = ''
$adDns = ''
$ouPath = ''
$broker = ''

# init.json: AgentSourcePath, AgentFeatures, InstallTimeoutSeconds, CloudbaseFirewallMode
$installer = ''
$features = ''
$installTimeout = ''
$firewallMode = ''

# Generated for each VM from the deployment name.
$hostname = ''

# Interactive AD join and Horizon registration credentials.
$domainUser = ''
$domainPassword = ''
$brokerUser = ''
$brokerPassword = ''

if (-not ($domain -and $adDns -and $broker -and $installer -and $features -and
          $installTimeout -and $firewallMode -and $hostname -and $domainUser -and
          $domainPassword -and $brokerUser -and $brokerPassword)) {
    throw 'Missing guest configuration. Render user data with Deploy.ps1 or fill the assignments for a manual AOC test.'
}

$state = 'HKLM:\SOFTWARE\SimpleVDI\CloudbaseDesktop'
$log = 'C:\Windows\Temp\cloudbase_init_run.log'
function Write-ProgressLog([string]$Message) {
    Add-Content -LiteralPath $log -Value "$(Get-Date -Format o) $Message"
}

function Enable-GuestWinRM {
    Enable-PSRemoting -SkipNetworkProfileCheck -Force -ErrorAction Stop
    if ((Get-Service -Name WinRM).Status -ne 'Running') {
        throw 'WinRM did not start.'
    }
    if (-not (Test-WSMan -ComputerName localhost -Port 5985 -ErrorAction Stop)) {
        throw 'The WinRM HTTP listener did not respond.'
    }
}

function Set-GuestStage([string]$Name) {
    Set-ItemProperty -Path $state -Name Stage -Value $Name
    Set-ItemProperty -Path $state -Name StageStatus -Value 'Running'
}

$exitCode = 1002
$step = 'Configuration'
try {
    if (-not (Test-Path $state)) { New-Item -Path $state -Force | Out-Null }
    $saved = Get-ItemProperty -Path $state
    if ($saved.Completed -eq 1) { exit 0 }

    $step = 'WinRM verification endpoint'
    Set-GuestStage $step
    Enable-GuestWinRM
    Write-ProgressLog 'WinRM PowerShell remoting enabled at initialization startup.'

    $computer = Get-CimInstance Win32_ComputerSystem
    $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')
    if (-not $computer.PartOfDomain -and -not $saved.NamePreparationBoot) {
        $step = 'DHCP IPv4 configuration'
        Set-GuestStage $step
        for ($attempt = 0; $attempt -lt 30; $attempt++) {
            $adapters = @(Get-NetAdapter | Where-Object Status -eq 'Up')
            if ($adapters.Count -gt 0) { break }
            Start-Sleep -Seconds 2
        }
        if ($adapters.Count -ne 1) { throw 'DHCP configuration requires one active desktop adapter.' }
        $index = $adapters[0].ifIndex
        if ((Get-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4).Dhcp -ne 'Enabled') {
            Set-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4 -Dhcp Enabled
        }
        for ($attempt = 0; $attempt -lt 30; $attempt++) {
            $lease = Get-NetIPAddress -InterfaceIndex $index -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.PrefixOrigin -eq 'Dhcp' -and $_.AddressState -eq 'Preferred' } |
                Select-Object -First 1
            if ($lease) { break }
            Start-Sleep -Seconds 2
        }
        if (-not $lease) { throw 'No usable DHCP IPv4 lease was observed on the desktop adapter.' }
        Write-ProgressLog "DHCP IPv4 address $($lease.IPAddress) on $($adapters[0].Name)."
    }

    # RDP is useful for support but is not required for domain join or Agent installation.
    try {
        $terminalServer = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
        Set-ItemProperty -Path $terminalServer -Name fDenyTSConnections -Value 0
        Set-ItemProperty -Path "$terminalServer\WinStations\RDP-Tcp" -Name UserAuthentication -Value 1
        Enable-NetFirewallRule -Name 'RemoteDesktop-UserMode-In-TCP' -ErrorAction Stop
        Start-Service -Name TermService -ErrorAction Stop
        $rdp = Get-CimInstance -Namespace 'root/cimv2/TerminalServices' -ClassName Win32_TerminalServiceSetting
        if ($rdp.AllowTSConnections -ne 1) {
            throw 'Remote Desktop connections are blocked by effective policy.'
        }
        Write-ProgressLog 'Windows Remote Desktop enabled with Network Level Authentication.'
    } catch {
        $detail = ($_.Exception.Message -split '[\r\n]')[0]
        Write-ProgressLog "WARNING: Windows Remote Desktop setup failed. $detail"
    }

    $step = 'Computer name'
    Set-GuestStage $step
    if ($hostname -notmatch '^(?![0-9]+$)[A-Za-z0-9](?:[A-Za-z0-9-]{0,13}[A-Za-z0-9])?$') {
        throw 'Set hostname to a valid Windows computer name of at most 15 characters.'
    }
    if ($computer.PartOfDomain -and ($computer.Domain -ine $domain -or $computer.Name -ine $hostname)) {
        throw 'The joined guest does not match the requested name and domain.'
    }
    if ($saved.NamePreparationBoot -eq $boot) { exit 1003 }
    if (-not $computer.PartOfDomain -and -not $saved.NamePreparationBoot) {
        if ($computer.Name -ine $hostname) {
            Rename-Computer -NewName $hostname -Force -ErrorAction Stop
        }
        Set-ItemProperty -Path $state -Name NamePreparationBoot -Value $boot
        Write-ProgressLog "Computer name prepared for $hostname. Cloudbase-Init will reboot and resume."
        exit 1003
    }

    if ($computer.Name -ine $hostname) { throw 'Requested computer name did not take effect after reboot.' }

    $step = 'Domain join'
    Set-GuestStage $step
    if (-not $computer.PartOfDomain) {
        if ($domainUser -like 'REPLACE_*' -or $domainPassword -like 'REPLACE_*') {
            throw 'Set the delegated AD join credentials.'
        }
        $step = 'AD DNS configuration'
        Set-GuestStage $step
        $dnsAddress = $null
        if (-not [System.Net.IPAddress]::TryParse($adDns, [ref]$dnsAddress) -or
            $dnsAddress.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
            throw 'Set adDns to the AD DNS server IPv4 address.'
        }
        $interfaces = @()
        for ($attempt = 0; $attempt -lt 20; $attempt++) {
            $interfaces = @(Get-NetIPConfiguration | Where-Object {
                $_.NetAdapter.Status -eq 'Up' -and $_.IPv4DefaultGateway
            })
            if ($interfaces.Count -gt 0) { break }
            Start-Sleep -Seconds 3
        }
        if ($interfaces.Count -ne 1) {
            throw 'Expected exactly one active interface with an IPv4 default gateway.'
        }
        $interface = $interfaces[0]
        Set-DnsClientServerAddress -InterfaceIndex $interface.InterfaceIndex -ServerAddresses $adDns
        Clear-DnsClientCache
        Write-ProgressLog "AD DNS set to $adDns on $($interface.InterfaceAlias)."
        $step = 'AD domain controller discovery'
        Set-GuestStage $step
        $ready = $false
        for ($attempt = 0; $attempt -lt 30; $attempt++) {
            & nltest.exe "/dsgetdc:$domain" /force | Out-Null
            if ($LASTEXITCODE -eq 0) { $ready = $true; break }
            Start-Sleep -Seconds 5
        }
        if (-not $ready) {
            Write-ProgressLog "Domain controller discovery failed for $domain (nltest exit code $LASTEXITCODE). Check AD DNS and network connectivity."
            throw 'AD domain controller discovery failed.'
        }
        $step = 'AD Add-Computer'
        Set-GuestStage $step
        $credential = [pscredential]::new($domainUser, (ConvertTo-SecureString $domainPassword -AsPlainText -Force))
        $joinOptions = @{}
        if ($ouPath) { $joinOptions.OUPath = $ouPath }
        $result = Add-Computer @joinOptions -DomainName $domain -Credential $credential -PassThru -ErrorAction Stop
        if (-not $result.HasSucceeded) { throw 'Add-Computer did not report success.' }
        Write-ProgressLog 'Domain join completed. Cloudbase-Init will reboot and resume.'
        exit 1003
    }
    if (-not (Test-ComputerSecureChannel -ErrorAction Stop)) {
        throw 'The domain secure channel is unavailable.'
    }

    $step = 'Windows Firewall'
    Set-GuestStage $step
    if ($firewallMode -eq 'Disable') {
        Set-NetFirewallProfile -Profile Domain,Private,Public -Enabled False -ErrorAction Stop
        if (Get-NetFirewallProfile -PolicyStore ActiveStore | Where-Object Enabled -eq 'True') {
            throw 'An effective firewall profile remains enabled. Check domain policy.'
        }
        Write-ProgressLog 'All Windows Firewall profiles are disabled.'
    } elseif ($firewallMode -ne 'Preserve') {
        throw 'Set firewallMode to Disable or Preserve.'
    }

    $step = 'Horizon Agent installation'
    Set-GuestStage $step
    if (-not $saved.AgentInstallBoot) {
        if ($brokerUser -notmatch '^[A-Za-z0-9_.-]+\\[A-Za-z0-9_.@-]+$' -or
            $brokerPassword -like 'REPLACE_*' -or
            $brokerPassword -match '["\r\n]' -or $brokerPassword.EndsWith('\')) {
            throw 'Set the Horizon registration account as NETBIOS\user and supply a supported password.'
        }
        if (Get-Service -Name wsnm -ErrorAction SilentlyContinue) {
            throw 'An Agent already exists. Inspect its registration and installation state.'
        }
        $step = 'Horizon Agent installer validation'
        Set-GuestStage $step
        if (-not (Test-Path -LiteralPath $installer -PathType Leaf)) {
            throw 'The configured installer file does not exist in the guest.'
        }
        if (Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($installer)) -ErrorAction SilentlyContinue) {
            throw 'The Agent installer is already running. Inspect it before retrying.'
        }
        Write-ProgressLog 'Checking Horizon Agent installer signature.'
        $signature = Get-AuthenticodeSignature -FilePath $installer
        Write-ProgressLog "Installer signature status: $($signature.Status)."
        if ($signature.Status -ne 'Valid') { throw 'The Horizon Agent installer signature is not valid.' }

        $step = 'Horizon Agent installation'
        Set-GuestStage $step

        $passwordProperty = $brokerPassword
        if ($brokerPassword -match '\s') {
            $passwordProperty = '\"' + $brokerPassword + '\"'
        }
        $arguments = '/s /v "/qn REBOOT=ReallySuppress ADDLOCAL={3} VDM_VC_MANAGED_AGENT=0 VDM_SERVER_NAME={0} VDM_SERVER_USERNAME={1} VDM_SERVER_PASSWORD={2}"' -f $broker, $brokerUser, $passwordProperty, $features
        $timeoutMs = [int]$installTimeout * 1000
        Write-ProgressLog "Starting Horizon Agent installer. Timeout: $installTimeout seconds."
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $installer
        $startInfo.Arguments = $arguments
        $startInfo.WorkingDirectory = Split-Path -Parent $installer
        $startInfo.UseShellExecute = $false
        $installWatch = [Diagnostics.Stopwatch]::StartNew()
        $process = [System.Diagnostics.Process]::Start($startInfo)
        try {
            Write-ProgressLog "Agent installer PID: $($process.Id)."
            if (-not $process.WaitForExit($timeoutMs)) {
                Write-ProgressLog 'Agent installer timed out and remains running. Inspect it before retrying.'
                throw 'Agent installer timed out.'
            }
            $installerExit = $process.ExitCode
        } finally {
            $process.Dispose()
        }
        Write-ProgressLog "Installer exit code $installerExit. Elapsed seconds: $([int]$installWatch.Elapsed.TotalSeconds)."
        if ($installerExit -notin @(0, 3010)) {
            throw 'Horizon Agent installer failed.'
        }
        Set-ItemProperty -Path $state -Name AgentInstallBoot -Value $boot
        Write-ProgressLog 'Agent installer succeeded. Cloudbase-Init will reboot and verify the service.'
        exit 1003
    }
    if ($saved.AgentInstallBoot -eq $boot) { exit 1003 }

    $step = 'Post-reboot verification'
    Set-GuestStage $step
    $service = Get-Service -Name wsnm
    $service.WaitForStatus('Running', [TimeSpan]::FromMinutes(2))
    if (Test-Path -LiteralPath $installer) { Remove-Item -LiteralPath $installer -Force }
    Set-ItemProperty -Path $state -Name StageStatus -Value Completed
    Set-ItemProperty -Path $state -Name Completed -Value 1
    Write-ProgressLog 'Domain secure channel and Horizon Agent service verified. Confirm registration in Horizon Console.'
    $exitCode = 0
} catch {
    Set-ItemProperty -Path $state -Name StageStatus -Value Failed -ErrorAction SilentlyContinue
    # Exception details and command arguments may contain secrets.
    Write-ProgressLog "FAILED at $step. See Windows or installer events for details."
    if ($step -eq 'AD DNS configuration') { Write-ProgressLog ($_.Exception.Message -split '[\r\n]')[0] }
    if ($step -eq 'AD Add-Computer') {
        Write-ProgressLog "Add-Computer failed (HRESULT $($_.Exception.HResult)). See C:\Windows\debug\NetSetup.log for the join result."
    }
    if ($step -eq 'WinRM verification endpoint') { Write-ProgressLog 'Check WinRM service, HTTP listener and effective domain Group Policy.' }
    if ($step -eq 'Windows Firewall') { Write-ProgressLog 'Check effective firewall policy and domain GPO.' }
}
exit $exitCode
