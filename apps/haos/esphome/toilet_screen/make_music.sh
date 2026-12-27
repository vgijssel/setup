#!/usr/bin/env bash
# Rebuild hedwig-theme.flac.
#
# Unlike the CC0 ambient track this replaced, there is no source recording to download:
# make_music.py synthesises the theme from a note list. See its docstring for the
# licensing position, which is weaker than the CC0 one and deliberately so.
#
# ffmpeg only containerises here. Everything that shapes the audio -- the 16 kHz mono
# 16-bit format the speaker is configured for, the level, the reverb, and the seamless loop
# point -- is done in Python, because every ffmpeg filter that could do the same job is
# dynamic and would treat the two ends of the file differently, which is exactly the seam
# the generator exists to avoid.
set -euo pipefail

OUT=${OUT:-hedwig-theme.flac}

uv run --with 'numpy==2.2.1' python make_music.py

# -compression_level 12 is the slowest and smallest setting; this runs by hand, not in CI,
# and every byte sits in a 32 MB flash the rest of the firmware also has to fit in.
ffmpeg -hide_banner -loglevel error -y \
  -i hedwig-theme.wav \
  -c:a flac -compression_level 12 "${OUT}"

rm -f hedwig-theme.wav
ls -lh "${OUT}"

# The clip length. `delay:` in the theme_loop script in toilet_screen.yaml must match it,
# or the loop either overlaps itself or leaves a silent gap.
ffprobe -v error -show_entries format=duration -of csv=p=0 "${OUT}"
