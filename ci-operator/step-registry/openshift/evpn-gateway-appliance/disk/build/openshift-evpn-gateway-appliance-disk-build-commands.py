#!/usr/bin/env python3
import ipaddress
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

BUILDER = "quay.io/centos-bootc/bootc-image-builder@sha256:a829b782ecee4764edcac472d5672a76f20002143618fcfbd17dc1cc7319e642"
BASE = "quay.io/centos-bootc/centos-bootc:stream10"
SOURCE = "localhost/evpn-appliance-rhel10:ci"
PAYLOADS = {"FRR_IMAGE": "frr", "NODE_EXPORTER_IMAGE": "node-exporter"}


def run(*args):
    subprocess.run(args, check=True)


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def verify_disks(digest):
    raw = "disk.raw"
    run("sfdisk", "--verify", raw)
    table = json.loads(output("sfdisk", "--json", raw))["partitiontable"]
    if table["label"] != "gpt" or not table["partitions"]:
        raise ValueError("AMI disk requires a populated GPT")
    disks = []
    for fmt in ("raw", "qcow2", "vmdk"):
        name = f"disk.{fmt}"
        if fmt != "raw":
            options = ["-o", "subformat=streamOptimized"] if fmt == "vmdk" else []
            run("qemu-img", "convert", "-f", "raw", "-O", fmt, *options, raw, name)
            run("qemu-img", "compare", "-f", "raw", "-F", fmt, raw, name)
        info = json.loads(output("qemu-img", "info", "--output=json", name))
        size = info["virtual-size"]
        if (
            info["format"] != fmt
            or size <= 0
            or (disks and size != disks[0]["virtual_bytes"])
        ):
            raise ValueError(f"Unexpected format or virtual size for {name}: {info}")
        disks.append({"filename": name, "format": fmt, "virtual_bytes": size})
    with open("disk.raw.zst", "wb") as archive:
        subprocess.run(["zstd", "-T0", "-1", "-c", raw], stdout=archive, check=True)
    manifest = {
        "artifact": {
            "filename": "disk.raw.zst",
            "bytes": os.path.getsize("disk.raw.zst"),
        },
        "source": SOURCE,
        "source_digest": digest,
        "builder": BUILDER,
        "disks": disks,
    }
    Path("disks.json").write_text(json.dumps(manifest, indent=2) + "\n")
    Path("SHA256SUMS").write_text(
        output("sha256sum", *(d["filename"] for d in disks), "disk.raw.zst") + "\n"
    )


def build():
    run(
        "dnf",
        "install",
        "-y",
        "podman",
        "netavark",
        "skopeo",
        "qemu-img",
        "util-linux",
        "zstd",
    )
    args = ["--build-arg", "BOOTC_BASE=" + BASE]
    for var, name in PAYLOADS.items():
        run("podman", "load", "-i", name + ".tar")
        args.extend(["--build-arg", f"{var}=localhost/{name}:ci"])
    run("podman", "pull", BASE)
    run("podman", "build", "--pull=never", *args, "-t", SOURCE, "rhel10")
    digest = output(
        "skopeo", "inspect", "--format", "{{.Digest}}", "containers-storage:" + SOURCE
    )
    config = Path("config.toml").absolute()
    config.write_text(
        '[[customizations.filesystem]]\nmountpoint = "/"\nminsize = "32 GiB"\n'
    )
    out = Path("output").absolute()
    out.mkdir()
    run(
        "podman",
        "run",
        "--rm",
        "--privileged",
        "--security-opt",
        "label=disable",
        "-v",
        "/var/lib/containers/storage:/var/lib/containers/storage",
        "-v",
        f"{config}:/config.toml:ro",
        "-v",
        f"{out}:/output",
        BUILDER,
        "--type",
        "ami",
        "--rootfs",
        "xfs",
        SOURCE,
    )
    os.chdir(out)
    (raw,) = Path(".").glob("*/disk.raw")
    raw.rename("disk.raw")
    verify_disks(digest)


def dispatch():
    shared = Path(os.environ["SHARED_DIR"])
    host = str(ipaddress.IPv4Address((shared / "public_address").read_text().strip()))
    options = ["-F", shared / "ssh_config", "-o", "BatchMode=yes"]
    ssh = ["ssh", *options, host]
    work = output(*ssh, "mktemp -d /var/tmp/ega-disks.XXXXXXXX")
    if not re.fullmatch(r"/var/tmp/ega-disks\.[a-zA-Z0-9]{8}", work):
        raise ValueError(f"Unexpected builder directory: {work!r}")
    scp = ["scp", *options]
    run(*scp, __file__, f"{host}:{work}/step.py")
    run(*scp, "-r", "/src/image/rhel10", f"{host}:{work}/")
    with TemporaryDirectory() as tmp:
        for var, name in PAYLOADS.items():
            archive = Path(tmp) / (name + ".tar")
            run(
                "skopeo",
                "copy",
                "--remove-signatures",
                "--src-tls-verify=true",
                "--authfile",
                "/var/run/registry-pull-credentials/.dockerconfigjson",
                "docker://" + os.environ[var],
                f"docker-archive:{archive}:localhost/{name}:ci",
            )
            run(*scp, archive, f"{host}:{work}/")
            archive.unlink()
    run(*ssh, f"cd {work} && sudo python3 step.py build")
    for report in ("disks.json", "SHA256SUMS"):
        run(
            *scp,
            f"{host}:{work}/output/{report}",
            Path(os.environ["ARTIFACT_DIR"]) / report,
        )

    artifacts = Path(os.environ["ARTIFACT_DIR"])
    with TemporaryDirectory(dir=artifacts) as tmp:
        archive = Path(tmp) / "disk.raw.zst"
        with archive.open("wb") as dest:
            subprocess.run(
                [*ssh, f"sudo cat {work}/output/disk.raw.zst"], stdout=dest, check=True
            )
        subprocess.run(
            [
                "sha256sum",
                "--check",
                "--ignore-missing",
                artifacts.resolve() / "SHA256SUMS",
            ],
            cwd=tmp,
            check=True,
        )
        archive.replace(artifacts / archive.name)
    (shared / "ega-builder-dir").write_text(work)
    (shared / "ega-disks.json").write_bytes((artifacts / "disks.json").read_bytes())
    (shared / "ega-checksums").write_bytes((artifacts / "SHA256SUMS").read_bytes())


if __name__ == "__main__":
    if sys.argv[1:] == ["build"]:
        build()
    elif not sys.argv[1:]:
        dispatch()
    else:
        sys.exit("usage: step.py [build]")
