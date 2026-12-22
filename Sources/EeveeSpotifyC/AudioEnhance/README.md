# Audio enhancement

A fixed chain on Spotify's own sound, after the equalizer's bands and before its limiter, at one of four
strengths (weak, medium, strong, extra strong). It is set on the equalizer's page in eevee's settings,
Listening › Equalizer, and is off by default. Off, once the fade out has finished, the sound passes through
untouched: nothing runs and the output is not taken over for it. It only reaches sound playing on this
device; another device through Connect plays without it, since the chain sits in this device's output.

The aim is perceived realism over fidelity to the master: delicacy, fineness, density of overlapping
sounds and clarity -- the grain of each individual sound, depth, and the fine structure of reverb tails
-- the way a rain recording can feel more real than rain. The stronger strengths may therefore go past
the original (side tails lifted beyond what survived, band detail beyond the dry balance) on purpose;
judge it by whether it feels real, not by whether it matches the master. Against that, less of the worn, frayed
texture lossy coding leaves. That texture is not a lack of high frequencies -- at the free tier's bitrates
(about 96-160 kbps, which this chain is tuned for) the top end is not missing but replaced by quantization
noise, the side channel collapses toward mono, the 2-6 kHz presence roughens in dense passages, spectral
holes open, reverb tails fragment, and coding overshoot pushes peaks at the ceiling. So nothing here
generates harmonics or lifts the top end wholesale, and it is neither an upscale nor an equalizer tweak:
the sound is decomposed in the time domain (bands, attack against sustain, mid against side), each part is
treated, and the result is recomposed residual-blended against the dry sound. What the codec discarded
cannot be recovered; this only stops the damage from standing in front of what survived. At high bitrates
there is little damage to work on, so weak and medium stay close to the dry sound; extra strong is set
past the point of taste on purpose, so while comparing on the device the side effects have a findable
edge.

An earlier, gentler set of presets was measured against codec-degraded material and then turned down
until it barely moved 160-320 kbps sound -- and in listening the difference could not be told. These
presets are tuned the other way, for 96-160 kbps, where the measured damage is larger and stronger
treatment measured better: the caps roughly double, the presence bands and the side get stages of their
own, and a fourth strength is added. Saved strengths 1-3 keep their values.

## The chain

1. **Headroom** −3 dB into the chain. The makeup at the end pays most of it back, plus part of what the
   cuts remove on average -- deliberately not all of it, so a master already at the ceiling keeps some
   of the room instead of being handed straight back to the limiter. The level cost is a few tenths of
   a decibel at strong and extra strong (see the table notes); compare at matched volume.
2. **Per-band detail and roughness taming.** Five bands (1.2, 2.4, 4.8, 8, 12 kHz) each watch
   themselves (fast envelope 4 ms, slow average 90 ms), and each band's own fast/slow balance is its
   grain: a band attacking against its own average is lifted a little, a band sustaining is shortened a
   little -- only in dense passages, so quiet reverb tails are not chopped band by band -- so individual
   components (a synth partial stack, a hat, a pluck) keep their edges and their gaps instead of
   smearing into one mass. Against that, a band bursting far over its average -- where musical noise and
   chirps live -- is dipped instead (peaking, Q 1.1, capped, gain smoothed over 8 ms), gated down on
   broadband attacks so real transients keep their edge. Presence detail is gentler, so its grain does
   not turn to harshness; the top bands' is stronger, where the fine structure lives. Linked stereo, so
   the image stays put.
3. **Presence suppression.** The 2.4 and 4.8 kHz bands dip sooner and deeper than the others, and further
   while they stand proud of the whole sound in a dense passage -- that is the 2-6 kHz roughness that
   reads as a bad radio. It is gated by density, so a sparse vocal or a sustained synth keeps its
   presence. This is the time-domain form of the offline "2-6 kHz dynamic suppression in dense frames";
   offline it measured mixed, so it is capped and gated rather than always on, and it is not the point
   of the chain: separation and detail are.
