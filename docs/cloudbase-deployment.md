# Deploy Windows desktops with Cloudbase-Init

Prepare Windows 10 with VM Tools and drivers, run the selected OSOT optimizations, then install and configure Cloudbase-Init using the Arcfra Windows initialization guide. Mark the template as having the VM Initialization Tool installed. The normal first boot configuration must run the User Data plugin and allow Cloudbase-Init to reboot. Complete any Sysprep work before sealing. Place the signed Horizon Agent EXE at the configured AgentSourcePath. Use a clean template without an existing Agent installation or the HKLM:\SOFTWARE\SimpleVDI\CloudbaseDesktop registry key.

## Configure init.json

For this template, install Windows, install Arcfra VM Tools, apply Windows updates and reboot, run Omnissa OS Optimization Tool (OSOT), then install and configure Cloudbase-Init before sealing.

Use the existing DomainName, DomainControllerIP, OUPath, ConnectionServer, AgentSourcePath and AgentFeatures fields. Set SkipAocCertificateCheck to true to use the legacy behavior for a lab AOC with an untrusted certificate. The setting applies to AOC login and API calls, including User Data delivery. Keep it false when the controller trusts the AOC certificate. For the initial test, set Count and Concurrency to 1 and choose an unused VM name and batch state file.

The example config includes the AOC 4.10.0 payload for POST /v2/api/create-vm-from-content-library-template. The endpoint takes a JSON array of VM objects. Each VM object includes cloud_init with hostname, nameservers (an array of DNS addresses), and user_data. Use the literal "{{USER_DATA}}" token. AOC expects raw script text in this field and limits it to 32 KiB. The script substitutes the VM name and DomainControllerIP for the other tokens. Network settings are inherited from the template unless you explicitly configure them.

See [AOC 4.10.0 OpenAPI](https://code.arcfra.com/specs/4.10.0-swagger.json) for the request schema. For another release, verify its schema before copying this configuration.

The controller prompts for credentials as before. Enter a delegated AD account that can join machines to the target OU and is authorized for WinRM verification on the joined guests. Enter a Horizon registration account in NETBIOS\user format. This installation path requires a registration password without double quotes, line breaks, or a trailing backslash. Use short-lived credentials because AOC and VM initialization media can retain User Data. Base64 is an encoding. Keep credentials out of init.json and use a harmless probe when inspecting or sharing requests.

## Run and verify

Run from elevated PowerShell 7 on the controller.

```powershell
.\Deploy.ps1 -ConfigPath .\init.json -StatePath .\batch-cloudbase-001.json -ValidateOnly
.\Deploy.ps1 -ConfigPath .\init.json -StatePath .\batch-cloudbase-001.json
```

ValidateOnly checks controller-side configuration and payload rendering. A real creation is needed to validate the AOC contract and first boot. Keep VM Tools IP reporting and domain WinRM reachable on TCP 5985 for controller verification. User Data enables Windows PowerShell remoting and checks the local WinRM HTTP listener at startup, before RDP, rename, and domain join. It checks WinRM again after the Agent reboot. The controller uses the AD account, so successful authentication still requires domain join. With CloudbaseFirewallMode set to Preserve, make sure the effective WinRM inbound rules allow TCP 5985 from the controller. Windows can restrict Public-profile rules to the local subnet. Use a domain policy scoped to the controller address when needed. The controller waits up to TimeoutSeconds + InstallTimeoutSeconds during CloudbasePending. Defaults are 900 + 1800 seconds. The guest installer timeout is set when User Data is submitted.

For a new workgroup VM, User Data enables WinRM, enables IPv4 DHCP on the single active desktop adapter and waits for a preferred lease. It then enables Windows Remote Desktop with Network Level Authentication and the built-in TCP firewall rule. Use a Windows edition that supports hosting RDP, such as Pro or Enterprise. Test RDP from the management network with an authorized Windows account. Then User Data renames the guest if necessary and requests one reboot even when the metadata already supplied the name before discovering AD through DNS and joining the domain. After the domain reboot it disables the Domain, Private and Public Windows Firewall profiles. Set CloudbaseFirewallMode to Preserve in init.json to keep the firewall profile settings. The guest checks effective firewall policy again after the Agent reboot. If a domain GPO enforces the firewall, review the policy for the target OU. After the domain reboot, initialization continues under the Cloudbase service account without an interactive administrator login. It installs the Agent from the local EXE, and reboots again. After checking the secure channel and the wsnm service, it removes the installer and writes a completion marker. Deploy.ps1 waits in CloudbasePending for that marker, checks the VM identity, and verifies hostname, domain and service before recording Verified. Confirm broker registration in Horizon Console. If applicable, run Add-HorizonPoolMachines.ps1 using the same batch state.

Check C:\Windows\Temp\cloudbase_init_run.log in the guest if initialization stalls. If the guest returns a retryable failure, fix the cause and reboot the VM to let Cloudbase-Init try again. If an installer failed after creating the Agent service, inspect the partial installation before retrying. Rerun the same deployment command with the same configuration and state. Changes to the initialization payload or guest script require a new batch state for new VMs.

## Run directly from AOC User Data

For a single test VM, copy Cloudbase-Desktop.ps1 into AOC User Data with #ps1_sysnative on the first line. For manual submission, fill every assignment in the configuration block except the optional ouPath. Specify installTimeout in seconds (for example 1800) and firewallMode as Preserve or Disable. Deploy.ps1 fills these assignments automatically during normal deployments. Set AD DNS in AOC. Use temporary credentials because initialization data can be retained. Check the guest log and Horizon Console after startup.

If Remote Desktop setup fails, User Data logs a warning with the Windows error and continues. Verify RDP separately after deployment. The guest attempts RDP setup again on each initialization reboot.

Before joining AD, User Data explicitly sets the configured DomainControllerIP as IPv4 DNS on the single active guest interface with an IPv4 default gateway. DHCP still supplies the IP and gateway. For direct User Data tests, set adDns in Cloudbase-Desktop.ps1. A guest with zero or multiple eligible interfaces stops at AD DNS configuration for review.
