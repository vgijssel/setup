"""Synthesise the Hedwig's Theme loop that plays while the toilet is occupied.

LICENSING, read this before copying the pattern elsewhere. "Hedwig's Theme" is John
Williams, 2001, and is in copyright. Nothing here is sampled: the audio is additive
synthesis driven by the note list below, so no third-party *sound recording* is
redistributed, but the *composition* still belongs to its publisher and this file is a
derivative work of it. That is a deliberate, eyes-open downgrade from the CC0 track it
replaced, and it is defensible only because the artefact is a fixture in a private
household. Do not ship it in anything distributed.

Writes hedwig-theme.wav at the speaker's own format (16 kHz mono 16-bit), so ESPHome never
resamples at playback time; make_music.sh wraps it into FLAC.

The loop is EXACTLY periodic, which the recording it replaced could not be. The whole
render is convolved with a synthetic hall impulse response and the tail that runs off the
end is wrapped back onto the head, so the reverb of the last bar is already decaying under
the first. There is no fade at either end and no seam to hide, which is why
toilet_screen.yaml can re-trigger it on a plain delay forever.

Regenerate with:
  uv run --with 'numpy==2.2.1' python toilet_screen/make_music.py
"""

import math
import wave

import numpy as np

RATE = 16000
EIGHTH = 0.21  # seconds; the theme is in 3/8 and this is its eighth note

# The melody, as (MIDI note, length in eighths). Four 16-eighth phrases: the two that open
# the theme, then the pair that answers them. 0 is a rest.
#
# Transcribed by ear into E minor. The harmonic oddity in P2 is not a typo -- the D and F
# naturals against the E minor drone are where the theme stops sounding like a lullaby.
P1 = [(71, 1), (76, 2), (79, 1), (78, 2), (76, 1), (83, 3), (81, 3), (78, 3)]
P2 = [(71, 1), (76, 2), (79, 1), (78, 2), (76, 1), (74, 3), (77, 3), (71, 3)]
P3 = [(71, 1), (76, 2), (79, 1), (78, 2), (76, 1), (83, 3), (86, 3), (85, 3)]
P4 = [(84, 2), (81, 1), (84, 2), (83, 1), (82, 2), (83, 1), (79, 3), (76, 4)]

STATEMENT = P1 + P2 + P3 + P4 + P1 + P2

# Three passes over the theme. The celesta level is identical in all three and only the
# accompaniment moves, because the loop point sits between the last pass and the first and
# a crescendo there would be audible as a jump. `pad` is the low string bed, `bass` the
# plucked root on each phrase.
PASSES = (
    {"pad": 0.00, "bass": 0.00, "shimmer": 0.00},
    {"pad": 0.26, "bass": 0.22, "shimmer": 0.00},
    {"pad": 0.14, "bass": 0.12, "shimmer": 0.30},
)

# One chord per 16-eighth phrase, as MIDI notes for the pad and the bass pluck. The theme
# barely modulates; this is a drone with one lift under P4.
EM = (40, 47, 52)
AM = (45, 52, 57)
PHRASE_CHORDS = (EM, EM, EM, AM, EM, EM)


def hz(note):
    return 440.0 * 2.0 ** ((note - 69) / 12.0)


def celesta(freq, dur, level):
    """A struck metal bar: fast attack, partials that decay faster the higher they are.

    The inharmonic upper partials (4.17, 5.43) are what separates a celesta from a sine
    with an envelope on it; they also run past this sample rate's comfort zone an octave
    up, which is why the shimmer voice is a plain octave instead.

    A real celesta rings far longer than this. The decays are cut to roughly 0.9 s because
    an eighth here is 0.21 s, so a 1.3 s decay leaves six notes of the melody sounding at
    once; through an 8 ohm micro speaker that is mud rather than shimmer. The hall reverb
    puts the tail back without smearing the pitches together.
    """
    n = int(RATE * (dur + 1.2))
    t = np.arange(n) / RATE
    out = np.zeros(n)
    for ratio, amp, decay in (
        (1.00, 1.00, 0.90),
        (2.00, 0.50, 0.66),
        (3.00, 0.22, 0.46),
        (4.17, 0.16, 0.32),
        (5.43, 0.09, 0.22),
    ):
        f = freq * ratio
        if f > RATE * 0.45:
            continue
        out += amp * np.exp(-t / decay) * np.sin(2.0 * math.pi * f * t)
    # 4 ms attack. Without it every note starts on a click, which at 16 kHz reads as a
    # tick rather than as a hammer.
    attack = np.minimum(1.0, t / 0.004)
    return out * attack * level


