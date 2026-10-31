import Foundation

// The editions of Windows 11 OSMates installs, by the EDITIONID an image list gives (ADR-0115). Every surface names an
// edition from this table, never from the image's own text.
public enum WindowsEdition {
    public static let names: [String: String] = [
        "Core": "Windows 11 Home",
        "CoreN": "Windows 11 Home N",
        "CoreSingleLanguage": "Windows 11 Home Single Language",
        "Professional": "Windows 11 Pro",
        "ProfessionalN": "Windows 11 Pro N",
        "ProfessionalWorkstation": "Windows 11 Pro for Workstations",
        "ProfessionalWorkstationN": "Windows 11 Pro N for Workstations",
        "ProfessionalEducation": "Windows 11 Pro Education",
        "ProfessionalEducationN": "Windows 11 Pro Education N",
        "Education": "Windows 11 Education",
        "EducationN": "Windows 11 Education N",
        "Enterprise": "Windows 11 Enterprise",
        "EnterpriseN": "Windows 11 Enterprise N",
    ]

    // What a request may say for each EDITIONID.
    public static let shortNames: [String: String] = [
        "Core": "home",
        "CoreN": "home-n",
        "CoreSingleLanguage": "home-single-language",
        "Professional": "pro",
        "ProfessionalN": "pro-n",
        "ProfessionalWorkstation": "pro-workstations",
        "ProfessionalWorkstationN": "pro-workstations-n",
        "ProfessionalEducation": "pro-education",
        "ProfessionalEducationN": "pro-education-n",
        "Education": "education",
        "EducationN": "education-n",
        "Enterprise": "enterprise",
        "EnterpriseN": "enterprise-n",
    ]

    public static let defaultEditionID = "Professional"

    // Microsoft's KMS client setup keys for Windows 11, which install an edition and activate nothing without a KMS
    // host; there are none for Home or an evaluation. learn.microsoft.com kms-client-activation-keys, 2026-04-02, for
    // the editions OSMates names.
    public static let setupKeys: [String: String] = [
        "Professional": "W269N-WFGWX-YVC9B-4J6C9-T83GX",
        "ProfessionalN": "MH37W-N47XK-V7XM9-C7227-GCQG9",
        "ProfessionalWorkstation": "NRG8B-VKK3Q-CXVCJ-9G2XF-6Q84J",
        "ProfessionalWorkstationN": "9FNHH-K3HBT-3W4TD-6383H-6XYWF",
        "ProfessionalEducation": "6TP4R-GNPTD-KYYHQ-7B7DP-J447Y",
        "ProfessionalEducationN": "YVWGF-BXNMC-HTQYQ-CPQ99-66QFC",
        "Education": "NW6C2-QMPVW-D7KKK-3GKT6-VCFB2",
        "EducationN": "2WH4N-8QGBV-H22JP-CT43Q-MDWWJ",
        "Enterprise": "NPPR9-FWDCX-D2C8J-H872K-2YT43",
        "EnterpriseN": "DPH2V-TTNVB-4X9Q3-TJR4H-KHJW4",
    ]

    // Microsoft's Windows Edition Upgrade table, kept to the targets `DISM /Online /Get-TargetEditions` listed for
    // Professional on Arm64 build 26300.9457 (2026-10-30).
    public static let upgrades: [String: Set<String>] = [
        "Professional": ["ProfessionalWorkstation", "ProfessionalEducation", "Education", "Enterprise"]
    ]

    public static func isEvaluation(_ editionID: String) -> Bool {
        editionID.lowercased().hasSuffix("eval")
    }

    public static func name(of editionID: String) -> String {
        names[editionID] ?? "Windows 11"
    }

    // An EDITIONID or a short name, without case.
    public static func editionID(matching text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespaces)
        if let id = names.keys.first(where: { $0.caseInsensitiveCompare(text) == .orderedSame }) { return id }
        return shortNames.first { $0.value.caseInsensitiveCompare(text) == .orderedSame }?.key
    }

    // The editions media installs: each installable image's own, then those its upgrades reach that it lacks.
    public static func choices(in media: WindowsMedia) -> [WindowsEditionChoice] {
        let images = media.installable
        var choices = images.map { image in
            WindowsEditionChoice(editionID: image.editionID, image: image.index, upgradeKey: nil)
        }
        for image in images {
            for target in (upgrades[image.editionID] ?? []).sorted()
            where !choices.contains(where: { $0.editionID == target }) {
                choices.append(
                    WindowsEditionChoice(editionID: target, image: image.index, upgradeKey: setupKeys[target]))
            }
        }
        return choices.sorted { order($0.editionID) < order($1.editionID) }
    }

    private static let listed = [
        "Professional", "ProfessionalN", "Core", "CoreN", "CoreSingleLanguage", "ProfessionalWorkstation",
        "ProfessionalWorkstationN", "ProfessionalEducation", "ProfessionalEducationN", "Education", "EducationN",
        "Enterprise", "EnterpriseN",
    ]

    private static func order(_ editionID: String) -> Int {
        listed.firstIndex(of: editionID) ?? listed.count
    }
}

// An edition a creation can install from the media: from its own image, or from another and upgraded at the first
// logon with its setup key.
public struct WindowsEditionChoice: Codable, Hashable, Sendable {
    public var editionID: String
    public var image: Int
    public var upgradeKey: String?

    public init(editionID: String, image: Int, upgradeKey: String?) {
        self.editionID = editionID
        self.image = image
        self.upgradeKey = upgradeKey
    }

    public var name: String { WindowsEdition.name(of: editionID) }
    public var isUpgrade: Bool { upgradeKey != nil }
    // Microsoft publishes no setup key for it: the person's product key installs it.
    public var needsProductKey: Bool { !isUpgrade && WindowsEdition.setupKeys[editionID] == nil }
}
