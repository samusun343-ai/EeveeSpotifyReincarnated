// AudioEnhance.h says what this is; README.md the chain and why. the parameters are the listening-test
// presets, run in real time: state is kept across buffers, and every coefficient is designed for the
// output's rate on the main thread.
#include "AudioEnhance.h"
#include <math.h>
#include <stdatomic.h>
#include <string.h>

// -6 dB of headroom into the chain, made up again after the expander, before the limiter: the transient
// boosts and the exciter then have room, and the loudness stays where it was.
static const double kHeadroom = 0.5011872336272722;     // -6 dB
static const double kMakeup = 1.9952623149688795;       // +6 dB
// a change is faded over this long, stepped every kStep frames like the equalizer's coefficients.
static const double kFadeSeconds = 0.03;
enum { kStep = 32 };
// past this a sample is not music (the equalizer's boosts reach about 4x full scale); clamped, so a fault
// upstream can't fill the envelopes and filters with something that takes seconds to decay.
static const double kSampleLimit = 16;
// envelope power under this (-180 dBFS RMS) is silence: flushed, so denormals never slow the render thread.
static const double kPowerFloor = 1e-18;
static const double kStateFloor = 1e-18;

#pragma mark - design

typedef struct {
    double attackDBPerOctave, maxAttackDB, sustainDBPerOctave, maxSustainDB;
    double exciterHighPassHz, exciterDrive, exciterMixDB;
    double monoBelowHz, sideGainDB;
    double expanderThresholdDB, expanderRatio, expanderMaxReductionDB;
} Preset;

// weak, medium, strong. the expander threshold is after the headroom, as in the listening test.
static const Preset kPresets[3] = {
    {1.2, 1.5, 0.6, 0.8, 3500, 2.0, -27.0, 100, 0.3, -21.0, 1.15, 2.0},
    {2.6, 3.0, 1.2, 1.8, 3000, 3.0, -22.0, 120, 0.7, -19.5, 1.30, 4.0},
    {4.0, 4.5, 2.0, 3.0, 2500, 4.0, -17.5, 150, 1.2, -18.0, 1.50, 6.0},
};

// a one-pole that reaches its input with time constant `milliseconds`, per frame at `rate`.
static double alpha(double rate, double milliseconds) {
    return 1 - exp(-1 / (rate * milliseconds / 1000));
}

// RBJ's high-pass, Butterworth (Q 1/sqrt(2)): the listening test's second-order Butterworth sections.
static AudioEnhanceBiquad highPass(double rate, double frequency) {
    double w = 2 * M_PI * fmin(frequency, 0.45 * rate) / rate;
    double c = cos(w), a = sin(w) / sqrt(2);
    double b0 = (1 + c) / 2, a0 = 1 + a;
    return (AudioEnhanceBiquad){b0 / a0, -(1 + c) / a0, b0 / a0, -2 * c / a0, (1 - a) / a0};
}

void AudioEnhanceDesignFor(double rate, int strength, bool on, AudioEnhanceParams *params) {
    if (strength < AudioEnhanceWeak || strength > AudioEnhanceStrong) strength = AudioEnhanceMedium;
    const Preset *preset = &kPresets[strength - 1];
    *params = (AudioEnhanceParams){
        .on = on,
        .strength = strength,
        .rate = rate,
        .attackDBPerOctave = preset->attackDBPerOctave,
        .maxAttackDB = preset->maxAttackDB,
        .sustainDBPerOctave = preset->sustainDBPerOctave,
        .maxSustainDB = preset->maxSustainDB,
        .exciterDrive = preset->exciterDrive,
        .exciterMix = pow(10, preset->exciterMixDB / 20),
        .exciterNorm = 1 / tanh(preset->exciterDrive * 0.5),
        .exciterHighPass = highPass(rate, preset->exciterHighPassHz),
        .monoHighPass = highPass(rate, preset->monoBelowHz),
        .sideGain = pow(10, preset->sideGainDB / 20),
        .expanderThresholdDB = preset->expanderThresholdDB,
        .expanderRatio = preset->expanderRatio,
        .expanderMaxReductionDB = preset->expanderMaxReductionDB,
        .fastAlpha = alpha(rate, 3),
        .slowAlpha = alpha(rate, 120),
        .transientSmoothAlpha = alpha(rate, 2),
        .expanderEnvAlpha = alpha(rate, 80),
        .expanderGainAlpha = alpha(rate, 60),
    };
}

