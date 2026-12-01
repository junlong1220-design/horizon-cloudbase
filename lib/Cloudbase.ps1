function New-CloudbaseCreateFields {
    param($Config,[string]$Hostname,[pscredential]$DomainCredential,[pscredential]$HorizonCredential)

    $template = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../Cloudbase-Desktop.ps1') -Raw
    $brokerPassword = $HorizonCredential.GetNetworkCredential().Password
    if ($brokerPassword -match '["\r\n]' -or $brokerPassword.EndsWith('\')) {
        throw 'Cloudbase mode requires a Horizon registration password without double quotes, line breaks, or a trailing backslash.'
    }
    $firewallMode = Get-AocOptionalProperty $Config 'CloudbaseFirewallMode'
    if ($null -eq $firewallMode) { $firewallMode = 'Disable' }
    if ($firewallMode -notin @('Disable','Preserve')) { throw 'CloudbaseFirewallMode must be Disable or Preserve.' }
    $installTimeout = Get-AocOptionalProperty $Config 'InstallTimeoutSeconds'
    if ($null -eq $installTimeout) { $installTimeout = 1800 }
    $parameters = @{
        installTimeout = $installTimeout
        firewallMode = $firewallMode
        adDns = $Config.DomainControllerIP
        domain = $Config.DomainName
        domainUser = $DomainCredential.UserName
        domainPassword = $DomainCredential.GetNetworkCredential().Password
        broker = $Config.ConnectionServer
        brokerUser = $HorizonCredential.UserName
        brokerPassword = $brokerPassword
        installer = $Config.AgentSourcePath
        features = $Config.AgentFeatures
        hostname = $Hostname
        ouPath = Get-AocOptionalProperty $Config 'OUPath'
    }
    $scriptText = [regex]::Replace($template, '(?m)^\$(\w+) = ''[^\r\n]*''\r?$', {
        param($match)
        $name = $match.Groups[1].Value
        if (-not $parameters.ContainsKey($name)) { return $match.Value }
        return '$' + $name + " = '" + ([string]$parameters[$name]).Replace("'", "''") + "'"
    })
    $bytes = [Text.Encoding]::UTF8.GetBytes($scriptText)
    if ($bytes.Length -gt 32768) { throw 'Rendered User Data exceeds 32 KB.' }
    $json = ConvertTo-Json -InputObject $Config.CloudbaseCreateFields -Depth 40 -Compress
    $tokens = [regex]::Matches($json, '"\{\{USER_DATA(?:_BASE64)?\}\}"')
    if ($tokens.Count -ne 1) {
        throw 'CloudbaseCreateFields must contain exactly one {{USER_DATA}} or {{USER_DATA_BASE64}} string value.'
    }
    $json = [regex]::Replace($json, '"\{\{(?:USER_DATA(?:_BASE64)?|HOSTNAME|DNS_SERVER)\}\}"', {
        param($match)
        $value = switch ($match.Value) {
            '"{{USER_DATA}}"' { $scriptText }
            '"{{USER_DATA_BASE64}}"' { [Convert]::ToBase64String($bytes) }
            '"{{HOSTNAME}}"' { $Hostname }
            '"{{DNS_SERVER}}"' { $Config.DomainControllerIP }
        }
        ConvertTo-Json -InputObject $value -Compress
    })
    ConvertFrom-Json -InputObject $json -AsHashtable
}
