"""Draw the drifting sparkle sprites, pre-rotated.

Replaces the falling-leaf sprites. The reason for baking the animation into static frames
is unchanged. LVGL's PPA draw unit refuses any image task that is rotated, scaled, or
carries alpha, so a runtime transform costs ~15 ms of a ~54 ms frame in the software
resampler. The angle becomes an `lv_image_set_src` call instead of a resample.

Four shapes x two sizes x sixteen frames, which is the same 128 sprites the leaves needed,
so the firmware size and the compile time do not move:

  glint  a four-pointed gold sparkle            frames are rotation
  star   a six-pointed moon-silver star         frames are rotation
  ember  a soft amber orb                       frames are a twinkle, see below
  wisp   a violet spark with a tail             frames are rotation

For `ember` a rotation would be invisible, so its sixteen frames are a brightness and
radius pulse instead. The animation lambda does not know the difference: it already walks
the frame index with a per-sprite rate, which for an ember reads as a twinkle and for the
others as a tumble.

Unlike the leaves these sprites are LIGHT SOURCES, so every one carries a wide, faint
halo. That makes the opaque-sprite variant the leaf generator used to emit pointless
rather than merely unprofitable: flattening a halo onto the page colour paints a visible
square of background wherever two sparkles cross, and the measured gain was only ~8%
because the redrawn area dominates rather than the blend.

Emits, for every shape x size x frame:
  spark-<shape>-<size>-<NN>.png   the sprite
  sparkles_images.yaml            the ESPHome `image:` list
  sparkle_frames.txt              the frame table to paste into the animation lambda

Supersampled 4x and reduced. Every taper is geometry rather than alpha, so the narrow tip
of a ray fades by being averaged against transparent background on the way down, which
costs nothing and never leaves a hard edge.

Regenerate with:
  uv run --with 'pillow==11.1.0' python toilet_screen/make_sparkles.py
"""

import math

from PIL import Image, ImageDraw

SS = 4  # supersample factor
FRAMES = 16  # rotation steps, 22.5 degrees apart; or twinkle phases for the ember

# Two sizes stand in for the depth that runtime scaling used to provide. The same footprint
# the leaves had, which is not a coincidence: a sprite made mostly of thin rays and a faint
# halo covers far less of its bounding box than a solid leaf did, so at the leaves' 34/50 it
# looked sparse on a 720x720 panel and these were sized up until a mock of the page read the
# way the leaf version did. The dirty rectangle, and so the frame cost, follows the bounding
# box rather than the ink, which is the reason not to go further.
SIZES = (34, 52)

# core, ray, halo, rotational symmetry. The palette is a deep-indigo night with gold,
# moonlight, and spell-violet in it; `main_page`'s bg_color in toilet_screen.yaml is chosen
# to sit under these.
#
# The symmetry is why the sixteen frames of a glint span 90 degrees rather than 360: a
# four-pointed star looks identical every quarter turn, so sweeping the full circle would
# spend twelve of the sixteen sprites on duplicates. Each shape therefore sweeps
# 360/symmetry, which also means a given spin rate turns a six-pointed star more slowly
# than a wisp. That is a feature -- the heavier shapes read as heavier -- and the animation
# lambda needs to know nothing about it, because it only ever walks the frame index.
SHAPES = {
    "glint": ((255, 250, 235), (255, 214, 122), (255, 168, 58), 4),
    "star": ((255, 255, 255), (226, 234, 255), (142, 176, 255), 6),
    "ember": ((255, 228, 172), (255, 196, 110), (255, 138, 40), 1),
    "wisp": ((246, 236, 255), (203, 162, 255), (138, 88, 230), 1),
}

# Image paths in the generated list are resolved relative to the main config file, which
# sits one level up from this directory.
ASSET_PREFIX = "toilet_screen/"


def halo(d, cx, cy, radius, rgb, peak, falloff):
    """A radial glow, drawn as concentric discs from the outside in.

    ImageDraw on an RGBA image REPLACES pixels rather than compositing, so painting
    largest-first with a rising alpha builds the ramp directly; compositing each ring would
    need a separate layer per step for the same result.
    """
    steps = 36
    for i in range(steps, 0, -1):
        t = i / steps
        alpha = int(peak * (1.0 - t) ** falloff)
        if alpha <= 0:
            continue
        r = radius * t
        d.ellipse((cx - r, cy - r, cx + r, cy + r), fill=rgb + (alpha,))


