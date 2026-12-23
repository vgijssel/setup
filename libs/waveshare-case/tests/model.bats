#!/usr/bin/env bats
#
# Replay the command script and assert the geometry it produces. Every expected number below
# was computed by hand from the module drawing before the model was built, and matched the
# measured value, so a mismatch here means the model moved, not that the tolerance is wrong.

setup() {
  SCRIPT="src/waveshare-p4-case.json"
  OUT="$BATS_TEST_TMPDIR/measure.json"
}

# One replay feeds every assertion; running it per test would cost ~2 s each.
replay() {
  if [ ! -f "$OUT" ]; then
    solidcraft-cli eval "$SCRIPT" --json-out "$OUT" --quiet
  fi
}

@test "script replays with no failed feature" {
  run solidcraft-cli eval "$SCRIPT" --json-out "$OUT" --quiet
  [ "$status" -eq 0 ]
  # eval exits 0 and still reports a broken feature, so read the timeline rather than $status.
  run jq -r '[.timeline[] | select(.error != null)] | length' "$OUT"
  [ "$output" = "0" ]
}

@test "builds exactly the two parts, named" {
  replay
  run jq -r '.body_count' "$OUT"
  [ "$output" = "2" ]
  run jq -r '[.bodies[].name] | sort | join(",")' "$OUT"
  [ "$output" = "Plate,Shell" ]
}

@test "total volume matches the computed geometry" {
  replay
  # 67616.84 mm3. A tolerance of 1 mm3 (15 ppm) absorbs kernel noise between CLI releases
  # while still catching the smallest real feature: a pilot hole removes 49 mm3.
  run jq -r 'if (.total.volume_mm3 - 67616.84 | fabs) < 1 then "ok" else "got \(.total.volume_mm3)" end' "$OUT"
  [ "$output" = "ok" ]
}

@test "each part has its expected volume" {
  replay
  run jq -r '.bodies[] | select(.name == "Shell") | if (.volume_mm3 - 47553.48 | fabs) < 1 then "ok" else "got \(.volume_mm3)" end' "$OUT"
  [ "$output" = "ok" ]
  run jq -r '.bodies[] | select(.name == "Plate") | if (.volume_mm3 - 20063.36 | fabs) < 1 then "ok" else "got \(.volume_mm3)" end' "$OUT"
  [ "$output" = "ok" ]
}

@test "face count is unchanged" {
  replay
  # A fillet or chamfer that stops chaining the whole perimeter shows up here and nowhere else:
  # it barely moves the volume.
  run jq -r '.total.faces' "$OUT"
  [ "$output" = "93" ]
}

@test "every sketch is fully constrained" {
  replay
  run jq -r '[.sketches[] | select(.dof != 0)] | length' "$OUT"
  [ "$output" = "0" ]
}

@test "shell outline and depth hold the module" {
  replay
  # 96.3 x 106.3 x 22.5 mm: the 86.5 mm module plus the fit, the frame and the 10 mm chin.
  run jq -r '.bodies[] | select(.name == "Shell") | .bbox | "\(.max[0] - .min[0] | round) \(.max[1] - .min[1] | round) \(.max[2] - .min[2] | round)"' "$OUT"
  [ "$output" = "96 106 23" ]
}

@test "plate clears the shell during the slide-down travel" {
  replay
  # The shell is placed 8 mm high and dropped onto the cleat, so its rear rim sweeps the plate.
  # The plate therefore must stop short of the cavity floor by at least that travel. Its lower
  # edge sits at y = -35 against a cavity floor at y = -43.65, giving 8.65 mm.
  run jq -r '.bodies[] | select(.name == "Plate") | if .bbox.min[1] >= -35.01 then "ok" else "plate reaches \(.bbox.min[1])" end' "$OUT"
  [ "$output" = "ok" ]
}

@test "module envelope does not foul either part" {
  replay
  # The cleat ramps are the one place the two parts come close. Cutting the exact 86.5 x 86.5
  # x 14 mm envelope out of both must remove nothing; anything else means the module cannot
  # seat. Built as a separate script so the committed source stays free of test scaffolding.
  local probe="$BATS_TEST_TMPDIR/probe.json"
  jq '.commands += [{
        "command": "solid.box",
        "params": {
          "name": "ModuleChk", "operation": "cut", "targets": ["Shell", "Plate"],
          "length": "mod_w", "width": "mod_h", "height": "mod_t",
          "center": ["0", "0", "plate_t + pad_h + mod_t/2"]
        }
      }]' "$SCRIPT" > "$probe"

  run solidcraft-cli eval "$probe" --json-out "$BATS_TEST_TMPDIR/probe-measure.json" --quiet
  [ "$status" -eq 0 ]
  run jq -r 'if (.total.volume_mm3 - 67616.84 | fabs) < 1 then "ok" else "envelope removed \(67616.84 - .total.volume_mm3) mm3" end' "$BATS_TEST_TMPDIR/probe-measure.json"
  [ "$output" = "ok" ]
}