#pragma mark - the render thread

static atomic_uint_fast64_t sg_ran, sg_cleared;

static struct {
    bool haveTarget;
    AudioEnhanceParams from, to, now;
    double amountFrom, amountTo, amount;    // 0 dry, 1 through the chain; `amount` where the last buffer ended
    uint32_t fadeAt, fadeLength;            // frames into the fade, fadeAt == fadeLength once it's over
    bool primed;                            // the envelopes hold this stream's level
    double fastPower, slowPower;            // the transient stage's envelopes, linked stereo
    double transientGainDB;                 // smoothed
    double expanderPower, expanderReductionDB;
    double exciterState[kAudioEnhanceMaxChannels][2][2];    // channel, high-pass stage, s1/s2
    double monoState[2];                                    // the side channel's high-pass
} sg;

static bool sameParams(const AudioEnhanceParams *a, const AudioEnhanceParams *b) {
    return a->on == b->on && a->strength == b->strength && a->rate == b->rate;
}

static void clearState(void) {
    sg.primed = false;
    sg.fastPower = sg.slowPower = sg.transientGainDB = 0;
    sg.expanderPower = sg.expanderReductionDB = 0;
    memset(sg.exciterState, 0, sizeof sg.exciterState);
    memset(sg.monoState, 0, sizeof sg.monoState);
}

void AudioEnhanceReset(void) {
    clearState();
    sg.from = sg.now = sg.to;
    sg.amountFrom = sg.amount = sg.amountTo;
    sg.fadeAt = sg.fadeLength = 0;
}

void AudioEnhanceAdopt(const AudioEnhanceParams *params, bool fade) {
    if (sg.haveTarget && sameParams(&sg.to, params)) {
        if (!fade) AudioEnhanceReset();
        return;
    }
    sg.haveTarget = true;
    sg.from = sg.now;
    sg.amountFrom = sg.amount;
    sg.to = *params;
    sg.amountTo = params->on ? 1 : 0;
    if (!fade) {
        sg.now = *params;
        AudioEnhanceReset();
        return;
    }
    // coming from dry, the state starts empty and the parameters are the new ones from the first frame;
    // only the amount ramps, so nothing of the old strength is heard. between strengths, and fading out,
    // the parameters and the amount both move.
    if (sg.amount == 0 && params->on) {
        sg.from = sg.now = *params;
        clearState();
    }
    sg.fadeAt = 0;
    sg.fadeLength = (uint32_t)ceil(kFadeSeconds * params->rate / kStep) * kStep;
}

bool AudioEnhanceActive(void) {
    return sg.haveTarget && (sg.amount > 0 || sg.amountTo > 0);
}

static double mix(double a, double b, double t) {
    return a + (b - a) * t;
}

static AudioEnhanceBiquad mixBiquad(const AudioEnhanceBiquad *a, const AudioEnhanceBiquad *b, double t) {
    return (AudioEnhanceBiquad){mix(a->b0, b->b0, t), mix(a->b1, b->b1, t), mix(a->b2, b->b2, t),
                                mix(a->a1, b->a1, t), mix(a->a2, b->a2, t)};
}

