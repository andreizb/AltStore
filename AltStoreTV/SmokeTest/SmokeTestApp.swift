import SwiftUI

@main
struct SmokeTestApp: App {
    @AppStorage("testValue") private var testValue = 0
    private let release = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 36) {
                Text("AltStore tvOS Test")
                    .font(.title)
                Text("Version \(release)").foregroundStyle(.secondary)
                Text("Saved value: \(testValue)")
                Button("Save Test Value") {
                    testValue += 1
                }
            }
        }
    }
}
