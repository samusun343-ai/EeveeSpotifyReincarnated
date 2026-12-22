// AudioEnhance.h says what this is; README.md the chain and why. state is kept across buffers, and
// every coefficient is designed for the output's rate on the main thread. the dynamic filters get
// fresh coefficients once per step from the smoothed gains, so nothing zippers.
#include "AudioEnhance.h"
#include <math.h>
#include <stdatomic.h>
#include <string.h>

// -3 dB of headroom into the chain. the makeup at the end pays most of it back but deliberately not
// all of it, and less of the cuts' average the stronger the strength: a master already at the ceiling,
// pushed a little further by low-bitrate coding's overshoot, keeps some of the room instead of being
// handed straight back to the limiter. the level cost is a few tenths of a decibel at strong and
// extra strong; the limiter after the chain (3 ms look-ahead, -0.3 dBFS sample ceiling) still catches
// what is left. there is no oversampled true-peak stage here, so this is headroom management, not a
// -1 dBTP guarantee.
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
// the declipper's detector: a flat top is this near full scale, this flat, for this many frames in a
// row. measured on loud masters the flat segments sit at 0.99 and over; ordinary peaks, and the
// overshoot low-bitrate coding adds (which is pointed, not flat), do not trip it. when it does trip,
// wet peaks over the knee are rounded toward the asymptote -- a causal, look-ahead-free stand-in for
// interpolation declipping, which cannot rebuild a peak it has not seen yet. it only ever softens a
// peak that was already flat, so it is insurance, not the main treatment.
static const double kClipLevel = 0.99, kClipFlat = 0.002;
enum { kClipRun = 3 };
static const double kClipKnee = 0.88, kClipWidth = 0.08;    // rounded toward 0.96 at most
static const double kCeilingKnee = 0.84, kCeilingWidth = 0.12;  // the wet soft ceiling, toward 0.96

#pragma mark - design

typedef struct {
    double scale;
    double maxBandDipDB, maxPresenceDipDB;
    double bandDetailDBPerOctave, maxBandAttackDB, maxBandSustainDB;
    double harshStaticDB, maxHarshDB, maxHoleFillDB;
    double maxMudDipDB;
    double attackDBPerOctave, maxAttackDB, sustainDBPerOctave, maxSustainDB;
    double delimit, maxLowContourDB;
    double sideGainDB, sideShelfDB, maxSideBoostDB, sideTailDB, sideTailShelfDB;
    double declip, ceiling;
    double expanderThresholdDB, expanderRatio, expanderMaxReductionDB;
    double makeupDB;            // most of the headroom back; see kHeadroom
    double wet;                 // residual blend: the chain's share against the dry sound
    double egrGain;             // synthesized grain layer, target RMS against the dry sound
} Preset;

// weak, medium, strong, extra strong. the first three strengths were measured against codec-degraded
// material and then gentled until, at 160-320 kbps, they barely moved the sound -- and in listening
// the difference could not be told. these presets are tuned the other way, for the free tier's
// 96-160 kbps, where the measured damage is larger and stronger treatment measured better (at 96k
// the spectral distance kept improving up to the strongest grid point tried): the caps roughly double
// from the gentled set, the presence bands and the side get their own stages, and extra strong is
// set past the point of taste on purpose, so the side effects have a findable edge while comparing
// on the device. the residual blend still bounds every strength, and the makeup no longer overpays
// for the cuts. the expander threshold is after the headroom.
static const Preset kPresets[4] = {
    {0.70, 1.0, 0.3, 0.25, 0.18, 0.22, -0.15, 1.2, 0.15, 0.8, 0.12, 0.16, 0.40, 0.6, 0.00, 0.10,
     0.0, 0.30, 0.3, 0.4, 0.3, 0.40, 0.35, -33.0, 1.03, 0.35, 3.20, 0.55, 0.09},
    {1.00, 1.7, 0.6, 0.45, 0.32, 0.40, -0.25, 2.2, 0.35, 1.4, 0.22, 0.27, 0.65, 0.9, 0.20, 0.20,
     0.2, 0.60, 0.7, 0.8, 0.6, 0.60, 0.50, -32.0, 1.05, 0.55, 3.38, 0.75, 0.14},
    {1.35, 2.6, 1.0, 0.70, 0.50, 0.65, -0.45, 3.6, 0.65, 2.2, 0.35, 0.45, 0.90, 1.3, 0.45, 0.35,
     0.5, 1.10, 1.3, 1.4, 1.0, 0.85, 0.70, -31.0, 1.07, 0.75, 3.60, 0.92, 0.17},
    {1.80, 4.0, 1.5, 1.05, 0.85, 0.95, -0.70, 5.5, 1.05, 3.2, 0.55, 0.70, 1.30, 1.9, 0.75, 0.50,
     1.0, 1.80, 2.1, 2.2, 1.8, 1.00, 0.90, -30.0, 1.09, 1.0, 3.82, 1.00, 0.28},
};

// the roughness bands: where codec musical noise and chirps sit, an octave apart from the presence up.
// bands 1 and 2 (2.4 and 4.8 kHz) are the presence pair the dense-passage suppression works on.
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

// a peaking or shelf section at `gainDB`; called on the render thread once per step and band,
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