// the parameters and amount at fade fraction `t`, into sg.now; returns the amount.
static double atFade(double t) {
    const AudioEnhanceParams *a = &sg.from, *b = &sg.to;
    sg.now = *b;
    sg.now.attackDBPerOctave = mix(a->attackDBPerOctave, b->attackDBPerOctave, t);
    sg.now.maxAttackDB = mix(a->maxAttackDB, b->maxAttackDB, t);
    sg.now.sustainDBPerOctave = mix(a->sustainDBPerOctave, b->sustainDBPerOctave, t);
    sg.now.maxSustainDB = mix(a->maxSustainDB, b->maxSustainDB, t);
    sg.now.exciterDrive = mix(a->exciterDrive, b->exciterDrive, t);
    sg.now.exciterMix = mix(a->exciterMix, b->exciterMix, t);
    sg.now.exciterNorm = mix(a->exciterNorm, b->exciterNorm, t);
    sg.now.exciterHighPass = mixBiquad(&a->exciterHighPass, &b->exciterHighPass, t);
    sg.now.monoHighPass = mixBiquad(&a->monoHighPass, &b->monoHighPass, t);
    sg.now.sideGain = mix(a->sideGain, b->sideGain, t);
    sg.now.expanderThresholdDB = mix(a->expanderThresholdDB, b->expanderThresholdDB, t);
    sg.now.expanderRatio = mix(a->expanderRatio, b->expanderRatio, t);
    sg.now.expanderMaxReductionDB = mix(a->expanderMaxReductionDB, b->expanderMaxReductionDB, t);
    // the envelope coefficients don't move: they depend on the rate alone, which a fade never crosses.
    return mix(sg.amountFrom, sg.amountTo, t);
}

// one biquad, transposed direct form II like the equalizer's, its state flushed out of the denormals.
static double biquad(const AudioEnhanceBiquad *q, double state[2], double x) {
    double y = q->b0 * x + state[0];
    state[0] = q->b1 * x - q->a1 * y + state[1];
    state[1] = q->b2 * x - q->a2 * y;
    if (fabs(state[0]) < kStateFloor) state[0] = 0;
    if (fabs(state[1]) < kStateFloor) state[1] = 0;
    return y;
}

static double sanitized(float sample) {
    return isfinite(sample) ? fmax(-kSampleLimit, fmin(kSampleLimit, sample)) : 0;
}

static double linear(double decibels) {
    return exp(decibels * (M_LN10 / 20));
}

