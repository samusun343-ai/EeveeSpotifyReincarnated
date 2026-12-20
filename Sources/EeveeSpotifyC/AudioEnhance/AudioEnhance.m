// AudioEnhance.h says what this is; README.md the chain and why. state is kept across buffers, and
// every coefficient is designed for the output's rate on the main thread. the dynamic filters get
// fresh coefficients once per step from the smoothed gains, so nothing zippers.
#include "AudioEnhance.h"
#include <math.h>
#include <stdatomic.h>
#include <string.h>

// -3 dB of headroom into the chain, made up again at the end (the preset's makeup, before the limiter):
// the stages mostly pull down, so this much room covers the small attack and side lifts.
static const double kHeadroom = 0.7079457843841379;     // -3 dB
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
    double scale;
    double maxBandDipDB;
    double harshStaticDB, maxHarshDB;
    double maxMudDipDB;
    double attackDBPerOctave, maxAttackDB, sustainDBPerOctave, maxSustainDB;
    double sideGainDB, sideShelfDB;
    double expanderThresholdDB, expanderRatio, expanderMaxReductionDB;
    double makeupDB;            // the headroom back, plus the average level the cuts remove
    double wet;                 // residual blend: the chain's share against the dry sound
} Preset;

// weak, medium, strong. measured against codec-degraded material (Vorbis 160k/320k of one segment,
// loudness-matched), the first presets moved the sound too far and came out about half a decibel loud:
// the makeup overpaid for the cuts, and at 320k, where there is little damage to work on, the always-on
// stages (expander, sustain, side shelf) were most of the deviation. so the caps came down, the makeup
// now only pays for what the cuts actually take, and the chain is residual-blended against the dry sound
// (wet below 1), which bounds how far any strength can move the sound at any bitrate. strong is roughly
// the old medium's amount of change, with the level held. the expander threshold is after the headroom.
static const Preset kPresets[3] = {
    {0.35, 0.7, -0.10, 1.2, 0.6, 0.10, 0.15, 0.3, 0.4, 0.0, 0.20, -30.0, 1.04, 0.4, 3.15, 0.45},
    {0.60, 1.1, -0.15, 2.0, 1.0, 0.15, 0.20, 0.5, 0.7, 0.0, 0.35, -29.0, 1.06, 0.7, 3.25, 0.65},
    {1.00, 1.6, -0.30, 3.0, 1.6, 0.25, 0.30, 0.8, 1.1, 0.15, 0.70, -27.0, 1.10, 1.2, 3.50, 0.85},
};

// the roughness bands: where codec musical noise and chirps sit, an octave apart from the presence up.
static const double kBandHz[kAudioEnhanceBands] = {1200, 2400, 4800, 8000, 12000};

// a one-pole that reaches its input with time constant `milliseconds`, per frame at `rate`.
static double alpha(double rate, double milliseconds) {
    return 1 - exp(-1 / (rate * milliseconds / 1000));
}

// RBJ designs, Q as given; frequencies clamped under Nyquist so a low output rate stays stable.
static AudioEnhanceBiquad highPass(double rate, double frequency, double q) {
    double w = 2 * M_PI * fmin(frequency, 0.45 * rate) / rate;
    double c = cos(w), a = sin(w) / (2 * q);
    double b0 = (1 + c) / 2, a0 = 1 + a;
    return (AudioEnhanceBiquad){b0 / a0, -(1 + c) / a0, b0 / a0, -2 * c / a0, (1 - a) / a0};
}

static AudioEnhanceBiquad bandPass(double rate, double frequency, double q) {
    double w = 2 * M_PI * fmin(frequency, 0.45 * rate) / rate;
    double c = cos(w), a = sin(w) / (2 * q);
    double a0 = 1 + a;
    return (AudioEnhanceBiquad){a / a0, 0, -a / a0, -2 * c / a0, (1 - a) / a0};
}

// a peaking or high-shelf section at `gainDB`; called on the render thread once per step and band,
// which is a few thousand sin/cos a second -- nothing next to the per-frame work.
static AudioEnhanceBiquad peaking(double rate, double frequency, double q, double gainDB) {
    double A = pow(10, gainDB / 40);
    double w = 2 * M_PI * fmin(frequency, 0.45 * rate) / rate;
    double c = cos(w), a = sin(w) / (2 * q);
    double a0 = 1 + a / A;
    return (AudioEnhanceBiquad){(1 + a * A) / a0, -2 * c / a0, (1 - a * A) / a0,
                                -2 * c / a0, (1 - a / A) / a0};
}

