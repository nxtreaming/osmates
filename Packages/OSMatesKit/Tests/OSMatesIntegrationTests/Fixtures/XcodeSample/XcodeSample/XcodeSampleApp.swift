import SwiftUI

@main
struct XcodeSampleApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct ContentView: View {
    @State private var taps = 0

    var body: some View {
        VStack(spacing: 20) {
            Text(taps == 0 ? "Not tapped" : "Tapped \(taps)")
                .accessibilityIdentifier("status")
            Button("Tap") { taps += 1 }
                .accessibilityIdentifier("tap")
        }
        .padding()
    }
}
