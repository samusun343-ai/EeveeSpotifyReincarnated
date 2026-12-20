// audio enhancement: a fixed chain run after the equalizer's filters and before its limiter (README.md).
// plain C, designed on the main thread for the output's rate and run on the render thread, like the equalizer.
#include <stdbool.h>
#include <stdint.h>

enum { kAudioEnhanceMaxChannels = 2 };

// strength as the settings name it; 0 is off.
enum { AudioEnhanceOff = 0, AudioEnhanceWeak = 1, AudioEnhanceMedium = 2, AudioEnhanceStrong = 3 };

typedef struct {
    double b0, b1, b2, a1, a2;
} AudioEnhanceBiquad;

// everything the render thread needs, made for one rate. gains that multiply samples are linear here;
// the dB ones are the chain's own (transient and expander gains are worked out in dB per frame).
typedef struct {
    bool on;
    int strength;               // AudioEnhanceWeak ... AudioEnhanceStrong, kept while off so a fade out
                                // still sounds like the strength that was playing
    double rate;
    double attackDBPerOctave, maxAttackDB;
    double sustainDBPerOctave, maxSustainDB;
    double exciterDrive, exciterMix, exciterNorm;   // mix linear, norm 1/tanh(drive/2)
    AudioEnhanceBiquad exciterHighPass;
    AudioEnhanceBiquad monoHighPass;                // the side channel's, for low-frequency mono
    double sideGain;                                // linear, above the mono crossover
    double expanderThresholdDB, expanderRatio, expanderMaxReductionDB;
    // one-pole coefficients: envelope power and gain smoothing, per frame at `rate`.
    double fastAlpha, slowAlpha, transientSmoothAlpha, expanderEnvAlpha, expanderGainAlpha;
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