static AudioEnhanceBiquad highShelf(double rate, double frequency, double q, double gainDB) {
    double A = pow(10, gainDB / 40);
    double w = 2 * M_PI * fmin(frequency, 0.45 * rate) / rate;
    double c = cos(w), a = sin(w) / (2 * q);
    double sq = 2 * sqrt(A) * a;
    double a0 = (A + 1) - (A - 1) * c + sq;
    return (AudioEnhanceBiquad){
        A * ((A + 1) + (A - 1) * c + sq) / a0, -2 * A * ((A - 1) + (A + 1) * c) / a0,
        A * ((A + 1) + (A - 1) * c - sq) / a0, 2 * ((A - 1) - (A + 1) * c) / a0,
        ((A + 1) - (A - 1) * c - sq) / a0};
}

void AudioEnhanceDesignFor(double rate, int strength, bool on, AudioEnhanceParams *params) {
    if (strength < AudioEnhanceWeak || strength > AudioEnhanceStrong) strength = AudioEnhanceMedium;
    const Preset *preset = &kPresets[strength - 1];
    *params = (AudioEnhanceParams){
        .on = on,
        .strength = strength,
        .rate = rate,
        .scale = preset->scale,
        .maxBandDipDB = preset->maxBandDipDB,
        .harshDetector = highPass(rate, 4500, 0.7071067811865476),
        .harshStaticDB = preset->harshStaticDB,
        .maxHarshDB = preset->maxHarshDB,
        .mudDetector = bandPass(rate, 300, 0.9),
        .maxMudDipDB = preset->maxMudDipDB,
        .attackDBPerOctave = preset->attackDBPerOctave,
        .maxAttackDB = preset->maxAttackDB,
        .sustainDBPerOctave = preset->sustainDBPerOctave,
        .maxSustainDB = preset->maxSustainDB,
        .monoHighPass = highPass(rate, 120, 0.7071067811865476),
        .sideGain = pow(10, preset->sideGainDB / 20),
        .sideShelfDB = preset->sideShelfDB,
        .expanderThresholdDB = preset->expanderThresholdDB,
        .expanderRatio = preset->expanderRatio,
        .expanderMaxReductionDB = preset->expanderMaxReductionDB,
        .makeup = pow(10, preset->makeupDB / 20),
        .wet = preset->wet,
        .fastAlpha = alpha(rate, 3),
        .slowAlpha = alpha(rate, 120),
        .transientSmoothAlpha = alpha(rate, 2),
        .expanderEnvAlpha = alpha(rate, 80),
        .expanderGainAlpha = alpha(rate, 60),
        .bandFastAlpha = alpha(rate, 4),
        .bandSlowAlpha = alpha(rate, 90),
        .dipSmoothAlpha = alpha(rate, 8),
        .harshSmoothAlpha = alpha(rate, 6),
        .mudSmoothAlpha = alpha(rate, 40),
    };
    for (int b = 0; b < kAudioEnhanceBands; b++) {
        params->bandHz[b] = kBandHz[b];
        params->bandDetector[b] = bandPass(rate, kBandHz[b], 1.1);
    }
}

#pragma mark - the render thread

static atomic_uint_fast64_t sg_ran, sg_cleared;

static struct {
    bool haveTarget;
    AudioEnhanceParams from, to, now;
    double amountFrom, amountTo, amount;    // 0 dry, the preset's wet through the chain; `amount` where the last buffer ended
    uint32_t fadeAt, fadeLength;            // frames into the fade, fadeAt == fadeLength once it's over
    bool primed;                            // the envelopes hold this stream's level
    double fastPower, slowPower;            // the transient stage's envelopes, linked stereo
    double transientGainDB;                 // smoothed
    double expanderPower, expanderReductionDB;
    double bandFast[kAudioEnhanceBands], bandSlow[kAudioEnhanceBands], bandDipDB[kAudioEnhanceBands];
    double bandDetectorState[kAudioEnhanceBands][2];
    double bandState[kAudioEnhanceMaxChannels][kAudioEnhanceBands][2];
    double harshFast, harshSlow, harshDB;   // the de-harsh envelopes and its smoothed shelf gain
    double harshDetectorState[kAudioEnhanceMaxChannels][2];
    double harshState[kAudioEnhanceMaxChannels][2], harshTopState[kAudioEnhanceMaxChannels][2];
    double mudPower, mudDipDB;
    double mudDetectorState[kAudioEnhanceMaxChannels][2];
    double mudState[kAudioEnhanceMaxChannels][2];
    double monoState[2], sideShelfState[2];
} sg;

