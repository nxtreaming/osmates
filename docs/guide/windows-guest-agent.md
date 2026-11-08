# Allow the Windows guest agent

The guest agent is unsigned in this beta. Smart App Control or your organization's policy may block it.

## Find the installed guest agent

OSMates uses `osmates-agent.exe` to run commands, copy files and read Windows controls. It also installs OSMates' drivers and shuts Windows down when asked.

Windows Setup installs it from OSMates' answer disc. For an imported machine, Prepare for OSMates or Install OSMates on the OSMATES disc installs it.

| Item | Value |
|---|---|
| Program | `C:\Program Files\OSMates\osmates-agent.exe` |
| Windows service | `OSMatesAgent` |
| Product name | OSMates |
| Signature status | `NotSigned` |

At startup, OSMates replaces a different guest-agent build with the one included in the app. Each release includes a new agent, so its file contents and hash change with updates.

## See which guest agent a machine has

1. In Windows File Explorer, open `C:\Program Files\OSMates`.
2. Open Properties for `osmates-agent.exe`, then Details.
3. Check Product version for the OSMates release and File version for the guest agent's version.

Or run in PowerShell:

```powershell
(Get-Item 'C:\Program Files\OSMates\osmates-agent.exe').VersionInfo |
    Format-List ProductName, ProductVersion, FileVersion, OriginalFilename
Get-AuthenticodeSignature 'C:\Program Files\OSMates\osmates-agent.exe'
```

The signature command reports `NotSigned`.

## Check Smart App Control

1. Inside Windows, open Windows Security.
2. Choose App & browser control > Smart App Control settings.
3. Check its state against the table below.

| State | Effect on the guest agent |
|---|---|
| Evaluation | Checks programs without blocking them. Windows may later switch itself On or Off. |
| On | May block the unsigned agent unless Microsoft's cloud service trusts it. |
| Off | Smart App Control doesn't block the agent. Other policies and antivirus checks still apply. |

Smart App Control checks programs as Windows loads them, including programs that weren't downloaded. If its cloud service can't judge a program, it checks its signature. Trusted Root Program certificates can satisfy that check. See Microsoft's [Smart App Control overview](https://learn.microsoft.com/en-us/windows/apps/develop/smart-app-control/overview).

If it blocks the agent, OSMates can't run commands, copy files, read controls or update the agent in that machine. Windows and its display keep running. The machine window and virtual power button still work.

For a command-line check, run `citool.exe -lp` as administrator. `VerifiedAndReputableDesktopEvaluation` means Evaluation; `VerifiedAndReputableDesktop` means On. See Microsoft's [testing instructions](https://learn.microsoft.com/en-us/windows/apps/develop/smart-app-control/test-your-app-with-smart-app-control).

### Turn Smart App Control off

Smart App Control has no exception for an individual app. If it blocks the guest agent and you choose to run it:

1. Open Windows Security > App & browser control > Smart App Control settings.
2. Choose Off.

OSMates never changes this setting. Recent Windows updates let you turn it on again without reinstalling. Availability depends on the device and its settings. It may already be off for managed devices, developer mode, S mode, disabled optional diagnostic data or a previous manual choice. With optional diagnostic data off, Microsoft's guidance still describes a reset or reinstall to turn it on. See the [Smart App Control FAQ](https://support.microsoft.com/en-us/windows/security/threat-malware-protection/smart-app-control-frequently-asked-questions).