def rays(d, cx, cy, count, angle0, length, halfwidth, rgb):
    """`count` needles radiating from the centre, evenly spaced.

    Each needle is a kite: centre, a shoulder either side at 28% of the way out, and the
    tip. Full alpha throughout -- the fade comes from the tip being sub-pixel after the
    4x reduction.
    """
    for k in range(count):
        a = angle0 + 2.0 * math.pi * k / count
        ca, sa = math.cos(a), math.sin(a)
        d.polygon(
            [
                (cx, cy),
                (
                    cx + 0.28 * length * ca - halfwidth * sa,
                    cy + 0.28 * length * sa + halfwidth * ca,
                ),
                (cx + length * ca, cy + length * sa),
                (
                    cx + 0.28 * length * ca + halfwidth * sa,
                    cy + 0.28 * length * sa - halfwidth * ca,
                ),
            ],
            fill=rgb + (255,),
        )


def render(shape, size, frame):
    canvas = size * SS
    img = Image.new("RGBA", (canvas, canvas), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    core, ray, glow, symmetry = SHAPES[shape]
    c = canvas / 2.0
    # 0.48 keeps every ray inside the inscribed circle, so no frame clips a tip.
    reach = canvas * 0.48
    angle = 2.0 * math.pi * frame / (FRAMES * symmetry)

    if shape == "ember":
        # A smooth cycle rather than a ramp: frame 15 sits next to frame 0, so a sprite
        # whose phase wraps does not jump. The orb has no rays to carry it, so the pulse
        # has to swing the halo wide and bright or it disappears against the page.
        pulse = 0.5 + 0.5 * math.cos(2.0 * math.pi * frame / FRAMES)
        halo(d, c, c, reach * (0.86 + 0.14 * pulse), glow, 190, 1.9)
        halo(d, c, c, reach * (0.46 + 0.12 * pulse), ray, 225, 1.5)
        r = reach * (0.20 + 0.07 * pulse)
        d.ellipse((c - r, c - r, c + r, c + r), fill=core + (int(185 + 70 * pulse),))
        return img.resize((size, size), Image.LANCZOS)

    halo(d, c, c, reach * 0.74, glow, 120, 2.6)

    if shape == "glint":
        rays(d, c, c, 4, angle, reach, canvas * 0.030, ray)
        # Short enough that the sprite still reads as four-pointed rather than eight.
        rays(d, c, c, 4, angle + math.pi / 4.0, reach * 0.30, canvas * 0.020, ray)
    elif shape == "star":
        rays(d, c, c, 6, angle, reach * 0.92, canvas * 0.034, ray)
    elif shape == "wisp":
        # Asymmetric on purpose: one long ray is the tail, the short one opposite it is the
        # head, so the sprite reads as moving even while it is stationary.
        rays(d, c, c, 1, angle, reach, canvas * 0.028, ray)
        rays(d, c, c, 1, angle + math.pi, reach * 0.34, canvas * 0.040, ray)

    r = reach * 0.15
    d.ellipse((c - r, c - r, c + r, c + r), fill=core + (255,))
    return img.resize((size, size), Image.LANCZOS)


images = []
table = []
for shape in SHAPES:
    for size in SIZES:
        row = []
        for frame in range(FRAMES):
            ident = f"spark_{shape}_{size}_{frame:02d}"
            name = f"spark-{shape}-{size}-{frame:02d}.png"
            render(shape, size, frame).save(name)
            images.append(
                f"  - id: {ident}\n"
                f"    file: {ASSET_PREFIX}{name}\n"
                f"    type: RGB565\n"
                f"    transparency: alpha_channel\n"
            )
            row.append(ident)
        table.append(row)

with open("sparkles_images.yaml", "w") as f:
    f.write(
        "# GENERATED by make_sparkles.py -- do not edit. One entry per shape/size/frame.\n"
    )
    f.writelines(images)

with open("sparkle_frames.txt", "w") as f:
    f.write(
        f"          // GENERATED by make_sparkles.py: {len(table)} kinds x {FRAMES}\n"
    )
    f.write(f"          static const int KINDS = {len(table)};\n")
    f.write(f"          static const int FRAMES = {FRAMES};\n")
    f.write("          static image::Image *const FRAMES_ALPHA[KINDS][FRAMES] = {\n")
    for row in table:
        f.write("              {")
        f.write(", ".join(f"id({i})" for i in row))
        f.write("},\n")
    f.write("          };\n")

print(f"{len(images)} sprites, {len(table)} kinds x {FRAMES} frames")
