import SwiftUI

/// The lyrics cascade's settings: whether it runs, which of its
/// sources are switched on, and the order they are consulted in
/// (design.md §11). Spotify's own lyrics are one row like any
/// other — switch them off or drag them down and a provider's
/// answer becomes the base instead. Until the user changes
/// anything here, the list shows the unconfigured arrangement:
/// only the selected lyrics source is switched on (its row is
/// marked as the selected one), everything else is off, and the
/// cascade does not run — the selected source serves alone, as
/// before. The first change stores the arrangement as shown,
/// and from then on it is the order that serves. The last
/// switched-on source cannot be switched off: a cascade with
/// no sources would have nothing to consult.
struct EeveeLyricsCascadeSettingsSection: View {
    @Binding var settings: LyricsCascadeSettings
    let selectedEntry: LyricsCascadeSource?

    var body: some View {
        Section {
            Toggle(
                "lyrics_cascade_enabled".localized,
                isOn: $settings.enabled
            )

            if settings.enabled {
                ForEach(settings.normalizedOrder, id: \.self) { source in
                    Toggle(isOn: enabledBinding(for: source)) {
                        HStack {
                            Text(title(for: source))
                            if source == selectedEntry {
                                Text("lyrics_cascade_selected".localized)
                                    .font(.caption)
                                    .foregroundColor(.gray)
                            }
                        }
                    }
                    .disabled(settings.activeOrder == [source])
                }
                .onMove { settings.move(fromOffsets: $0, toOffset: $1) }

                EditButton()
            }
        } header: {
            Text("lyrics_cascade_section".localized)
        } footer: {
            Text("lyrics_cascade_section_footer".localized)
        }
    }

    private func title(for source: LyricsCascadeSource) -> String {
        switch source {
        case .official:
            return "lyrics_cascade_official".localized
        default:
            return source.provider?.description ?? source.rawValue
        }
    }

    private func enabledBinding(for source: LyricsCascadeSource) -> Binding<Bool> {
        Binding(
            get: { !settings.disabledSources.contains(source) },
            set: { isOn in
                if isOn {
                    settings.disabledSources.remove(source)
                } else {
                    settings.disabledSources.insert(source)
                }
            }
        )
    }
}
