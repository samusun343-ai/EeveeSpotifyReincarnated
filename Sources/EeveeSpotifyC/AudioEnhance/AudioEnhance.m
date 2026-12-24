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
    double detailGain;          // regenerated-detail layer, target RMS against the dry sound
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
     0.0, 0.30, 0.3, 0.4, 0.3, 0.40, 0.35, -33.0, 1.03, 0.35, 3.05, 0.70, 0.15},
    {1.00, 1.7, 0.6, 0.45, 0.32, 0.40, -0.25, 2.2, 0.35, 1.4, 0.22, 0.27, 0.65, 0.9, 0.20, 0.20,
     0.2, 0.60, 0.7, 0.8, 0.6, 0.60, 0.50, -32.0, 1.05, 0.55, 3.10, 0.88, 0.25},
    {1.35, 2.6, 1.0, 0.70, 0.50, 0.65, -0.45, 3.6, 0.65, 2.2, 0.35, 0.45, 0.90, 1.3, 0.45, 0.35,
     0.5, 1.10, 1.3, 1.4, 1.0, 0.85, 0.70, -31.0, 1.07, 0.75, 3.15, 1.00, 0.36},
    {1.80, 4.0, 1.5, 1.05, 0.85, 0.95, -0.70, 5.5, 1.05, 3.2, 0.55, 0.70, 1.30, 1.9, 0.75, 0.50,
     1.0, 1.80, 2.1, 2.2, 1.8, 1.00, 0.90, -30.0, 1.09, 1.0, 3.20, 1.00, 0.54},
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
        .detailGain = preset->detailGain,
        .detailPowerAlpha = alpha(rate, 150),
        .detailGainAlpha = alpha(rate, 120),
        .detailEnvAlpha = alpha(rate, 60),
        .detailCrowdAlpha = alpha(rate, 150),
        .detailFeedHPAlpha = 1 - exp(-2 * M_PI * 180 / rate),
        .detailFocusAttackAlpha = alpha(rate, 4),
        .detailFocusReleaseAlpha = alpha(rate, 90),
        .transientLowAlpha = 1 - exp(-2 * M_PI * 140 / rate),
        .fastAlpha = alpha(rate, 3),
        .slowAlpha = alpha(rate, 120),
        .transientSmoothAlpha = alpha(rate, 1),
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
    // detail bands: 24 log-spaced components from 35 Hz to 14 kHz -- sub and kick fundamentals
    // included -- narrow enough that each one is mostly one partial stack of one sound, wide
    // enough to overlap into a continuous decomposition.
    for (int b = 0; b < kAudioEnhanceDetailBands; b++) {
        double lo = 35 * pow(14000.0 / 35, (double)b / kAudioEnhanceDetailBands);
        double hi = 35 * pow(14000.0 / 35, (double)(b + 1) / kAudioEnhanceDetailBands);
        double centre = sqrt(lo * hi);
        params->detailHz[b] = centre;
        params->detailDetector[b] = bandPass(rate, centre, 3.2);
        // where fineness is heard: the low bands would only add mud, the very top only harshness.
        // the top two shelves sit lower than they did: with masking-aware allocation
        // moving the layer's share into audible bands, the top was taking share that
        // reads as crackle rather than fineness; the AGC hands it to the mid instead.
        params->detailWeight[b] = centre < 70 ? 0.55 : centre < 160 ? 0.80
            : centre < 500 ? 0.45 : centre < 1000 ? 0.72 : centre < 3000 ? 1.10
            : centre < 8000 ? 1.15 : centre < 12000 ? 0.82 : 0.52;
        // harmonic companions taper where their 2f/3f would land in the harsh top or alias.
        params->detailHarmonicWeight[b] = centre < 160 ? 0.8 : centre < 500 ? 0.5 : centre < 4000 ? 1.0
            : centre < 8000 ? 1.0 - 0.65 * (centre - 4000) / 4000 : 0.12;
        // micro-modulation rate per band, irrationally spread so bands never move together.
        params->detailModInc[b] = 2 * M_PI * (0.7 + 0.83 * fmod(b * 2.399963, 7.0)) / rate;
        params->detailLogHz[b] = log(centre);
        // noise grain stays fine rather than crackling: low-passed at the component itself.
        params->detailNoiseAlpha[b] = 1 - exp(-2 * M_PI * fmin(centre, 8000) / rate);
        // regenerated partials are smoothed inside their own component: squaring/cubing a
        // component aliases above it, and the raw derivative (beater) is mostly top-end hash;
        // unsmoothed, that read on device as jagged / crackly rather than fine. the cutoff
        // keeps the 2f/3f companions and takes the alias hash off.
        params->detailSynthAlpha[b] = 1 - exp(-2 * M_PI * fmin(centre * 4.5, 14000) / rate);
    }
    params->detailDCAlpha = 2 * M_PI * 16 / rate;
    params->detailSideLPAlpha = 1 - exp(-2 * M_PI * 150 / rate);
    params->detailLPAlpha = 1 - exp(-2 * M_PI * 10500 / rate);
    params->detailHFAlpha = 1 - exp(-2 * M_PI * 3000 / rate);
    params->detailSmoothAlpha = alpha(rate, 29);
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
    // detail-regeneration state. fixed-size, no allocation on the render thread.
    double detailState[kAudioEnhanceMaxChannels][kAudioEnhanceDetailBands][2];
    double detailFast[kAudioEnhanceMaxChannels][kAudioEnhanceDetailBands];
    double detailSlow[kAudioEnhanceMaxChannels][kAudioEnhanceDetailBands];
    double detailDC[kAudioEnhanceMaxChannels][kAudioEnhanceDetailBands];
    double detailPhase[kAudioEnhanceMaxChannels][kAudioEnhanceDetailBands];
    double detailVar[kAudioEnhanceMaxChannels][kAudioEnhanceDetailBands];  // envelope fluctuation: wobble/growl depth
    double detailPrevX[kAudioEnhanceMaxChannels][kAudioEnhanceDetailBands];
    double detailNoiseLP[kAudioEnhanceMaxChannels][kAudioEnhanceDetailBands];
    double detailSynthLP[kAudioEnhanceMaxChannels][kAudioEnhanceDetailBands];
    double detailBeaterLP[kAudioEnhanceMaxChannels][kAudioEnhanceDetailBands];
    uint32_t detailRng[kAudioEnhanceMaxChannels][kAudioEnhanceDetailBands];
    uint32_t detailRngCommon[kAudioEnhanceDetailBands];
    double detailFluct[kAudioEnhanceDetailBands];  // smoothed, channel-linked LFO fluctuation
    double detailFocus[kAudioEnhanceDetailBands];  // onset-locked detail envelope, channel-linked
    double transientLowLP[kAudioEnhanceMaxChannels];  // bass-safe transient crossover state
    double detailCentroidFast, detailCentroidSlow;  // spectral-centroid trend: riser / downlifter
    float detailRing[2][16384];
    uint32_t detailAt;
    double detailLP[2];
    double detailOutLP[2], dryOutLP[2];  // 3 kHz split for the detail-layer smoothness cap
    double detailHFPow, dryHFPow, detailHFGain;
    double detailDuck;      // kick-triggered breathing of the detail layer
    double detailSideLP;    // low detail kept mono: centre anchor
    double detailSynthPower, detailGainNow;  // AGC: regenerated RMS tracked against the dry sound
    double detailCrowd, detailBassHeavy;  // smoothed density / bass-share readings (dirt guard)
    double envFeedLP[2];  // envelopment feed low-pass, subtracted for a high-passed feed
    // diffuse envelopment field: parallel combs + series allpasses per ear (Schroeder/Freeverb
    // shape), equal energy both ears, decorrelated by length only -- it wraps, it does not sway.
    float envComb[2][4][2048];
    uint32_t envCombAt[2][4];
    double envCombLP[2][4];
    float envAllpass[2][2][1024];
    uint32_t envAllpassAt[2][2];
    float envFeedAllpass[2][512];  // phase-only decorrelation of the diffuse feed, per ear
    uint32_t envFeedAllpassAt[2];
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
    memset(sg.detailState, 0, sizeof sg.detailState);
    memset(sg.detailFast, 0, sizeof sg.detailFast);
    memset(sg.detailSlow, 0, sizeof sg.detailSlow);
    memset(sg.detailDC, 0, sizeof sg.detailDC);
    // modulation phase is common to both ears: independent phases made the image wander
    // (heard on device as the sound swaying left/right, a slow vu-vu in the fine detail).
    for (int c = 0; c < kAudioEnhanceMaxChannels; c++)
        for (int b = 0; b < kAudioEnhanceDetailBands; b++)
            sg.detailPhase[c][b] = fmod(b * 2.399963, 2 * M_PI);
    memset(sg.detailVar, 0, sizeof sg.detailVar);
    memset(sg.detailPrevX, 0, sizeof sg.detailPrevX);
    memset(sg.detailNoiseLP, 0, sizeof sg.detailNoiseLP);
    memset(sg.detailSynthLP, 0, sizeof sg.detailSynthLP);
    memset(sg.detailBeaterLP, 0, sizeof sg.detailBeaterLP);
    memset(sg.detailFluct, 0, sizeof sg.detailFluct);
    memset(sg.detailFocus, 0, sizeof sg.detailFocus);
    memset(sg.transientLowLP, 0, sizeof sg.transientLowLP);
    for (int c = 0; c < kAudioEnhanceMaxChannels; c++)
        for (int b = 0; b < kAudioEnhanceDetailBands; b++)
            sg.detailRng[c][b] = 0x9e3779b9u ^ (uint32_t)(b * 2654435761u) ^ (uint32_t)(c * 40503u);
    for (int b = 0; b < kAudioEnhanceDetailBands; b++)
        sg.detailRngCommon[b] = 0x85ebca6bu ^ (uint32_t)(b * 2246822519u);
    sg.detailCentroidFast = sg.detailCentroidSlow = 0;
    memset(sg.detailRing, 0, sizeof sg.detailRing);
    sg.detailAt = 0;
    memset(sg.detailLP, 0, sizeof sg.detailLP);
    memset(sg.detailOutLP, 0, sizeof sg.detailOutLP);
    memset(sg.dryOutLP, 0, sizeof sg.dryOutLP);
    sg.detailHFPow = sg.dryHFPow = 0;
    sg.detailHFGain = 1;
    sg.detailDuck = 0;
    sg.detailSideLP = 0;
    sg.detailSynthPower = 0;
    sg.detailGainNow = 0;
    sg.detailCrowd = sg.detailBassHeavy = 0;
    memset(sg.envFeedLP, 0, sizeof sg.envFeedLP);
    memset(sg.envComb, 0, sizeof sg.envComb);
    memset(sg.envCombAt, 0, sizeof sg.envCombAt);
    memset(sg.envCombLP, 0, sizeof sg.envCombLP);
    memset(sg.envAllpass, 0, sizeof sg.envAllpass);
    memset(sg.envAllpassAt, 0, sizeof sg.envAllpassAt);
    memset(sg.envFeedAllpass, 0, sizeof sg.envFeedAllpass);
    memset(sg.envFeedAllpassAt, 0, sizeof sg.envFeedAllpassAt);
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
    sg.now.detailGain = mix(a->detailGain, b->detailGain, t);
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
    return expf((float)(decibels * (M_LN10 / 20)));
}

