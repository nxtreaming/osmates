# The Windows guest agent

The Windows guest agent isn't signed, so Smart App Control may block it. Here's what you'll see and how to allow it, on your own PC, in a domain or with Intune.

OSMates works in a Windows machine through its guest agent, `osmates-agent.exe`. It runs commands, copies files, reads the screen's controls, installs OSMates' drivers and shuts Windows down for the app. Setup installs it from the machine's answer disc as the service `OSMatesAgent`, in `C:\Program Files\OSMates`. A machine imported from another app gets it from Prepare for OSMates or Install OSMates on the OSMATES disc. When a machine starts with another build, the app replaces it with its own ([ADR-0028](../adr/0028-windows-guest-agent.md), [ADR-0040](../adr/0040-guest-agent-updates-itself.md)).

Why it ships unsigned is in [ADR-0089](../adr/0089-the-windows-agent-carries-a-version-resource-and-ships-unsigned.md).

## See which guest agent a machine has

Open Properties > Details of `C:\Program Files\OSMates\osmates-agent.exe`. The product is OSMates. The product version is the OSMates release it came with. The file version is the guest agent's own. In PowerShell:

```powershell
(Get-Item 'C:\Program Files\OSMates\osmates-agent.exe').VersionInfo |
    Format-List ProductName, ProductVersion, FileVersion, OriginalFilename
Get-AuthenticodeSignature 'C:\Program Files\OSMates\osmates-agent.exe'
```

The signature's status is `NotSigned`. Every OSMates release comes with a new guest agent. Its bytes and its hash change with each update.

## Check Smart App Control