static bool sameParams(const AudioEnhanceParams *a, const AudioEnhanceParams *b) {
    return a->on == b->on && a->strength == b->strength && a->rate == b->rate;
}

static void clearState(void) {
    sg.primed = false;
    sg.fastPower = sg.slowPower = sg.transientGainDB = 0;
    sg.expanderPower = sg.expanderReductionDB = 0;
    sg.harshFast = sg.harshSlow = sg.harshDB = 0;
    sg.mudPower = sg.mudDipDB = 0;
    memset(sg.bandFast, 0, sizeof sg.bandFast);
    memset(sg.bandSlow, 0, sizeof sg.bandSlow);
    memset(sg.bandDipDB, 0, sizeof sg.bandDipDB);
    memset(sg.bandDetectorState, 0, sizeof sg.bandDetectorState);
    memset(sg.bandState, 0, sizeof sg.bandState);
    memset(sg.harshDetectorState, 0, sizeof sg.harshDetectorState);
    memset(sg.harshState, 0, sizeof sg.harshState);
    memset(sg.harshTopState, 0, sizeof sg.harshTopState);
    memset(sg.mudDetectorState, 0, sizeof sg.mudDetectorState);
    memset(sg.mudState, 0, sizeof sg.mudState);
    memset(sg.monoState, 0, sizeof sg.monoState);
    memset(sg.sideShelfState, 0, sizeof sg.sideShelfState);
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
    sg.amountTo = params->on ? params->wet : 0;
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

// the parameters and amount at fade fraction `t`, into sg.now; returns the amount. the detector
// sections depend on the rate alone, which a fade never crosses, so they are taken as they are.
static double atFade(double t) {
    const AudioEnhanceParams *a = &sg.from, *b = &sg.to;
    sg.now = *b;
    sg.now.scale = mix(a->scale, b->scale, t);
    sg.now.maxBandDipDB = mix(a->maxBandDipDB, b->maxBandDipDB, t);
    sg.now.harshStaticDB = mix(a->harshStaticDB, b->harshStaticDB, t);
    sg.now.maxHarshDB = mix(a->maxHarshDB, b->maxHarshDB, t);
    sg.now.maxMudDipDB = mix(a->maxMudDipDB, b->maxMudDipDB, t);
    sg.now.attackDBPerOctave = mix(a->attackDBPerOctave, b->attackDBPerOctave, t);
    sg.now.maxAttackDB = mix(a->maxAttackDB, b->maxAttackDB, t);
    sg.now.sustainDBPerOctave = mix(a->sustainDBPerOctave, b->sustainDBPerOctave, t);
    sg.now.maxSustainDB = mix(a->maxSustainDB, b->maxSustainDB, t);
    sg.now.sideGain = mix(a->sideGain, b->sideGain, t);
    sg.now.sideShelfDB = mix(a->sideShelfDB, b->sideShelfDB, t);
    sg.now.expanderThresholdDB = mix(a->expanderThresholdDB, b->expanderThresholdDB, t);
    sg.now.expanderRatio = mix(a->expanderRatio, b->expanderRatio, t);
    sg.now.expanderMaxReductionDB = mix(a->expanderMaxReductionDB, b->expanderMaxReductionDB, t);
    sg.now.makeup = mix(a->makeup, b->makeup, t);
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

static double powerDB(double power) {
    return 10 * log10(fmax(power, kPowerFloor));
}

bool AudioEnhanceRun(float *const *lanes, uint32_t channels, uint32_t frames) {
    if (!AudioEnhanceActive() || !lanes || channels < 1 || channels > kAudioEnhanceMaxChannels || frames == 0) return false;
    for (uint32_t c = 0; c < channels; c++) {
        if (!lanes[c]) return false;
    }
    if (!sg.primed) {
        // the envelopes start at this buffer's level, so fast and slow agree and no gain fires on the
        // stream's first buffer, a song's start, or the sound after silence.
        uint32_t counted = frames < 1024 ? frames : 1024;
        double power = 0;
        for (uint32_t c = 0; c < channels; c++) {
            for (uint32_t n = 0; n < counted; n++) {
                double y = sanitized(lanes[c][n]) * kHeadroom;
                power += y * y;
            }
        }
        power /= channels * counted;
        sg.fastPower = sg.slowPower = sg.expanderPower = power;
        sg.harshFast = sg.harshSlow = power * 0.01;
        sg.mudPower = power * 0.1;
        for (int b = 0; b < kAudioEnhanceBands; b++) sg.bandFast[b] = sg.bandSlow[b] = power * 0.05;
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
        // the dynamic sections for this step, from the gains as they stand.
        AudioEnhanceBiquad bandDip[kAudioEnhanceBands];
        for (int b = 0; b < kAudioEnhanceBands; b++)
            bandDip[b] = peaking(p->rate, p->bandHz[b], 1.1, -sg.bandDipDB[b]);
        AudioEnhanceBiquad harshShelf = highShelf(p->rate, 5500, 0.7, sg.harshDB);
        AudioEnhanceBiquad harshTop = highShelf(p->rate, 10000, 0.7, 0.5 * (sg.harshDB - p->harshStaticDB));
        AudioEnhanceBiquad mudDip = peaking(p->rate, 300, 0.9, -sg.mudDipDB);
        AudioEnhanceBiquad sideShelf = highShelf(p->rate, 3000, 0.7, p->sideShelfDB);
        for (uint32_t n = 0; n < count; n++) {
            double dry[kAudioEnhanceMaxChannels], y[kAudioEnhanceMaxChannels];
            double power = 0;
            for (uint32_t c = 0; c < channels; c++) {
                dry[c] = sanitized(lanes[c][start + n]);
                y[c] = dry[c] * kHeadroom;
                power += y[c] * y[c];
            }
            power /= channels;
            double mono = channels == 2 ? (y[0] + y[1]) / 2 : y[0];
            // the broadband envelopes first: how far the fast stands over the slow, in octaves, is both
            // the separation gain and the gate that keeps the roughness dips off real attacks.
            sg.fastPower += p->fastAlpha * (power - sg.fastPower);
            sg.slowPower += p->slowAlpha * (power - sg.slowPower);
            if (sg.fastPower < kPowerFloor) sg.fastPower = 0;
            if (sg.slowPower < kPowerFloor) sg.slowPower = 0;
            double octaves = 0.5 * log2(fmax(sg.fastPower, kPowerFloor) / fmax(sg.slowPower, kPowerFloor));
            double onset = fmin(fmax(octaves, 0), 1);
            // roughness taming: a band bursting over its own 90 ms average is where musical noise and
            // chirps live; dip that band a little, less while the whole sound is attacking.
            for (int b = 0; b < kAudioEnhanceBands; b++) {
                double band = biquad(&p->bandDetector[b], sg.bandDetectorState[b], mono);
                sg.bandFast[b] += p->bandFastAlpha * (band * band - sg.bandFast[b]);
                sg.bandSlow[b] += p->bandSlowAlpha * (band * band - sg.bandSlow[b]);
                double burst = powerDB(sg.bandFast[b]) - powerDB(sg.bandSlow[b]);
                double wanted = fmin(fmax(0.30 * (burst - 1.4), 0), p->maxBandDipDB) * (1 - 0.7 * onset);
                sg.bandDipDB[b] += p->dipSmoothAlpha * (wanted - sg.bandDipDB[b]);
            }
            // de-harsh: the top bursting over itself, or standing proud of the whole, pulls the shelf
            // down; otherwise only the small static part applies, so it never just darkens.
            double harshPower = 0, mudPower = 0;
            for (uint32_t c = 0; c < channels; c++) {
                double harsh = biquad(&p->harshDetector, sg.harshDetectorState[c], y[c]);
                harshPower += harsh * harsh;
                double mud = biquad(&p->mudDetector, sg.mudDetectorState[c], y[c]);
                mudPower += mud * mud;
            }
            harshPower /= channels;
            mudPower /= channels;
            sg.harshFast += p->bandFastAlpha * (harshPower - sg.harshFast);
            sg.harshSlow += p->bandSlowAlpha * (harshPower - sg.harshSlow);
            sg.mudPower += p->bandSlowAlpha * (mudPower - sg.mudPower);
            double harshBurst = powerDB(sg.harshFast) - powerDB(sg.harshSlow);
            double harshRel = powerDB(sg.harshSlow) - powerDB(sg.slowPower);
            double harshWanted = p->harshStaticDB
                - fmin(fmax(0.9 * fmax(harshBurst - 0.8, 0) + 0.45 * fmax(harshRel + 10.5, 0), 0),
                       p->maxHarshDB) * p->scale;
            sg.harshDB += p->harshSmoothAlpha * (harshWanted - sg.harshDB);
            // mud: 180-500 Hz standing proud of the whole is the overlap that hides the layers.
            double mudRel = powerDB(sg.mudPower) - powerDB(sg.slowPower);
            double mudWanted = fmin(fmax(0.55 * fmax(mudRel + 12.5, 0), 0), p->maxMudDipDB);
            sg.mudDipDB += p->mudSmoothAlpha * (mudWanted - sg.mudDipDB);
            // the sound itself: mud dip, band dips, de-harsh shelves. all cuts, all linked stereo.
            for (uint32_t c = 0; c < channels; c++) {
                double v = biquad(&mudDip, sg.mudState[c], y[c]);
                for (int b = 0; b < kAudioEnhanceBands; b++)
                    v = biquad(&bandDip[b], sg.bandState[c][b], v);
                v = biquad(&harshShelf, sg.harshState[c], v);
                y[c] = biquad(&harshTop, sg.harshTopState[c], v);
            }
            // separation: attacks essentially untouched, sustains shortened so overlaps show their gaps.
            double wanted = octaves > 0 ? fmin(p->attackDBPerOctave * octaves, p->maxAttackDB)
                                        : fmax(p->sustainDBPerOctave * octaves, -p->maxSustainDB);
            sg.transientGainDB += p->transientSmoothAlpha * (wanted - sg.transientGainDB);
            double transient = linear(sg.transientGainDB);
            for (uint32_t c = 0; c < channels; c++) y[c] *= transient;
            // image: low frequencies mono, the side's presence kept. no broadband widening -- that
            // thins the centre and invents a stage that was not in the recording.
            if (channels == 2) {
                double mid = (y[0] + y[1]) / 2, side = (y[0] - y[1]) / 2;
                double sideHigh = biquad(&p->monoHighPass, sg.monoState, side);
                sideHigh = biquad(&sideShelf, sg.sideShelfState, sideHigh) * p->sideGain;
                y[0] = mid + sideHigh;
                y[1] = mid - sideHigh;
            }
            // a very light downward expander on the whole level, slow both ways so it doesn't pump:
            // the gaps between sounds get a little quieter, which is where the layering reads.
            double level = 0;
            for (uint32_t c = 0; c < channels; c++) level += y[c] * y[c];
            sg.expanderPower += p->expanderEnvAlpha * (level / channels - sg.expanderPower);
            if (sg.expanderPower < kPowerFloor) sg.expanderPower = 0;
            double envDB = powerDB(sg.expanderPower);
            double reduction = fmax(-p->expanderMaxReductionDB,
                                    fmin(0, (p->expanderRatio - 1) * (envDB - p->expanderThresholdDB)));
            sg.expanderReductionDB += p->expanderGainAlpha * (reduction - sg.expanderReductionDB);
            double gain = linear(sg.expanderReductionDB) * p->makeup;
            double amount = amountStart + (amountEnd - amountStart) * (n + 1) / count;
            for (uint32_t c = 0; c < channels; c++) {
                lanes[c][start + n] = (float)(dry[c] + amount * (y[c] * gain - dry[c]));
            }
        }
        sg.amount = amountEnd;
    }
    // a fault let in would stay in the envelopes and filters for good; the buffer goes out silent instead.
    bool sound = isfinite(sg.fastPower) && isfinite(sg.slowPower) && isfinite(sg.transientGainDB)
                 && isfinite(sg.expanderPower) && isfinite(sg.expanderReductionDB)
                 && isfinite(sg.harshDB) && isfinite(sg.mudDipDB);
    for (int b = 0; sound && b < kAudioEnhanceBands; b++)
        sound = isfinite(sg.bandDipDB[b]) && isfinite(sg.bandFast[b]) && isfinite(sg.bandSlow[b]);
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