bool AudioEnhanceRun(float *const *lanes, uint32_t channels, uint32_t frames) {
    if (!AudioEnhanceActive() || !lanes || channels < 1 || channels > kAudioEnhanceMaxChannels || frames == 0) return false;
    for (uint32_t c = 0; c < channels; c++) {
        if (!lanes[c]) return false;
    }
    if (!sg.primed) {
        // the envelopes start at this buffer's level, so fast and slow agree and no attack gain fires on
        // the stream's first buffer, a song's start, or the sound after silence.
        uint32_t counted = frames < 1024 ? frames : 1024;
        double power = 0;
        for (uint32_t c = 0; c < channels; c++) {
            for (uint32_t n = 0; n < counted; n++) {
                double y = sanitized(lanes[c][n]) * kHeadroom;
                power += y * y;
            }
        }
        sg.fastPower = sg.slowPower = sg.expanderPower = power / (channels * counted);
        sg.primed = true;
    }
    for (uint32_t start = 0; start < frames; start += kStep) {
        uint32_t count = frames - start < kStep ? frames - start : kStep;
        double amountStart = sg.amount, amountEnd = sg.amount;
        if (sg.fadeAt < sg.fadeLength) {
            amountStart = atFade((double)sg.fadeAt / sg.fadeLength);
            sg.fadeAt = sg.fadeAt + count < sg.fadeLength ? sg.fadeAt + count : sg.fadeLength;
            amountEnd = sg.fadeAt == sg.fadeLength ? sg.amountTo : atFade((double)sg.fadeAt / sg.fadeLength);
            if (sg.fadeAt == sg.fadeLength) sg.from = sg.now = sg.to;
        }
        const AudioEnhanceParams *p = &sg.now;
        for (uint32_t n = 0; n < count; n++) {
            double dry[kAudioEnhanceMaxChannels], y[kAudioEnhanceMaxChannels];
            double power = 0;
            for (uint32_t c = 0; c < channels; c++) {
                dry[c] = sanitized(lanes[c][start + n]);
                y[c] = dry[c] * kHeadroom;
                power += y[c] * y[c];
            }
            power /= channels;
            // transient emphasis and sustain shortening: how far the fast envelope stands over the slow
            // one, in octaves, turned into a gain either way and smoothed. linked, so the image stays put.
            sg.fastPower += p->fastAlpha * (power - sg.fastPower);
            sg.slowPower += p->slowAlpha * (power - sg.slowPower);
            if (sg.fastPower < kPowerFloor) sg.fastPower = 0;
            if (sg.slowPower < kPowerFloor) sg.slowPower = 0;
            double octaves = 0.5 * log2(fmax(sg.fastPower, kPowerFloor) / fmax(sg.slowPower, kPowerFloor));
            double wanted = octaves > 0 ? fmin(p->attackDBPerOctave * octaves, p->maxAttackDB)
                                        : fmax(p->sustainDBPerOctave * octaves, -p->maxSustainDB);
            sg.transientGainDB += p->transientSmoothAlpha * (wanted - sg.transientGainDB);
            double transient = linear(sg.transientGainDB);
            for (uint32_t c = 0; c < channels; c++) y[c] *= transient;
            // the exciter, in parallel at a low mix: only the harmonics the tanh makes of the high
            // frequencies are added back. no oversampling (README.md).
            for (uint32_t c = 0; c < channels; c++) {
                double high = biquad(&p->exciterHighPass, sg.exciterState[c][0], y[c]);
                double shaped = tanh(p->exciterDrive * high) * p->exciterNorm;
                y[c] += biquad(&p->exciterHighPass, sg.exciterState[c][1], shaped) * p->exciterMix;
            }
            // low frequencies mono, the side a little up above the crossover.
            if (channels == 2) {
                double mid = (y[0] + y[1]) / 2, side = (y[0] - y[1]) / 2;
                double sideHigh = biquad(&p->monoHighPass, sg.monoState, side) * p->sideGain;
                y[0] = mid + sideHigh;
                y[1] = mid - sideHigh;
            }
            // a light downward expander on the whole level, slow both ways so it doesn't pump.
            double level = 0;
            for (uint32_t c = 0; c < channels; c++) level += y[c] * y[c];
            sg.expanderPower += p->expanderEnvAlpha * (level / channels - sg.expanderPower);
            if (sg.expanderPower < kPowerFloor) sg.expanderPower = 0;
            double envDB = 10 * log10(fmax(sg.expanderPower, kPowerFloor));
            double reduction = fmax(-p->expanderMaxReductionDB,
                                    fmin(0, (p->expanderRatio - 1) * (envDB - p->expanderThresholdDB)));
            sg.expanderReductionDB += p->expanderGainAlpha * (reduction - sg.expanderReductionDB);
            double gain = linear(sg.expanderReductionDB) * kMakeup;
            double amount = amountStart + (amountEnd - amountStart) * (n + 1) / count;
            for (uint32_t c = 0; c < channels; c++) {
                lanes[c][start + n] = (float)(dry[c] + amount * (y[c] * gain - dry[c]));
            }
        }
        sg.amount = amountEnd;
    }
    // a fault let in would stay in the envelopes and filters for good; the buffer goes out silent instead.
    bool sound = isfinite(sg.fastPower) && isfinite(sg.slowPower) && isfinite(sg.transientGainDB)
                 && isfinite(sg.expanderPower) && isfinite(sg.expanderReductionDB);
    for (uint32_t c = 0; sound && c < kAudioEnhanceMaxChannels; c++) {
        for (int stage = 0; stage < 2; stage++) {
            sound = isfinite(sg.exciterState[c][stage][0]) && isfinite(sg.exciterState[c][stage][1]);
        }
    }
    sound = sound && isfinite(sg.monoState[0]) && isfinite(sg.monoState[1]);
    if (!sound) {
        clearState();
        for (uint32_t c = 0; c < channels; c++) memset(lanes[c], 0, frames * sizeof(float));
        atomic_fetch_add_explicit(&sg_cleared, 1, memory_order_relaxed);
        return true;
    }
    atomic_fetch_add_explicit(&sg_ran, 1, memory_order_relaxed);
    return true;
}

AudioEnhanceStats AudioEnhanceReadStats(void) {
    return (AudioEnhanceStats){atomic_load_explicit(&sg_ran, memory_order_relaxed),
                               atomic_load_explicit(&sg_cleared, memory_order_relaxed)};
}
