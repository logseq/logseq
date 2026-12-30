"""Prepare the pinned libghostty-vt static library and headers for the desktop target."""
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import urllib.request

VT = "1.1.0"
ZIG = "0.17.0"
RELEASE = f"https://release.files.ghostty.org/libghostty-vt/{VT}"
MACOS_HASH = "b5f38b438b152a9814ecb17b97b8303e61a56533613034f4486af4395def236a"
WINDOWS_X64_HASH = "60682358c929102311e06f73581359bbf2f14deeb6aa146ceb56d013755a2d7c"
SOURCE_HASH = "e6bc7f1299b57c74c61fbf8d8a05cc102974d0a848731dae568bb7a362eee570"
DEPS_HASH = "a4165a3ad16193a0740eb77d1b1379d43cfd90f42d42a89bf74ce21794eb5ac8"
ZIG_HASHES = {
    "aarch64-macos": "b607e9b9234790a008116ae5bdb71c6243b84b9fb42a53a9e70fde41c06c536a",
    "x86_64-macos": "4f9a1c5269aa17ebda5e6d3c2b89d6cbf36f7d2b22a0306e9ab98f25f95529c6",
    "aarch64-linux": "9e8d11661d4ae3bd57702a3832781e23ad151dde5798e16a5ccd503f65234ff8",
    "x86_64-linux": "1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026",
    "aarch64-windows": "0a59d91fa1cb40cf068e9b0954434ce973500c7a2ea749f1e01af62cdab52d26",
    "x86_64-windows": "b5663f69581dcf391293fbf16c06cb80d81d806545ce618b4d0bab7f0eb8c428",
}
CACHE = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "logseq/ghostty-vt"


def unpack(url, digest, dest):
    CACHE.mkdir(parents=True, exist_ok=True)
    archive = CACHE / url.rsplit("/", 1)[1]
    if not archive.exists():
        with tempfile.TemporaryDirectory(dir=CACHE) as tmp:
            partial = Path(tmp) / archive.name
            request = urllib.request.Request(url, headers={
                "User-Agent": "Logseq-Native-Build/1.0 (+https://github.com/logseq/logseq)"
            })
            with urllib.request.urlopen(request, timeout=120) as response, partial.open("wb") as out:
                shutil.copyfileobj(response, out)
            if hashlib.sha256(partial.read_bytes()).hexdigest() != digest:
                raise ValueError(f"Checksum mismatch for {url}")
            partial.replace(archive)
    elif hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
        raise ValueError(f"Checksum mismatch for {archive}")
    shutil.unpack_archive(archive, dest)


def compiler(root):
    zig = shutil.which("zig")
    if zig and subprocess.check_output([zig, "version"], text=True).strip() == ZIG:
        return zig
    arch = platform.machine().lower()
    arch = {"arm64": "aarch64", "amd64": "x86_64"}.get(arch, arch)
    system = {"darwin": "macos", "linux": "linux", "win32": "windows"}[sys.platform]
    host = f"{arch}-{system}"
    name = f"zig-{host}-{ZIG}"
    suffix = ".zip" if system == "windows" else ".tar.xz"
    unpack(f"https://ziglang.org/download/{ZIG}/{name}{suffix}", ZIG_HASHES[host], root)
    return root / name / ("zig.exe" if system == "windows" else "zig")


def install_prebuilt(target, root):
    if target == "x86_64-windows-gnu":
        name = f"ghostty-vt-{VT}-{target}"
        unpack(f"{RELEASE}/{name}.zip", WINDOWS_X64_HASH, root)
        library = root / name / "lib/ghostty-vt-static.lib"
        headers = root / name / "include/ghostty"
    elif target in {"aarch64-macos", "x86_64-macos"}:
        unpack(f"{RELEASE}/ghostty-vt-{VT}.xcframework.zip", MACOS_HASH, root)
        macos = root / "ghostty-vt.xcframework/macos-arm64_x86_64"
        library = macos / "libghostty-vt.a"
        headers = macos / "Headers/ghostty"
    else:
        raise ValueError(f"No pinned libghostty-vt archive for {target}")
    shutil.copyfile(library, "libghostty-vt.a")
    shutil.copytree(headers, "Headers/ghostty")


def build(target):
    windows = "-windows-" in target
    with tempfile.TemporaryDirectory() as tmp:
        # Zig computes relative paths between the sources and offline packages.
        # Both must use the same canonical root, including on macOS (/private/tmp).
        root = Path(tmp).resolve()
        if os.environ.get("LOGSEQ_GHOSTTY_PREBUILT") == "1":
            return install_prebuilt(target, root)
        package = f"libghostty-vt-{VT}"
        unpack(f"{RELEASE}/{package}.tar.gz", SOURCE_HASH, root)
        unpack(f"{RELEASE}/{package}-deps.tar.gz", DEPS_HASH, root)
        prefix = root / "out"
        # SIMD links the VT module with libc. Without it Wuffs supplies weak,
        # hidden calloc/free stubs that intercept the host allocator on ELF.
        subprocess.run([
            compiler(root), "build", "--system", root / f"{package}-deps",
            "-Doptimize=ReleaseFast", "-Dcpu=baseline", "-Dsimd=true",
            f"-Dtarget={target}", "--prefix", prefix,
        ], cwd=root / package, check=True)
        archive = "ghostty-vt-static.lib" if windows else "libghostty-vt.a"
        shutil.copyfile(prefix / "lib" / archive, "libghostty-vt.a")
        shutil.copytree(prefix / "include" / "ghostty", "Headers/ghostty")


if __name__ == "__main__":
    os_type, system, architecture = sys.argv[1:]
    os_abi = "windows-gnu" if os_type == "Win32" else {"macosx": "macos", "linux": "linux-gnu"}[system]
    cpu = {"amd64": "x86_64", "arm64": "aarch64"}[architecture]
    build(f"{cpu}-{os_abi}")
