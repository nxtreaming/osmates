# The Windows guest agent

OSMates works in a Windows machine through its guest agent, `osmates-agent.exe`: it runs commands, copies files,
reads the screen's controls and shuts Windows down for the app. Setup installs it from the machine's answer disc as the
service `OSMatesAgent` in `C:\Program Files\OSMates`, and the app replaces it with its own build when a machine starts
with another one ([ADR-0028](adr/0028-windows-guest-agent.md), [ADR-0040](adr/0040-guest-agent-updates-itself.md)).

The agent is not signed
([ADR-0089](adr/0089-the-windows-agent-carries-a-version-resource-and-ships-unsigned.md)). This page says what Windows
does with it, and how to allow it on your own PC, in a domain and with Intune.

## Which agent a machine has

Properties > Details of `C:\Program Files\OSMates\osmates-agent.exe` shows OSMates as the product, the release of
OSMates it came with as the product version, and the agent's own version as the file version. In PowerShell:

```powershell
(Get-Item 'C:\Program Files\OSMates\osmates-agent.exe').VersionInfo |
    Format-List ProductName, ProductVersion, FileVersion, OriginalFilename
Get-AuthenticodeSignature 'C:\Program Files\OSMates\osmates-agent.exe'
```

The signature's status is `NotSigned`. Every release of OSMates comes with a new agent, so its bytes and its hash
change with each update.

## Smart App Control

