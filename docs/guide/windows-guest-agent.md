# Allow the Windows guest agent

The Windows guest agent isn't signed. Smart App Control or your organization's policy can block it, and then OSMates can't run commands in that machine.

## Where the guest agent is

The guest agent runs commands, copies files, reads Windows controls and installs drivers. Windows Setup installs it. On an imported machine, **Prepare for OSMates** or **Install OSMates** installs it.

| Item | Value |
|---|---|
| Program | `C:\Program Files\OSMates\osmates-agent.exe` |
| Windows service | `OSMatesAgent` |
| Signature status | `NotSigned` |

OSMates replaces an older agent with the one in the app at startup. Each release ships a new build, so its hash changes with updates.

## See which guest agent a machine has

1. In File Explorer, open `C:\Program Files\OSMates`.
2. Open **Properties** for `osmates-agent.exe`, then **Details**.
3. Read **Product version** for the OSMates release.

Or in PowerShell:

```powershell
(Get-Item 'C:\Program Files\OSMates\osmates-agent.exe').VersionInfo |
    Format-List ProductName, ProductVersion, FileVersion, OriginalFilename
Get-AuthenticodeSignature 'C:\Program Files\OSMates\osmates-agent.exe'
```

The signature check reports `NotSigned`.

## Check Smart App Control

1. In Windows, open **Windows Security**.
2. Choose **App & browser control > Smart App Control settings**.
3. Read the state.

| State | Effect on the guest agent |
|---|---|
| Evaluation | Programs aren't blocked. Windows can switch to On or Off later. |
| On | The unsigned agent can be blocked. |
| Off | Smart App Control doesn't block it. Other policies and antivirus still apply. |

If Smart App Control blocks the agent, commands, file copies, control reading and agent updates stop working in that machine. Windows, its display and the virtual power button keep working.

As administrator, `citool.exe -lp` also shows the state. `VerifiedAndReputableDesktopEvaluation` means Evaluation and `VerifiedAndReputableDesktop` means On. See Microsoft's [Smart App Control overview](https://learn.microsoft.com/en-us/windows/apps/develop/smart-app-control/overview).

### Turn Smart App Control off

Smart App Control has no exception for one app. To run the agent, turn it off:

1. Open **Windows Security > App & browser control > Smart App Control settings**.
2. Choose **Off**.

OSMates never changes this setting. Whether you can turn it back on depends on your Windows version. See Microsoft's [Smart App Control FAQ](https://support.microsoft.com/en-us/windows/security/threat-malware-protection/smart-app-control-frequently-asked-questions).

## If Defender reports the agent

Defender scans the agent when it's written and when it starts. To fix a report:

1. Run `Get-MpThreatDetection` in PowerShell to see the detection.
2. Submit the file as a false positive at [Microsoft Security Intelligence](https://www.microsoft.com/wdsi/filesubmission).

### Add a Defender exclusion

An exclusion stops Defender scanning that folder, which lowers protection. Add one only to fix a specific problem. It doesn't bypass Smart App Control or App Control for Business.

In PowerShell as administrator:

```powershell
Add-MpPreference -ExclusionPath 'C:\Program Files\OSMates'
```

Or choose **Windows Security > Virus & threat protection > Manage settings > Exclusions**. Only administrators can write to that folder. OSMates never adds an exclusion itself.

## Allow the guest agent in a domain or with Intune

This section is for whoever manages your Windows policies. Allow the agent in the policy that blocks it.

### Turn off Smart App Control on managed machines

1. Set the DWORD `VerifiedAndReputablePolicyState` to `0` under `HKLM\SYSTEM\CurrentControlSet\Control\CI\Policy`.
2. Run `CiTool.exe -r` to apply it.

See Microsoft's [Application Control guidance](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/appcontrol).

### Add an App Control for Business rule

An enforced App Control policy needs a rule for the agent. Use a folder rule, not a hash rule. A hash changes with every release, and the folder also covers update copies.

Add the rule to an existing policy:

```powershell
$rule = New-CIPolicyRule -FilePathRule '%OSDRIVE%\Program Files\OSMates\*'
Merge-CIPolicy -PolicyPaths .\policy.xml -OutputFilePath .\policy.xml -Rules $rule
```

Or make a supplemental policy. The base policy must allow supplements with rule option 17. With the same `$rule`:

```powershell
New-CIPolicy -MultiplePolicyFormat -Rules $rule -FilePath .\osmates.xml
Set-CIPolicyIdInfo -FilePath .\osmates.xml -SupplementsBasePolicyID '<base policy ID>'
```

See Microsoft on [file-path rules](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/design/select-types-of-rules-to-create#more-information-about-filepath-rules) and [multiple policies](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/design/deploy-multiple-appcontrol-policies).

### Deploy the policy

In Intune:

1. Open **Endpoint security > App Control for Business**.
2. Create a policy.
3. Under **Configuration settings**, choose **Enter xml data** and upload the XML.

For Group Policy, see Microsoft's [deployment guide](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/deployment/deploy-appcontrol-policies-using-group-policy). It supports only the single-policy format.

### Configure a Defender exclusion centrally

Exclude `C:\Program Files\OSMates` in your management tool.

| Tool | Setting |
|---|---|
| Intune | **Endpoint security > Antivirus**, a Microsoft Defender Antivirus exclusions profile, **Excluded paths** |
| Group Policy | **Computer Configuration > Administrative templates > Windows components > Microsoft Defender Antivirus > Exclusions > Path Exclusions** |

In Group Policy, enter the path as the value name and `0` as the value. See [Configure custom exclusions](https://learn.microsoft.com/en-us/defender-endpoint/microsoft-defender-antivirus-exclusions-configure).

## Remove the guest agent

1. Open a Windows terminal as administrator.
2. Stop and delete the service:

   ```powershell
   sc.exe stop OSMatesAgent
   sc.exe delete OSMatesAgent
   ```

3. Delete `C:\Program Files\OSMates`.

Without the agent, OSMates can't run commands, copy files or read controls in that machine.
