import Foundation
import Testing
@testable import Recording

@Suite("Recording settings")
struct RecordingSettingsTests {
    @Test func everythingIsOffByDefault() {
        let settings = RecordingSettings()
        #expect(!settings.saveToFile && !settings.serveHLS && !settings.streamWithFFmpeg)
        #expect(!settings.isEnabled)
    }

    @Test(arguments: 0..<3)
    func isEnabledWhenAnyOutputOn(_ output: Int) {
        var settings = RecordingSettings()
        switch output {
        case 0: settings.saveToFile = true
        case 1: settings.serveHLS = true
        default: settings.streamWithFFmpeg = true
        }
        #expect(settings.isEnabled)
    }

    @Test func codableRoundTrip() throws {
        var settings = RecordingSettings()
        settings.saveToFile = true
        settings.streamWithFFmpeg = true
        let decoded = try JSONDecoder().decode(RecordingSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded == settings)
    }
}
