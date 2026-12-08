#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/eevee-oracle-tests.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> [1/3] Running ResolveConfigurationSnapshot test..."
python3 Tests/ResolveConfigurationSnapshot/test.py
python3 Tests/NativeLyricsOfflineCache/test.py

echo "==> [2/3] Compiling and running Swift test suites..."
for main_swift in Tests/*/main.swift; do
    suite_dir="$(dirname "$main_swift")"
    suite_name="$(basename "$suite_dir")"
    bin_path="$TMP_DIR/$suite_name"

    extra_sources=()
    case "$suite_name" in
        HomeFeedFilter)
            extra_sources+=("Sources/EeveeSpotify/Pages/HomeFeedFilter.swift" "Sources/EeveeSpotify/Pages/HomeFeedCapture.swift" "Sources/EeveeSpotify/Pages/HomeShelfPolicy.swift")
            ;;
        HomeRecommendationMatcher)
            extra_sources+=("Sources/EeveeSpotify/Pages/HomeRecommendationMatcher.swift")
            ;;
        LyricsRomanization)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/LyricsRomanization.swift")
            ;;
        NativeOfflineLyricsFormat)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/NativeOfflineLyricsFormat.swift")
            ;;
        NativeOfflineLyricsDatabase)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/NativeOfflineLyricsDatabase.swift")
            ;;
        LyricsProviders)
            lyrics=Sources/EeveeSpotify/Lyrics
            ext=Sources/EeveeSpotify/Shared/Models/Extensions
            extra_sources+=("$lyrics"/Repositories/*.swift "$lyrics"/Models/{Genius,Lrclib,Petit,LrcRed,LiriQo}/*.swift
                "$lyrics"/Models/{LyricsError,LyricsSearchQuery,LyricsLineDto,LyricsRomanizationStatus,KaraokeLyricsDto}.swift
                "$lyrics"/Models/Settings/LyricsOptions.swift "$lyrics"/Protocols/LyricsRepository.swift
                "$lyrics"/{LyricsDownloadHTTP,LyricsRequestGate,LyricsUncensorFill}.swift
                "$ext"/{CharacterSet,Collection,Dictionary}+Extension.swift)
            while IFS= read -r file; do extra_sources+=("$file"); done < <(find Sources/EeveeSpotify/Dependencies/XMLCoder -name '*.swift')
            ;;
        LyricsRequestGate)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/LyricsRequestGate.swift")
            ;;
        LyricsDownloadHTTP)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/LyricsRequestGate.swift"
                "Sources/EeveeSpotify/Lyrics/LyricsDownloadHTTP.swift"
                # The download context carries the custom view's lyrics.
                "Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto.swift")
            ;;
        KaraokeStoreHarvest)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsStore.swift")
            ;;
        LyricsColors)
            # The single lyrics color decision: contrast guarantee
            # for text colors, custom colors, original-colors
            # compatibility, settings backward compatibility.
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/LyricsColorResolver.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsColorOptions.swift")
            ;;
        LyricsTaskState)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/LyricsTaskState.swift")
            ;;
        TrackMetadataCapture)
            # The captured now-playing metadata as one atomic unit:
            # the wrong-track bug's state transitions (a previous
            # track's ISRC surviving into the next track's capture)
            # pinned against the production state machine.
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/TrackMetadataCapture.swift")
            ;;
        LyricsNotFoundStore)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/LyricsNotFoundStore.swift")
            ;;
        LyricsfileKaraoke)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto+Lyricsfile.swift")
            ;;
        LyricsMatchVerification)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/LyricsIdentity.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsMatchVerification.swift")
            ;;
        LyricsTranslationVerification)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/LyricsTranslationDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsTranslationVerification.swift")
            ;;
        LyricsTranslationAlignment)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/LyricsTranslationDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsTranslationVerification.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsTranslationAlignment.swift")
            ;;
        CascadeJob)
            # The F3 cascade job core + settings model. Same host
            # substitutes as CascadeMerge (in the suite's main.swift),
            # plus the real @UserDefault wrapper for the settings
            # round trip.
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/CascadeLyrics.swift"
                "Sources/EeveeSpotify/Lyrics/Models/CascadeLyrics+Adapters.swift"
                "Sources/EeveeSpotify/Lyrics/Models/CascadeMerger.swift"
                "Sources/EeveeSpotify/Lyrics/CascadeLyrics+OfficialAdapter.swift"
                "Sources/EeveeSpotify/Lyrics/Models/CascadeJobCore.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsCascadeOptions.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsCascadeOptions+UserDefaults.swift"
                "Sources/EeveeSpotify/Shared/Models/UserDefaultPropertyWrapper.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsLineDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsRomanizationStatus.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsTranslationDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto+LineSynced.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsSource.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsOptions.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsSearchQuery.swift")
            ;;
        CascadePrefetch)
            # The F3.5 stage-A prefetch planner + the job core's
            # prefetch extensions. Same host substitutes as CascadeJob
            # (in the suite's main.swift).
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/CascadeLyrics.swift"
                "Sources/EeveeSpotify/Lyrics/Models/CascadeLyrics+Adapters.swift"
                "Sources/EeveeSpotify/Lyrics/Models/CascadeMerger.swift"
                "Sources/EeveeSpotify/Lyrics/CascadeLyrics+OfficialAdapter.swift"
                "Sources/EeveeSpotify/Lyrics/Models/CascadeJobCore.swift"
                "Sources/EeveeSpotify/Lyrics/Models/CascadePrefetchPlanner.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsCascadeOptions.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsCascadeOptions+UserDefaults.swift"
                "Sources/EeveeSpotify/Shared/Models/UserDefaultPropertyWrapper.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsLineDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsRomanizationStatus.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsTranslationDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto+LineSynced.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsSource.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsOptions.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsSearchQuery.swift")
            ;;
        CascadeOffline)
            # The F4 offline cascade: version 2 store entries, the
            # serial download walk and the offline material builder.
            # Same host substitutes as CascadeJob (in the suite's
            # main.swift). LyricsIdentity joins for the ISRC keying;
            # its strippedTrackTitle double is in the suite's main.
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/OfflineLyricsStore.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsIdentity.swift"
                "Sources/EeveeSpotify/Lyrics/Models/CascadeLyrics.swift"
                "Sources/EeveeSpotify/Lyrics/Models/CascadeLyrics+Adapters.swift"
                "Sources/EeveeSpotify/Lyrics/Models/CascadeMerger.swift"
                "Sources/EeveeSpotify/Lyrics/CascadeLyrics+OfficialAdapter.swift"
                "Sources/EeveeSpotify/Lyrics/Models/CascadeDownload.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsCascadeOptions.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsCascadeOptions+UserDefaults.swift"
                "Sources/EeveeSpotify/Shared/Models/UserDefaultPropertyWrapper.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsLineDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsRomanizationStatus.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsTranslationDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto+LineSynced.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsSource.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsOptions.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsSearchQuery.swift")
            ;;
        OfficialPayloadWire)
            # Schema-independent wire inspection of the official
            # payload (syncType / syllable detection, color splice),
            # verified against real captured payloads.
            extra_sources+=("Sources/EeveeSpotify/Lyrics/OfficialPayloadWire.swift")
            ;;
        PetitKaraoke)
            # PetitLyrics as a word-sync donor (overnight analysis B):
            # the pure karaoke builder over the Petit models, verified
            # against B's real wordsSynced response (PetitFixtures.json).
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/Petit/PetitLyricsData.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Petit/PetitLyricsData+Karaoke.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Petit/PetitLyricsLine.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Petit/PetitLyricsWord.swift"
                "Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto.swift")
            ;;
        SourceImprovements)
            # The source-capability audit §9 wiring: ISRC on the
            # query, lrc.red's pure hit selection, and the fields the
            # audit found undecided (Petit isrc/duration, LiriQo
            # candidate duration/isrc + metadata, Genius
            # translation_songs), decoded from real captured responses.
            lyrics=Sources/EeveeSpotify/Lyrics
            extra_sources+=("$lyrics"/Models/LyricsSearchQuery.swift "$lyrics"/Models/KaraokeLyricsDto.swift
                "$lyrics"/Models/LrcRed/*.swift "$lyrics"/Models/LiriQo/*.swift
                "$lyrics"/Models/Petit/*.swift "$lyrics"/Models/Genius/*.swift)
            while IFS= read -r file; do extra_sources+=("$file"); done < <(find Sources/EeveeSpotify/Dependencies/XMLCoder -name '*.swift')
            ;;
        CascadeMerge)
            # The F2 component model + merge engine. LyricsDto and the
            # protobuf message types are host substitutes defined in
            # the suite's main.swift (same pattern as LyricsProviders);
            # the official adapter is compiled against them.
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/CascadeLyrics.swift"
                "Sources/EeveeSpotify/Lyrics/Models/CascadeLyrics+Adapters.swift"
                "Sources/EeveeSpotify/Lyrics/Models/CascadeMerger.swift"
                "Sources/EeveeSpotify/Lyrics/CascadeLyrics+OfficialAdapter.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsLineDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsRomanizationStatus.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsTranslationDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto.swift"
                "Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto+LineSynced.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsSource.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsOptions.swift")
            ;;
        OfflineLyricsStore)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/Models/OfflineLyricsStore.swift"
                "Sources/EeveeSpotify/Lyrics/Models/LyricsIdentity.swift"
                "Sources/EeveeSpotify/Lyrics/Models/Settings/LyricsOptions.swift"
                "Sources/EeveeSpotify/Lyrics/Models/KaraokeLyricsDto.swift")
            ;;
        OfflineLyricsDownloader)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/OfflineLyricsDownloader.swift"
                "Sources/EeveeSpotify/Lyrics/LyricsForegroundExecution.swift"
                "Sources/EeveeSpotify/Lyrics/LyricsRequestGate.swift"
                "Sources/EeveeSpotify/Lyrics/LyricsNotFoundStore.swift")
            ;;
        NativeLyricsMetadata)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/NativeLyricsMetadata.swift")
            ;;
        NativeLyricsCard)
            extra_sources+=("Sources/EeveeSpotify/Lyrics/NativeLyricsCard.swift")
            ;;
        BrowsitaSectionStripper)
            extra_sources+=("Sources/EeveeSpotify/Premium/Helpers/BrowsitaSectionStripper.swift")
            ;;
        URLAdClassification)
            extra_sources+=("Sources/EeveeSpotify/Shared/Models/Extensions/URL+Extension.swift")
            ;;
        ServerSidedFeaturePolicy)
            extra_sources+=("Sources/EeveeSpotify/Premium/Helpers/ServerSidedFeaturePolicy.swift")
            ;;
        BundledConfigurationPolicy)
            extra_sources+=("Sources/EeveeSpotify/Premium/Helpers/BundledConfigurationPolicy.swift")
            ;;
        VersionHookTarget)
            extra_sources+=("Sources/EeveeSpotify/Shared/Models/VersionHookTarget.swift")
            ;;
    esac

    if [ "${#extra_sources[@]}" -gt 0 ]; then
        swiftc "${extra_sources[@]}" "$main_swift" -o "$bin_path"
    else
        swiftc "$main_swift" -o "$bin_path"
    fi
    "$bin_path"
done

if [ -f "patched.ipa" ]; then
    echo "==> [3/3] Running offline Oracle IPA audit against patched.ipa..."
    python3 Scripts/oracle-audit-ipa.py "$@" patched.ipa
else
    echo "==> [3/3] Skipping offline Oracle IPA audit (patched.ipa not found)"
fi

echo "==> All Oracle tests and audits passed!"