Smart App Control lets a program run only when Microsoft's cloud service predicts that it is safe, or when it is
signed with a certificate from the Trusted Root Program: "If the app intelligence service is unable to make a
prediction, then Smart App Control will still allow an app to run if it is signed with a certificate issued by a
certificate authority (CA) within the Trusted Root Program"
([Smart App Control](https://learn.microsoft.com/en-us/windows/apps/develop/smart-app-control/overview)). It checks
every program as Windows loads it, not only downloads. An unsigned program the cloud has no verdict on is blocked:
"If the app is unsigned, or the signature is invalid, Smart App Control will consider it untrusted"
([What is Smart App Control?](https://support.microsoft.com/en-us/topic/what-is-smart-app-control-285ea03d-fa88-4d56-882e-6698afdb7003)).

It is in one of three states, which Windows Security > App & browser control > Smart App Control settings shows:

- **Evaluation**, where a new Windows starts unless optional diagnostic data was turned off during setup. It blocks
  nothing, and the agent runs. Windows may turn it on or off by itself later.
- **On**. Windows blocks the agent unless the cloud predicts it safe. Without its agent, OSMates cannot run commands,
  copy files or read the screen's controls in that machine, and cannot update the agent. Windows itself keeps running,
  and the window, the display and the power button still work.
- **Off**. The agent runs. Microsoft lists why it can be off: the device is managed by an organisation or has
  developer mode on, someone turned it off, Windows runs in S mode, or optional diagnostic data is turned off
  ([What is Smart App Control?](https://support.microsoft.com/en-us/topic/what-is-smart-app-control-285ea03d-fa88-4d56-882e-6698afdb7003)).

`citool.exe -lp`, in a terminal run as administrator, names the state too: the policy
`VerifiedAndReputableDesktopEvaluation` is evaluation and `VerifiedAndReputableDesktop` is on
([Test App Signatures with Smart App Control](https://learn.microsoft.com/en-us/windows/apps/develop/smart-app-control/test-your-app-with-smart-app-control)).

### Allowing the agent

Smart App Control has no exceptions: "There is currently no way to bypass Smart App Control protection for individual
apps" ([What is Smart App Control?](https://support.microsoft.com/en-us/topic/what-is-smart-app-control-285ea03d-fa88-4d56-882e-6698afdb7003)).
To run the agent where it is on, turn it off in Windows Security > App & browser control > Smart App Control
settings. OSMates never changes this setting.

- In Settings, choosing On or Off is final unless the state is Evaluation
  ([Test App Signatures with Smart App Control](https://learn.microsoft.com/en-us/windows/apps/develop/smart-app-control/test-your-app-with-smart-app-control)).
  Microsoft adds that "Recent Windows updates allow Smart App Control to be enabled without requiring a clean
  installation" ([What is Smart App Control?](https://support.microsoft.com/en-us/topic/what-is-smart-app-control-285ea03d-fa88-4d56-882e-6698afdb7003)).
- Where optional diagnostic data is turned off, the same page says: "If you want to turn Smart App Control on, you'll
  need to reset this PC, or reinstall Windows, and select Send optional diagnostic data during the setup process".
  Settings > Privacy & security > Diagnostics & feedback > Diagnostic data shows whether Windows sends it
  ([Diagnostics, feedback, and privacy in Windows](https://support.microsoft.com/en-us/windows/diagnostics-feedback-and-privacy-in-windows-28808a2b-a31b-dd73-dcd3-4559a5199319)).
- After the update of 13 October 2026,
  [KB5127648](https://support.microsoft.com/help/5127648), "some devices might be unable to turn on Smart App Control in
  the Windows Security app if it has been turned off". The article gives Microsoft's workaround.

## Microsoft Defender Antivirus

Defender scans the agent when it is written and when it starts. On the Windows 11 development machine, it found
nothing in the agent after any of its updates. The agent reaches Windows from the answer disc and from the app, never
as a download, so SmartScreen and block at first sight do not look at it: block at first sight "only uses the cloud
protection backend for executable files and nonportable executable files that are downloaded from the Internet, or that
originate from the Internet zone"
([Configure block at first sight](https://learn.microsoft.com/en-us/defender-endpoint/configure-block-at-first-sight-microsoft-defender-antivirus)).
A copy you download inside Windows is checked by both.

If Defender ever reports the agent, `Get-MpThreatDetection` names the detection. Send the file to Microsoft as a false
positive at [Microsoft Security Intelligence](https://www.microsoft.com/wdsi/filesubmission). Microsoft warns that
"Every exclusion is a protection gap that lowers your defenses"
([Exclusions in Microsoft Defender Antivirus](https://learn.microsoft.com/en-us/defender-endpoint/microsoft-defender-antivirus-exclusions-overview)).
If you still want one, exclude the folder `C:\Program Files\OSMates`, which holds only the agent, the copies of it an
update makes and the update's log, and which only administrators can write. In PowerShell run as administrator:

```powershell
Add-MpPreference -ExclusionPath 'C:\Program Files\OSMates'
```

The Windows Security app has the same under Virus & threat protection > Manage settings > Exclusions. OSMates never
adds an exclusion itself.

## Machines in a domain or managed with Intune

**Smart App Control.** "Smart App Control starts in evaluation mode and switches off within 48 hours for enterprise
managed devices unless the user turns it on first." To turn it off across an organisation, Microsoft documents the
registry value `VerifiedAndReputablePolicyState` (DWORD) under `HKLM\SYSTEM\CurrentControlSet\Control\CI\Policy`: 0
is off, then `CiTool.exe -r`
([Application Control for Windows](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/appcontrol)).

**App Control for Business.** Where your organisation enforces an App Control policy, the agent runs only if a rule
allows it. A hash rule would have to change with every release. A file path rule for the folder covers the agent and
its updates, which run from the same folder; App Control takes path rules only for paths that only administrators can
write, as Program Files is
([App Control policy rules and file rules](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/design/select-types-of-rules-to-create#more-information-about-filepath-rules)):

```powershell
$rule = New-CIPolicyRule -FilePathRule '%OSDRIVE%\Program Files\OSMates\*'
Merge-CIPolicy -PolicyPaths .\policy.xml -OutputFilePath .\policy.xml -Rules $rule
```

`New-CIPolicyRule` only returns the rule; `Merge-CIPolicy` adds it to your policy
([Merge-CIPolicy](https://learn.microsoft.com/en-us/powershell/module/configci/merge-cipolicy)). To keep it out of the
base policy, put it in a supplemental policy instead. The base policy must allow supplemental policies (rule option 17)
([Use multiple App Control for Business policies](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/design/deploy-multiple-appcontrol-policies)):

```powershell
New-CIPolicy -MultiplePolicyFormat -Rules $rule -FilePath .\osmates.xml
Set-CIPolicyIdInfo -FilePath .\osmates.xml -SupplementsBasePolicyID '<base policy ID>'
```

- With Intune: upload the policy's XML under Endpoint security > App Control for Business > Create Policy > Enter xml
  data
  ([Manage approved apps with App Control for Business](https://learn.microsoft.com/en-us/intune/device-configuration/endpoint-security/manage-app-control)).
- With Group Policy: Computer Configuration > Administrative Templates > System > Device Guard > Deploy App Control for
  Business deploys a single-policy format policy; for Windows 11 Microsoft recommends another way to deploy
  ([Deploy App Control policies via Group Policy](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/deployment/deploy-appcontrol-policies-using-group-policy)).

**Defender exclusions.** With Intune: Endpoint security > Antivirus > Create policy, platform Windows, profile Microsoft
Defender Antivirus exclusions, Excluded paths. With Group Policy: Computer Configuration > Administrative templates >
Windows components > Microsoft Defender Antivirus > Exclusions > Path Exclusions, value name
`C:\Program Files\OSMates`, value `0`
([Configure custom exclusions](https://learn.microsoft.com/en-us/defender-endpoint/microsoft-defender-antivirus-exclusions-configure)).

## Removing the agent

In a terminal run as administrator: `sc.exe stop OSMatesAgent`, `sc.exe delete OSMatesAgent`, then delete
`C:\Program Files\OSMates`.
