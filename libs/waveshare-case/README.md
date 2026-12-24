# Waveshare `ESP32-P4` wall case

A two-part wall mount for the Waveshare `ESP32-P4-WIFI6-Touch-LCD-4B`, sized for a standard
European flush-mount box. The screen stays visible; the buttons and both USB-C ports sit
inside the case.

The source of truth is `src/waveshare-p4-case.json`, a SolidCraft command script. It is the
parametric recipe, not a mesh, so every artifact in `dist/` is derived and none of it is
committed.

## The module

Taken from the dimension drawing on the
[Waveshare wiki](https://docs.waveshare.com/ESP32-P4-WIFI6-Touch-LCD-4B#dimensions), which
publishes the numbers only as an image:

| Property | Value |
| --- | --- |
| Outline | 86.50 x 86.50 mm |
| Thickness | 14.00 mm, the variant without the relay base |
| Active area | 71.93 x 71.93 mm, centred on the front |
| Buttons and both USB-C ports | one side edge |

The module ships inside its own plastic enclosure, so these are finished outside dimensions
rather than bare board dimensions. No feature in this model is cut to match an individual
port, so the exact position of each port along that edge does not matter.

## The two parts

`Plate` screws to the flush-mount box through two counterbored holes on a 60 mm pitch. Four
pads hold the module clear of the connectors on its back, and the open centre passes the
wiring.

`Shell` is the bezel. The module drops in from behind and seats against the inside of the
front face, which leaves about 2 mm of the black glass border showing around the active area.

### Mounting and removal

A 45-degree cleat across the top of the plate carries the weight. Place the shell about 8 mm
high, drop it down, and the ramp wedges it against the wall. Two M3 countersunk screws low on
the left and right edges then stop it lifting. To take it off, undo those two screws, lift,
and pull away.

The screws sit on the side edges rather than the bottom because the shell sweeps 8 mm down
over the plate as it seats, so the plate cannot reach into the bottom wall's travel. The test
suite asserts that clearance.

### Orientation and power

**The port edge faces up.** That fixes the screen rotation to set in firmware.

The 10 mm chin along that edge is the room a low-profile right-angle USB-C plug needs, with
the cable then routed back into the box through the open top of the plate. The chin also
houses the cleat, so it cannot shrink to nothing: a `chin` of 0 fails to rebuild.

Powering the panel through the 2.0 mm expansion header on the back instead would free that
space, at the cost of a redesigned catch.

## Fasteners

- 2 x the flush-mount box's own M3.5 screws, through 4.3 mm clearance holes with a 7.6 mm by
  2.0 mm counterbore
- 2 x M3 by 10 mm countersunk, into 2.5 mm pilot holes in the plate's side edges

## Targets

```bash
moon run waveshare-case:test    # replay the script and assert the measured geometry
moon run waveshare-case:build   # write the artifacts to dist/
```

`build` produces three files:

| File | Use |
| --- | --- |
| `waveshare-p4-case.sc` | Open in SolidCraft to carry the design on |
| `waveshare-p4-case.3mf` | Mesh, for a slicer |
| `waveshare-p4-case.step` | Boundary representation, for other CAD |

Prefer the `.sc` for printing. It restores the parameters, the feature timeline and both
print-face marks, so **Send to Slicer** lays each body on the right face. The `.3mf` that
`build` writes comes out as the bodies lie in the model, because the `--out` flag does not
apply the print faces.

## Printing

Both parts print without support in the orientations the script marks: the shell on its bezel
face, the plate on its wall side. The steepest overhangs are the 45-degree cleat ramps. The
only bridges are the short ones over the side screw holes and the counterbore ledges.

The fit between the parts depends on holding roughly 0.4 mm clearances. If a first print comes
out tight or loose, change `cl_clear` for the ramp, or `fit` and `pl_gap` for the lateral fit,
rather than scaling in the slicer.

## Changing the model

Parameters live in the first 39 commands of the script. To try a value without editing:

```bash
solidcraft-cli eval src/waveshare-p4-case.json --param chin=14mm
```

Run `moon run waveshare-case:test` afterwards. The expected volumes in `tests/model.bats` were
computed by hand from the module drawing and then matched against the measured values, so they
pin the geometry rather than record whatever the model happened to produce. Changing the design
on purpose means updating those numbers along with it.

### Why the script uses the command API

SolidCraft can also export a timeline as JSON, but that form serializes each feature against a
specific design format version and replays only on a build that reads it. This script calls the
public `solid.*` commands instead, which survives a `solidcraft-cli` upgrade. Version 0.70.0 still changed
behaviour under it: an unscoped `join` extrude started picking up every body it touched, which
merged the two parts and silently dropped both pilot holes. Every combining feature here names
its `targets` for that reason, and `tests/model.bats` is what catches the next such change.