4. **De-harsh and hole fill.** A 5.5 kHz high shelf pulled down only while the level above 4.5 kHz
   bursts over itself or stands proud of the whole, plus half as much again at 10 kHz. The other way, a
   top that is missing against the whole -- a hole the codec left -- is filled by the same shelf lifted
   a little, gated to sound that is neither bursting nor near silence, so it fills holes instead of
   lifting hiss. Otherwise only a small static part applies.
5. **Mud.** A 300 Hz peaking dip while 180-500 Hz stands proud of the whole: the overlap that hides the
   layers underneath.
6. **Separation and crest recovery.** Fast (3 ms) and slow (120 ms) envelopes of the linked stereo
   power; attacks are lifted a little, sustains shortened so overlapping sounds show their gaps -- the
   shortening mostly in dense passages, so quiet tails keep their length. In
   dense, loud passages -- where a limiter-squashed master and low-bitrate coding flatten the crest --
   the attack caps grow by the delimit factor (the gentle form of de-limiting; offline, de-limiting
   measured mixed, so it is gated to dense passages and capped), and a 120 Hz low shelf follows the
   attack so the kick's outline comes back with it.
7. **Image and side reconstruction.** Low frequencies mono (side high-passed at 120 Hz), the side's
   presence kept with a shelf on the side alone. On top of the static side gain, the side is lifted
   further only while it stands collapsed against the mid (joint stereo at low bitrates thins it until
   the overlaps go mono) or while the whole sound is quiet, where the reverb tails live; while quiet the
   side shelf itself also rises, so the tails keep their fine top, not just their level. Depth comes
   from the side and the tails, not from widening at full level, so the centre is not thinned.
8. **Downward expander**, very light: 80 ms envelope, gain smoothed over 60 ms, capped at 0.55 dB at
   medium, so the gaps between sounds get a little quieter without pumping.
9. **Soft ceiling and detection-limited declipping.** The wet path's peaks over a knee at 0.84 are
   rounded toward an asymptote of 0.96, by a share that grows with strength, so the makeup and attack
   lift do not hand the limiter a taller peak than the dry sound had. On top of that, while flat-topped
   near-full-scale peaks are actually detected (0.99 and over, flat for 3 frames -- measured loud
   masters sit there; pointed codec overshoot does not trip it), the rounding deepens. This is a causal,
   look-ahead-free stand-in for interpolation declipping, which cannot rebuild a peak it has not seen
   yet; it only softens peaks that were already flat, so it is insurance, not the main treatment. There
   is no oversampled true-peak stage: this is headroom management, not a −1 dBTP guarantee, and the
   limiter after the chain (3 ms look-ahead, −0.3 dBFS sample ceiling, 80 ms release while the
   enhancement is on) still has the last word.
10. **Residual blend.** The chain's output is mixed over the dry sound (wet 0.55 / 0.75 / 0.92 / 1.00),
    so no strength can move the sound further than that share of the chain's change; the fade in and out
    is the same mix moving between 0 and the preset's wet.

| | Weak | Medium | Strong | Extra strong |
|---|---|---|---|---|
| Roughness dip cap (presence ×1.4) | 1.0 dB | 1.7 dB | 2.6 dB | 4.0 dB |
| Presence-proud dip cap (extra, dense only) | 0.3 dB | 0.6 dB | 1.0 dB | 1.5 dB |
| Band detail dB/octave (attack / sustain cap) | 0.25 (0.18 / 0.22) | 0.45 (0.32 / 0.40) | 0.70 (0.50 / 0.65) | 1.05 (0.85 / 0.95) |
| De-harsh static / dynamic cap | −0.15 / 1.2 dB | −0.25 / 2.2 dB | −0.45 / 3.6 dB | −0.70 / 5.5 dB |
| Hole-fill lift cap | 0.15 dB | 0.35 dB | 0.65 dB | 1.05 dB |
| Mud dip cap | 0.8 dB | 1.4 dB | 2.2 dB | 3.2 dB |
| Attack dB/octave (cap, before delimit) | 0.12 (0.16) | 0.22 (0.27) | 0.35 (0.45) | 0.55 (0.70) |
| Delimit factor (dense passages) | 0 | 0.20 | 0.45 | 0.75 |
| Low-contour shelf cap | 0.10 dB | 0.20 dB | 0.35 dB | 0.50 dB |
| Sustain dB/octave (cap) | 0.40 (0.6) | 0.65 (0.9) | 0.90 (1.3) | 1.30 (1.9) |
| Side lift / side shelf | 0 / +0.30 dB | +0.2 / +0.60 dB | +0.5 / +1.10 dB | +1.0 / +1.80 dB |
| Collapsed-side boost cap | 0.3 dB | 0.7 dB | 1.3 dB | 2.1 dB |
| Quiet-tail side lift cap / tail shelf | 0.4 / +0.3 dB | 0.8 / +0.6 dB | 1.4 / +1.0 dB | 2.2 / +1.8 dB |
| Declip share (when detected) | 0.40 | 0.60 | 0.85 | 1.00 |
| Soft-ceiling share | 0.35 | 0.50 | 0.70 | 0.90 |
| Expander threshold / ratio / cap | −33 dBFS / 1.03 / 0.35 dB | −32 / 1.05 / 0.55 dB | −31 / 1.07 / 0.75 dB | −30 / 1.09 / 1.0 dB |
| Makeup | +3.20 dB | +3.38 dB | +3.60 dB | +3.82 dB |
| Wet (residual blend) | 0.55 | 0.75 | 0.92 | 1.00 |