Smart App Control runs a program only when Microsoft's cloud service predicts it's safe. It also runs one signed with a certificate from the Trusted Root Program: "If the app intelligence service is unable to make a prediction, then Smart App Control will still allow an app to run if it is signed with a certificate issued by a certificate authority (CA) within the Trusted Root Program" ([Smart App Control](https://learn.microsoft.com/en-us/windows/apps/develop/smart-app-control/overview)).

It checks every program as Windows loads it, downloads or not. It blocks an unsigned program the cloud has no verdict on: "If the app is unsigned, or the signature is invalid, Smart App Control will consider it untrusted" ([What is Smart App Control?](https://support.microsoft.com/en-us/topic/what-is-smart-app-control-285ea03d-fa88-4d56-882e-6698afdb7003)).

Windows Security > App & browser control > Smart App Control settings shows which of three states it's in:

- **Evaluation.** A new Windows starts here, unless optional diagnostic data was off during setup. It blocks nothing, and the guest agent runs. Windows may turn it on or off by itself later.
- **On.** Windows blocks the guest agent unless the cloud predicts it's safe. Then OSMates can't run commands, copy files or read the screen's controls in that machine. It can't update the guest agent either. Windows keeps running, and the window, the display and the power button still work.
- **Off.** The guest agent runs. Microsoft lists why it can be off: the device is managed by an organisation or has developer mode on. Or someone turned it off, Windows runs in S mode, or optional diagnostic data is off ([What is Smart App Control?](https://support.microsoft.com/en-us/topic/what-is-smart-app-control-285ea03d-fa88-4d56-882e-6698afdb7003)).

`citool.exe -lp`, in a terminal run as administrator, names the state too. The policy `VerifiedAndReputableDesktopEvaluation` is evaluation, and `VerifiedAndReputableDesktop` is on ([Test App Signatures with Smart App Control](https://learn.microsoft.com/en-us/windows/apps/develop/smart-app-control/test-your-app-with-smart-app-control)).

### Turn Smart App Control off

Smart App Control has no exceptions: "There is currently no way to bypass Smart App Control protection for individual apps" ([What is Smart App Control?](https://support.microsoft.com/en-us/topic/what-is-smart-app-control-285ea03d-fa88-4d56-882e-6698afdb7003)).

To run the guest agent where it's on, turn it off in Windows Security > App & browser control > Smart App Control settings. OSMates never changes this setting.

- In Settings, On or Off is final unless the state is Evaluation ([Test App Signatures with Smart App Control](https://learn.microsoft.com/en-us/windows/apps/develop/smart-app-control/test-your-app-with-smart-app-control)). Microsoft adds that "Recent Windows updates allow Smart App Control to be enabled without requiring a clean installation" ([What is Smart App Control?](https://support.microsoft.com/en-us/topic/what-is-smart-app-control-285ea03d-fa88-4d56-882e-6698afdb7003)).
- With optional diagnostic data off, the same page says: "If you want to turn Smart App Control on, you'll need to reset this PC, or reinstall Windows, and select Send optional diagnostic data during the setup process". Settings > Privacy & security > Diagnostics & feedback > Diagnostic data shows whether Windows sends it ([Diagnostics, feedback, and privacy in Windows](https://support.microsoft.com/en-us/windows/diagnostics-feedback-and-privacy-in-windows-28808a2b-a31b-dd73-dcd3-4559a5199319)).
- After the update of 13 October 2026, [KB5127648](https://support.microsoft.com/help/5127648), "some devices might be unable to turn on Smart App Control in the Windows Security app if it has been turned off". The article gives Microsoft's workaround.

## Work with Microsoft Defender Antivirus

Defender scans the guest agent when it's written and when it starts. On the Windows 11 development machine, it found nothing after any update.

The guest agent reaches Windows from the answer disc and from the app, never as a download. So SmartScreen and block at first sight don't look at it. Block at first sight "only uses the cloud protection backend for executable files and nonportable executable files that are downloaded from the Internet, or that originate from the Internet zone" ([Configure block at first sight](https://learn.microsoft.com/en-us/defender-endpoint/configure-block-at-first-sight-microsoft-defender-antivirus)). Both check a copy you download inside Windows.

If Defender ever reports the guest agent, `Get-MpThreatDetection` names the detection. Send the file to Microsoft as a false positive at [Microsoft Security Intelligence](https://www.microsoft.com/wdsi/filesubmission).

Microsoft warns that "Every exclusion is a protection gap that lowers your defenses" ([Exclusions in Microsoft Defender Antivirus](https://learn.microsoft.com/en-us/defender-endpoint/microsoft-defender-antivirus-exclusions-overview)). If you still want one, exclude the folder `C:\Program Files\OSMates`. It holds only the guest agent, the copies an update makes and the record of an update that failed. Only administrators can write to it. In PowerShell run as administrator:

```powershell
Add-MpPreference -ExclusionPath 'C:\Program Files\OSMates'
```

The Windows Security app has the same under Virus & threat protection > Manage settings > Exclusions. OSMates never adds an exclusion itself.

## Allow the guest agent in a domain or with Intune

**Smart App Control.** "Smart App Control starts in evaluation mode and switches off within 48 hours for enterprise managed devices unless the user turns it on first." To turn it off across an organisation, set the DWORD `VerifiedAndReputablePolicyState` under `HKLM\SYSTEM\CurrentControlSet\Control\CI\Policy` to 0. Then run `CiTool.exe -r` ([Application Control for Windows](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/appcontrol)).

**App Control for Business.** Where your organisation enforces an App Control policy, the guest agent runs only if a rule allows it. A hash rule would change with every release. A file path rule for the folder covers the guest agent and its updates, which run from the same folder. App Control takes path rules only for paths only administrators can write, as Program Files is ([App Control policy rules and file rules](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/design/select-types-of-rules-to-create#more-information-about-filepath-rules)):

```powershell
$rule = New-CIPolicyRule -FilePathRule '%OSDRIVE%\Program Files\OSMates\*'
Merge-CIPolicy -PolicyPaths .\policy.xml -OutputFilePath .\policy.xml -Rules $rule
```

`New-CIPolicyRule` only returns the rule. `Merge-CIPolicy` adds it to your policy ([Merge-CIPolicy](https://learn.microsoft.com/en-us/powershell/module/configci/merge-cipolicy)).

To keep it out of the base policy, put it in a supplemental policy. The base policy must allow supplemental policies, rule option 17 ([Use multiple App Control for Business policies](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/design/deploy-multiple-appcontrol-policies)):

```powershell
New-CIPolicy -MultiplePolicyFormat -Rules $rule -FilePath .\osmates.xml
Set-CIPolicyIdInfo -FilePath .\osmates.xml -SupplementsBasePolicyID '<base policy ID>'
```

- With Intune: upload the policy's XML under Endpoint security > App Control for Business > Create Policy > Enter xml data ([Manage approved apps with App Control for Business](https://learn.microsoft.com/en-us/intune/device-configuration/endpoint-security/manage-app-control)).
- With Group Policy: Computer Configuration > Administrative Templates > System > Device Guard > Deploy App Control for Business deploys a single-policy format policy. For Windows 11, Microsoft recommends another way ([Deploy App Control policies via Group Policy](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/deployment/deploy-appcontrol-policies-using-group-policy)).

**Defender exclusions.** With Intune: Endpoint security > Antivirus > Create policy, platform Windows, profile Microsoft Defender Antivirus exclusions, Excluded paths. With Group Policy: Computer Configuration > Administrative templates > Windows components > Microsoft Defender Antivirus > Exclusions > Path Exclusions. Use the value name `C:\Program Files\OSMates` and the value `0` ([Configure custom exclusions](https://learn.microsoft.com/en-us/defender-endpoint/microsoft-defender-antivirus-exclusions-configure)).

## Remove the guest agent

In a terminal run as administrator, run `sc.exe stop OSMatesAgent` and `sc.exe delete OSMatesAgent`. Then delete `C:\Program Files\OSMates`.
