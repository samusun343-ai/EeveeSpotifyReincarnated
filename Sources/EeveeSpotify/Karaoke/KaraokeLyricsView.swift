import SwiftUI

@available(iOS 15.0, *)
struct KaraokeLyricsView: View {
    var onDismiss: () -> Void
    @StateObject private var model: KaraokeLyricsViewModel
    private let options = UserDefaults.karaokeOptions

    init(trackId: String?, lyrics: KaraokeLyricsDto, onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
        _model = StateObject(wrappedValue: KaraokeLyricsViewModel(trackId: trackId, lyrics: lyrics, onNoLyrics: onDismiss))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topTrailing) {
                if KaraokeGlass.isEnabled {
                    KaraokeGlassBackground().ignoresSafeArea()
                } else {
                    KaraokeBackgroundView()
                }
                if let lyrics = model.lyrics {
                    content(lyrics: lyrics, layouts: model.layouts, screenWidth: geo.size.width)
                        // A new song starts from its own scroll position and state.
                        .id(model.trackId)
                }
                closeButton
                if model.lyrics != nil, UserDefaults.lyricsTimingEnabled {
                    timingOffsetControls
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func content(lyrics: KaraokeLyricsDto, layouts: [KaraokeLineLayout], screenWidth: CGFloat) -> some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30.0)) { _ in
            // The user's timing correction shifts the position this view
            // compares line timestamps against, instead of rewriting the
            // stored lyrics: a positive offset therefore shows every line
            // later, and overlay adjustments take effect on the next frame.
            let currentMs = KaraokePlaybackTracker.shared.currentPositionMs() - model.timingOffsetMs

            KaraokeScrollingLines(
                lyrics: lyrics,
                layouts: layouts,
                options: options,
                currentMs: currentMs,
                activeLineIndex: activeLineIndex(in: lyrics, at: currentMs),
                screenWidth: screenWidth
            )
        }
    }

    private func activeLineIndex(in lyrics: KaraokeLyricsDto, at currentMs: Int) -> Int? {
        guard !lyrics.lines.isEmpty else { return nil }
        for (index, line) in lyrics.lines.enumerated().reversed() {
            if currentMs >= line.startMs {
                return index
            }
        }
        return nil
    }

    /// Per-track lyrics timing correction: step the current song's lyrics
    /// ±0.1 s at a time while watching them, or clear the song's own value.
    /// The label shows the correction in effect (global + this track's).
    @ViewBuilder private var timingOffsetControls: some View {
        if model.trackId != nil {
            VStack {
                Spacer()

                HStack(spacing: 14) {
                    Button { model.adjustTimingOffset(by: -100) } label: {
                        Text("−0.1s")
                    }

                    Text(LyricsTimingOffsets.format(model.timingOffsetMs))
                        .frame(minWidth: 52)

                    Button { model.adjustTimingOffset(by: 100) } label: {
                        Text("+0.1s")
                    }

                    if model.trackTimingOffsetMs != 0 {
                        Button { model.resetTimingOffset() } label: {
                            Image(systemName: "arrow.counterclockwise")
                        }
                    }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white.opacity(0.9))
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(Capsule().fill(Color.white.opacity(0.12)))
                .padding(.bottom, 34)
            }
        }
    }

    @ViewBuilder private var closeButtonBackground: some View {
        if KaraokeGlass.isEnabled {
            KaraokeGlassCapsule()
        } else {
            Circle().fill(Color.white.opacity(0.12))
        }
    }

    private var closeButton: some View {
        Button(action: onDismiss) {
            Image(systemName: "chevron.down")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(.white.opacity(0.85))
                .padding(14)
                .background(closeButtonBackground)
        }
        .padding(.top, 50)
        .padding(.trailing, 20)
    }
}

@available(iOS 15.0, *)
private struct KaraokeScrollingLines: View {
    let lyrics: KaraokeLyricsDto
    let layouts: [KaraokeLineLayout]
    let options: KaraokeOptions
    let currentMs: Int
    let activeLineIndex: Int?
    let screenWidth: CGFloat

    private let horizontalPadding: CGFloat = 24

    /// Lines being sung right now. Overlapping parts (lead +
    /// background, duet overlap) light up together instead of the
    /// single latest-started line winning; the scroll anchor stays
    /// the latest-started line.
    private var activeIndices: Set<Int> {
        var result = Set<Int>()
        for (index, line) in lyrics.lines.enumerated() {
            let backgroundEnd = line.backgroundSyllables?.last?.endMs ?? line.endMs
            if currentMs >= line.startMs, currentMs < max(line.endMs, backgroundEnd) {
                result.insert(index)
            }
        }
        if let activeLineIndex { result.insert(activeLineIndex) }
        return result
    }

    private func lineMs(for index: Int, active: Set<Int>) -> Int {
        if active.contains(index) { return currentMs }
        guard lyrics.lines.indices.contains(index) else { return -1 }
        return lyrics.lines[index].endMs <= currentMs ? Int.max / 2 : -1
    }

    private var hasDuet: Bool {
        lyrics.lines.contains { $0.isOppositeAligned == true }
    }

