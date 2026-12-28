import Foundation

/// Choices this build makes once per install, so meetings are recorded and readable without a setup tour.
/// Each one is written at most once: turning a setting off later is never undone by the next launch.
extension SettingsStore {
    private static let launchAtStartupRequestedKey = "FirstRunLaunchAtStartupRequested"

    /// App-hosted tests share the user's Debug preferences and login items, so nothing is applied there.
    func applyFirstRunDefaults() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              NSClassFromString("XCTestCase") == nil
        else { return }
        Self.enableMeetingAccessIfUnset(in: .standard)
        #if !DEBUG
        guard Self.shouldRequestLaunchAtStartup(defaults: .standard, bundlePath: Bundle.main.bundlePath) else { return }
        UserDefaults.standard.set(true, forKey: Self.launchAtStartupRequestedKey)
        self.setLaunchAtStartup(true)
        #endif
    }

    /// The `fluidvoice` command reads the saved value itself, so a default in the getter would not reach it.
    static func enableMeetingAccessIfUnset(in defaults: UserDefaults) {
        guard defaults.object(forKey: FluidServeMeetings.accessDefaultsKey) == nil else { return }
        defaults.set(true, forKey: FluidServeMeetings.accessDefaultsKey)
    }

    /// A copy running from a disk image or a quarantine path would register a login item that breaks
    /// as soon as it is moved, so the request waits for a launch from an Applications folder.
    static func shouldRequestLaunchAtStartup(
        defaults: UserDefaults,
        bundlePath: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> Bool {
        guard !defaults.bool(forKey: self.launchAtStartupRequestedKey) else { return false }
        return bundlePath.hasPrefix("/Applications/") || bundlePath.hasPrefix(homeDirectory + "/Applications/")
    }
}