The expander threshold is after the headroom. The limiter's slow trim still answers to the equalizer
curve's peak alone, so with the equalizer flat there is no trim and only the peaks are caught.

Local C verification (synthetic dense loud stereo, RMS −9.8 dBFS, peak 0.995, 48 kHz; the harness is
kept with the project's working files, not in this repo): off and post-fade-out passthrough are exact;
every strength stays finite with peak at or under 1.01 before the limiter (extra strong 0.97); the level
sits 0.1 / 0.3 / 0.5 / 0.7 dB under the dry sound from weak to extra strong, and 0.3 / 0.6 / 1.0 / 1.4 dB
under on the same material 34 dB quieter; the change against the dry sound grows −37.7 / −32.3 / −27.5 /
−23.9 dBFS RMS, so the strengths are graded and extra strong is unmistakable. Flat-topped peaks are
rounded (0.995 → 0.95 at extra strong) while pointed peaks just under the detector level are not
declipped. NaN/Inf input, mono, silence-then-resume, strength switching and 44.1 kHz all stay finite
and bounded. That is a measurement of bounds and grading, not of perceived improvement, which only
listening can settle; the offline decomposition this approximates (spectral smoothing, hole fill, side
reconstruction in the STFT domain) cannot be matched exactly in the time domain, and the approximations
are named where they are made.

## How it runs

The parameters ride in the equalizer's design (`EqualizerDesign.enhance`), so one triple buffer hands both
over and a rate change redesigns both; until the design matches the output's rate the sound passes as it
is, as with the equalizer. `EqualizerRun` runs the bands, then this chain, then the limiter, and the
limiter runs whenever the chain is sounding or fading, whether **Prevent clipping** is on or not — the
chain ends in it either way. Turning it on or off, or changing strength, fades over 30 ms: the amount in
or out, and the parameters between strengths. The render side never allocates, locks, logs or waits;
samples are sanitized and clamped, envelope and filter state is flushed out of the denormals, and a fault
that gets into the state clears it and silences that buffer. The dynamic sections get fresh coefficients
once per 32-frame step from the smoothed gains. Added latency is the filters' group delay (sub-millisecond
at the top, a few milliseconds at the bottom) plus the limiter's existing 3 ms look-ahead.

Bluetooth re-encoding happens after this chain, so what it cleans up is re-coded again on the way to the
headphones; that is unavoidable from inside the app.

## Silence and stream changes

A buffer marked silent, or another stream taking over, clears the envelopes, filters and smoothed gains
and drops the limiter's delayed tail (3 ms), as the equalizer already did; the next buffer crossfades back
into the delay. The envelopes are then primed from that buffer's level, so no gain fires on a song's first
buffer. Sound that is merely quiet, without the silence mark, decays through the envelopes as usual.

## Files

