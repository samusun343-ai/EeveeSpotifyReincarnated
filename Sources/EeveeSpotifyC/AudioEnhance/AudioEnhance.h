// audio enhancement: a fixed chain run after the equalizer's filters and before its limiter (README.md).
// plain C, designed on the main thread for the output's rate and run on the render thread, like the equalizer.
//
// the aim is perceived realism over fidelity to the master: delicacy, fineness, layering and clarity --
// the grain of each individual sound, depth, and the fine structure of reverb tails -- the way a rain
// recording can feel more real than rain. the stronger strengths may therefore go past the original
// (side tails, band detail) on purpose. against that, less of the worn, frayed texture lossy coding
// leaves -- not added brightness, and not an upscale or an equalizer tweak. it is tuned for the free
// tier's low bitrates (about 96-160 kbps), where the damage is quantization noise standing in for the top
// end, a collapsed side channel, presence-band roughness in dense passages and peaks pushed at the ceiling:
// the chain decomposes the sound in the time domain (bands, attack against sustain, mid against side),
// treats each part, and recomposes it residual-blended against the dry sound. the dynamic stages
// mostly pull down what bursts, stands proud, or muddies, and the lifts (attack, side, quiet tails,
// a missing top) are capped and gated; on top of that, a detail-regeneration layer generates fine
// structure inside each component again (below), because band gains alone read as an equalizer.
#include <stdbool.h>
#include <stdint.h>

enum { kAudioEnhanceMaxChannels = 2, kAudioEnhanceBands = 5, kAudioEnhanceDetailBands = 24 };

// strength as the settings name it; 0 is off. 1-3 keep the values saved by earlier versions.
enum {
    AudioEnhanceOff = 0,
    AudioEnhanceWeak = 1,
    AudioEnhanceMedium = 2,
    AudioEnhanceStrong = 3,
    AudioEnhanceExtraStrong = 4,
};

typedef struct {
    double b0, b1, b2, a1, a2;
} AudioEnhanceBiquad;

