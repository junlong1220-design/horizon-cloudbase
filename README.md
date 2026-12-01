# Horizon Deployment with Cloudbase-init

Create Windows guest VMs from an AOC template, obtain DHCP addresses, rename and reboot, join AD and reboot, silently install Horizon Agent, reboot, and verify the `wsnm` service. Confirm broker registration separately in Horizon Console.

## Requirements

- A Windows controller machine for running this script with elevated PowerShell 7.2 or later.
- Network access to Arcfra Operation Center, guest OS WinRM on TCP 5985, Active Directory, and the Horizon Connection Server.
- A golden image template with VM Tools, Cloudbase-Init configured to run user data with administrative privileges, and DHCP.
- AD DNS reachable through PowerShell remoting, with the `DNS Server` module and an account authorized to delete DNS records for cleanup.

Usernames and passwords are requested interactively. Do not store them in JSON. The domain account can be entered as `administrator@demo.com`; the Horizon registration account must use the `DEMO\administrator` format.

## 1. Prepare the Cloudbase-Init template

Follow the [Cloudbase-Init deployment guide](./docs/cloudbase-deployment.md) to install VM Tools, optimize Windows, configure Cloudbase-Init and seal the template. Place the signed Horizon Agent EXE in the template. Cloudbase-Init handles guest setup. The controller uses WinRM to verify the result.


## 2. Configure and deploy

Copy `init.example.json` to `init.json`. Configure the AOC endpoint, template, cluster, VM naming, AD, Horizon and `CloudbaseCreateFields` using the [deployment guide](./docs/cloudbase-deployment.md). Enter AOC, AD and Horizon credentials when prompted.

```powershell
.\Deploy.ps1 -ConfigPath .\init.json -StatePath .\batch-102.json -ValidateOnly
.\Deploy.ps1 -ConfigPath .\init.json -StatePath .\batch-102.json
```

Use a fresh batch state for new VMs. To resume, rerun with the same configuration, guest script and state. Retain older batch files for cleanup and keep the matching older release if you need to resume a legacy deployment.

## 3. Enroll deployed VMs into an existing Horizon manual pool

Stage two uses Horizon PowerCLI on the Windows controller. Stage one (`Deploy.ps1`) remains independent and does not require PowerCLI. Create the target pool once in Horizon Console as **Manual / Other sources**. Use its exact Pool ID, not its display name. This script does not create pools, change user assignments, or grant entitlements.

