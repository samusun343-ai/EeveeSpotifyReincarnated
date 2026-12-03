import SwiftUI

struct EeveeLyricsSettingsView: View {
    @StateObject var viewModel = EeveeLyricsSettingsViewModel()
    @State private var karaokeOptions: KaraokeOptions = UserDefaults.karaokeOptions
    @State private var cascadeSettings: LyricsCascadeSettings = UserDefaults.lyricsCascadeSettings
    /// Set when `cascadeSettings` is being refreshed after a
    /// source change: the refresh must not be saved back, or an
    /// arrangement the user never made (the unconfigured one the
    /// getter derives) would become their stored arrangement
    /// merely because they changed the source with this screen
    /// open.
    @State private var cascadeRefreshInFlight = false
    @State private var timingOffsets: LyricsTimingOffsets = UserDefaults.lyricsTimingOffsets
    @State var spicyLyricsApiKey: String = UserDefaults.spicyLyricsApiKey

    var body: some View {
        List {
            lyricsSourceSection()

            // The cascade section stays visible with the source
            // set to Spotify itself: the cascade is gated off in
            // that state, but the user must be able to see the
            // arrangement and change it — hiding it made a state
            // the cascade itself caused (provider lyrics served
            // under a "not replaced" selection) impossible to
            // inspect or fix from the settings.
            EeveeLyricsCascadeSettingsSection(
                settings: $cascadeSettings,
                selectedEntry: LyricsCascadeSource.entry(for: viewModel.lyricsSource)
            )

            if viewModel.lyricsSource != .notReplaced {
                if viewModel.lyricsSource != .genius {
                    geniusFallbackSection()
                }
                
                hideOnErrorSection()
                romanizedLyricsSection()
                lyricsTimingOffsetSection()
                
                if viewModel.lyricsSource.supportsCustomLyricsView {
                    karaokeAppearanceSection()
                    SettingsResetSection(visible: karaokeOptions != KaraokeOptions()) { karaokeOptions = KaraokeOptions() }
                }
            }

            SpacerView()
        }
        .eeveeSettingsStyle()
        .animation(.default, value: viewModel.animationValues)
        .onChange(of: karaokeOptions) {
            UserDefaults.karaokeOptions = $0
            // The playing track's karaoke affordances re-evaluate now,
            // not at the next track change (see the function).
            invalidateKaraokeOptionsChange()
        }
        .onChange(of: cascadeSettings) {
            if cascadeRefreshInFlight {
                cascadeRefreshInFlight = false
                return
            }
            UserDefaults.lyricsCascadeSettings = $0
            // A waiting prefetched answer was produced under the
            // previous arrangement of sources; it must not be
            // served under the new one.
            discardPrefetchedLyrics()
        }
        .onChange(of: viewModel.lyricsSource) { _ in
            // The arrangement on screen was loaded when the view
            // opened: after a source change it is refreshed from
            // the stored (and just reconciled) value — or, when
            // nothing is stored, the unconfigured arrangement for
            // the new selection — instead of the previous
            // selection's arrangement staying on screen as the
            // value a later edit here would save. The refresh
            // itself saves nothing (see cascadeRefreshInFlight).
            let refreshed = UserDefaults.lyricsCascadeSettings
            if refreshed != cascadeSettings {
                cascadeRefreshInFlight = true
                cascadeSettings = refreshed
            }
        }
        .onChange(of: timingOffsets) { UserDefaults.lyricsTimingOffsets = $0 }
        .onChange(of: spicyLyricsApiKey) { UserDefaults.spicyLyricsApiKey = $0 }
    }

    @ViewBuilder private func karaokeAppearanceSection() -> some View {
        Section {
            Toggle(
                "karaoke_enabled".localized,
                isOn: $karaokeOptions.enabled
            )

            if karaokeOptions.enabled {
                Picker("karaoke_alignment".localized, selection: $karaokeOptions.textAlignment) {
                    ForEach(KaraokeTextAlignment.allCases, id: \.self) { alignment in
                        Text(alignment.displayName).tag(alignment)
                    }
                }

                Toggle(
                    "karaoke_reversed_direction".localized,
                    isOn: $karaokeOptions.reversedDirection
                )

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("karaoke_blur_intensity".localized)
                        Spacer()
                        Text(String(format: "%.1f", karaokeOptions.blurIntensity))
                            .foregroundColor(.gray)
                    }
                    Slider(value: $karaokeOptions.blurIntensity, in: 0...4, step: 0.1)
                }
            }

        } header: {
            Text("karaoke_section".localized)
        } footer: {
            Text("karaoke_section_footer".localized)
        }
    }
    
    @ViewBuilder private func geniusFallbackSection() -> some View {
        Section {
            Toggle(
                "genius_fallback".localized,
                isOn: $viewModel.lyricsOptions.geniusFallback
            )
            
            if viewModel.lyricsOptions.geniusFallback {
                Toggle(
                    "show_fallback_reasons".localized,
                    isOn: $viewModel.lyricsOptions.showFallbackReasons
                )
            }
        } footer: {
            Text("genius_fallback_description"
                .localizeWithFormat(viewModel.lyricsSource.description))
        }
    }
    
    @ViewBuilder private func romanizedLyricsSection() -> some View {
        Section {
            Toggle(
                "romanized_lyrics".localized,
                isOn: $viewModel.lyricsOptions.romanization
            )
        } footer: {
            Text("romanized_lyrics_description".localized)
        }
    }
    
    @ViewBuilder private func lyricsTimingOffsetSection() -> some View {
        Section {
            Stepper(value: $timingOffsets.globalMs, in: -2_000...2_000, step: 100) {
                HStack {
                    Text("lyrics_timing_offset_global".localized)
                    Spacer()
                    Text(LyricsTimingOffsets.format(timingOffsets.globalMs))
                        .foregroundColor(.gray)
                }
            }
        } header: {
            Text("lyrics_timing_offset_section".localized)
        } footer: {
            Text("lyrics_timing_offset_description".localized)
        }
    }

    @ViewBuilder private func hideOnErrorSection() -> some View {
        Section {
            Toggle(
                "hide_lyrics_on_error".localized,
                isOn: $viewModel.lyricsOptions.hideOnError
            )
        } footer: {
            Text("hide_lyrics_on_error_description".localized)
        }
    }
}
