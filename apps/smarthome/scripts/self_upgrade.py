#!/usr/bin/env python3
"""Point the HAOS guest at the artifact libs/haos-image publishes -- NAME INCLUDED.

Writes six fields across two bundles: the VirtualMachineImage's `metadata.name`, description,
`backingImageName`, `displayName`, `url` and `checksum` in src/haos-image, and the boot disk's
`imageId` and `storageClassName` in src/haos-vm. It does NOT commit, branch, or open a pull
request: `release:self_upgrade` depends on this task and on apps/secret's equivalent, and does the
git work once so every pin lands in ONE commit on ONE pull request. Splitting the write from the
commit is what lets a second consumer be added by writing a script, rather than by teaching the
release tooling about it.

There is ONE code path, and it runs in CI. An earlier revision had a second, `--check`, which
re-derived the name from the manifest and asserted rather than wrote; it existed because the writer
was held out of CI, and a writer held out of CI needs an assertion to stand in for it. Letting the
writer itself run is strictly stronger: it recomputes the same derivation from the same inputs and
then makes the file agree, so there is no assertion to keep in step with the derivation, and a
hand-edited field is corrected rather than merely reported. It is cached on those inputs, so the
steady state costs nothing.

─── WHY THE NAME IS DERIVED AND NOT HAND-WRITTEN ──────────────────────────────────────────────
This script used to rewrite `url` and `checksum` only, and that wedged the guest for five days.
`spec.url` is IMMUTABLE. Repointing it under an unchanged `metadata.name` is not an upgrade, it is
an illegal patch, and Harvester says so:

    cannot patch "haos-18-2" with kind VirtualMachineImage: admission webhook
    "validator.harvesterhci.io" denied the request: url cannot be modified

Fleet then sat in `ErrApplied` while the live image kept the OLD url -- upstream's `.qcow2.xz`,
which Longhorn cannot parse -- and so imported to `progress: 99` with `virtualSize: 0`. The boot
volume stayed `attaching` on `WaitForBackingImage` and the VM stayed in `Scheduling`. Every part
of that failure was silent except the one bundle condition.

So the name is a FUNCTION of the immutable fields. Any change to `url` or `checksum` necessarily
produces a different object name, which makes the illegal patch unrepresentable: a new image is a
SIBLING, created beside the old one, and Harvester's immutability is never tested. Deriving the
name from the version alone would NOT be enough -- the url also carries the host and the
release-please tag, and the failure above changed the host while the version stood still.

The version slug stays in the name so a human reading the Harvester UI can still tell which Home
Assistant release an image is; the digest is what makes it correct.
───────────────────────────────────────────────────────────────────────────────────────────────

WHY THE URL CANNOT BE HARDCODED HERE. It is built from the release-please tag, which is
`<component><tag-separator><version>` -- all three of which live in release-please-config.json.
libs/haos-image derives it there and writes it to dist/pin.json as a build output; this reads that
file. Re-deriving it here would be a second place to get the tag format wrong, and the format is
load-bearing: with release-please's default `@` separator the URL carries a percent-encoded
`haos-image%4018.2.0`.

WHY THE CHECKSUM COMES FROM THE SAME FILE. Harvester validates the downloaded image against
`spec.checksum`, so the value has to describe the exact bytes that were published. Only the build
has seen them. Computing it here would mean downloading a gibibyte to learn something the build
already knew. It is a SHA512 -- see CHECKSUM_RE, which refuses anything Longhorn would.

WHY BOTH BUNDLES ARE WRITTEN TOGETHER. The per-image StorageClass is named after the image, and
the VM's `volumeClaimTemplates` annotation names that class. Leaving the VM behind is not a
cosmetic drift: Harvester's VM validator rejects a guest whose template names a class that does
not exist (`failed to get storage class ...`), so a cold start into a repository where only the
image moved would not come up at all. Rewriting it is safe for a RUNNING guest because
`createPVCsFromAnnotation` only acts `if apierrors.IsNotFound(err)` -- the annotation is inert
once the PVC exists, so this never disturbs a live boot disk. It describes the next cold start.

A MISSING pin.json IS AN ERROR, not a skip. This task declares a dependency on haos-image:build, so
the file is either there or the dependency is broken -- and silently leaving a stale URL in place is
precisely the failure this exists to prevent.
"""

from __future__ import annotations

import hashlib
import json
import re
import sys
from pathlib import Path

PROJECT = Path(__file__).resolve().parent.parent
REPO_ROOT = PROJECT.parents[1]
IMAGE_MANIFEST = PROJECT / "src" / "haos-image" / "virtualmachineimage-haos.yaml"
VM_MANIFEST = PROJECT / "src" / "haos-vm" / "virtualmachine-haos.yaml"
PIN = REPO_ROOT / "libs" / "haos-image" / "dist" / "pin.json"

