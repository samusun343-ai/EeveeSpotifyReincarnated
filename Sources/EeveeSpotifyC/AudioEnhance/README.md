# Audio enhancement

A fixed chain on Spotify's own sound, after the equalizer's bands and before its limiter, at one of three
strengths (weak, medium, strong). It is set on the equalizer's page in eevee's settings, Listening ›
Equalizer, and is off by default. Off, once the fade out has finished, the sound passes through untouched:
nothing runs and the output is not taken over for it. It only reaches sound playing on this device; another
device through Connect plays without it, since the chain sits in this device's output.

The parameters come from a listening test done offline; this is the same chain in real time, with state kept
across buffers and every coefficient designed for the output's rate.

## The chain

1. **Headroom** −6 dB.
2. **Transient emphasis / sustain shortening.** Fast (3 ms) and slow (120 ms) envelopes of the linked stereo
   power; how far the fast one stands over the slow one, in octaves, becomes a gain — up on attacks, down
   through sustains — smoothed over 2 ms.
3. **Harmonic exciter**, in parallel at a low mix: high-pass, `tanh` drive, the same high-pass again, so
   only the harmonics made of the high frequencies are added back.
4. **M/S**: the side channel high-passed (low frequencies mono) and lifted a little above the crossover.
5. **Downward expander** on the whole level: 80 ms envelope, gain smoothed over 60 ms, capped, so it
   doesn't pump.
6. **Makeup** +6 dB, then the equalizer's **limiter**: 3 ms look-ahead, −0.3 dBFS ceiling, 80 ms release
   while the enhancement is on (100 ms for the equalizer alone).

| | Weak | Medium | Strong |
|---|---|---|---|
| Attack dB/octave (cap) | 1.2 (1.5) | 2.6 (3.0) | 4.0 (4.5) |
| Sustain dB/octave (cap) | 0.6 (0.8) | 1.2 (1.8) | 2.0 (3.0) |
| Exciter high-pass / drive / mix | 3.5 kHz / 2.0 / −27 dB | 3 kHz / 3.0 / −22 dB | 2.5 kHz / 4.0 / −17.5 dB |
| Low-frequency mono below / side lift | 100 Hz / +0.3 dB | 120 Hz / +0.7 dB | 150 Hz / +1.2 dB |
| Expander threshold / ratio / cap | −21 dBFS / 1.15 / 2 dB | −19.5 dBFS / 1.3 / 4 dB | −18 dBFS / 1.5 / 6 dB |

The expander threshold is after the headroom. The makeup is what the offline test did by matching loudness
afterwards, done here as a fixed +6 dB into the limiter, so turning it on doesn't drop the volume; the
limiter catches what the boosts push over. The limiter's slow trim still answers to the equalizer curve's
peak alone, so with the equalizer flat there is no trim and only the peaks are caught.

## How it runs

The parameters ride in the equalizer's design (`EqualizerDesign.enhance`), so one triple buffer hands both
over and a rate change redesigns both; until the design matches the output's rate the sound passes as it
is, as with the equalizer. `EqualizerRun` runs the bands, then this chain, then the limiter, and the
limiter runs whenever the chain is sounding or fading, whether **Prevent clipping** is on or not — the
chain ends in it either way. Turning it on or off, or changing strength, fades over 30 ms: the amount in
or out, and the parameters between strengths. The render side never allocates, locks, logs or waits;
samples are sanitized and clamped, envelope and filter state is flushed out of the denormals, and a fault
that gets into the state clears it and silences that buffer.

The exciter is not oversampled. Its mix is low (−27 to −17.5 dB) and its input is already high-passed, so
the harmonics that fold back sit near Nyquist at that mix; oversampling the branch would cost a pair of
half-band filters, their delay against the dry sound in parallel, and render-thread CPU, for aliasing
below the branch's own level. If strong sounds harsh on device, this is the first thing to revisit.

## Silence and stream changes

A buffer marked silent, or another stream taking over, clears the envelopes, filters and smoothed gains
and drops the limiter's delayed tail (3 ms), as the equalizer already did; the next buffer crossfades back
into the delay. The envelopes are then primed from that buffer's level, so no attack gain fires on a
song's first buffer. Sound that is merely quiet, without the silence mark, decays through the envelopes
as usual: the expander settles at its cap and the limiter lets go over its release.

## Files

| File | What it does |
|---|---|
| `AudioEnhance.h/.m` | The core, plain C: the presets, the design for a rate, and the render side |
| `../Equalizer/Equalizer.h/.m` | Carries the parameters in its design and runs the chain before its limiter |
| `../include/EeveeEqualizer.h`, `../Equalizer/EeveeEqualizer.m` | The C API the Swift side calls, and the log |
| `../../EeveeSpotify/Player/AudioEnhance.swift` | The setting and the call |
| `../../EeveeSpotify/Player/EqualizerSettingsView.swift` | The toggle and strength picker, on the equalizer's page |
