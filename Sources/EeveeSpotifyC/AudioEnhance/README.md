# Audio enhancement

A fixed chain on Spotify's own sound, after the equalizer's bands and before its limiter, at one of three
strengths (weak, medium, strong). It is set on the equalizer's page in eevee's settings, Listening ›
Equalizer, and is off by default. Off, once the fade out has finished, the sound passes through untouched:
nothing runs and the output is not taken over for it. It only reaches sound playing on this device; another
device through Connect plays without it, since the chain sits in this device's output.

The aim is delicacy, fineness, density of overlapping sounds and clarity, with less of the worn, frayed
texture lossy coding leaves. That texture is not a lack of high frequencies -- it is quantization noise
modulating frame to frame, spectral holes, pre-echo, a damaged side channel and fragmented reverb tails --
so nothing here generates harmonics or lifts the top end. An earlier version did exactly that (a parallel
exciter) and was replaced: added harmonics make the fraying worse, not better. Every dynamic stage here
only pulls down what bursts, stands proud or muddies; the rest is separation and image care. What was
discarded by the codec cannot be recovered by this chain, and at high bitrates there is little damage to
work on, so the strengths are deliberately conservative.

## The chain

1. **Headroom** −3 dB, made up again at the end (with a little extra for what the cuts remove on average,
   so turning it on doesn't drop the volume).
2. **Roughness taming.** Five bands (1.2, 2.4, 4.8, 8, 12 kHz) each watch themselves: when a band's fast
   envelope (4 ms) bursts over its own slow average (90 ms) -- where musical noise and chirps live -- that
   band is dipped a little (peaking, Q 1.1, capped, gain smoothed over 8 ms). A broadband attack gates the
   dips down, so real transients keep their edge. Linked stereo, so the image stays put.
3. **De-harsh.** A 5.5 kHz high shelf pulled down only while the level above 4.5 kHz bursts over itself or
   stands proud of the whole, plus half as much again at 10 kHz. Otherwise only a small static part
   applies, so it never simply darkens.
4. **Mud.** A 300 Hz peaking dip while 180–500 Hz stands proud of the whole: the overlap that hides the
   layers underneath.
5. **Separation.** Fast (3 ms) and slow (120 ms) envelopes of the linked stereo power; attacks are
   essentially untouched, sustains are shortened a little so overlapping sounds show their gaps.
6. **Image.** Low frequencies mono (side high-passed at 120 Hz), the side's presence kept with a small
   shelf on the side alone. No broadband widening: that thins the centre and invents a stage.
7. **Downward expander**, very light: 80 ms envelope, gain smoothed over 60 ms, capped at 1.5 dB at
   medium, so the gaps between sounds get a little quieter without pumping.
8. **Makeup**, then the equalizer's **limiter**: 3 ms look-ahead, −0.3 dBFS ceiling, 80 ms release while
   the enhancement is on (100 ms for the equalizer alone).

| | Weak | Medium | Strong |
|---|---|---|---|
| Roughness dip cap | 0.9 dB | 1.6 dB | 2.2 dB |
| De-harsh static / dynamic cap | −0.2 / 1.8 dB | −0.4 / 3.2 dB | −0.6 / 4.2 dB |
| Mud dip cap | 1.0 dB | 1.8 dB | 2.4 dB |
| Attack dB/octave (cap) | 0.15 (0.2) | 0.25 (0.3) | 0.35 (0.5) |
| Sustain dB/octave (cap) | 0.5 (0.7) | 0.9 (1.2) | 1.2 (1.7) |
| Side lift / side shelf | +0.15 / +0.5 dB | +0.25 / +0.9 dB | +0.35 / +1.2 dB |
| Expander threshold / ratio / cap | −30 dBFS / 1.08 / 0.8 dB | −28 dBFS / 1.12 / 1.5 dB | −26 dBFS / 1.16 / 2.2 dB |
| Makeup | +3.3 dB | +3.7 dB | +3.9 dB |

The expander threshold is after the headroom. The limiter's slow trim still answers to the equalizer
curve's peak alone, so with the equalizer flat there is no trim and only the peaks are caught.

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
headphones; that is unavoidable from inside the app and is one reason the strengths stay conservative.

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