// everything the render thread needs, made for one rate. gains that multiply samples are linear here;
// the dB ones are the chain's own (worked out per frame from the envelopes).
typedef struct {
    bool on;
    int strength;               // AudioEnhanceWeak ... AudioEnhanceExtraStrong, kept while off so a fade
                                // out still sounds like the strength that was playing
    double rate;
    double scale;               // how eagerly the burst detectors answer, per strength
    // per-band detail and roughness taming, in the same five bands. each band's own fast/slow balance
    // is its grain: a band attacking against its own average is lifted a little and a band sustaining
    // is shortened a little, so individual components -- a synth partial stack, a hat, a pluck -- keep
    // their edges and their gaps instead of smearing into one mass. against that, a band bursting far
    // over its average (musical noise, chirps) is dipped, gated down on broadband attacks so real
    // transients keep their edge. the 2.4 and 4.8 kHz bands dip sooner and deeper, and dip further
    // while they stand proud of the whole in a dense passage (the presence roughness low-bitrate
    // coding leaves), up to maxPresenceDipDB more; their detail lift is gentler, so presence grain
    // does not turn to harshness, and the top bands' is stronger, where the fine structure lives.
    double bandHz[kAudioEnhanceBands];
    AudioEnhanceBiquad bandDetector[kAudioEnhanceBands];
    double maxBandDipDB;
    double maxPresenceDipDB;
    double bandDetailDBPerOctave, maxBandAttackDB, maxBandSustainDB;
    // de-harsh: a high shelf pulled down only while the top bursts or stands proud of the whole, and
    // lifted a little (maxHoleFillDB) only while the top is missing against the whole -- a spectral
    // hole filled by shelf, the time-domain stand-in for the offline hole fill.
    AudioEnhanceBiquad harshDetector;   // high-pass, for the level above 4.5 kHz
    double harshStaticDB, maxHarshDB, maxHoleFillDB;
    // mud: a low-mid peaking dip while 180-500 Hz stands proud of the whole.
    AudioEnhanceBiquad mudDetector;
    double maxMudDipDB;
    // separation and crest recovery: attacks lifted a little, sustains shortened so overlaps show their
    // gaps. in dense, loud passages -- where a limiter-squashed master and low-bitrate coding flatten
    // the crest -- the attack lift grows by the delimit factor, and a low shelf follows the attack so
    // the kick's outline comes back with it (maxLowContourDB).
    double attackDBPerOctave, maxAttackDB;
    double sustainDBPerOctave, maxSustainDB;
    double delimit;             // extra attack lift in dense loud passages, as a fraction of the caps
    double maxLowContourDB;
    // image: low frequencies mono, the side's presence kept (a shelf on the side alone). on top of the
    // static side gain, the side is lifted while it stands collapsed against the mid (maxSideBoostDB,
    // the side reconstruction low-bitrate joint stereo needs) and while the whole is quiet, so reverb
    // tails keep their width (sideTailDB). no broadband widening at full level.
    AudioEnhanceBiquad monoHighPass;
    double sideGain;            // linear, above the mono crossover
    double sideShelfDB;
    double maxSideBoostDB, sideTailDB;
    double sideTailShelfDB;     // extra side shelf while quiet, so reverb tails keep their fine top
    // detection-limited declipping, as insurance only: while flat-topped near-full-scale peaks are
    // actually detected, the wet peaks are rounded gently toward a ceiling below full scale, by this
    // share. undetected peaks pass as they are; the limiter after the chain still has the last word.
    double declip;              // 0 ... 1
    // the wet path's soft ceiling: peaks over the knee are rounded toward an asymptote just under
    // full scale, by this share, growing with strength. it keeps the makeup and the attack lift from
    // handing the limiter a taller peak than the dry sound had; the limiter still has the last word.
    double ceiling;             // 0 ... 1
    // a very light downward expander, for the gaps between sounds; capped small so it cannot pump.
    double expanderThresholdDB, expanderRatio, expanderMaxReductionDB;
    double makeup;              // linear; most of the headroom back, deliberately not all of it at the
                                // stronger strengths, so peaks keep some of the room the chain made
    double wet;                 // how much of the chain is mixed over the dry sound (residual blend):
                                // the rest stays dry, so the chain can only move the sound so far
    // detail regeneration: the sound is decomposed into 24 narrow components (35 Hz to 14 kHz, sub and kick included),
    // and from each component the fine structure the codec smoothed away is generated again, locked
    // to that component itself -- harmonic companions at 2f/3f of its partial stack (the component
    // normalised by its own envelope, squared and cubed), micro-modulation sidebands a few hertz
    // wide around each partial (slow per-band, per-ear modulation), micro-attacks inside sustained
    // sounds, and quiet components lifted relative to loud ones so inner detail is not buried. this
    // is processing that adds detail inside each individual sound, not a band turned up or down and
    // not noise grains laid over the top (an earlier grain layer read as crackle on the device, and
    // the chain without this layer read as an equalizer). detailGain is the regenerated layer's
    // target RMS against the dry sound, before the residual blend.
    double detailGain;
    double detailHz[kAudioEnhanceDetailBands];
    AudioEnhanceBiquad detailDetector[kAudioEnhanceDetailBands];
    double detailWeight[kAudioEnhanceDetailBands];
    double detailHarmonicWeight[kAudioEnhanceDetailBands];
    double detailModInc[kAudioEnhanceDetailBands];
    // precomputed on the main thread so the render thread never calls log/exp per band per frame:
    // at 48 kHz that was millions of transcendental calls a second and could starve the render
    // callback into dropouts (heard on device as the sound breaking up / jagged, not smooth).
    double detailLogHz[kAudioEnhanceDetailBands];
    double detailNoiseAlpha[kAudioEnhanceDetailBands];
    double detailSynthAlpha[kAudioEnhanceDetailBands];  // per-band smoothing of the regenerated detail
    double detailDCAlpha, detailSideLPAlpha, detailLPAlpha;
    double detailHFAlpha, detailSmoothAlpha;  // 3 kHz split + ~29 ms gain smoothing for the detail cap
    double detailPowerAlpha, detailGainAlpha, detailEnvAlpha;
    double detailCrowdAlpha, detailFeedHPAlpha;  // density/bass reading smoothing, envelopment feed high-pass
    double detailFocusAttackAlpha, detailFocusReleaseAlpha;  // onset-locked detail envelope, per band
    double transientLowAlpha;   // crossover under which transient gain is gentled (bass stays clean)
    // one-pole coefficients: envelope power and gain smoothing, per frame at `rate`.
    double fastAlpha, slowAlpha, transientSmoothAlpha, expanderEnvAlpha, expanderGainAlpha;
    double bandFastAlpha, bandSlowAlpha, dipSmoothAlpha, harshSmoothAlpha, mudSmoothAlpha;
    double clipDecayAlpha, sideEnvAlpha, sideGainAlpha;
} AudioEnhanceParams;

#pragma mark - the config side, one thread (the main one)

// the parameters for `strength` at `rate`; `on` false keeps them, for the fade out. an unknown strength
// is taken as medium.
void AudioEnhanceDesignFor(double rate, int strength, bool on, AudioEnhanceParams *params);

#pragma mark - the render thread

// a new set of parameters: faded to over 30 ms (the amount in or out, and the parameters between
// strengths), or taken at once with the state cleared when `fade` is false (another stream, another rate).
// the same parameters again change nothing, so the equalizer's slider moves don't restart a fade.
void AudioEnhanceAdopt(const AudioEnhanceParams *params, bool fade);
// silence, or another stream: envelopes, filters and smoothed gains cleared, the amount taken at once.
// the next buffer with sound primes the envelopes from its first frame, so no attack gain fires on it.
void AudioEnhanceReset(void);
// whether it is sounding or fading: the limiter stays on while this holds, whatever the equalizer wants.
bool AudioEnhanceActive(void);
// `lanes` through the chain. never allocates, locks, logs or waits. returns whether they changed.
bool AudioEnhanceRun(float *const *lanes, uint32_t channels, uint32_t frames);

#pragma mark - for the log, any thread

typedef struct {
    uint64_t run, cleared;      // buffers run through it, and those cleared after a fault
} AudioEnhanceStats;

AudioEnhanceStats AudioEnhanceReadStats(void);
