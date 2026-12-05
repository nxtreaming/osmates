import OSMatesApplication
import OSMatesDomain
import SwiftUI

// osmatesd's ports, which a machine's windows and the Agents window build their models with.
struct DaemonServices {
    let service: any VirtualMachineService
    let jobs: any JobService
    let recordings: any RecordingService
    let access: any AgentAccessService
    let audit: any AuditService
    let credentials: any CredentialService
}

extension EnvironmentValues {
    @Entry var daemon: DaemonServices?
}
