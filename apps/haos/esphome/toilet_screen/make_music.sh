#!/usr/bin/env bash
# Re-cut sauna-music.flac from the source album.
#
# "Calm Pill 11 - The Healing Lake" by Alaeddin Hallak, released CC0 1.0 (public domain
# dedication) at https://archive.org/details/CalmPills. CC0 is why this one was chosen over
# the many CC BY-NC albums alongside it: firmware carries no attribution notice, and an
# NC clause would be questionable in a fixture that is arguably part of a household.
#
# The source is a 60-minute, 148 MB mix. ffmpeg seeks it over HTTP range requests, so only
# the excerpt is transferred rather than the whole file.
#
# 16 kHz mono 16-bit is not a compromise forced by flash: it matches the speaker's own
# configured format, so ESPHome never resamples at playback time. The 8 ohm micro speaker
# cannot reproduce anything the lost bandwidth contained.
set -euo pipefail

START=${START:-00:15:00}
LENGTH=${LENGTH:-300} # seconds; the loop interval in toilet_screen.yaml must match
OUT=${OUT:-sauna-music.flac}

URL="https://archive.org/download/CalmPills/Uplifting_Pills_-_Calm_Pill_11_-_The_Healing_Lake_8BE609A8-7115-4273-8A1A-CE5738459E7A.mp3"

ffmpeg -hide_banner -loglevel error -y \
  -user_agent "esphome-toilet-screen/1.0" \
  -ss "${START}" -t "${LENGTH}" -i "${URL}" \
  -ac 1 -ar 16000 -sample_fmt s16 \
  -af "highpass=f=120,loudnorm=I=-16:TP=-1.5:LRA=9,afade=t=in:st=0:d=2.5,afade=t=out:st=$((LENGTH - 5)):d=5" \
  -c:a flac "${OUT}"

ls -lh "${OUT}"