NAMESPACE = "haos"

# Short enough to read aloud, long enough that a collision is not a concern across the handful of
# HAOS releases this repository ever pins. It is a cache-busting discriminator, not a security
# boundary -- `checksum` is what actually validates the bytes.
DIGEST_LENGTH = 8

# Upstream's own asset filename, which the published `url` ends with. This is what lets the check
# path recover the version WITHOUT dist/pin.json: everything the name is derived from is present
# in the manifest itself, so the derivation can be re-verified offline. Two-part and nothing else,
# matching the shape _versions.py enforces -- `18.5.rc1` is not a thing that can be pinned.
ASSET_RE = re.compile(r"/haos_ova-(\d+\.\d+)\.qcow2$")

# A SHA512 and nothing else. Harvester hands `spec.checksum` straight to the Longhorn BackingImage,
# and longhorn-manager's webhook takes a 128-character hex digest or an empty string -- probed
# against the live v1.12.2 webhook, which rejects 64 and 127 characters alike with
# `invalid checksum <value>`. Harvester does NOT check the format, so a wrong one is accepted by
# the API and refused a layer down: the image stays `Initialized=False`, no BackingImage is ever
# created, and the only sign is a condition on the image. A SHA256 pinned here did exactly that on
# 2026-12-01, which is why the shape is asserted before anything is written rather than after
# Harvester has been asked to store it.
CHECKSUM_RE = re.compile(r"\A[0-9a-f]{128}\Z")


class ManifestError(RuntimeError):
    """A manifest or the pin does not have the shape this script requires."""


# --- the derivation ---------------------------------------------------------------------------


def identity(url: str, checksum: str) -> dict[str, str]:
    """Every derived field, from the two immutable ones. The whole contract lives here.

    The digest covers BOTH immutable fields. `url` alone would be enough for every failure seen so
    far, but `checksum` is immutable too, so an identity that ignored it could still describe two
    different objects under one name.
    """
    match = ASSET_RE.search(url)
    if not match:
        raise ManifestError(
            f"cannot read a Home Assistant version out of {url!r}.\n"
            "  The url must end in /haos_ova-<major>.<minor>.qcow2, which is upstream's own\n"
            "  filename minus the .xz. The name is derived from it, so an unrecognised url\n"
            "  cannot be named."
        )
    if not CHECKSUM_RE.match(checksum):
        raise ManifestError(
            f"{checksum!r} is not a SHA512.\n"
            "  Longhorn's BackingImage validator takes 128 lowercase hex characters and refuses\n"
            "  anything else, so pinning this would leave the image at Initialized=False with no\n"
            "  backing image and no error anywhere a human looks. haos-image:build writes the\n"
            "  digest as `sha512` in dist/pin.json; a stale pin.json from an older build still\n"
            "  carrying `sha256` is the likely cause -- delete libs/haos-image/dist/pin.json and\n"
            "  re-run `moon run haos-image:build`."
        )
    upstream = match.group(1)
    digest = hashlib.sha256(f"{url}\n{checksum}".encode()).hexdigest()[:DIGEST_LENGTH]

    # Dots are legal in a DNS subdomain but not in the `imageDisplayName` LABEL Harvester derives
    # from displayName, so the name slug uses dashes. 18.2 -> 18-2.
    name = f"haos-{upstream.replace('.', '-')}-{digest}"
    return {
        "name": name,
        "display_name": f"haos-os-{upstream}-{digest}",
        "description": f"Home Assistant OS {upstream}",
    }


# --- reading and writing the two manifests ----------------------------------------------------

# Each anchored on its own indentation rather than matched loosely, because `  name: ` at metadata
# level and `  displayName: ` at spec level are the only occurrences at those depths and a loose
# pattern would also hit `namespace:` or a comment. A count other than one is a refusal, not a
# guess: this file is the one place a wrong write stays invisible until a guest fails to boot.
IMAGE_FIELDS = {
    "name": r"(?m)^(  name: )(.*)$",
    "description": r"(?m)^(    field\.cattle\.io/description: )(.*)$",
    "backing_image_name": r"(?m)^(  backingImageName: )(.*)$",
    "display_name": r"(?m)^(  displayName: )(.*)$",
    "url": r"(?m)^(  url: )(.*)$",
    "checksum": r"(?m)^(  checksum: )(.*)$",
}

# The boot disk, as Harvester's own UI writes it: a JSON array in a YAML annotation. Captured in
# three parts so the surrounding quoting is reproduced byte for byte and only the JSON is touched.
VCT_RE = re.compile(r"(?m)^(    harvesterhci\.io/volumeClaimTemplates: ')(.*)('\s*)$")


