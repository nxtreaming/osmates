import Foundation

// The engine's USB security key hands its 64-byte HID reports to the key's CTAPHID side and takes the reports it sends
// back (ADR-0199). The calls come with the USB controller's lock held, so they never wait.
public protocol SecurityKeyLink: AnyObject, Sendable {
    // `send` takes each report for the guest, in order.
    func connect(send: @escaping @Sendable (Data) -> Void)
    // An output report the guest wrote.
    func receive(_ report: Data)
    // The guest reset the device: transactions and channels go, credentials stay.
    func reset()
    func stop()
}