    /// Per-line alignment: group lines centered, the other singer
    /// on the opposite side, the lead on the configured side (the
    /// leading side when the configured alignment is centered and
    /// the song is a duet, so the two singers actually separate).
    private func lineAlignment(for line: KaraokeLineDto, base: HorizontalAlignment) -> HorizontalAlignment {
        guard options.duetAlignment, hasDuet else { return base }
        if line.isGroupAgent == true { return .center }
        if line.isOppositeAligned == true {
            return base == .trailing ? .leading : .trailing
        }
        return base == .center ? .leading : base
    }

    private func textAlignment(_ alignment: HorizontalAlignment) -> TextAlignment {
        switch alignment {
        case .leading: return .leading
        case .trailing: return .trailing
        default: return .center
        }
    }

    var body: some View {
        let alignment = options.textAlignment.horizontalAlignment
        let flip: CGFloat = options.reversedDirection ? -1 : 1

        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                // Lazy: only the rows near the screen are built, instead of every line of the song.
                LazyVStack(alignment: alignment, spacing: 28) {
                    Spacer().frame(height: 80)

                    ForEach(Array(layouts.enumerated()), id: \.offset) { index, layout in
                        let line = lyrics.lines.indices.contains(index) ? lyrics.lines[index] : nil
                        let resolvedAlignment = line.map { lineAlignment(for: $0, base: alignment) } ?? alignment
                        let active = activeIndices
                        VStack(alignment: resolvedAlignment, spacing: 6) {
                            if options.songPartHeadings, let part = line?.songPart, !part.isEmpty,
                               index == 0 || lyrics.lines[index - 1].songPart != part {
                                Text(part.uppercased())
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(.white.opacity(0.45))
                                    .frame(maxWidth: .infinity, alignment: Alignment(horizontal: resolvedAlignment, vertical: .center))
                            }
                            if options.duetAlignment, let name = line?.agentName, !name.isEmpty {
                                Text(name)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(.white.opacity(0.4))
                                    .frame(maxWidth: .infinity, alignment: Alignment(horizontal: resolvedAlignment, vertical: .center))
                            }
                            KaraokeLineView(
                                layout: layout,
                                // Only lines being sung need the live position. The others get a constant
                                // (before / after the whole line), so SwiftUI sees unchanged input and does not
                                // redraw them on every frame.
                                currentMs: lineMs(for: index, active: active),
                                isActiveLine: active.contains(index),
                                availableWidth: max(0, screenWidth - horizontalPadding * 2),
                                alignment: resolvedAlignment
                            )
                            if options.backgroundVocals,
                               let background = line?.backgroundSyllables, !background.isEmpty {
                                KaraokeLineView(
                                    layout: KaraokeLineLayout(
                                        words: KaraokeLineDto(syllables: background, startMs: line?.startMs ?? 0,
                                                              endMs: line?.endMs ?? 0).words,
                                        isRTL: layout.isRTL
                                    ),
                                    currentMs: lineMs(for: index, active: active),
                                    isActiveLine: active.contains(index),
                                    availableWidth: max(0, screenWidth - horizontalPadding * 2),
                                    alignment: resolvedAlignment,
                                    fontSize: 19
                                )
                                .opacity(0.75)
                            }
                            if options.lineTranslation, let line {
                                if let translation = line.translation, !translation.isEmpty,
                                   translation != line.plainText {
                                    Text(translation)
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundColor(.white.opacity(active.contains(index) ? 0.75 : 0.4))
                                        .multilineTextAlignment(textAlignment(resolvedAlignment))
                                        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: resolvedAlignment, vertical: .center))
                                }
                                if let transliteration = line.transliteration, !transliteration.isEmpty,
                                   transliteration != line.plainText,
                                   transliteration != line.translation {
                                    Text(transliteration)
                                        .font(.system(size: 15, weight: .regular))
                                        .foregroundColor(.white.opacity(active.contains(index) ? 0.6 : 0.35))
                                        .multilineTextAlignment(textAlignment(resolvedAlignment))
                                        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: resolvedAlignment, vertical: .center))
                                }
                            }
                        }
                        .id(index)
                        .padding(.horizontal, horizontalPadding)
                        .scaleEffect(x: 1, y: flip)
                    }

                    KaraokeCreditsFooterView(lyrics: lyrics)
                        .scaleEffect(x: 1, y: flip)

                    Spacer().frame(height: 200)
                }
                .frame(maxWidth: .infinity)
            }
            .onAppear {
                guard let activeLineIndex = activeLineIndex, activeLineIndex < lyrics.lines.count else { return }
                proxy.scrollTo(activeLineIndex, anchor: .center)
            }
            .onChange(of: activeLineIndex) { newIndex in
                guard let newIndex = newIndex, newIndex < lyrics.lines.count else { return }
                // Single-curve stand-in for SpicyLyrics' overshoot scroll.
                withAnimation(.timingCurve(0.3, 1.4, 0.7, 1.0, duration: 0.8)) {
                    proxy.scrollTo(newIndex, anchor: .center)
                }
            }
            // Flip the list and counter-flip rows; y-only so leading/trailing alignment isn't mirrored.
            .scaleEffect(x: 1, y: flip)
        }
        .environment(\.layoutDirection, lyrics.isRTL ? .rightToLeft : .leftToRight)
    }
}