def write_image(derived: dict[str, str], url: str, checksum: str) -> str:
    # Both written unquoted: a `url` and a hex checksum carry no YAML-significant characters, and
    # yamllint rejects redundant quotes.
    replacements = {
        "name": derived["name"],
        "description": derived["description"],
        "backing_image_name": derived["name"],
        "display_name": derived["display_name"],
        "url": url,
        "checksum": checksum,
    }
    text = IMAGE_MANIFEST.read_text()

    # Every field is counted BEFORE anything is substituted, because `re.sub` reports no error when
    # a pattern matches nothing: a field renamed or re-indented upstream would silently keep its
    # old value and the guest would fail to boot on an artifact nobody published. A count other
    # than one is a refusal, not a guess.
    wrong = [
        f"{field} matched {len(re.findall(pattern, text))} lines"
        for field, pattern in IMAGE_FIELDS.items()
        if len(re.findall(pattern, text)) != 1
    ]
    if wrong:
        raise ManifestError(
            f"unexpected shape in {IMAGE_MANIFEST.relative_to(REPO_ROOT)}:\n  - "
            + "\n  - ".join(wrong)
            + "\n  Each field must appear exactly once at its own indentation."
        )

    for field, pattern in IMAGE_FIELDS.items():
        text = re.sub(
            pattern, lambda m, v=replacements[field]: m.group(1) + v, text, count=1
        )
    return text


def _vm_templates(text: str) -> list:
    matches = VCT_RE.findall(text)
    if len(matches) != 1:
        raise ManifestError(
            f"expected exactly one `harvesterhci.io/volumeClaimTemplates:` line in "
            f"{VM_MANIFEST.relative_to(REPO_ROOT)}, found {len(matches)}."
        )
    templates = json.loads(matches[0][1])
    if len(templates) != 1:
        raise ManifestError(
            f"expected exactly one volume claim template in "
            f"{VM_MANIFEST.relative_to(REPO_ROOT)}, found {len(templates)}. The boot disk is the "
            "only one this guest declares; a second would need its own rule."
        )
    return templates


def write_vm(name: str) -> str:
    """`imageId` and `storageClassName` inside the volumeClaimTemplates annotation.

    Parsed as JSON and re-serialised rather than string-substituted, so a rename cannot leave one
    of the two behind -- the same class of half-written pin that caused the outage this derivation
    exists to prevent. Re-serialised compactly because that is the form Harvester writes, and
    `json.dumps` preserves key order, so an unchanged name produces a byte-identical line and this
    stays idempotent.
    """
    text = VM_MANIFEST.read_text()

    def replace(match: re.Match[str]) -> str:
        templates = _vm_templates(match.group(0))
        templates[0]["metadata"]["annotations"][
            "harvesterhci.io/imageId"
        ] = f"{NAMESPACE}/{name}"
        templates[0]["spec"]["storageClassName"] = name
        # Single-quoted YAML, and the JSON contains no single quote, so no escaping is needed.
        return (
            match.group(1)
            + json.dumps(templates, separators=(",", ":"))
            + match.group(3)
        )

    return VCT_RE.sub(replace, text, count=1)


# --- the entry point --------------------------------------------------------------------------


def write() -> int:
    if not PIN.exists():
        raise ManifestError(
            f"{PIN} is missing.\n"
            "  This task depends on haos-image:build, which writes it. Run\n"
            "  `moon run haos-image:build` first, or check that the dependency is still declared."
        )
    pin = json.loads(PIN.read_text())
    missing = [key for key in ("url", "sha512", "tag") if not pin.get(key)]
    if missing:
        raise ManifestError(
            f"{PIN} is missing {', '.join(missing)}.\n"
            "  It was probably written by an older build. Delete libs/haos-image/dist and re-run\n"
            "  `moon run haos-image:build`."
        )

    url, checksum = pin["url"], pin["sha512"]
    derived = identity(url, checksum)
    # BOTH new contents are built before EITHER is written, so a failure reading or rewriting the
    # second manifest cannot leave the first one already changed. Fleet cannot share a value
    # between two bundles, so the image's name is necessarily written twice, and half a rename is
    # the one state nothing downstream can recover from, because Harvester rejects a guest whose
    # template names a StorageClass that does not exist.
    contents = {
        IMAGE_MANIFEST: write_image(derived, url, checksum),
        VM_MANIFEST: write_vm(derived["name"]),
    }

    stale = [path for path, body in contents.items() if body != path.read_text()]
    if not stale:
        print(f"==> apps/smarthome already pins {derived['name']}; nothing to do")
        return 0

    for path in stale:
        path.write_text(contents[path])

    print(f"==> pinned {pin['tag']} as {derived['name']}")
    print(f"    url:      {url}")
    print(f"    checksum: {checksum}")
    for path in stale:
        print(f"    wrote:    {path.relative_to(REPO_ROOT)}")
    return 0


def main() -> int:
    try:
        return write()
    except ManifestError as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