Check diagnostic data in Settings > Privacy & security > Diagnostics & feedback > Diagnostic data. See [Windows diagnostic settings](https://support.microsoft.com/en-us/windows/diagnostics-feedback-and-privacy-in-windows-28808a2b-a31b-dd73-dcd3-4559a5199319).

If On is unavailable after the 13 October 2026 update, Microsoft's [KB5127648](https://support.microsoft.com/help/5127648) lists fixes and workarounds. It says updates from 27 October resolve this for supported versions, while Windows 11 24H2 may still need a workaround.

## Work with Microsoft Defender Antivirus

Defender scans the agent when it's written and when it starts. OSMates installs it from a disc or the Mac app, rather than an internet download. SmartScreen and Defender's block-at-first-sight download checks don't normally apply to that installation. They can apply if you download a copy inside Windows. See [Microsoft's block-at-first-sight guidance](https://learn.microsoft.com/en-us/defender-endpoint/configure-block-at-first-sight-microsoft-defender-antivirus).

If Defender reports the agent:

1. Run `Get-MpThreatDetection` in PowerShell to identify the detection.
2. Submit the file as a suspected false positive through [Microsoft Security Intelligence](https://www.microsoft.com/wdsi/filesubmission).

### Add a Defender exclusion if needed

An exclusion stops Defender scanning that path and reduces protection. Use it to address a specific problem, not as routine setup. See [Microsoft's exclusion guidance](https://learn.microsoft.com/en-us/defender-endpoint/microsoft-defender-antivirus-exclusions-overview).

If you choose to exclude the agent folder, run PowerShell as administrator:

```powershell
Add-MpPreference -ExclusionPath 'C:\Program Files\OSMates'
```

Or add the folder in Windows Security > Virus & threat protection > Manage settings > Exclusions.

This folder contains the agent, update copies, driver files and a record of any failed update. Only administrators can write there. OSMates never adds an exclusion itself. A Defender exclusion doesn't bypass Smart App Control or App Control for Business.

## Allow the guest agent in a domain or with Intune

These changes are for the person who manages your Windows policies. Allow the agent through the policy that blocks it.

### Turn off Smart App Control on managed machines

Enterprise-managed devices normally leave Evaluation and turn Smart App Control off within 48 hours, unless someone turns it on first.

To turn it off across your organization:

1. Set the DWORD `VerifiedAndReputablePolicyState` to `0` under `HKLM\SYSTEM\CurrentControlSet\Control\CI\Policy`.
2. Run `CiTool.exe -r` to apply the change.

See Microsoft's [Application Control guidance](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/appcontrol).

### Add an App Control for Business rule

An enforced App Control policy needs a rule that permits the agent. Hash rules must change with every release. A folder rule covers both the installed agent and update copies, which run from that folder.

App Control normally permits file-path rules only for locations writable by administrators, such as Program Files. See [file-path rules](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/design/select-types-of-rules-to-create#more-information-about-filepath-rules).

To add a rule to an existing policy:

```powershell
$rule = New-CIPolicyRule -FilePathRule '%OSDRIVE%\Program Files\OSMates\*'
Merge-CIPolicy -PolicyPaths .\policy.xml -OutputFilePath .\policy.xml -Rules $rule
```

`New-CIPolicyRule` creates the rule object; [Merge-CIPolicy](https://learn.microsoft.com/en-us/powershell/module/configci/merge-cipolicy) adds it to the policy.

For a separate supplemental policy, the base policy must permit supplements with rule option 17. Using the same `$rule`:

```powershell
New-CIPolicy -MultiplePolicyFormat -Rules $rule -FilePath .\osmates.xml
Set-CIPolicyIdInfo -FilePath .\osmates.xml -SupplementsBasePolicyID '<base policy ID>'
```

Replace `<base policy ID>` with yours. See [multiple App Control policies](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/design/deploy-multiple-appcontrol-policies).

### Deploy the policy

In Intune:

1. Open Endpoint security > App Control for Business.
2. Create a policy.
3. Under Configuration settings, choose Enter xml data and upload the XML.

See [Manage apps with App Control for Business](https://learn.microsoft.com/en-us/intune/device-configuration/endpoint-security/manage-app-control).

Group Policy uses Computer Configuration > Administrative Templates > System > Device Guard > Deploy App Control for Business. It supports only the single-policy format. Microsoft recommends another deployment method for Windows 11. See [deployment through Group Policy](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/deployment/deploy-appcontrol-policies-using-group-policy).

### Configure a Defender exclusion centrally

If an exclusion is needed, use these settings:

| Management tool | Setting |
|---|---|
| Intune | Endpoint security > Antivirus > Create policy; Windows platform, Microsoft Defender Antivirus exclusions profile, Excluded paths |
| Group Policy | Computer Configuration > Administrative templates > Windows components > Microsoft Defender Antivirus > Exclusions > Path Exclusions |

Use `C:\Program Files\OSMates`. In Group Policy, enter it as the value name and use `0` as the value. See [Configure custom exclusions](https://learn.microsoft.com/en-us/defender-endpoint/microsoft-defender-antivirus-exclusions-configure).

## Remove the guest agent

1. Open a Windows terminal as administrator.
2. Stop and remove the service:

   ```powershell
   sc.exe stop OSMatesAgent
   sc.exe delete OSMatesAgent
   ```

3. Delete `C:\Program Files\OSMates`.

Commands, file copies and control reading through the guest agent stop working after removal.
