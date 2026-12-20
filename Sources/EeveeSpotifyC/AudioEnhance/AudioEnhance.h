// audio enhancement: a fixed chain run after the equalizer's filters and before its limiter (README.md).
// plain C, designed on the main thread for the output's rate and run on the render thread, like the equalizer.
//
// the aim is delicacy, fineness, layering and clarity with less of the worn, frayed texture lossy coding
// leaves -- not added brightness. nothing here generates harmonics or lifts the top end; the dynamic
// stages only pull down what bursts, stands proud, or muddies, and the rest is separation and image care.
#include <stdbool.h>
#include <stdint.h>

enum { kAudioEnhanceMaxChannels = 2, kAudioEnhanceBands = 5 };

// strength as the settings name it; 0 is off.
enum { AudioEnhanceOff = 0, AudioEnhanceWeak = 1, AudioEnhanceMedium = 2, AudioEnhanceStrong = 3 };

typedef struct {
    double b0, b1, b2, a1, a2;
} AudioEnhanceBiquad;

// everything the render thread needs, made for one rate. gains that multiply samples are linear here;
// the dB ones are the chain's own (worked out per frame from the envelopes).
typedef struct {
    bool on;
    int strength;               // AudioEnhanceWeak ... AudioEnhanceStrong, kept while off so a fade out
                                // still sounds like the strength that was playing
    double rate;
    double scale;               // the strength as one number, for the stages designed at medium
    // roughness taming: per-band dynamic dips when a band bursts over its own average (musical noise,
    // chirps), gated down on broadband attacks so real transients keep their edge.
    double bandHz[kAudioEnhanceBands];
    AudioEnhanceBiquad bandDetector[kAudioEnhanceBands];
    double maxBandDipDB;
    // de-harsh: a high shelf pulled down only while the top bursts or stands proud of the whole.
    AudioEnhanceBiquad harshDetector;   // high-pass, for the level above 4.5 kHz
    double harshStaticDB, maxHarshDB;
    // mud: a low-mid peaking dip while 180-500 Hz stands proud of the whole.
    AudioEnhanceBiquad mudDetector;
    double maxMudDipDB;
    // separation: attacks barely touched, sustains shortened a little so overlaps show their gaps.
    double attackDBPerOctave, maxAttackDB;
    double sustainDBPerOctave, maxSustainDB;
    // image: low frequencies mono, the side's presence kept (a shelf on the side alone, no widening).
    AudioEnhanceBiquad monoHighPass;
    double sideGain;            // linear, above the mono crossover
    double sideShelfDB;
    // a very light downward expander, for the gaps between sounds; capped small so it cannot pump.
    double expanderThresholdDB, expanderRatio, expanderMaxReductionDB;
    double makeup;              // linear; the headroom back, plus what the cuts take out on average
    double wet;                 // how much of the chain is mixed over the dry sound (residual blend):
                                // the rest stays dry, so the chain can only move the sound so far
    // one-pole coefficients: envelope power and gain smoothing, per frame at `rate`.
    double fastAlpha, slowAlpha, transientSmoothAlpha, expanderEnvAlpha, expanderGainAlpha;
    double bandFastAlpha, bandSlowAlpha, dipSmoothAlpha, harshSmoothAlpha, mudSmoothAlpha;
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
