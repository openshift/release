#!/usr/bin/env python3
"""Pin a hosted control-plane payload and find its minor's earliest public multi-arch GA."""

import argparse
import json
import os
import re
import shlex
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


UPDATE_GRAPH = "https://api.openshift.com/api/upgrades_info/v1/graph"
MIRROR = "https://mirror.openshift.com/pub/openshift-v4/multi/clients/ocp"
DIGEST = r"sha256:[0-9a-f]{64}"
ENV_FILENAME = "hosted-cluster-install-releases.env"


@dataclass(frozen=True)
class Release:
    version: str
    image: str

    def __post_init__(self):
        if not isinstance(self.image, str) or not re.fullmatch(rf"[^@\s]+@{DIGEST}", self.image):
            raise ValueError(f"expected a digest-pinned pullspec for {self.version}, got {self.image!r}")

    @property
    def major_minor(self):
        major_minor = ".".join(self.version.split(".", 2)[:2])
        if not re.fullmatch(r"[0-9]+\.[0-9]+", major_minor):
            raise ValueError(f"expected a numeric major.minor in release version {self.version!r}")
        return major_minor


def pin_pullspec(image, digest):
    """Replace any existing tag or digest, preserving the registry and its port."""
    path = image.partition("@")[0]
    prefix, slash, name = path.rpartition("/")
    repository_name = name.partition(":")[0]
    return f"{prefix}{slash}{repository_name}@{digest}"


def inspect_control_plane(image, registry_config):
    # Select the same amd64 control-plane manifest in CI and on developer machines.
    command = ["oc", "adm", "release", "info", "--filter-by-os=linux/amd64", "-o", "json"]
    if registry_config:
        command.extend(["--registry-config", registry_config])
    info = json.loads(subprocess.check_output([*command, "--", image], text=True))

    # The CPO reports the image-stream name in controlPlaneVersion.history.
    version = info["references"]["metadata"]["name"]
    return Release(version, pin_pullspec(info["image"], info["digest"]))


def fetch(url, accept):
    request = Request(url, headers={"Accept": accept})
    for attempt in range(4):
        try:
            with urlopen(request, timeout=30) as response:
                return response.read().decode("utf-8")
        except HTTPError as error:
            if error.code not in (408, 429, 500, 502, 503, 504) or attempt == 3:
                raise
        except (URLError, TimeoutError):
            if attempt == 3:
                raise
        time.sleep(2 ** attempt)


def mirrored_release(version):
    # Each client architecture's release.txt points to the same manifest list.
    url = f"{MIRROR}/{version}/amd64/release.txt"
    try:
        metadata = fetch(url, "text/plain")
    except HTTPError as error:
        if error.code == 404:
            return None
        raise

    fields = {}
    for line in metadata.splitlines():
        key, _, value = line.partition(":")
        if key in ("Name", "Pull From"):
            fields[key] = value.strip()
    if fields.get("Name") != version:
        raise ValueError(f"expected release {version} in {url}")
    return Release(version, fields.get("Pull From", ""))


def earliest_public_multiarch_ga(minor):
    url = f"{UPDATE_GRAPH}?arch=multi&channel=stable-{minor}"
    graph = json.loads(fetch(url, "application/json"))
    payload_by_patch = {}
    for node in graph["nodes"]:
        node_minor, _, patch = node["version"].rpartition(".")
        if node_minor == minor and patch.isdecimal():
            payload_by_patch[int(patch)] = node["payload"]
    if not payload_by_patch:
        raise ValueError(f"no multi-arch GA for OpenShift {minor} in {url}")

    first_patch = min(payload_by_patch)
    # A published GA can disappear from the update graph. Check only earlier patches.
    for patch in range(first_patch):
        archived = mirrored_release(f"{minor}.{patch}")
        if archived is not None:
            return archived
    return Release(f"{minor}.{first_patch}", payload_by_patch[first_patch])


def write_releases(control_plane, data_plane, output):
    values = {
        "HOSTED_CLUSTER_CONTROL_PLANE_RELEASE_IMAGE": control_plane.image,
        "HOSTED_CLUSTER_CONTROL_PLANE_RELEASE_VERSION": control_plane.version,
        "HOSTED_CLUSTER_DATA_PLANE_RELEASE_IMAGE": data_plane.image,
        "HOSTED_CLUSTER_DATA_PLANE_RELEASE_VERSION": data_plane.version,
    }
    exports = "".join(f"export {key}={shlex.quote(value)}\n" for key, value in values.items())
    if output == "-":
        sys.stdout.write(exports)
    else:
        destination = Path(output)
        with TemporaryDirectory(dir=destination.parent) as directory:
            temporary = Path(directory) / ENV_FILENAME
            temporary.write_text(exports, encoding="utf-8")
            temporary.replace(destination)
        print(f"Wrote {destination}", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Local example (requires oc on PATH):\n"
            "  ./%(prog)s quay.io/openshift-release-dev/ocp-release:5.0.6-x86_64 -o releases.env\n"
            "  source releases.env"
        ),
    )
    parser.add_argument(
        "image", nargs="?", default=os.environ.get("CONTROL_PLANE_RELEASE_IMAGE"), metavar="PULLSPEC",
        help="hosted control-plane release image (Prow supplies CONTROL_PLANE_RELEASE_IMAGE)",
    )
    parser.add_argument(
        "--registry-config", metavar="FILE",
        help="pull secret for oc (defaults to oc's usual registry credentials)",
    )
    shared_dir = os.environ.get("SHARED_DIR")
    parser.add_argument(
        "-o", "--output", metavar="FILE",
        default=str(Path(shared_dir) / ENV_FILENAME) if shared_dir else "-",
        help=f"write shell exports to FILE (default stdout, or $SHARED_DIR/{ENV_FILENAME} "
             "when SHARED_DIR is set). Use '-' for stdout.",
    )
    args = parser.parse_args()
    if not args.image:
        parser.error("supply the control-plane PULLSPEC or set CONTROL_PLANE_RELEASE_IMAGE")

    control_plane = inspect_control_plane(args.image, args.registry_config)
    data_plane = earliest_public_multiarch_ga(control_plane.major_minor)
    print(f"Control plane: {control_plane.version}. Data plane and workers: {data_plane.version}.", file=sys.stderr)
    write_releases(control_plane, data_plane, args.output)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"Could not resolve install-skew releases: {error}")