static double powerDB(double power) {
    return 10 * log10f((float)fmax(power, kPowerFloor));
}

static double clamp01(double x) {
    return fmin(fmax(x, 0), 1);
}

// one frame of the regenerated-detail layer. the sound is decomposed into 24 narrow components
// (180 Hz to 14 kHz), each component is read for what kind of EDM element it is carrying, and the
// fine structure that element should have is generated again, locked to the component itself --
// not noise laid over the top, and not a band turned up or down. the reading is soft (weights, not
// labels) from the component's own behaviour:
//   attackness (fast envelope over slow) in the low bands is kick / 808 / donk / tom: its detail is
//     the beater contour, a phase-shifted copy weighted by the attack, plus harmonic body;
//   a sustained low component is sub bass: its detail is slow beating (micro-modulation sidebands)
//     and a second harmonic that makes the sub read on small speakers;
//   envelope fluctuation depth in the bass/low-mid is wobble, growl, Reese and FM bass: its detail
//     is harmonic companions swelled in phase with the detected LFO fluctuation itself, so the
//     wobble's teeth move with the wobble instead of sitting still;
//   a tonal mid/high component is screech, lead or glide: harmonic companions and sidebands, with
//     extra detail while the spectral centroid is moving (glide / portamento);
//   a non-tonal high component is white noise, scratch, riser or reverse cymbal: its detail is
//     decorrelated noise grain shaped by the component's own envelope, low-passed so it stays
//     fine rather than crackling, lifted while the centroid trends up (riser, reverse cymbal) or
//     down (downlifter);
//   micro-attacks inside sustained components (bitcrush and granular texture, bow, breath, pick)
//     are weighted up by their own fast/slow balance.
// harmonic companions are the component normalised by its own envelope, squared and cubed: new
// partials at 2f and 3f of whatever partial stack is in the band, phase-locked and following its
// envelope, tapered where they would land in the harsh top or alias. quiet components are lifted
// relative to loud ones before regeneration (upward expansion), so inner detail is not buried.
// a few sub-millisecond asymmetric taps give the layer the fine comb of early reflections. the
// layer is AGC'd to the preset's target RMS against the dry sound, gated near silence, soft-shaped
// at about twice its target RMS, and governed by the same residual blend and fade as the chain.
static void detailFrame(const AudioEnhanceParams *p, const double dry[2], uint32_t channels,
                        double slowDB, double out[2]) {
    out[0] = out[1] = 0;
    if (p->detailGain <= 0) return;
    double dryRMS = sqrt(fmax(sg.slowPower, 0)) / kHeadroom;
    // first pass: decompose, and read each component's envelopes.
    double xs[2][kAudioEnhanceDetailBands], es[2][kAudioEnhanceDetailBands];
    double fes[2][kAudioEnhanceDetailBands];
    double centroidNum = 0, centroidDen = 0;
    for (uint32_t c = 0; c < channels; c++) {
        for (int b = 0; b < kAudioEnhanceDetailBands; b++) {
            double x = biquad(&p->detailDetector[b], sg.detailState[c][b], dry[c]);
            sg.detailFast[c][b] += p->bandFastAlpha * (x * x - sg.detailFast[c][b]);
            sg.detailSlow[c][b] += p->detailEnvAlpha * (x * x - sg.detailSlow[c][b]);
            xs[c][b] = x;
            es[c][b] = sqrt(fmax(sg.detailSlow[c][b], 0));
            fes[c][b] = sqrt(fmax(sg.detailFast[c][b], 0));
            double fluct = es[c][b] > 1e-7 ? fes[c][b] / es[c][b] - 1 : 0;
            sg.detailVar[c][b] += (1.0 / (p->rate * 0.30))
                                  * (fluct * fluct - sg.detailVar[c][b]);
            centroidNum += p->detailLogHz[b] * sg.detailSlow[c][b];
            centroidDen += sg.detailSlow[c][b];
        }
    }
    if (centroidDen > 1e-18) {
        double centroid = centroidNum / centroidDen;
        if (sg.detailCentroidSlow == 0) sg.detailCentroidFast = sg.detailCentroidSlow = centroid;
        sg.detailCentroidFast += (1.0 / (p->rate * 0.5)) * (centroid - sg.detailCentroidFast);
        sg.detailCentroidSlow += (1.0 / (p->rate * 3.0)) * (centroid - sg.detailCentroidSlow);
    }
    double slope = sg.detailCentroidFast - sg.detailCentroidSlow;  // log-frequency trend
    double riser = clamp01(slope * 6), downlifter = clamp01(-slope * 6);
    // channel-linked readings: every gain below is decided once for both ears. deciding them
    // per ear let the regenerated layer's balance drift with each ear's own envelopes, which
    // is heard as the image swaying (gura-gura) and a slow vu-vu / gwan-gwan in the detail.
    double eLink[kAudioEnhanceDetailBands], feLink[kAudioEnhanceDetailBands];
    double varLink[kAudioEnhanceDetailBands];
    for (int b = 0; b < kAudioEnhanceDetailBands; b++) {
        double e2 = 0, fe2 = 0, var = 0;
        for (uint32_t c = 0; c < channels; c++) {
            e2 += es[c][b] * es[c][b];
            fe2 += fes[c][b] * fes[c][b];
            var += sg.detailVar[c][b];
        }
        eLink[b] = sqrt(e2 / channels);
        feLink[b] = sqrt(fe2 / channels);
        varLink[b] = var / channels;
        double fluctRaw = eLink[b] > 1e-7
            ? fmin(fmax(feLink[b] / eLink[b] - 1, -1), 1) : 0;
        sg.detailFluct[b] += (1.0 / (p->rate * 0.045)) * (fluctRaw - sg.detailFluct[b]);
    }
    // dirt guard readings. heard on device: passages with many elements, and heavy bass,
    // turn dirty. the mechanisms are all in this layer: every one of the 24 components
    // generating at once (occupancy), squaring/cubing a component that carries several
    // overlapping partials (sum/difference intermodulation, not harmonics -- worst in the
    // low bands where kick, sub and bass stack), quiet components lifted into the gaps,
    // noise grain and sidebands over an already full spectrum, and the diffuse field
    // accumulating low energy. so the layer reads how crowded the spectrum is and how
    // much of it is bass, and in crowded / bass-heavy passages it generates less, and
    // cleaner: fewer intermodulation products, less lift, less grain, a high-passed and
    // shorter diffuse field. sparse passages keep the full layer, which is where the
    // fineness, dimension and envelopment are actually heard.
    double occupancy = 0, bassPower = 0, totalPower = 0;
    for (int b = 0; b < kAudioEnhanceDetailBands; b++) {
        occupancy += clamp01(eLink[b] / (dryRMS * 0.10 + 1e-9));
        totalPower += eLink[b] * eLink[b];
        if (p->detailHz[b] < 160) bassPower += eLink[b] * eLink[b];
    }
    occupancy /= kAudioEnhanceDetailBands;
    double bassShare = totalPower > 1e-18 ? bassPower / totalPower : 0;
    double crowdWanted = clamp01((occupancy - 0.42) / 0.33);
    double bassWanted = clamp01((bassShare - 0.32) / 0.38);
    sg.detailCrowd += p->detailCrowdAlpha * (crowdWanted - sg.detailCrowd);
    sg.detailBassHeavy += p->detailCrowdAlpha * (bassWanted - sg.detailBassHeavy);
    double crowd = sg.detailCrowd, bassHeavy = sg.detailBassHeavy;
    double synth[2] = {0, 0};
    double kickHit = 0;
    // per-band readings decided once (channel-linked, and half the transcendental work):
    // attackness, tonal/noisy balance, lift and the modulation value do not depend on the ear.
    double attackB[kAudioEnhanceDetailBands], tonalB[kAudioEnhanceDetailBands];
    double noisyB[kAudioEnhanceDetailBands], subB[kAudioEnhanceDetailBands];
    double wobbleB[kAudioEnhanceDetailBands], liftB[kAudioEnhanceDetailBands];
    double modB[kAudioEnhanceDetailBands], focusB[kAudioEnhanceDetailBands];
    double maskB[kAudioEnhanceDetailBands];
    for (int b = 0; b < kAudioEnhanceDetailBands; b++) {
        double e = eLink[b], fe = feLink[b], f = p->detailHz[b];
        double attackness = e < 1e-7 ? 0 : fmin(fmax(fe / e - 1, 0), 1.5);
        attackB[b] = attackness;
        double depth = clamp01(sqrtf((float)fmax(varLink[b], 0)) * 1.6f);
        double neighbour = 0;
        int neighbours = 0;
        if (b > 0) { neighbour += eLink[b - 1]; neighbours++; }
        if (b + 1 < kAudioEnhanceDetailBands) { neighbour += eLink[b + 1]; neighbours++; }
        neighbour /= neighbours;
        double tonal = clamp01((e / (neighbour + 1e-9) - 1) / 3);
        tonalB[b] = tonal;
        noisyB[b] = (1 - tonal) * (f > 2500 ? 1 : f > 1200 ? 0.5 : 0.15);
        double sustain = clamp01(e / (dryRMS * 0.25 + 1e-9)) * (1 - attackness / 1.5);
        subB[b] = f < 110 ? sustain : 0;
        if (f < 160) kickHit = fmax(kickHit, fmin(attackness, 1));
        wobbleB[b] = f >= 60 && f < 900 ? depth : 0;
        double liftIn = fmin(fmax(dryRMS * 0.18 / fmax(e, 1e-9), 0.5), 3.2);
        liftB[b] = exp2f((float)(0.6 * (1 - 0.75 * crowd)) * log2f((float)liftIn));
        // onset-locked detail envelope. the layer used to speak at the same rate through a
        // sound's sustain as at its attack, and sustain is where generated detail turns to
        // wash: it fills the gaps that separate one sound from the next, so each sound read
        // blurred even with more detail in it. now each component's detail is shaped by its
        // own attack: full and more while the component is arriving (fast rise, ~90 ms
        // release so the body of the hit keeps its grain), a little over half while it merely
        // sustains. the AGC renormalises the layer as a whole, so the energy moves from
        // sustain wash to attack definition instead of simply growing. low components are
        // exempted in part: a sub's beating detail is a sustain phenomenon, and shaping it
        // at envelope rate would amplitude-modulate the bass itself. channel-linked, like
        // every gain that could move the image.
        double focusWanted = clamp01(attackness / 0.22);
        double focusAlpha = focusWanted > sg.detailFocus[b] ? p->detailFocusAttackAlpha
                                                             : p->detailFocusReleaseAlpha;
        sg.detailFocus[b] += focusAlpha * (focusWanted - sg.detailFocus[b]);
        double focusShape = 0.55 + 1.25 * sg.detailFocus[b] * sg.detailFocus[b];
        double focusShare = f < 160 ? 0.35 : f < 400 ? 0.70 : 1.0;
        focusB[b] = 1 + (focusShape - 1) * focusShare;
        // masking-aware allocation. detail generated in a band a much louder neighbour
        // masks is not heard as fineness -- it is only dirt in the valley, and through
        // the AGC it steals share from bands the ear can actually read. so a band
        // sitting far under its loudest neighbour generates less, and the layer's
        // energy moves to audible components. three exemptions keep it honest: an
        // arriving component is temporally unmasked even under a loud neighbour, a
        // sparse passage's quiet tails are the fineness itself (the cut mostly
        // answers to crowd), and the low bands keep most of theirs (a sub under a
        // kick is felt, not masked away).
        double neighbourMax = 0;
        if (b > 0) neighbourMax = fmax(neighbourMax, eLink[b - 1]);
        if (b + 1 < kAudioEnhanceDetailBands) neighbourMax = fmax(neighbourMax, eLink[b + 1]);
        double masked = clamp01((log2((neighbourMax + 1e-9) / (e + 1e-9)) - 2.5) / 2.5);
        maskB[b] = 1 - 0.55 * masked * (0.35 + 0.65 * crowd)
                       * (1 - 0.7 * sg.detailFocus[b]) * (f < 250 ? 0.5 : 1);
        sg.detailPhase[0][b] += p->detailModInc[b];
        if (sg.detailPhase[0][b] > 2 * M_PI) sg.detailPhase[0][b] -= 2 * M_PI;
        sg.detailPhase[1][b] = sg.detailPhase[0][b];
        modB[b] = 0.6 * sinf((float)sg.detailPhase[0][b])
                + 0.4 * sinf((float)(sg.detailPhase[0][b] * 1.618033988749895 + 1.3));
    }
    for (uint32_t c = 0; c < channels; c++) {
        for (int b = 0; b < kAudioEnhanceDetailBands; b++) {
            double x = xs[c][b], e = eLink[b];
            double dx = x - sg.detailPrevX[c][b];
            sg.detailPrevX[c][b] = x;
            if (e < 1e-7) continue;
            double f = p->detailHz[b];
            double attackness = attackB[b], tonal = tonalB[b], noisy = noisyB[b];
            double sub = subB[b], wobble = wobbleB[b];
            double u = x / (e * 1.4142135623730951);
            // softer normalisation: the harder squaring aliased and read as jagged/crackly.
            u = u / (1 + 0.45 * u * u);
            double h2raw = u * u;
            sg.detailDC[c][b] += p->detailDCAlpha * (h2raw - sg.detailDC[c][b]);
            double h2 = h2raw - sg.detailDC[c][b];
            double h3 = u * u * u - 0.75 * u;
            double fluct = sg.detailFluct[b];
            // companions only stay harmonic while the component is mostly one partial
            // stack; crowded, and in the bass where kick/sub/bass overlap, squaring makes
            // intermodulation dirt, so generation there is cut hardest.
            double harmScale = (1 - 0.72 * crowd) * (f < 250 ? 1 - 0.62 * bassHeavy : 1);
            // colour where the component is tonal: companions carry the vividness, so they
            // take share from the pitch-blurring sidebands and the noise grain below.
            // squaring a non-tonal component does not make companions at all -- squared
            // noise is envelope-rate rumble and hash, dirt under risers and hats -- so
            // harmonic generation now mostly answers to tonality, and noisy components
            // get their detail from the grain below instead. through the AGC the share
            // moves to tonal companions, where the vividness is.
            double harmonic = e * 1.4142135623730951 * (0.70 * h2 + 0.48 * h3)
                              * p->detailHarmonicWeight[b] * (0.16 + 0.95 * tonal)
                              * (1 + 0.32 * wobble * fluct + 0.5 * sub) * harmScale;
            double sidebands = x * modB[b] * (0.16 + 0.34 * sub + 0.20 * wobble
                                          + 0.2 * clamp01(fabs(slope) * 6) * tonal)
                               * (f > 1200 ? 0.35 + 0.65 * tonal : 1)
                               * (1 - 0.55 * crowd) * (f < 250 ? 1 - 0.5 * bassHeavy : 1);
            // beater contour from a smoothed derivative, frequency-normalised. the raw
            // per-sample difference grows with frequency, so unnormalised it was nearly
            // absent where the beater lives (a 100 Hz component's difference is ~1% of
            // its amplitude) and largest in the top, where it was only hash. dividing
            // the frequency back out (clamped below 120 Hz, where the band's upper edge
            // would be over-read) puts the contour at kick/low-mid definition and takes
            // it out of the harsh top. it is a quadrature copy, weighted by the attack,
            // so it sharpens the hit's outline without moving its pitch or position.
            sg.detailBeaterLP[c][b] += p->detailSynthAlpha[b] * (dx - sg.detailBeaterLP[c][b]);
            double beater = sg.detailBeaterLP[c][b] * attackness
                            * (p->rate / (2 * M_PI * fmax(f, 120)))
                            * (f < 400 ? 0.30 : f < 1000 ? 0.18 : 0.08)
                            * (f < 250 ? 1 - 0.45 * bassHeavy : 1 - 0.3 * crowd);
            double microAttack = x * attackness * (0.65 + 0.85 * noisy) * (1 - 0.5 * crowd);
            uint32_t rng = sg.detailRng[c][b];
            rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
            sg.detailRng[c][b] = rng;
            if (c == 0) {
                uint32_t common = sg.detailRngCommon[b];
                common ^= common << 13; common ^= common >> 17; common ^= common << 5;
                sg.detailRngCommon[b] = common;
            }
            double noise = 0.65 * ((double)(sg.detailRngCommon[b] >> 8) / 8388608.0 - 1.0)
                         + 0.35 * ((double)(rng >> 8) / 8388608.0 - 1.0);
            sg.detailNoiseLP[c][b] += p->detailNoiseAlpha[b] * (noise - sg.detailNoiseLP[c][b]);
            double noiseDetail = sg.detailNoiseLP[c][b] * e * noisy * 0.72
                                 * (0.55 + 0.45 * riser + 0.45 * downlifter
                                    + 0.5 * fmin(attackness, 1)) * (1 - 0.62 * crowd);
            double bandSynth = (harmonic + sidebands + beater + microAttack + noiseDetail)
                               * liftB[b] * p->detailWeight[b] * focusB[b] * maskB[b]
                               * (f < 160 ? 1 - 0.55 * bassHeavy : 1);
            // smooth the regenerated detail inside its component before it joins the layer:
            // fineness without the alias hash on top of it.
            sg.detailSynthLP[c][b] += p->detailSynthAlpha[b]
                                      * (bandSynth - sg.detailSynthLP[c][b]);
            synth[c] += sg.detailSynthLP[c][b];
        }
    }
    if (channels == 1) synth[1] = synth[0];
    // breathing: a kick hit ducks the detail layer briefly (fast down, ~180 ms back), the
    // sidechain separation that makes dense EDM feel alive instead of flat. the dry body is
    // untouched; only the regenerated detail makes room, then blooms back into the gap.
    double duckWanted = kickHit;
    double duckAlpha = duckWanted > sg.detailDuck ? 1.0 / (p->rate * 0.014)
                                                    : 1.0 / (p->rate * 0.280);
    sg.detailDuck += duckAlpha * (duckWanted - sg.detailDuck);
    // shallower than before: at 0.45 deep with a 5 ms attack the breathing itself was heard
    // as gwan-gwan pumping under every kick.
    double duckGain = 1 - 0.18 * sg.detailDuck;
    synth[0] *= duckGain;
    synth[1] *= duckGain;
    // centre anchor: low detail mono, so kick and sub stay solid and mono-compatible while the
    // peripheral detail (noise, riser, tails) is where the true left/right difference lives.
    if (channels == 2) {
        double mid = (synth[0] + synth[1]) / 2, side = (synth[0] - synth[1]) / 2;
        sg.detailSideLP += p->detailSideLPAlpha * (side - sg.detailSideLP);
        synth[0] = mid + (side - sg.detailSideLP);
        synth[1] = mid - (side - sg.detailSideLP);
    }
    // envelopment, not sway. what was here before -- sub-millisecond asymmetric cross taps
    // plus a 140 ms ping-pong throw to the opposite ear -- put energy alternately left and
    // right, heard on device as the sound swaying and still not wrapping around. listener
    // envelopment comes from late, diffuse, decorrelated energy of equal power at both
    // ears, plus near early reflections that say the space is close enough to touch.
    // so: symmetric early taps (7/13/19 ms, same gains both ears, a little cross-feed for
    // the around-the-head part) and a Schroeder diffuse field (4 damped combs + 2 allpasses
    // per ear, lengths offset between ears for decorrelation, gains identical). the field
    // is fed by the regenerated layer and a touch of the dry sound's upper body, so the
    // wrap follows the music, and it blooms a little more in quiet gaps. nothing alternates,
    // so the image stays put while the space closes around it.
    double room[2] = {synth[0] * 0.94, synth[1] * 0.94};
    static const double kTapMs[3] = {7, 13, 19};
    static const double kTapGain[3] = {0.08, 0.06, 0.04};
    sg.detailRing[0][sg.detailAt] = (float)synth[0];
    sg.detailRing[1][sg.detailAt] = (float)synth[1];
    for (int t = 0; t < 3; t++) {
        uint32_t back = (uint32_t)(kTapMs[t] / 1000 * p->rate);
        if (back < 1) back = 1;
        if (back > 16383) back = 16383;
        uint32_t at = (sg.detailAt + 16384 - back) & 16383;
        for (int c = 0; c < 2; c++) {
            int other = channels == 2 ? 1 - c : c;
            room[c] += (sg.detailRing[c][at] * 0.65 + sg.detailRing[other][at] * 0.35)
                       * kTapGain[t];
        }
    }
    sg.detailAt = (sg.detailAt + 1) & 16383;
    {
        static const double kCombMs[4] = {29.7, 31.9, 34.1, 36.7};
        static const double kAllpassMs[2] = {12.6, 10.0};
        double bloom = 0.85 + 0.30 * clamp01((-18 - slowDB) / 12);
        for (int c = 0; c < 2; c++) {
            double dryC = dry[c < (int)channels ? c : 0];
            sg.envFeedLP[c] += p->detailFeedHPAlpha * ((synth[c] + 0.18 * (1 - crowd) * dryC)
                                                       - sg.envFeedLP[c]);
            double feed = (synth[c] + 0.18 * (1 - crowd) * dryC) - sg.envFeedLP[c];
            // phase-only decorrelation of the feed, a different allpass length per ear:
            // the two ears' diffuse fields were fed near-identical signals, so their late
            // energy stayed correlated and read as a wide-but-flat wash in front rather
            // than a field around the head. an allpass changes no magnitude and no gain
            // balance -- nothing alternates, the image cannot sway -- it only drops the
            // interaural coherence of the late field, which is what envelopment is made of.
            {
                uint32_t len = (uint32_t)((c ? 0.0044 : 0.0031) * p->rate);
                if (len < 16) len = 16;
                if (len > 511) len = 511;
                uint32_t at = sg.envFeedAllpassAt[c] % len;
                double delayed = sg.envFeedAllpass[c][at];
                double v = feed + delayed * 0.55;
                sg.envFeedAllpass[c][at] = (float)v;
                sg.envFeedAllpassAt[c] = at + 1;
                feed = delayed - v * 0.55;
            }
            double diffuse = 0;
            for (int k = 0; k < 4; k++) {
                uint32_t len = (uint32_t)(kCombMs[k] / 1000 * p->rate) + (c ? 23 : 0);
                if (len < 16) len = 16;
                if (len > 2047) len = 2047;
                uint32_t at = sg.envCombAt[c][k] % len;
                double delayed = sg.envComb[c][k][at];
                // damped feedback: the tail darkens as it decays, like a real room's late field
                sg.envCombLP[c][k] += 0.38 * (delayed - sg.envCombLP[c][k]);
                sg.envComb[c][k][at] = (float)(feed * 0.22 + sg.envCombLP[c][k]
                                               * (0.74 - 0.20 * crowd - 0.10 * bassHeavy));
                sg.envCombAt[c][k] = at + 1;
                diffuse += delayed * 0.25;
            }
            for (int k = 0; k < 2; k++) {
                uint32_t len = (uint32_t)(kAllpassMs[k] / 1000 * p->rate) + (c ? 17 : 0);
                if (len < 16) len = 16;
                if (len > 1023) len = 1023;
                uint32_t at = sg.envAllpassAt[c][k] % len;
                double delayed = sg.envAllpass[c][k][at];
                double v = diffuse + delayed * 0.5;
                sg.envAllpass[c][k][at] = (float)v;
                sg.envAllpassAt[c][k] = at + 1;
                diffuse = delayed - v * 0.5;
            }
            room[c] += diffuse * 0.75 * bloom * (1 - 0.38 * crowd) * (1 - 0.25 * bassHeavy);
        }
    }
    for (int c = 0; c < 2; c++) {
        sg.detailLP[c] += p->detailLPAlpha * (room[c] - sg.detailLP[c]);
        room[c] = sg.detailLP[c];
    }
    // AGC to the target RMS against the dry sound, gated near silence; gain comes down fast so a
    // dense passage cannot overshoot, and recovers slowly so the layer does not pump.
    double synthPower = (room[0] * room[0] + room[1] * room[1]) / 2;
    sg.detailSynthPower += p->detailPowerAlpha * (synthPower - sg.detailSynthPower);
    if (sg.detailSynthPower < kPowerFloor) sg.detailSynthPower = 0;
    double synthRMS = sqrt(fmax(sg.detailSynthPower, 0));
    double gate = clamp01((slowDB + 50) / 15);
    double targetGain = p->detailGain * (1 - 0.52 * crowd) * (1 - 0.22 * bassHeavy);
    double wanted = synthRMS > 1e-9 ? fmin(targetGain * dryRMS / synthRMS, 2.5) * gate : 0;
    // slow both ways: a 25 ms pull-down made the layer pump audibly (gwan-gwan) under dense hits
    double gainAlpha = wanted < sg.detailGainNow ? 1.0 / (p->rate * 0.070)
                                                  : 1.0 / (p->rate * 0.320);
    sg.detailGainNow += gainAlpha * (wanted - sg.detailGainNow);
    // the layer's soft cap sits higher than it did: with detail focused onto attacks
    // the layer's crest grew, and a tanh cap at 2.4x its RMS was ridden on every hit --
    // saturation intermodulation inside the layer itself, dirt exactly at the moments
    // meant to read sharpest. 2.9x keeps the cap as overshoot insurance; the wet
    // ceiling after the chain still bounds the sum.
    double cap = 2.9 * targetGain * dryRMS + 0.015;
    out[0] = cap * tanh(room[0] * sg.detailGainNow / cap);
    out[1] = cap * tanh(room[1] * sg.detailGainNow / cap);
    // smoothness cap on the added layer only (parallel-line finding): the whole sound did not
    // get rougher, but the added layer itself is spiky -- its fast high-frequency detail rides
    // on the dry sound's smoothness like fine cracks (heard as jagged / crackly, not smooth).
    // so above 3 kHz the added layer may not exceed a fraction of what the dry sound itself
    // holds there (the parallel line's per-bin 0.6x cap, as a causal broadband envelope cap
    // that actually engages: 0.30x at strong), gain smoothed over ~29 ms and channel-linked so
    // nothing sways. low/mid detail, envelopment and power are untouched: this is the full
    // layer with only its crackle edge held to the dry sound's own smoothness.
    {
        double dryHF[2], detailHF[2], detailLow[2];
        for (int c = 0; c < 2; c++) {
            double dryC = dry[c < (int)channels ? c : 0];
            sg.dryOutLP[c] += p->detailHFAlpha * (dryC - sg.dryOutLP[c]);
            dryHF[c] = dryC - sg.dryOutLP[c];
            sg.detailOutLP[c] += p->detailHFAlpha * (out[c] - sg.detailOutLP[c]);
            detailLow[c] = sg.detailOutLP[c];
            detailHF[c] = out[c] - detailLow[c];
        }
        double dryPow = (dryHF[0] * dryHF[0] + dryHF[1] * dryHF[1]) / 2;
        double detailPow = (detailHF[0] * detailHF[0] + detailHF[1] * detailHF[1]) / 2;
        sg.dryHFPow += p->detailSmoothAlpha * (dryPow - sg.dryHFPow);
        sg.detailHFPow += p->detailSmoothAlpha * (detailPow - sg.detailHFPow);
        double ratio = 0.9375 * targetGain;  // 0.30 at strong, less when crowded
        double wanted = sg.detailHFPow > 1e-18
            ? fmin(1.0, ratio * sqrt(sg.dryHFPow / sg.detailHFPow)) : 1.0;
        sg.detailHFGain += p->detailSmoothAlpha * (wanted - sg.detailHFGain);
        for (int c = 0; c < 2; c++)
            out[c] = detailLow[c] + detailHF[c] * sg.detailHFGain;
    }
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
        for (int c = 0; c < kAudioEnhanceMaxChannels; c++)
            for (int b = 0; b < kAudioEnhanceDetailBands; b++)
                sg.detailFast[c][b] = sg.detailSlow[c][b] = power * 0.02;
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
            double lowWanted = p->maxLowContourDB * onset * dense * (1 - 0.6 * sg.detailBassHeavy);
            sg.lowContourDB += p->transientSmoothAlpha * (lowWanted - sg.lowContourDB);
            // bass-safe transient shaping: the gain above was broadband, so in heavy-bass
            // passages it amplitude-modulated the sub waveform itself at envelope rate --
            // intermodulation sidebands around the fundamental, heard as dirt exactly
            // where the bass is heaviest, and sustain-shortening chopped the sub's body.
            // split at ~140 Hz (complementary one-pole, exact when the gains agree): the
            // outline above keeps the full attack lift and sustain shortening, the body
            // below takes only about a third of the decibels. punch stays (beater and the
            // low contour shelf live above the split), the sub stops being modulated.
            double transient = linear(sg.transientGainDB);
            double transientLow = linear(0.35 * sg.transientGainDB);
            for (uint32_t c = 0; c < channels; c++) {
                sg.transientLowLP[c] += p->transientLowAlpha * (y[c] - sg.transientLowLP[c]);
                double low = sg.transientLowLP[c];
                y[c] = low * transientLow + (y[c] - low) * transient;
            }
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
            // the dirt guard thins the added layer in crowded passages; pay its level
            // back on the body so the comparison is cleanliness, not loudness.
            double gain = linear(sg.expanderReductionDB) * p->makeup
                          * (1 + 0.16 * sg.detailCrowd * p->detailGain);
            double amount = amountStart + (amountEnd - amountStart) * (n + 1) / count;
            double detail[2];
            detailFrame(p, dry, channels, slowDB, detail);
            for (uint32_t c = 0; c < channels; c++) {
                double wet = y[c] * gain + detail[c];
                // the wet soft ceiling, then the declipper's rounding on top of it while flat tops
                // are actually being seen.
                // with the detail layer sounding, the ceiling share rises: regenerated partials
                // crest above the body, and their peaks must not hand the limiter a taller peak
                // than the dry sound had.
                // a tanh ceiling ridden constantly by dense, bass-heavy peaks is itself
                // saturation dirt; ease it there and let the limiter after the chain work.
                double ceilingShare = fmax(p->ceiling,
                                           p->detailGain > 0 ? 0.85 - 0.38 * dense : 0);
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
                 && isfinite(sg.detailSynthPower) && isfinite(sg.detailGainNow);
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