| File | What it does |
|---|---|
| `AudioEnhance.h/.m` | The core, plain C: the presets, the design for a rate, and the render side |
| `../Equalizer/Equalizer.h/.m` | Carries the parameters in its design and runs the chain before its limiter |
| `../include/EeveeEqualizer.h`, `../Equalizer/EeveeEqualizer.m` | The C API the Swift side calls, and the log |
| `../../EeveeSpotify/Player/AudioEnhance.swift` | The setting and the call |
| `../../EeveeSpotify/Player/EqualizerSettingsView.swift` | The toggle and strength picker, on the equalizer's page |

## Detail regeneration, per element

Filtering the waveform -- the chain above -- moves band magnitudes by decibels, and on a loud,
limited EDM master those moves sit under the dense signal's own masking threshold: measured
differences the ear could not tell, and on the device the chain alone read as an equalizer, not as
processing. A synthesized grain layer tried next (texture and event noise grains over the dry body)
read as crackle. And a generic detail layer still missed the point, because fineness is not one
thing: a kick's fineness is its beater contour, a sub's is its slow beating, a wobble's is teeth
that move with its LFO, a screech's is its friction, a riser's is its climb, noise's is its grain,
a glide's is its slide. So the strengths carry a detail-regeneration layer that reads each
component for what kind of element it is carrying, and generates that element's fine structure
again, locked to the component itself.

The sound is decomposed into 24 narrow components (35 Hz to 14 kHz, sub and kick fundamentals
included). Each component is read softly -- weights, not labels -- from its own behaviour:
attackness (fast envelope over slow), sustain, envelope-fluctuation depth, tonality against its
neighbours, and the whole sound's spectral-centroid trend. Then, per element:

- **Kick / 808 / donk / tom** (low, attacking): beater contour from a phase-shifted copy weighted
  by the attack, plus harmonic body.
- **Sub bass** (low, sustained): slow beating from micro-modulation sidebands, and a second
  harmonic that makes the sub read on small speakers.
- **Wobble / growl / Reese / FM bass** (bass, envelope fluctuating): harmonic companions swelled
  in phase with the detected LFO fluctuation itself, so the teeth move with the wobble.
- **Screech / lead / glide** (tonal mid/high): harmonic companions and sidebands, with extra
  detail while the centroid is moving.
- **White noise / scratch / riser / reverse cymbal / downlifter** (non-tonal high): decorrelated
  noise grain shaped by the component's own envelope and low-passed so it stays fine rather than
  crackling, lifted while the centroid trends up or down.
- **Bitcrush / granular texture** (micro-attacks inside sustained components): weighted up by
  their own fast/slow balance.

Harmonic companions are the component normalised by its own envelope, squared and cubed: new
partials at 2f and 3f of whatever partial stack is in the band, phase-locked and following its
envelope, tapered where they would land in the harsh top or alias. Quiet components are lifted
relative to loud ones before regeneration, so inner detail is not buried under the loud parts of
the same sound. Every gain in the layer is decided once for both ears (channel-linked readings, common
modulation phase, mostly-common noise grain), the LFO swell is smoothed and shallow, and the
breathing duck and AGC are slow: an earlier version decided gains per ear, modulated deep and
unsmoothed, ducked hard on every kick and threw a 140 ms ping-pong echo to the opposite ear,
and on the device that read as the image swaying left/right with a slow vu-vu / gwan-gwan in
the fine detail, and still not wrapping around. Envelopment instead comes from symmetric near
early reflections (7/13/19 ms, same gains both ears) and a Schroeder diffuse field (four damped
combs and two allpasses per ear, lengths offset between ears, gains identical) fed by the layer
and a touch of the dry body: late decorrelated energy of equal power at both ears, so the space
closes around the listener without anything alternating. The layer is AGC'd to a target RMS against the dry sound per strength
(0.10 / 0.17 / 0.25 / 0.38 before the residual blend), gated near silence, soft-shaped at about
twice its target RMS, and governed by the same residual blend and fade as the chain. The element
reading is heuristic -- overlapping elements in one component get a blend of recipes, and a glide
is read from centroid movement, not pitch tracking. Whether it reads as fineness and realism, or
as thickness and shimmer at the stronger strengths, is a listening judgement, not a measurement.
Extra strong is past the point of taste on purpose, so the edge is findable on the device.