Install the matching [Omnissa Horizon PowerCLI package](https://developer.omnissa.com/horizon-powercli/download/) and the `Omnissa.Horizon.Helper` module under a path in `$env:PSModulePath`. Confirm both modules and the required helper commands are available:

```powershell
Import-Module Omnissa.VimAutomation.HorizonView
Import-Module Omnissa.Horizon.Helper
Get-Command Connect-HVServer,Get-HVPool,Get-HVQueryFilter,Get-HVQueryResult,Add-HVDesktop
```

For initial configuration only:

```powershell
Copy-Item .\horizon-pool.example.json .\horizon-pool.json
notepad .\horizon-pool.json
```

```json
{
  "ConnectionServer": "192.168.1.10",
  "PoolName": "YOUR-EXISTING-POOL-ID"
}
```

A blank PoolName prompts interactively. This separate file keeps pool settings out of the existing deployment configuration hash. Keep `init.json` ConnectionServer pointed at the pod used for Agent registration; the enrollment endpoint must address that same pod. Use a trusted certificate and its matching FQDN if the IP does not match the certificate. The script does not disable certificate validation. Horizon administrator credentials are entered once per invocation and are not stored in JSON or receipts.

Run the two stages separately:

```powershell
.\Deploy.ps1 -ConfigPath .\init.json -StatePath .\batch-102.json
.\Add-HorizonPoolMachines.ps1 -StatePath .\batch-102.json
.\Add-HorizonPoolMachines.ps1 -StatePath .\batch-102.json -Execute
```

The second command is a live read-only Horizon preview: it reports existing membership and registration readiness without adding machines or saving a receipt. Review that result, then run the third command to enroll. Execute is an explicit choice; `Deploy.ps1` never adds machines to a pool automatically. After stage one succeeds, a single follow-up `Add-HorizonPoolMachines.ps1 -StatePath .\batch-102.json -Execute` runs stage two.

Only error-free `Verified` deployment entries are selected. The script constructs exact guest FQDNs from saved hostnames and DomainName, queries registered unmanaged machines, and waits for `AVAILABLE` before adding each machine. It rejects duplicate broker identities and membership in another pool. It does not independently compare the Horizon machine to an AOC BIOS UUID; protect batch files and resolve stale broker registrations before enrollment. A pool lookup or permission failure is not treated as an empty result.

Already confirmed members are skipped. Each new addition is submitted once per run and then verified against Horizon pool membership. A `Completed` entry means membership was observed, not that a Horizon Client session was tested. Entitle users/groups and verify client connectivity separately. Operations run sequentially; each VM has a maximum registration/membership wait of 600 seconds, with 5-second polling. These can be overridden with `-TimeoutSeconds` and `-PollSeconds` if needed.

The original deployment state is not edited. Results are stored beside it as `batch-102.horizon.json`, bound to the batch tags, DNS domain, server and target pool ID. Keep all files together. A batch lock prevents overlap with deployment or cleanup. A cleanup receipt blocks enrollment.

For selected machines only:

```powershell
.\Add-HorizonPoolMachines.ps1 -StatePath .\batch-102.json -Names 'VDI-0001','VDI-0002' -Execute
```

Every explicitly selected name must be present and Verified. To resume an incomplete run, fix the cause and rerun with the same files. The script rechecks live membership even for Completed entries. If a result is `Submitted` or `Uncertain`, it will observe membership but will not automatically repeat the add. Inspect Console first. Only if no add is pending and the machine remains unassigned should an administrator explicitly permit another attempt, limited to the affected names:

```powershell
.\Add-HorizonPoolMachines.ps1 -StatePath .\batch-102.json -Names 'VDI-0001' -Execute -RetryUncertain
```

Inspect incomplete results:

```powershell
(Get-Content .\batch-102.horizon.json -Raw | ConvertFrom-Json).Entries |
    Where-Object { $_.Error -or $_.Phase -ne 'Completed' } |
    Format-List Hostname,DnsName,Phase,Error
```

Cleanup still does not remove Horizon pool entries or registrations. Retire them separately before reusing VM names. Do not reuse the old enrollment receipt for newly created VMs. New deployments require a new state path.

API references: [Add-HVDesktop](https://developer.omnissa.com/horizon-powercli/Omnissa.Horizon.Helper/Add-HVDesktop/), [registered unmanaged machines](https://developer.omnissa.com/horizon-apis/view/versions/2406/vdi.resources.RegisteredPhysicalMachine.RegisteredPhysicalMachineInfo/). PowerCLI uses View APIs, which Omnissa has announced will be deprecated in a future release; keep this stage separate for future REST migration.

## 4. Cleanup: preview, execute and resume

Cleanup forcibly powers off selected batch VMs, moves them to the AOC recycle bin, and deletes matching forward A/AAAA and reverse PTR DNS records. It does not permanently delete VMs, AD computer accounts, or Horizon Console entries. Forced power-off interrupts running workloads. Restoring a recycled VM may require DNS re-registration.

### Step 1: select the correct batch

Use elevated PowerShell 7.2+ on the controller, open the project directory, and identify the deployment state for the batch to remove. Keep `init.json` pointed at the correct AOC, cluster and DNS domain. Stop deployment before cleanup.

### Step 2: preview

```powershell
.\Cleanup.ps1 -StatePath 'C:\horizon-simple\batch-101.json'
```

Enter AOC and AD credentials. Review the VM names/IDs and DNS records. Without `-Execute`, no VM or DNS changes are made. Preview may temporarily update controller TrustedHosts for DNS remoting and restores it afterward.

### Step 3: execute

```powershell
.\Cleanup.ps1 -StatePath 'C:\horizon-simple\batch-101.json' -Execute
```

To clean only selected VMs from that batch:

```powershell
.\Cleanup.ps1 -StatePath .\batch-101.json -Names 'vm-0001','vm-0002' -Execute
```

The script verifies saved VM IDs, ownership tags, cluster, and active VM names. AOC recycle-bin names are accepted only with confirmed recycle state and matching identity. DNS uses the original batch hostnames, not recycle-bin names.

### Step 4: check completion

Successful entries show `recycled; matching DNS records removed`. Progress is saved separately in `batch-101.cleanup.json`; keep it together with `batch-101.json`.

To list incomplete entries:

```powershell
(Get-Content .\batch-101.cleanup.json -Raw | ConvertFrom-Json).Entries |
    Where-Object { $_.Error -or $_.Phase -ne 'Completed' } |
    Format-List Hostname,Phase,TaskId,Error
```

### Step 5: resume if needed

Fix the reported cause and rerun the same cleanup command. Already recycled VMs can continue DNS cleanup without another recycle request.
For uncertain results, inspect AOC without changing VMs/DNS/state:

```powershell
.\diagnostics\Get-CleanupDiagnostics.ps1 -StatePath .\batch-101.json -Names 'vm-0001'
```

If `RecyclePending` has no task ID, automatic resubmission is blocked. Check AOC task center. If the VM is stopped and no recycle task is active, manually move it to the recycle bin, then rerun cleanup. Do not blindly clear its phase or delete the receipt.

If a state save reports access denied, check permissions, read-only attributes and processes holding the reported file. The scripts retry transient file errors; persistent failures need investigation. Do not automatically adopt temporary snapshots as state.

Once cleanup starts, deployment with that state is blocked. For new deployments, use a new state path and unused names. AD computer accounts remain and may need separate administrative review before names are reused.

## Troubleshooting deployment

For CloudbasePending, inspect `C:\Windows\Temp\cloudbase_init_run.log` in the guest and check DHCP, VM Tools IP reporting and domain WinRM. For an uncertain AOC task, review Task Center before retrying. See the [deployment guide](./docs/cloudbase-deployment.md).