static AudioEnhanceBiquad lowShelf(double rate, double frequency, double q, double gainDB) {
    double A = pow(10, gainDB / 40);
    double w = 2 * M_PI * fmin(frequency, 0.45 * rate) / rate;
    double c = cos(w), a = sin(w) / (2 * q);
    double sq = 2 * sqrt(A) * a;
    double a0 = (A + 1) + (A - 1) * c + sq;
    return (AudioEnhanceBiquad){
        A * ((A + 1) - (A - 1) * c + sq) / a0, 2 * A * ((A - 1) - (A + 1) * c) / a0,
        A * ((A + 1) - (A - 1) * c - sq) / a0, -2 * ((A - 1) + (A + 1) * c) / a0,
        ((A + 1) + (A - 1) * c - sq) / a0};
}

void AudioEnhanceDesignFor(double rate, int strength, bool on, AudioEnhanceParams *params) {
    if (strength < AudioEnhanceWeak || strength > AudioEnhanceExtraStrong) strength = AudioEnhanceMedium;
    const Preset *preset = &kPresets[strength - 1];
    *params = (AudioEnhanceParams){
        .on = on,
        .strength = strength,
        .rate = rate,
        .scale = preset->scale,
        .maxBandDipDB = preset->maxBandDipDB,
        .maxPresenceDipDB = preset->maxPresenceDipDB,
        .bandDetailDBPerOctave = preset->bandDetailDBPerOctave,
        .maxBandAttackDB = preset->maxBandAttackDB,
        .maxBandSustainDB = preset->maxBandSustainDB,
        .harshDetector = highPass(rate, 4500, 0.7071067811865476),
        .harshStaticDB = preset->harshStaticDB,
        .maxHarshDB = preset->maxHarshDB,
        .maxHoleFillDB = preset->maxHoleFillDB,
        .mudDetector = bandPass(rate, 300, 0.9),
        .maxMudDipDB = preset->maxMudDipDB,
        .attackDBPerOctave = preset->attackDBPerOctave,
        .maxAttackDB = preset->maxAttackDB,
        .sustainDBPerOctave = preset->sustainDBPerOctave,
        .maxSustainDB = preset->maxSustainDB,
        .delimit = preset->delimit,
        .maxLowContourDB = preset->maxLowContourDB,
        .monoHighPass = highPass(rate, 120, 0.7071067811865476),
        .sideGain = pow(10, preset->sideGainDB / 20),
        .sideShelfDB = preset->sideShelfDB,
        .maxSideBoostDB = preset->maxSideBoostDB,
        .sideTailDB = preset->sideTailDB,
        .sideTailShelfDB = preset->sideTailShelfDB,
        .declip = preset->declip,
        .ceiling = preset->ceiling,
        .expanderThresholdDB = preset->expanderThresholdDB,
        .expanderRatio = preset->expanderRatio,
        .expanderMaxReductionDB = preset->expanderMaxReductionDB,
        .makeup = pow(10, preset->makeupDB / 20),
        .wet = preset->wet,
        .egrGain = preset->egrGain,
        .egrEnvAlpha = alpha(rate, 150),
        .egrGainAlpha = alpha(rate, 120),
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
        .clipDecayAlpha = alpha(rate, 50),
        .sideEnvAlpha = alpha(rate, 120),
        .sideGainAlpha = alpha(rate, 80),
    };
    for (int b = 0; b < kAudioEnhanceBands; b++) {
        params->bandHz[b] = kBandHz[b];
        params->bandDetector[b] = bandPass(rate, kBandHz[b], 1.1);
    }
    // event bands, log-spaced 250 Hz to 16 kHz like the offline prototype's sixteen, halved for the
    // render thread; centres are geometric means of the edges.
    for (int b = 0; b < kAudioEnhanceEventBands; b++) {
        double lo = 250 * pow(64.0, (double)b / kAudioEnhanceEventBands);
        double hi = 250 * pow(64.0, (double)(b + 1) / kAudioEnhanceEventBands);
        params->eventDetector[b] = bandPass(rate, sqrt(lo * hi), 1.1);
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
    double lowContourDB;                    // smoothed
    double expanderPower, expanderReductionDB;
    double bandFast[kAudioEnhanceBands], bandSlow[kAudioEnhanceBands], bandGainDB[kAudioEnhanceBands];
    double bandDetectorState[kAudioEnhanceBands][2];
    double bandState[kAudioEnhanceMaxChannels][kAudioEnhanceBands][2];
    double harshFast, harshSlow, harshDB;   // the de-harsh envelopes and its smoothed shelf gain
    double harshDetectorState[kAudioEnhanceMaxChannels][2];
    double harshState[kAudioEnhanceMaxChannels][2], harshTopState[kAudioEnhanceMaxChannels][2];
    double mudPower, mudDipDB;
    double mudDetectorState[kAudioEnhanceMaxChannels][2];
    double mudState[kAudioEnhanceMaxChannels][2];
    double lowState[kAudioEnhanceMaxChannels][2];
    double monoState[2], sideShelfState[2];
    double midPower, sidePower;             // the image stage's envelopes
    double sideBoostDB, sideTailDB;         // smoothed
    double sideShelfNowDB;                  // smoothed, static shelf plus the quiet-tail shelf
    double clipEnv;                         // 1 while flat-topped peaks are being seen, decaying after
    double prevDry[kAudioEnhanceMaxChannels];
    int flatRun[kAudioEnhanceMaxChannels];
    // EGR state. fixed-size, no allocation on the render thread: a grain pool, the room's ring
    // (61 ms at any rate up to 192 kHz), and the diffuse combs.
    uint32_t rng[2];
    double texState[kAudioEnhanceMaxChannels][kAudioEnhanceBands][2];
    double eventState[kAudioEnhanceMaxChannels][kAudioEnhanceEventBands][2];
    double eventFast[kAudioEnhanceEventBands], eventSlow[kAudioEnhanceEventBands];
    double eventBalance[kAudioEnhanceEventBands];   // smoothed (R-L)/(R+L) power balance per band
    uint32_t eventCooldown[kAudioEnhanceEventBands];
    struct {
        bool on;
        int band;
        double env, decay, gainL, gainR;
        uint32_t age, delayL, delayR, length;
        double state[2];
    } grains[48];
    float roomRing[2][16384];
    uint32_t roomAt;
    double tapState[6][2];
    float combRing[2][4][4096];
    uint32_t combAt[2][4];
    double combLP[2];
    double texAmp[kAudioEnhanceBands];      // smoothed texture amplitude per band
    uint32_t grainGate;                     // frames until another event grain may start
    double synthLP[2];                      // softening low-pass on the synthesized layer
    double egrSynthPower, egrGainNow;       // AGC: synthesized RMS tracked against the dry sound
} sg;

static bool sameParams(const AudioEnhanceParams *a, const AudioEnhanceParams *b) {
    return a->on == b->on && a->strength == b->strength && a->rate == b->rate;
}

static void clearState(void) {
    sg.primed = false;
    sg.fastPower = sg.slowPower = sg.transientGainDB = sg.lowContourDB = 0;
    sg.expanderPower = sg.expanderReductionDB = 0;
    sg.harshFast = sg.harshSlow = sg.harshDB = 0;
    sg.mudPower = sg.mudDipDB = 0;
    sg.midPower = sg.sidePower = sg.sideBoostDB = sg.sideTailDB = sg.sideShelfNowDB = 0;
    sg.clipEnv = 0;
    memset(sg.prevDry, 0, sizeof sg.prevDry);
    memset(sg.flatRun, 0, sizeof sg.flatRun);
    memset(sg.bandFast, 0, sizeof sg.bandFast);
    memset(sg.bandSlow, 0, sizeof sg.bandSlow);
    memset(sg.bandGainDB, 0, sizeof sg.bandGainDB);
    memset(sg.bandDetectorState, 0, sizeof sg.bandDetectorState);
    memset(sg.bandState, 0, sizeof sg.bandState);
    memset(sg.harshDetectorState, 0, sizeof sg.harshDetectorState);
    memset(sg.harshState, 0, sizeof sg.harshState);
    memset(sg.harshTopState, 0, sizeof sg.harshTopState);
    memset(sg.mudDetectorState, 0, sizeof sg.mudDetectorState);
    memset(sg.mudState, 0, sizeof sg.mudState);
    memset(sg.lowState, 0, sizeof sg.lowState);
    memset(sg.monoState, 0, sizeof sg.monoState);
    memset(sg.sideShelfState, 0, sizeof sg.sideShelfState);
    sg.rng[0] = 0x9e3779b9u; sg.rng[1] = 0x85ebca6bu;
    memset(sg.texState, 0, sizeof sg.texState);
    memset(sg.eventState, 0, sizeof sg.eventState);
    memset(sg.eventFast, 0, sizeof sg.eventFast);
    memset(sg.eventSlow, 0, sizeof sg.eventSlow);
    memset(sg.eventBalance, 0, sizeof sg.eventBalance);
    memset(sg.eventCooldown, 0, sizeof sg.eventCooldown);
    memset(sg.grains, 0, sizeof sg.grains);
    memset(sg.roomRing, 0, sizeof sg.roomRing);
    sg.roomAt = 0;
    memset(sg.tapState, 0, sizeof sg.tapState);
    memset(sg.combRing, 0, sizeof sg.combRing);
    memset(sg.combAt, 0, sizeof sg.combAt);
    memset(sg.combLP, 0, sizeof sg.combLP);
    memset(sg.texAmp, 0, sizeof sg.texAmp);
    sg.grainGate = 0;
    memset(sg.synthLP, 0, sizeof sg.synthLP);
    sg.egrSynthPower = 0;
    sg.egrGainNow = 0;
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
    sg.now.maxPresenceDipDB = mix(a->maxPresenceDipDB, b->maxPresenceDipDB, t);
    sg.now.bandDetailDBPerOctave = mix(a->bandDetailDBPerOctave, b->bandDetailDBPerOctave, t);
    sg.now.maxBandAttackDB = mix(a->maxBandAttackDB, b->maxBandAttackDB, t);
    sg.now.maxBandSustainDB = mix(a->maxBandSustainDB, b->maxBandSustainDB, t);
    sg.now.harshStaticDB = mix(a->harshStaticDB, b->harshStaticDB, t);
    sg.now.maxHarshDB = mix(a->maxHarshDB, b->maxHarshDB, t);
    sg.now.maxHoleFillDB = mix(a->maxHoleFillDB, b->maxHoleFillDB, t);
    sg.now.maxMudDipDB = mix(a->maxMudDipDB, b->maxMudDipDB, t);
    sg.now.attackDBPerOctave = mix(a->attackDBPerOctave, b->attackDBPerOctave, t);
    sg.now.maxAttackDB = mix(a->maxAttackDB, b->maxAttackDB, t);
    sg.now.sustainDBPerOctave = mix(a->sustainDBPerOctave, b->sustainDBPerOctave, t);
    sg.now.maxSustainDB = mix(a->maxSustainDB, b->maxSustainDB, t);
    sg.now.delimit = mix(a->delimit, b->delimit, t);
    sg.now.maxLowContourDB = mix(a->maxLowContourDB, b->maxLowContourDB, t);
    sg.now.sideGain = mix(a->sideGain, b->sideGain, t);
    sg.now.sideShelfDB = mix(a->sideShelfDB, b->sideShelfDB, t);
    sg.now.maxSideBoostDB = mix(a->maxSideBoostDB, b->maxSideBoostDB, t);
    sg.now.sideTailDB = mix(a->sideTailDB, b->sideTailDB, t);
    sg.now.sideTailShelfDB = mix(a->sideTailShelfDB, b->sideTailShelfDB, t);
    sg.now.declip = mix(a->declip, b->declip, t);
    sg.now.ceiling = mix(a->ceiling, b->ceiling, t);
    sg.now.expanderThresholdDB = mix(a->expanderThresholdDB, b->expanderThresholdDB, t);
    sg.now.expanderRatio = mix(a->expanderRatio, b->expanderRatio, t);
    sg.now.expanderMaxReductionDB = mix(a->expanderMaxReductionDB, b->expanderMaxReductionDB, t);
    sg.now.makeup = mix(a->makeup, b->makeup, t);
    sg.now.egrGain = mix(a->egrGain, b->egrGain, t);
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

static double clamp01(double x) {
    return fmin(fmax(x, 0), 1);
}

// xorshift noise in [-1, 1), one stream per ear so the texture is decorrelated between ears.
static double egrNoise(int ear) {
    uint32_t x = sg.rng[ear];
    x ^= x << 13; x ^= x >> 17; x ^= x << 5;
    sg.rng[ear] = x;
    return (double)(x >> 8) / 8388608.0 - 1.0;
}

// one frame of the synthesized grain layer, from the dry sound as score. `dry` is the sound as it
// arrived (before headroom), `slowDB` the chain's slow level after headroom. the layer is AGC'd to
// the preset's target RMS against the dry sound, gated near silence so it never hisses on its own,
// and returned per channel; the caller adds it to the wet path, so the residual blend and the fade
// govern it like everything else. mono gets the texture and grains without pan or room swap.
static void egrFrame(const AudioEnhanceParams *p, const double dry[2], uint32_t channels,
                     double slowDB, double out[2]) {
    out[0] = out[1] = 0;
    if (p->egrGain <= 0) return;
    double mono = channels == 2 ? (dry[0] + dry[1]) / 2 : dry[0];
    // texture grains: per-ear noise through the roughness bands, shaped by each band's
    // contrast-expanded envelope plus its decay-valley tail. band envelopes are the chain's own
    // (after headroom, on the mono sum); the AGC below sets the absolute level.
    static const double kTexWeight[kAudioEnhanceBands] = {0.30, 0.65, 0.90, 0.65, 0.35};
    double synth[2] = {0, 0};
    for (int b = 0; b < kAudioEnhanceBands; b++) {
        double slowAmp = sqrt(fmax(sg.bandSlow[b], 0));
        double fastAmp = sqrt(fmax(sg.bandFast[b], 0));
        double ratio = slowAmp > 1e-9 ? fmin(fastAmp / slowAmp, 2.5) : 0;
        double contrast = slowAmp * pow(ratio, 1.25);
        double tail = fmax(slowAmp - fastAmp, 0) * 0.9;
        double wanted = sqrt(contrast * contrast + tail * tail) * kTexWeight[b];
        // the amplitude itself is smoothed (8 ms up, 40 ms down): multiplied straight onto noise,
        // the raw contrast envelope amplitude-modulates the texture into crackle.
        double a = wanted > sg.texAmp[b] ? 1.0 / (p->rate * 0.008) : 1.0 / (p->rate * 0.040);
        sg.texAmp[b] += a * (wanted - sg.texAmp[b]);
        for (uint32_t c = 0; c < channels; c++) {
            double v = biquad(&p->bandDetector[b], sg.texState[c][b], egrNoise((int)c));
            synth[c] += v * sg.texAmp[b] * 0.9;
        }
    }
    if (channels == 1) synth[1] = synth[0];
    // event grains: a band whose fast envelope jumps over its slow one is an event; re-render it as
    // a short band-pass noise grain. cooldown per band plus a global gate keep dense passages from
    // machine-gunning.
    if (sg.grainGate > 0) sg.grainGate--;
    for (int b = 0; b < kAudioEnhanceEventBands; b++) {
        double powerL = 0, powerR = 0;
        double vL = biquad(&p->eventDetector[b], sg.eventState[0][b], dry[0]);
        powerL = vL * vL;
        if (channels == 2) {
            double vR = biquad(&p->eventDetector[b], sg.eventState[1][b], dry[1]);
            powerR = vR * vR;
        } else {
            powerR = powerL;
        }
        double power = (powerL + powerR) / 2;
        double prevFast = sg.eventFast[b];
        sg.eventFast[b] += p->bandFastAlpha * (power - sg.eventFast[b]);
        sg.eventSlow[b] += p->bandSlowAlpha * (power - sg.eventSlow[b]);
        double balance = (powerR - powerL) / (powerR + powerL + 1e-18);
        sg.eventBalance[b] += 0.0015 * (balance - sg.eventBalance[b]);
        if (sg.eventCooldown[b] > 0) sg.eventCooldown[b]--;
        // a real event, not the band breathing: fast well over slow, the band loud enough against
        // the whole sound to matter, and a global gate so grains cannot machine-gun across bands
        // (at 2.2x and 30 ms per band the first version fired hundreds of grains a second and the
        // layer read as crackle -- heard on the device as a rattling, percussive patter).
        bool onset = sg.eventFast[b] > sg.eventSlow[b] * 4.5 && sg.eventFast[b] > prevFast
                     && sg.eventFast[b] > sg.slowPower * 0.002
                     && sg.eventCooldown[b] == 0 && sg.grainGate == 0 && slowDB > -38;
        if (!onset) continue;
        sg.eventCooldown[b] = (uint32_t)(p->rate * 0.09);
        sg.grainGate = (uint32_t)(p->rate * 0.010);
        int sounding = 0;
        for (int g = 0; g < 48; g++) sounding += sg.grains[g].on ? 1 : 0;
        if (sounding >= 16) continue;
        for (int g = 0; g < 48; g++) {
            if (sg.grains[g].on) continue;
            double lo = 250 * pow(64.0, (double)b / kAudioEnhanceEventBands);
            double centre = lo * pow(64.0, 0.5 / kAudioEnhanceEventBands);
            double seconds = centre < 1000 ? 0.090 : centre < 4000 ? 0.060 : 0.042;
            double pan = channels == 2 ? fmax(-0.95, fmin(0.95, sg.eventBalance[b] * 1.3
                                       + (egrNoise(0)) * 0.15)) : 0;
            double strength = fmin(sg.eventFast[b] / fmax(sg.eventSlow[b], 1e-18) / 6.0, 1.2);
            double amp = 0.075 * sqrt(strength);
            sg.grains[g].on = true;
            sg.grains[g].band = b;
            sg.grains[g].env = 1;
            sg.grains[g].length = (uint32_t)(p->rate * seconds);
            sg.grains[g].decay = exp(-1.0 / (p->rate * seconds * 0.45));
            sg.grains[g].gainL = amp * sqrt((1 - pan) / 2) * sqrt(2);
            sg.grains[g].gainR = amp * sqrt((1 + pan) / 2) * sqrt(2);
            uint32_t delay = (uint32_t)(fabs(pan) * 0.00035 * p->rate);
            sg.grains[g].delayL = pan > 0 ? delay : 0;
            sg.grains[g].delayR = pan > 0 ? 0 : delay;
            sg.grains[g].age = 0;
            sg.grains[g].state[0] = sg.grains[g].state[1] = 0;
            break;
        }
    }
    for (int g = 0; g < 48; g++) {
        if (!sg.grains[g].on) continue;
        // a smooth window at both ends (30% raised attack, last 35% released to zero): the first
        // version's 4 ms linear attack and hard truncation at 4% of peak made every grain a click.
        // the delayed ear gets its own window from its own start, not a jump into mid-grain.
        double length = sg.grains[g].length;
        double v = biquad(&p->eventDetector[sg.grains[g].band], sg.grains[g].state,
                          egrNoise(g & 1)) * sg.grains[g].env * 1.7;
        sg.grains[g].env *= sg.grains[g].decay;
        for (int c = 0; c < 2; c++) {
            if (c == 1 && channels != 2) break;
            uint32_t delay = c == 0 ? sg.grains[g].delayL : sg.grains[g].delayR;
            if (sg.grains[g].age < delay) continue;
            double t = (double)(sg.grains[g].age - delay) / length;
            double window = 1;
            if (t < 0.30) { double u = t / 0.30; window = u * u * (3 - 2 * u); }
            else if (t > 0.65) { double u = (t - 0.65) / 0.35; window = 1 - u * u * (3 - 2 * u); }
            synth[c] += v * window * (c == 0 ? sg.grains[g].gainL : sg.grains[g].gainR);
        }
        if (++sg.grains[g].age >= sg.grains[g].length) sg.grains[g].on = false;
    }
    if (channels == 1) synth[1] = synth[0];
    // virtual room on the synthesized layer only: asymmetric early reflections, alternating pan,
    // progressively darker; then decorrelated diffuse combs, different lengths per ear.
    double room[2] = {synth[0], synth[1]};
    static const double kTapMs[6] = {7, 13, 19, 29, 43, 61};
    static const double kTapGain[6] = {0.20, 0.16, 0.13, 0.10, 0.07, 0.05};
    sg.roomRing[0][sg.roomAt] = (float)synth[0];
    sg.roomRing[1][sg.roomAt] = (float)synth[1];
    for (int t = 0; t < 6; t++) {
        uint32_t back = (uint32_t)(kTapMs[t] / 1000 * p->rate);
        if (back >= 16384) back = 16383;
        uint32_t at = (sg.roomAt + 16384 - back) & 16383;
        double alphaLP = 0.30 - t * 0.035;
        for (int c = 0; c < 2; c++) {
            int src = (channels == 2 && t % 2 == 0) ? 1 - c : c;
            sg.tapState[t][c] += alphaLP * (sg.roomRing[src][at] - sg.tapState[t][c]);
            room[c] += sg.tapState[t][c] * kTapGain[t];
        }
    }
    sg.roomAt = (sg.roomAt + 1) & 16383;
    static const int kComb[2][4] = {{1557, 1617, 1491, 1422}, {1277, 1356, 1188, 1116}};
    for (int c = 0; c < 2; c++) {
        double acc = 0;
        for (int k = 0; k < 4; k++) {
            uint32_t length = (uint32_t)(kComb[c][k] * p->rate / 44100);
            if (length < 1) length = 1;
            if (length > 4096) length = 4096;
            uint32_t at = sg.combAt[c][k] % length;
            double delayed = sg.combRing[c][k][at];
            sg.combRing[c][k][at] = (float)(synth[c] + delayed * 0.52);
            sg.combAt[c][k] = at + 1;
            acc += delayed;
        }
        acc /= 4;
        sg.combLP[c] += 0.22 * (acc - sg.combLP[c]);
        room[c] += sg.combLP[c] * 0.32;
    }
    // a gentle low-pass over the whole synthesized layer: band-pass noise grains have very large
    // sample-to-sample steps at the top bands, which is what reads as crackle; the air stays, the
    // steps go.
    double lpAlpha = 1 - exp(-2 * M_PI * 8500 / p->rate);
    for (int c = 0; c < 2; c++) {
        sg.synthLP[c] += lpAlpha * (room[c] - sg.synthLP[c]);
        room[c] = sg.synthLP[c];
    }
    // AGC to the target RMS against the dry sound, gated near silence.
    double synthPower = (room[0] * room[0] + room[1] * room[1]) / 2;
    sg.egrSynthPower += p->egrEnvAlpha * (synthPower - sg.egrSynthPower);
    if (sg.egrSynthPower < kPowerFloor) sg.egrSynthPower = 0;
    double dryRMS = sqrt(fmax(sg.slowPower, 0)) / kHeadroom;
    double synthRMS = sqrt(fmax(sg.egrSynthPower, 0));
    double gate = clamp01((slowDB + 50) / 15);
    double wanted = synthRMS > 1e-9 ? fmin(p->egrGain * dryRMS / synthRMS, 2.5) * gate : 0;
    // gain comes down fast (25 ms) so a burst of grains cannot overshoot while the AGC is still
    // thinking in 120 ms; it recovers at the slow rate so the layer does not pump.
    double gainAlpha = wanted < sg.egrGainNow ? 1.0 / (p->rate * 0.025) : p->egrGainAlpha;
    sg.egrGainNow += gainAlpha * (wanted - sg.egrGainNow);
    // grains crest far above their RMS; soft-shape the layer at about twice its target RMS so a
    // coincident stack of grains cannot spike past the body it decorates.
    double cap = 2.2 * p->egrGain * dryRMS + 0.015;
    out[0] = cap * tanh(room[0] * sg.egrGainNow / cap);
    out[1] = cap * tanh(room[1] * sg.egrGainNow / cap);
    (void)mono;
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
        sg.midPower = power;
        sg.sidePower = power * 0.1;
        for (int b = 0; b < kAudioEnhanceBands; b++) sg.bandFast[b] = sg.bandSlow[b] = power * 0.05;
        for (int b = 0; b < kAudioEnhanceEventBands; b++)
            sg.eventFast[b] = sg.eventSlow[b] = power * 0.04;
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
            bandDip[b] = peaking(p->rate, p->bandHz[b], 1.1, sg.bandGainDB[b]);
        AudioEnhanceBiquad harshShelf = highShelf(p->rate, 5500, 0.7, sg.harshDB);
        AudioEnhanceBiquad harshTop = highShelf(p->rate, 10000, 0.7, 0.5 * (sg.harshDB - p->harshStaticDB));
        AudioEnhanceBiquad mudDip = peaking(p->rate, 300, 0.9, -sg.mudDipDB);
        AudioEnhanceBiquad lowContour = lowShelf(p->rate, 120, 0.7, sg.lowContourDB);
        AudioEnhanceBiquad sideShelf = highShelf(p->rate, 3000, 0.7, sg.sideShelfNowDB);
        for (uint32_t n = 0; n < count; n++) {
            double dry[kAudioEnhanceMaxChannels], y[kAudioEnhanceMaxChannels];
            double power = 0;
            for (uint32_t c = 0; c < channels; c++) {
                dry[c] = sanitized(lanes[c][start + n]);
                y[c] = dry[c] * kHeadroom;
                power += y[c] * y[c];
                // the declipper's detector, on the sound as it arrived (after the equalizer).
                if (fabs(dry[c]) >= kClipLevel && dry[c] * sg.prevDry[c] > 0
                    && fabs(dry[c] - sg.prevDry[c]) < kClipFlat) {
                    if (++sg.flatRun[c] >= kClipRun) sg.clipEnv = 1;
                } else {
                    sg.flatRun[c] = 0;
                }
                sg.prevDry[c] = dry[c];
            }
            sg.clipEnv += p->clipDecayAlpha * (0 - sg.clipEnv);
            if (sg.clipEnv < 1e-4) sg.clipEnv = 0;
            power /= channels;
            double mono = channels == 2 ? (y[0] + y[1]) / 2 : y[0];
            // the broadband envelopes first: how far the fast stands over the slow, in octaves, is both
            // the separation gain and the gate that keeps the roughness dips off real attacks.
            sg.fastPower += p->fastAlpha * (power - sg.fastPower);
            sg.slowPower += p->slowAlpha * (power - sg.slowPower);
            if (sg.fastPower < kPowerFloor) sg.fastPower = 0;
            if (sg.slowPower < kPowerFloor) sg.slowPower = 0;
            double slowDB = powerDB(sg.slowPower);
            double octaves = 0.5 * log2(fmax(sg.fastPower, kPowerFloor) / fmax(sg.slowPower, kPowerFloor));
            double onset = clamp01(octaves);
            // dense and loud, after the headroom: a drop's RMS sits near -9 dB here, a verse far below.
            // the crest recovery and the low contour answer to this; quiet passages are left alone.
            double dense = clamp01((slowDB + 16) / 8);
            // per-band detail against roughness: a band's fast/slow balance is its grain. attacking
            // against its own average, a band is lifted a little; sustaining, it is shortened a
            // little -- but only in dense passages, so quiet reverb tails are not chopped band by
            // band. bursting far over its average is where musical noise and chirps live, and that
            // is dipped instead, less while the whole sound is attacking. the presence pair dips
            // sooner and deeper, and further while it stands proud of the whole in a dense passage
            // -- the 2-6 kHz roughness that reads as a bad radio -- gated by density so a sparse
            // vocal or a sustained synth keeps its presence. presence detail is gentler and the
            // top bands' stronger, where the fine structure lives.
            for (int b = 0; b < kAudioEnhanceBands; b++) {
                bool presence = b == 1 || b == 2;
                double band = biquad(&p->bandDetector[b], sg.bandDetectorState[b], mono);
                sg.bandFast[b] += p->bandFastAlpha * (band * band - sg.bandFast[b]);
                sg.bandSlow[b] += p->bandSlowAlpha * (band * band - sg.bandSlow[b]);
                double burst = powerDB(sg.bandFast[b]) - powerDB(sg.bandSlow[b]);
                double bandOctaves = 0.5 * log2(fmax(sg.bandFast[b], kPowerFloor)
                                                / fmax(sg.bandSlow[b], kPowerFloor));
                double detailWeight = presence ? 0.6 : b >= 3 ? 1.15 : 0.85;
                double detail = bandOctaves > 0
                    ? fmin(p->bandDetailDBPerOctave * bandOctaves, p->maxBandAttackDB)
                    : fmax(p->bandDetailDBPerOctave * bandOctaves * (0.3 + 0.7 * dense),
                           -p->maxBandSustainDB);
                double slope = 0.30 * p->scale * (presence ? 1.25 : 1);
                double cap = p->maxBandDipDB * (presence ? 1.4 : 1);
                double dip = fmin(fmax(slope * (burst - (presence ? 0.9 : 1.4)), 0), cap)
                             * (1 - 0.7 * onset);
                if (presence) {
                    double proud = powerDB(sg.bandSlow[b]) - slowDB;
                    dip += fmin(fmax(0.30 * (proud + 16), 0), p->maxPresenceDipDB)
                           * (1 - 0.5 * onset) * dense;
                }
                double wanted = detailWeight * detail - dip;
                sg.bandGainDB[b] += p->dipSmoothAlpha * (wanted - sg.bandGainDB[b]);
            }
            // de-harsh: the top bursting over itself, or standing proud of the whole, pulls the shelf
            // down. the other way, a top that is missing against the whole -- a hole the codec left --
            // is filled by the same shelf lifted a little, gated to sound that is neither bursting
            // nor near silence, so it fills holes instead of lifting hiss. otherwise only the small
            // static part applies, so it never simply darkens or brightens.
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
            double harshRel = powerDB(sg.harshSlow) - slowDB;
            double holeFill = p->maxHoleFillDB * clamp01((-19 - harshRel) / 8)
                              * clamp01((slowDB + 38) / 10) * clamp01((2.0 - harshBurst) / 2);
            double harshWanted = p->harshStaticDB + holeFill
                - fmin(fmax(p->scale * (0.9 * fmax(harshBurst - 0.8, 0)
                                        + 0.45 * fmax(harshRel + 10.5, 0)), 0),
                       p->maxHarshDB);
            sg.harshDB += p->harshSmoothAlpha * (harshWanted - sg.harshDB);
            // mud: 180-500 Hz standing proud of the whole is the overlap that hides the layers.
            double mudRel = powerDB(sg.mudPower) - slowDB;
            double mudWanted = fmin(fmax(0.55 * fmax(mudRel + 12.5, 0), 0), p->maxMudDipDB);
            sg.mudDipDB += p->mudSmoothAlpha * (mudWanted - sg.mudDipDB);
            // the sound itself: mud dip, band dips, de-harsh shelves, the attack's low contour. the
            // dips are cuts and linked stereo, so the image stays put.
            for (uint32_t c = 0; c < channels; c++) {
                double v = biquad(&mudDip, sg.mudState[c], y[c]);
                for (int b = 0; b < kAudioEnhanceBands; b++)
                    v = biquad(&bandDip[b], sg.bandState[c][b], v);
                v = biquad(&harshShelf, sg.harshState[c], v);
                v = biquad(&harshTop, sg.harshTopState[c], v);
                y[c] = biquad(&lowContour, sg.lowState[c], v);
            }
            // separation and crest recovery: attacks lifted, sustains shortened so overlaps show their
            // gaps -- the shortening mostly in dense passages, so quiet tails keep their length. in dense loud passages the attack caps grow by the delimit factor -- the gentle
            // form of undoing a limiter's flattening, gated so quiet attacks are not exaggerated --
            // and the low shelf follows the attack, for the kick's outline.
            double attackCap = p->maxAttackDB * (1 + 0.5 * p->delimit * dense);
            double wanted = octaves > 0
                ? fmin(p->attackDBPerOctave * (1 + 0.5 * p->delimit * dense) * octaves, attackCap)
                : fmax(p->sustainDBPerOctave * octaves, -p->maxSustainDB) * (0.35 + 0.65 * dense);
            sg.transientGainDB += p->transientSmoothAlpha * (wanted - sg.transientGainDB);
            double lowWanted = p->maxLowContourDB * onset * dense;
            sg.lowContourDB += p->transientSmoothAlpha * (lowWanted - sg.lowContourDB);
            double transient = linear(sg.transientGainDB);
            for (uint32_t c = 0; c < channels; c++) y[c] *= transient;
            // image: low frequencies mono, the side's presence kept. the side is lifted further only
            // while it stands collapsed against the mid (joint stereo at low bitrates thins it until
            // the overlaps go mono) or while the whole is quiet, where the reverb tails live; at full
            // level with a healthy side, neither lift answers, so the centre is not thinned.
            if (channels == 2) {
                double mid = (y[0] + y[1]) / 2, side = (y[0] - y[1]) / 2;
                sg.midPower += p->sideEnvAlpha * (mid * mid - sg.midPower);
                sg.sidePower += p->sideEnvAlpha * (side * side - sg.sidePower);
                if (sg.midPower < kPowerFloor) sg.midPower = 0;
                if (sg.sidePower < kPowerFloor) sg.sidePower = 0;
                double sideRel = powerDB(sg.sidePower) - powerDB(sg.midPower);
                double boostWanted = p->maxSideBoostDB * clamp01((-9 - sideRel) / 8)
                                     * clamp01((slowDB + 36) / 10);
                double tailGate = clamp01((slowDB + 48) / 10) * clamp01((-20 - slowDB) / 10);
                double tailWanted = p->sideTailDB * tailGate;
                sg.sideBoostDB += p->sideGainAlpha * (boostWanted - sg.sideBoostDB);
                sg.sideTailDB += p->sideGainAlpha * (tailWanted - sg.sideTailDB);
                // the tail's fine top with it: the side shelf itself rises while quiet, so the
                // reverb's detail, not just its level, survives the codec's side collapse.
                double shelfWanted = p->sideShelfDB + p->sideTailShelfDB * tailGate;
                sg.sideShelfNowDB += p->sideGainAlpha * (shelfWanted - sg.sideShelfNowDB);
                double sideHigh = biquad(&p->monoHighPass, sg.monoState, side);
                sideHigh = biquad(&sideShelf, sg.sideShelfState, sideHigh)
                           * p->sideGain * linear(sg.sideBoostDB + sg.sideTailDB);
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
            double egr[2];
            egrFrame(p, dry, channels, slowDB, egr);
            for (uint32_t c = 0; c < channels; c++) {
                double wet = y[c] * gain + egr[c];
                // the wet soft ceiling, then the declipper's rounding on top of it while flat tops
                // are actually being seen.
                // with the grain layer sounding, the ceiling share rises: synthesized grains have a
                // high crest, and their peaks must not hand the limiter a taller peak than the dry
                // sound had. the offline prototype loudness-matched with the same soft shaping.
                double ceilingShare = fmax(p->ceiling, p->egrGain > 0 ? 0.85 : 0);
                if (ceilingShare > 0 && fabs(wet) > kCeilingKnee) {
                    double a = fabs(wet);
                    double rounded = kCeilingKnee
                        + kCeilingWidth * tanh((a - kCeilingKnee) / kCeilingWidth);
                    wet = (wet < 0 ? -1 : 1) * mix(a, rounded, ceilingShare);
                }
                if (sg.clipEnv > 0 && p->declip > 0 && fabs(wet) > kClipKnee) {
                    double a = fabs(wet);
                    double rounded = kClipKnee + kClipWidth * tanh((a - kClipKnee) / kClipWidth);
                    wet = (wet < 0 ? -1 : 1) * mix(a, rounded, p->declip * sg.clipEnv);
                }
                lanes[c][start + n] = (float)(dry[c] + amount * (wet - dry[c]));
            }
        }
        sg.amount = amountEnd;
    }
    // a fault let in would stay in the envelopes and filters for good; the buffer goes out silent instead.
    bool sound = isfinite(sg.fastPower) && isfinite(sg.slowPower) && isfinite(sg.transientGainDB)
                 && isfinite(sg.lowContourDB) && isfinite(sg.expanderPower)
                 && isfinite(sg.expanderReductionDB) && isfinite(sg.harshDB) && isfinite(sg.mudDipDB)
                 && isfinite(sg.midPower) && isfinite(sg.sidePower) && isfinite(sg.sideBoostDB)
                 && isfinite(sg.sideTailDB) && isfinite(sg.sideShelfNowDB) && isfinite(sg.clipEnv)
                 && isfinite(sg.egrSynthPower) && isfinite(sg.egrGainNow);
    for (int b = 0; sound && b < kAudioEnhanceBands; b++)
        sound = isfinite(sg.bandGainDB[b]) && isfinite(sg.bandFast[b]) && isfinite(sg.bandSlow[b]);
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
