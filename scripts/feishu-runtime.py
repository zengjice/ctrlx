"""Build and embed the pinned Feishu channel runtime. Run only at build time."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "integrations/feishu-channel"
BUILD = ROOT / ".build-local/feishu-channel"
VERSION = "24.24.0"
ARCHIVES = {
    "arm64": "a729e07b7a04780eaf657544ab0a6d6c25a64a06f835cbc4caf50d9fe4126e14",
    "x86_64": "584e8ea7a28ae61bd74d550c23883026b6febf7c0def35588a0ff62128875272",
}


def fingerprint():
    files = [SOURCE / "package.json", SOURCE / "package-lock.json", SOURCE / "tsconfig.json",
             Path(__file__), ROOT / "scripts/build-feishu-channel.sh"]
    files += sorted((SOURCE / "src").glob("*.ts"))
    return hashlib.sha256(b"".join(p.read_bytes() for p in files)).hexdigest()


def verify_startup(directory):
    # Match FeishuChannelProcess: no JIT, credentials or connection commands.
    subprocess.run([str(directory / "node"), "--jitless", str(directory / "channel.cjs")],
                   input=b"", capture_output=True, check=True, timeout=15,
                   env={"HOME": str(Path.home()), "LANG": "en_US.UTF-8"})


def verify():
    record = json.loads((BUILD / "build.json").read_text())
    if record["source"] != fingerprint():
        raise RuntimeError("Feishu sources changed. Run bash scripts/build-feishu-channel.sh.")
    for name, digest in record["files"].items():
        if hashlib.sha256((BUILD / name).read_bytes()).hexdigest() != digest:
            raise RuntimeError("Feishu runtime integrity mismatch: " + name)
    subprocess.run(["codesign", "--verify", "--strict", str(BUILD / "node")], check=True)
    verify_startup(BUILD)


def build():
    arch = os.uname().machine
    if arch not in ARCHIVES:
        raise RuntimeError("Unsupported Mac architecture: " + arch)
    BUILD.mkdir(parents=True, exist_ok=True)
    cache = ROOT / ".build-local/downloads"
    cache.mkdir(parents=True, exist_ok=True)
    name = f"node-v{VERSION}-darwin-{'x64' if arch == 'x86_64' else arch}"
    archive = cache / (name + ".tar.gz")
    if not archive.exists():
        partial = archive.with_suffix(".partial")
        subprocess.run(["curl", "--fail", "--location", "--retry", "2", "--output", str(partial),
                        f"https://nodejs.org/dist/v{VERSION}/{name}.tar.gz"], check=True)
        if hashlib.sha256(partial.read_bytes()).hexdigest() != ARCHIVES[arch]:
            raise RuntimeError("Downloaded Node.js checksum mismatch.")
        partial.replace(archive)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != ARCHIVES[arch]:
        raise RuntimeError("Cached Node.js checksum mismatch.")
    with tarfile.open(archive) as tar:
        for member, target in [("bin/node", "node"), ("LICENSE", "Node-LICENSE")]:
            stream = tar.extractfile(name + "/" + member)
            if stream is None:
                raise RuntimeError("Missing Node.js archive member: " + member)
            (BUILD / target).write_bytes(stream.read())
    (BUILD / "node").chmod(0o755)
    subprocess.run(["npm", "ci", "--ignore-scripts", "--no-audit", "--no-fund"], cwd=SOURCE, check=True)
    subprocess.run(["npm", "run", "build"], cwd=SOURCE, check=True)
    shutil.copy2(SOURCE / "dist/channel.cjs", BUILD / "channel.cjs")
    licenses = []
    for package in sorted((SOURCE / "node_modules").rglob("package.json")):
        info = json.loads(package.read_text())
        notices = []
        for path in sorted(package.parent.glob("*")):
            if path.is_file() and path.name.lower().startswith(("license", "licence", "notice", "copying")):
                notices.append(path.read_text(errors="replace"))
        if notices:
            licenses.append(info.get("name", package.parent.name) + " " + info.get("version", "") + "\n" + "\n".join(notices))
    (BUILD / "ThirdPartyNotices.txt").write_text("\n\n".join(licenses))
    subprocess.run(["codesign", "--force", "--options", "runtime", "--sign",
                    os.environ.get("CTRLX_FEISHU_SIGN_IDENTITY", "-"), str(BUILD / "node")], check=True)
    record = {"source": fingerprint(), "node": VERSION, "arch": arch,
              "files": {name: hashlib.sha256((BUILD / name).read_bytes()).hexdigest()
                        for name in ["node", "channel.cjs", "Node-LICENSE", "ThirdPartyNotices.txt"]}}
    (BUILD / "build.json").write_text(json.dumps(record, indent=2) + "\n")
    verify()


def embed():
    destination = Path(os.environ["TARGET_BUILD_DIR"]) / os.environ["CONTENTS_FOLDER_PATH"] / "Resources/FeishuChannel"
    if not (BUILD / "build.json").exists():
        if destination.exists() or os.environ.get("ACTION") == "install":
            raise RuntimeError("Build the Feishu runtime before archiving or reusing this output.")
        print("warning: Feishu runtime not built. Run bash scripts/build-feishu-channel.sh.")
        return
    verify()
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".feishu-") as stage:
        for name in ["node", "channel.cjs", "Node-LICENSE", "ThirdPartyNotices.txt", "build.json"]:
            shutil.copy2(BUILD / name, Path(stage) / name)
        identity = os.environ.get("EXPANDED_CODE_SIGN_IDENTITY")
        if os.environ.get("CODE_SIGNING_ALLOWED") != "NO" and identity:
            args = ["codesign", "--force", "--options", "runtime", "--sign", identity]
            if os.environ.get("ACTION") == "install":
                args.append("--timestamp")
            subprocess.run([*args, str(Path(stage) / "node")], check=True)
        verify_startup(Path(stage))
        shutil.copytree(stage, destination, dirs_exist_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=["build", "embed", "verify"])
    args = parser.parse_args()
    {"build": build, "embed": embed, "verify": verify}[args.operation]()