def pluck(freq, dur, level):
    """Low plucked string: a few harmonics, quick decay, no inharmonicity."""
    n = int(RATE * (dur + 0.9))
    t = np.arange(n) / RATE
    out = np.zeros(n)
    for k, decay in ((1, 1.10), (2, 0.70), (3, 0.45), (4, 0.30)):
        f = freq * k
        if f > RATE * 0.45:
            continue
        out += (1.0 / k) * np.exp(-t / decay) * np.sin(2.0 * math.pi * f * t)
    return out * np.minimum(1.0, t / 0.006) * level


def pad(freq, dur, level):
    """Bowed bed: a soft saw, slow in and out, slightly detuned against itself."""
    n = int(RATE * dur)
    t = np.arange(n) / RATE
    out = np.zeros(n)
    for k in range(1, 9):
        f = freq * k
        if f > RATE * 0.45:
            break
        for detune in (0.9985, 1.0015):
            out += (1.0 / (k * k)) * np.sin(2.0 * math.pi * f * detune * t + k)
    env = np.minimum(np.minimum(1.0, t / 0.9), np.minimum(1.0, (dur - t) / 0.9))
    return out * np.clip(env, 0.0, 1.0) * level


def add(buf, src, at):
    """Mix src into buf at sample offset `at`, wrapping past the end.

    Wrapping rather than clipping is what makes the loop seamless: the decay of the last
    note of the last pass lands underneath the first note of the first.
    """
    n = len(buf)
    at %= n
    head = min(len(src), n - at)
    buf[at : at + head] += src[:head]
    if head < len(src):
        add(buf, src[head:], 0)


def hall_ir(seconds=1.9, tau=0.52):
    """A synthetic hall: decaying noise plus a handful of early reflections.

    Smoothed with a short moving average so the high end rolls off; undamped noise sounds
    like tape hiss through a 2 W speaker rather than like stone.
    """
    n = int(RATE * seconds)
    rng = np.random.default_rng(20261221)
    ir = rng.standard_normal(n) * np.exp(-np.arange(n) / (RATE * tau))
    for delay_ms, amp in ((17, 0.45), (29, 0.33), (41, 0.26), (67, 0.18)):
        d = int(RATE * delay_ms / 1000.0)
        ir[d] += amp
    k = 5
    ir = np.convolve(ir, np.ones(k) / k, mode="same")
    ir[0] = 0.0  # the dry signal is mixed in separately
    return ir / np.sqrt(np.sum(ir * ir))


def convolve_circular(sig, ir):
    """FFT convolution with the tail wrapped onto the head, so the result still loops."""
    n = len(sig)
    size = 1 << (n + len(ir)).bit_length()
    wet = np.fft.irfft(np.fft.rfft(sig, size) * np.fft.rfft(ir, size), size)
    out = wet[:n].copy()
    tail = wet[n : n + len(ir)]
    out[: len(tail)] += tail
    return out


total_eighths = len(PASSES) * sum(d for _, d in STATEMENT)
total = int(RATE * total_eighths * EIGHTH)
dry = np.zeros(total)

cursor = 0  # in eighths, across the whole loop
for shape in PASSES:
    for note, length in STATEMENT:
        at = int(RATE * cursor * EIGHTH)
        dur = length * EIGHTH
        if note:
            add(dry, celesta(hz(note), dur, 0.30), at)
            if shape["shimmer"]:
                add(dry, celesta(hz(note + 12), dur, 0.30 * shape["shimmer"]), at)
        cursor += length

    # The accompaniment is laid down per phrase rather than per note: one bowed chord and
    # one plucked root every 16 eighths.
    phrase_start = cursor - sum(d for _, d in STATEMENT)
    for i, chord in enumerate(PHRASE_CHORDS):
        at = int(RATE * (phrase_start + i * 16) * EIGHTH)
        if shape["pad"]:
            for note in chord:
                add(dry, pad(hz(note), 16 * EIGHTH, shape["pad"] * 0.16), at)
        if shape["bass"]:
            add(dry, pluck(hz(chord[0] - 12), 16 * EIGHTH, shape["bass"] * 0.55), at)

mix = 0.74 * dry + 0.46 * convolve_circular(dry, hall_ir())

# Peak normalise rather than running ffmpeg's loudnorm. loudnorm is a dynamic filter, so
# it would treat the two ends of the file differently and reintroduce the seam this whole
# file exists to avoid.
mix *= 0.89 / np.max(np.abs(mix))

with wave.open("hedwig-theme.wav", "wb") as w:
    w.setnchannels(1)
    w.setsampwidth(2)
    w.setframerate(RATE)
    pcm = np.clip(mix * 32767.0, -32768, 32767).astype("<i2")
    w.writeframes(pcm.tobytes())

print(
    f"hedwig-theme.wav: {total / RATE:.2f} s, {len(PASSES)} passes, "
    f"{total_eighths} eighths at {EIGHTH} s"
)
