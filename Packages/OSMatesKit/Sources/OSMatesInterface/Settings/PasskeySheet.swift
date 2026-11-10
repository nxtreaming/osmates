import CoreImage
import CoreImage.CIFilterBuiltins
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Settings > Remote > Add a Passkey…: the link as a QR code to scan with the phone, and as text to copy (ADR-0174).
struct PasskeySheet: View {
    @Environment(RemoteSettingsModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add a Passkey", bundle: .module)
                .font(.headline)
            Text(
                "Scan the code with the phone’s camera, or open the link on the computer. Then name the passkey and confirm with Face ID, Touch ID or the device’s code.",
                bundle: .module
            )
            .fixedSize(horizontal: false, vertical: true)
            if let invite = model.invite {
                HStack {
                    Spacer()
                    if let code = Self.code(invite.link) {
                        Image(decorative: code, scale: 1)
                            .interpolation(.none)
                            .resizable()
                            .aspectRatio(1, contentMode: .fit)
                            .frame(maxWidth: 200, maxHeight: 200)
                            .accessibilityLabel(Text("QR code of the link", bundle: .module))
                    }
                    Spacer()
                }
                CopyableRow(label: Text("Link", bundle: .module), text: invite.link, identifier: "passkey.link")
                Text(
                    "The link works once, until \(invite.expiresAt.formatted(date: .omitted, time: .shortened)). The device must be in your tailnet.",
                    bundle: .module)
            }
            HStack {
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Text("Done", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("passkey.done")
            }
        }
        .padding(20)
        .frame(minWidth: 380, idealWidth: 420)
        .onExitCommand { dismiss() }
    }

    // Core Image's own generator, at medium error correction.
    static func code(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
