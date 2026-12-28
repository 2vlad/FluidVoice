import SwiftUI

/// What happens without asking: which calls are recorded, and where their transcripts are copied.
/// Applies at once, like the calendar settings below it: there is nothing here to review before saving.
struct MeetingAutomaticRecordingSettings: View {
    let applications: [MeetingApplicationOption]

    @ObservedObject private var settings = SettingsStore.shared

    struct AppChoice: Identifiable, Equatable {
        /// The app the call audio belongs to, which is the browser for a web app.
        let id: String
        let name: String
    }

    /// Running apps that could hold a call, plus every app already left out, so a choice can be
    /// undone after that app was closed.
    static func appChoices(applications: [MeetingApplicationIdentity], excluded: Set<String>) -> [AppChoice] {
        var names: [String: AppChoice] = [:]
        for application in applications {
            let id = CallAudioAppCatalog.listedApp(forHelper: application.bundleIdentifier) ?? application.bundleIdentifier
            guard !id.isEmpty, !CallAudioAppCatalog.isNeverACall(bundleIdentifier: id) else { continue }
            let isWebApp = id != application.bundleIdentifier
            if names[id.lowercased()] == nil || !isWebApp {
                names[id.lowercased()] = AppChoice(id: id, name: isWebApp || application.displayName.isEmpty ? id : application.displayName)
            }
        }
        for id in excluded where names[id.lowercased()] == nil {
            names[id.lowercased()] = AppChoice(id: id, name: id)
        }
        return names.values.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private var excludedSummary: String {
        let count = self.settings.meetingAutoStartExcludedApps.count
        switch count {
        case 0: return "None"
        case 1: return "1 app"
        default: return "\(count) apps"
        }
    }

    var body: some View {
        MeetingSettingsGroup(title: "Automatic recording") {
            VStack(spacing: 0) {
                MeetingAdaptiveSetupRow(
                    title: "Record calls automatically",
                    detail: "Starts when an app uses the microphone and plays sound at the same time, and stops when the call ends. Tell the others that you record.",
                    trailingSwitch: true
                ) {
                    Toggle("Record calls automatically", isOn: self.$settings.meetingAutoStartEnabled)
                        .fluidSettingsSwitch()
                        .accessibilityLabel("Record calls automatically")
                }

                if self.settings.meetingAutoStartEnabled {
                    FluidHairline()
                    MeetingAdaptiveSetupRow(
                        title: "Never record these apps",
                        detail: "Their calls are only recorded when you start a recording yourself."
                    ) {
                        Menu {
                            ForEach(Self.appChoices(
                                applications: self.applications.map(\.identity),
                                excluded: self.settings.meetingAutoStartExcludedApps
                            )) { app in
                                Toggle(app.name, isOn: self.isExcluded(app.id))
                            }
                        } label: {
                            Text(self.excludedSummary)
                        }
                        .fluidDropdownStyle(fillsWidth: true)
                        .accessibilityLabel("Apps that are never recorded automatically")
                    }
                }

                FluidHairline()
                MeetingAdaptiveSetupRow(
                    title: "Save transcripts as Markdown",
                    detail: "Keeps a copy of every meeting of a minute or longer in the FluidVoice Meetings folder in your home folder, until you delete it there.",
                    trailingSwitch: true
                ) {
                    Toggle("Save transcripts as Markdown", isOn: self.$settings.meetingAutoExportMarkdownEnabled)
                        .fluidSettingsSwitch()
                        .accessibilityLabel("Save transcripts as Markdown")
                }
            }
        }
    }

    private func isExcluded(_ bundleIdentifier: String) -> Binding<Bool> {
        Binding(
            get: { self.settings.meetingAutoStartExcludedApps.contains(bundleIdentifier) },
            set: { isExcluded in
                if isExcluded {
                    self.settings.meetingAutoStartExcludedApps.insert(bundleIdentifier)
                } else {
                    self.settings.meetingAutoStartExcludedApps.remove(bundleIdentifier)
                }
            }
        )
    }
}
