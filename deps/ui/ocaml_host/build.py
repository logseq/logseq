#!/usr/bin/env python3
"""Build the experimental self-drawn OCaml desktop application."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
import os
from pathlib import Path
import hashlib
import platform
import plistlib
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
PDFIUM_RELEASE = "chromium/8179"
PDFIUM_LINUX_ARCHIVES = {
    "aarch64": ("pdfium-linux-arm64.tgz", "18bb6d568257b28d14f6c3b8bfb48caf73d4615b319ca4d43b424c2a03431d9f"),
    "x86_64": ("pdfium-linux-x64.tgz", "b4766a6bf2856efbcc6c3cc7d6ae9022bdc6bb36ddc1acdd92d1f1873f773f4b"),
}
PDFIUM_WINDOWS_ARCHIVES = {
    "amd64": ("pdfium-win-x64.tgz", "836a77c9053f624839c66010cddea7b675628a36b8831d2330178bb169d241b6"),
}
WEBVIEW2_SDK = "1.0.3405.78"
WEBVIEW2_SHA256 = "d035807b2aaba871e8c014759626f566e96934e6ce6f0587056ee81d5228c373"


def run(*arguments, **kwargs):
    return subprocess.run([str(value) for value in arguments], check=True, **kwargs)


def patch_windows_gui_subsystem(path):
    data = bytearray(path.read_bytes())
    if len(data) < 0x40 or data[:2] != b"MZ":
        raise ValueError(f"Invalid Windows executable: {path}")
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    optional = pe + 4 + 20
    if data[pe:pe + 4] != b"PE\0\0" or optional + 70 > len(data):
        raise ValueError(f"Invalid Windows PE header: {path}")
    magic = struct.unpack_from("<H", data, optional)[0]
    if magic not in (0x10B, 0x20B):
        raise ValueError(f"Unknown Windows PE optional header: {path}")
    subsystem = optional + 68
    if data[subsystem:subsystem + 2] == struct.pack("<H", 3):
        data[subsystem:subsystem + 2] = struct.pack("<H", 2)
        path.write_bytes(data)


def embed_windows_icon(executable, icon):
    import ctypes
    from ctypes import wintypes

    payload = icon.read_bytes()
    if len(payload) < 6:
        raise ValueError(f"Invalid Windows icon: {icon}")
    reserved, kind, count = struct.unpack_from("<HHH", payload, 0)
    if reserved != 0 or kind != 1 or count < 1:
        raise ValueError(f"Invalid Windows icon: {icon}")
    images = []
    for index in range(count):
        offset = 6 + index * 16
        width, height, colors, reserved, planes, bits, size, image_offset = struct.unpack_from(
            "<BBBBHHII", payload, offset)
        image = payload[image_offset:image_offset + size]
        if len(image) != size:
            raise ValueError(f"Truncated Windows icon image: {icon}")
        images.append((width, height, colors, reserved, planes, bits, size, image))

    group = bytearray(struct.pack("<HHH", 0, 1, count))
    for resource_id, (width, height, colors, reserved, planes, bits, size, _) in enumerate(images, 1):
        group += struct.pack("<BBBBHHIH", width, height, colors, reserved, planes, bits, size,
                             resource_id)

    kernel32 = ctypes.windll.kernel32
    kernel32.BeginUpdateResourceW.argtypes = [wintypes.LPCWSTR, wintypes.BOOL]
    kernel32.BeginUpdateResourceW.restype = wintypes.HANDLE
    kernel32.UpdateResourceW.argtypes = [
        wintypes.HANDLE, ctypes.c_void_p, ctypes.c_void_p, wintypes.WORD,
        ctypes.c_void_p, wintypes.DWORD,
    ]
    kernel32.UpdateResourceW.restype = wintypes.BOOL
    kernel32.EndUpdateResourceW.argtypes = [wintypes.HANDLE, wintypes.BOOL]
    kernel32.EndUpdateResourceW.restype = wintypes.BOOL

    handle = kernel32.BeginUpdateResourceW(str(executable), False)
    if not handle:
        raise ctypes.WinError()
    try:
        for resource_id, (*_, image) in enumerate(images, 1):
            buffer = ctypes.create_string_buffer(image, len(image))
            if not kernel32.UpdateResourceW(handle, ctypes.c_void_p(3), ctypes.c_void_p(resource_id),
                                            0x409, buffer, len(image)):
                raise ctypes.WinError()
        group_payload = bytes(group)
        buffer = ctypes.create_string_buffer(group_payload, len(group_payload))
        if not kernel32.UpdateResourceW(handle, ctypes.c_void_p(14), ctypes.c_void_p(1),
                                        0x409, buffer, len(group_payload)):
            raise ctypes.WinError()
    except Exception:
        kernel32.EndUpdateResourceW(handle, True)
        raise
    if not kernel32.EndUpdateResourceW(handle, False):
        raise ctypes.WinError()


def download_archive(url, archive, digest):
    if not archive.is_file():
        archive.parent.mkdir(parents=True, exist_ok=True)
        partial = archive.with_suffix(".partial")
        with urllib.request.urlopen(url) as response, partial.open("wb") as file:
            shutil.copyfileobj(response, file)
        if hashlib.sha256(partial.read_bytes()).hexdigest() != digest:
            raise ValueError(f"Archive checksum mismatch for {partial}")
        partial.replace(archive)
    elif hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
        raise ValueError(f"Archive checksum mismatch for {archive}")
    return archive


SPARKLE_VERSION = "2.11.0"
SPARKLE_SHA256 = "34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e"


def sparkle_sdk():
    name = f"Sparkle-{SPARKLE_VERSION}.tar.xz"
    url = f"https://github.com/sparkle-project/Sparkle/releases/download/{SPARKLE_VERSION}/{name}"
    directory = HERE.parent / "_build/sparkle" / SPARKLE_VERSION
    archive = download_archive(url, directory / name, SPARKLE_SHA256)
    run("tar", "-xf", archive, "-C", directory, "Sparkle.framework", "LICENSE", "bin")
    return directory


def configure_updates(metadata):
    arch = {"arm64": "arm64", "x86_64": "x64"}[platform.machine()]
    channel = os.environ.get("LOGSEQ_NATIVE_CHANNEL", "beta")
    if channel not in ("nightly", "beta", "stable"):
        raise ValueError("Unknown native update channel")
    version = json.loads((ROOT / "resources/package.json").read_text())["version"]
    metadata.update(
        CFBundleShortVersionString=version,
        CFBundleVersion=str(int(os.environ.get("LOGSEQ_NATIVE_BUILD", time.time()))),
        SUFeedURL=f"https://github.com/logseq/logseq/releases/download/native-{channel}/appcast-{arch}.xml",
        SUPublicEDKey="U56j34XLppE737k67mE9M2ax/oIdGqvohLlVl5dF0Tk=",
        SURequireSignedFeed=True,
        SURequireFeedBundleIdentifier=True,
        SUVerifyUpdateBeforeExtraction=True,
        SUEnableAutomaticChecks=True,
        SUAutomaticallyUpdate=False,
    )


def bundle_sparkle(frameworks, resources, sign):
    sdk = sparkle_sdk()
    target = frameworks / "Sparkle.framework"
    shutil.copytree(sdk / "Sparkle.framework", target, symlinks=True)
    shutil.copy2(sdk / "LICENSE", resources / "Sparkle-LICENSE.txt")
    version = target / "Versions/B"
    for helper in ["XPCServices/Downloader.xpc", "XPCServices/Installer.xpc", "Autoupdate", "Updater.app"]:
        run(*sign, version / helper)
    run(*sign, target)


def pdfium_archive(archives):
    machine = platform.machine().lower()
    if machine not in archives:
        raise ValueError(f"No pinned PDFium {PDFIUM_RELEASE} archive for {sys.platform} {machine}")
    name, digest = archives[machine]
    archive = HERE.parent / "_build/pdfium" / PDFIUM_RELEASE.replace("/", "-") / name
    url = ("https://github.com/bblanchon/pdfium-binaries/releases/download/"
           + urllib.parse.quote(PDFIUM_RELEASE, safe="") + "/" + name)
    try:
        return download_archive(url, archive, digest)
    except urllib.error.HTTPError as error:
        if (error.code != 618
                or urllib.parse.urlsplit(error.url).hostname != "release-assets.githubusercontent.com"):
            raise
        error.close()
        # Request a fresh signed redirect when a cache serves an expired one.
        return download_archive(f"{url}?retry={time.time_ns()}", archive, digest)


def bundle_pdfium(archives, runtime, binary_directory, resources):
    licenses = resources / "licenses/pdfium"
    binary_directory.mkdir(exist_ok=True)
    licenses.mkdir(parents=True)
    binary = binary_directory / Path(runtime).name
    with tarfile.open(pdfium_archive(archives)) as archive:
        for member in archive.getmembers():
            if member.name == runtime:
                target = binary
            elif member.name == "LICENSE":
                target = licenses / "LICENSE"
            elif member.name.startswith("licenses/") and member.isfile():
                target = licenses / Path(member.name).name
            else:
                continue
            with archive.extractfile(member) as source, target.open("wb") as file:
                shutil.copyfileobj(source, file)
    if not binary.is_file():
        raise ValueError(f"The PDFium archive does not contain {runtime}")


def bundle_little_cms(libraries, resources, env):
    libdir = subprocess.check_output(
        ["pkg-config", "--variable=libdir", "lcms2"], text=True, env=env).strip()
    runtime = Path(libdir) / "liblcms2.so.2"
    license_override = env.get("LCMS2_LICENSE_FILE")
    candidates = [Path(license_override)] if license_override else [
        Path("/usr/share/doc/liblcms2-2/copyright"),
        Path("/usr/share/licenses/lcms2/LICENSE"),
        Path("/usr/share/licenses/lcms2/COPYING"),
    ]
    license_file = next((path for path in candidates if path.is_file()), None)
    if license_file is None:
        raise ValueError("Set LCMS2_LICENSE_FILE to the license notice for the Little CMS runtime")
    libraries.mkdir(exist_ok=True)
    shutil.copy2(runtime, libraries / runtime.name)
    licenses = resources / "licenses/lcms2"
    licenses.mkdir(parents=True)
    shutil.copy2(license_file, licenses / "LICENSE")


def bundle_linux_file_chooser(resources):
    schemas = resources / "glib-2.0/schemas"
    schemas.mkdir(parents=True)
    shutil.copy2("/usr/share/glib-2.0/schemas/org.gtk.Settings.FileChooser.gschema.xml", schemas)
    run("glib-compile-schemas", "--strict", schemas)
    licenses = resources / "licenses/gtk3"
    licenses.mkdir(parents=True)
    shutil.copy2("/usr/share/doc/libgtk-3-common/copyright", licenses / "LICENSE")


def bundle_linux_decor(libraries, resources, env):
    sdl = libraries / "libSDL3.so.0"
    if b"libdecor-0.so.0" not in sdl.read_bytes():
        raise ValueError("Rebuild SDL3 with libdecor-0-dev installed for Wayland decorations")
    runtime = Path(subprocess.check_output(
        ["pkg-config", "--variable=libdir", "libdecor-0"], text=True, env=env).strip())
    shutil.copy2(runtime / "libdecor-0.so.0", libraries)
    plugins = libraries / "libdecor/plugins-1"
    plugins.mkdir(parents=True)
    shutil.copy2(runtime / "libdecor/plugins-1/libdecor-cairo.so", plugins)
    # SDL loads libdecor dynamically, outside the executable's RUNPATH.
    sdl.chmod(sdl.stat().st_mode | 0o200)
    run("patchelf", "--set-rpath", "$ORIGIN", sdl, env=env)
    licenses = resources / "licenses/libdecor"
    licenses.mkdir(parents=True)
    shutil.copy2("/usr/share/doc/libdecor-0-plugin-1-cairo/copyright", licenses / "LICENSE")


def bundle_linux_jpeg(host, libraries, resources, env):
    # A system library with the same SONAME may lack libjpeg-turbo's ICC API.
    needed = subprocess.check_output(
        ["patchelf", "--print-needed", host], text=True, env=env).splitlines()
    jpeg, = [name for name in needed if name.startswith("libjpeg.so.")]
    libdir = subprocess.check_output(
        ["pkg-config", "--variable=libdir", "libjpeg"], text=True, env=env).strip()
    shutil.copy2(Path(libdir) / jpeg, libraries / jpeg)

    license_override = env.get("LIBJPEG_LICENSE_FILE")
    candidates = [Path(license_override)] if license_override else [
        Path("/usr/share/doc/libjpeg-turbo8/copyright"),
        Path("/usr/share/doc/libjpeg62-turbo/copyright"),
        Path("/usr/share/licenses/libjpeg-turbo/LICENSE.md"),
    ]
    license_file = next((path for path in candidates if path.is_file()), None)
    if license_file is None:
        raise ValueError("Set LIBJPEG_LICENSE_FILE to the license notice for libjpeg-turbo")
    licenses = resources / "licenses/libjpeg-turbo"
    licenses.mkdir(parents=True)
    shutil.copy2(license_file, licenses / "LICENSE")


def bundle_linux_webp(libraries, resources, env):
    def pkg_variable(package, variable):
        return Path(subprocess.check_output(
            ["pkg-config", f"--variable={variable}", package], text=True, env=env).strip())

    runtime_dir = pkg_variable("libwebp", "libdir")
    runtimes = [
        runtime_dir / "libwebp.so.7",
        pkg_variable("libwebpdemux", "libdir") / "libwebpdemux.so.2",
    ]
    needed = subprocess.check_output(
        ["patchelf", "--print-needed", runtimes[0]], text=True, env=env).splitlines()
    runtimes.extend(runtime_dir / name for name in needed if name.startswith("libsharpyuv.so."))
    for runtime in runtimes:
        target = libraries / runtime.name
        shutil.copy2(runtime, target)
        target.chmod(target.stat().st_mode | 0o200)
        # The host's RUNPATH does not apply to indirect dependencies.
        run("patchelf", "--set-rpath", "$ORIGIN", target, env=env)

    license_override = env.get("LIBWEBP_LICENSE_FILE")
    candidates = [Path(license_override)] if license_override else [
        Path("/usr/share/doc/libwebp-dev/copyright"),
        Path("/usr/share/licenses/libwebp/COPYING"),
        pkg_variable("libwebp", "prefix") / "share/licenses/libwebp/COPYING",
    ]
    license_file = next((path for path in candidates if path.is_file()), None)
    if license_file is None:
        raise ValueError("Set LIBWEBP_LICENSE_FILE to the license notice for the WebP runtimes")
    licenses = resources / "licenses/libwebp"
    licenses.mkdir(parents=True)
    shutil.copy2(license_file, licenses / "LICENSE")


def bundle_webview2_loader(binaries, resources):
    package = f"microsoft.web.webview2.{WEBVIEW2_SDK}.nupkg"
    url = f"https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/{WEBVIEW2_SDK}/{package}"
    archive = download_archive(url, HERE.parent / "_build/webview2" / package, WEBVIEW2_SHA256)
    licenses = resources / "licenses/webview2"
    licenses.mkdir(parents=True)
    with zipfile.ZipFile(archive) as sdk:
        (binaries / "WebView2Loader.dll").write_bytes(sdk.read("build/native/x64/WebView2Loader.dll"))
        for name in ("LICENSE.txt", "NOTICE.txt"):
            (licenses / name).write_bytes(sdk.read(name))


def windows_sdl_dir():
    if "SDL3_DIR" not in os.environ:
        raise ValueError("Set SDL3_DIR to the SDL3 MinGW development directory")
    sdl_dir = Path(os.environ["SDL3_DIR"]).resolve()
    if not (sdl_dir / "bin/SDL3.dll").is_file():
        raise ValueError("SDL3_DIR must point to the SDL3 MinGW development directory")
    return sdl_dir


def windows_sdl_pkg_config(sdl_dir):
    source = sdl_dir / "lib/pkgconfig/sdl3.pc"
    config_path = HERE.parent / "_build/windows-sdl3-pkgconfig"
    config_path.mkdir(parents=True, exist_ok=True)
    # The SDL SDK adds a GUI subsystem flag which FlexDLL does not accept.
    lines = []
    for line in source.read_text(encoding="utf-8").splitlines():
        if line.startswith("prefix="):
            line = f"prefix={sdl_dir.as_posix()}"
        if line.startswith("Libs:"):
            line = line.replace(" -mwindows", "")
        lines.append(line)
    (config_path / source.name).write_text("\n".join(lines) + "\n", encoding="utf-8")
    return config_path


def windows_webp_dir():
    sdk_path = os.environ.get("LIBWEBP_DIR")
    if not sdk_path:
        raise ValueError("Set LIBWEBP_DIR to the MinGW x64 libwebp SDK directory")
    sdk = Path(sdk_path).resolve()
    required = (
        "include/webp/decode.h", "include/webp/encode.h", "include/webp/demux.h",
        "lib/libwebp.a", "lib/libwebpdemux.a", "lib/libsharpyuv.a",
        "lib/pkgconfig/libwebp.pc", "lib/pkgconfig/libwebpdemux.pc", "lib/pkgconfig/libsharpyuv.pc",
        "share/licenses/libwebp/COPYING",
    )
    if any(not (sdk / name).is_file() for name in required):
        raise ValueError("LIBWEBP_DIR must point to a complete MinGW x64 libwebp SDK")
    return sdk


CLI_RUNTIME_FILES = (
    "logseq-cli.js",
    "db-worker-node.js",
    "db-worker-node-assets.json",
)
CLI_SKILL = Path(".agents/skills/logseq-cli/SKILL.md")


def cli_runtime_files(source):
    source = Path(source)
    if not source.is_dir():
        raise ValueError(f"CLI runtime directory does not exist: {source}")
    for relative in CLI_RUNTIME_FILES:
        path = source / relative
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"CLI runtime is missing required file: {relative}")
    manifest_path = source / "db-worker-node-assets.json"
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise ValueError(f"Invalid CLI runtime asset manifest: {error}") from error
    if manifest != {"assets": []}:
        raise ValueError('CLI runtime asset manifest must be {"assets": []}')
    if (ROOT / CLI_SKILL).is_symlink() or not (ROOT / CLI_SKILL).is_file():
        raise ValueError(f"Missing CLI skill from checkout: {CLI_SKILL.as_posix()}")
    return (*CLI_RUNTIME_FILES, CLI_SKILL.as_posix())


def stage_cli_runtime(source, destination):
    source = Path(source)
    destination = Path(destination)
    cli_runtime_files(source)
    destination.mkdir(parents=True, exist_ok=False)
    for relative in CLI_RUNTIME_FILES:
        shutil.copy2(source / relative, destination / relative)
    skill = destination / CLI_SKILL
    skill.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(ROOT / CLI_SKILL, skill)
    return destination


def dune_build(project, targets, environment, build_dir, jobs=None):
    arguments = ["opam", "exec", "--", "dune", "build", "--profile", "release"]
    if jobs is not None:
        arguments.extend(["-j", str(jobs)])
    if build_dir is not None:
        arguments.extend(["--build-dir", build_dir])
    run(*arguments, *targets, cwd=project, env=environment)
    return project / "_build" if build_dir is None else build_dir


def materialize_windows_symlink_placeholders():
    """Restore source files Git materialized as symlink-target text on Windows."""
    originals = {}
    if sys.platform != "win32":
        return originals
    replacements = []
    for relative in (
        "deps/ui/native/services/graph_dir.ml",
        "deps/ui/native/services/regexp.ml",
        "deps/ui/native/services/regexp.mli",
    ):
        path = ROOT / relative
        if not path.is_file() or path.is_symlink():
            continue
        try:
            target_text = path.read_text(encoding="utf-8").strip()
        except UnicodeDecodeError:
            continue
        if "\n" in target_text or not target_text.startswith((".", "/", "\\")):
            continue
        source = (path.parent / target_text).resolve()
        if not source.is_file():
            raise ValueError(f"Windows symlink placeholder target is missing: {path} -> {target_text}")
        replacements.append((path, path.read_bytes(), source.read_bytes()))
    for path, original, replacement in replacements:
        originals[path] = original
        path.write_bytes(replacement)
    return originals


def restore_windows_symlink_placeholders(originals):
    for path, content in originals.items():
        path.write_bytes(content)


def generate_build_metadata(environment):
    run(sys.executable, ROOT / "deps/db-worker/scripts/build_metadata.py",
        "--repo-root", ROOT, ROOT / "deps/db-worker/bin/build_metadata.ml",
        env=environment)


def build_targets(build_root, environment, host_target, extra_host_targets, parallel):
    worker_environment = environment.copy()

    def worker():
        # Leave capacity for the host while the SQLite amalgamation compiles.
        return dune_build(ROOT / "deps/db-worker", ["bin/main.exe"], worker_environment,
                          build_root / "db" if build_root is not None else None,
                          jobs=2 if parallel else None)

    def host():
        if sys.platform == "darwin":
            environment["LOGSEQ_MACOS_FONTS"] = "resources"
        originals = materialize_windows_symlink_placeholders()
        try:
            return dune_build(HERE.parent, [host_target, *extra_host_targets], environment,
                              build_root / "ui" if build_root is not None else None)
        finally:
            restore_windows_symlink_placeholders(originals)

    if not parallel:
        return worker(), host()
    with ThreadPoolExecutor(max_workers=1) as pool:
        pending = pool.submit(worker)
        host_build = host()
        return pending.result(), host_build


@contextmanager
def lui_sdk(lui_source, environment, build_root, workspace):
    if workspace:
        if lui_source is None:
            raise ValueError("--workspace-lui requires --lui-source")
        if not (lui_source / "platform/native/lui_host/dune").is_file():
            raise ValueError(f"Missing native LUI library in {lui_source}")
        # Dune schedules just the native LUI dependencies alongside the host.
        link = HERE.parent / "release-lui"
        link.symlink_to(lui_source, target_is_directory=True)
        try:
            yield
        finally:
            link.unlink()
        return

    if lui_source is not None:
        lui_build = dune_build(lui_source, ["lui.install"], environment,
                               build_root / "lui" if build_root is not None else None)
        libraries = lui_build / "install/default/lib"
        environment["OCAMLPATH"] = str(libraries) + (
            os.pathsep + environment["OCAMLPATH"] if environment.get("OCAMLPATH") else "")
    host_library = run("opam", "exec", "--", "ocamlfind", "query", "lui.host",
                       env=environment, stdout=subprocess.PIPE, text=True).stdout.strip()
    print(host_library)
    if lui_source is not None and not (libraries / "lui/host").samefile(host_library):
        raise RuntimeError(f"Expected lui.host from {libraries}, found {host_library}")
    yield


def build(output, lui_source=None, build_root=None, identity=None, extra_host_targets=(), parallel=False,
          workspace_lui=False, cli_runtime=None):
    if sys.platform not in {"darwin", "linux", "win32"}:
        raise ValueError("The experimental application host supports macOS, Linux and Windows")
    if identity and sys.platform != "darwin":
        raise ValueError("A code signing identity is supported only on macOS")
    if cli_runtime is not None:
        cli_runtime = Path(cli_runtime)
        cli_runtime_files(cli_runtime)
    windows = sys.platform == "win32"
    if build_root is not None:
        build_root = build_root.resolve()
        build_root.mkdir(parents=True, exist_ok=True)
    run("node", ROOT / "scripts/core-plugins.mjs")
    build_environment = os.environ.copy()
    sdl_dir = None
    if windows:
        sdl_dir = windows_sdl_dir()
        webp_dir = windows_webp_dir()
        pkg_config = windows_sdl_pkg_config(sdl_dir)
        pkg_paths = [str(pkg_config), str(webp_dir / "lib/pkgconfig")]
        if build_environment.get("PKG_CONFIG_PATH"):
            pkg_paths.append(build_environment["PKG_CONFIG_PATH"])
        build_environment["PKG_CONFIG_PATH"] = os.pathsep.join(pkg_paths)
    generate_build_metadata(build_environment)
    if lui_source is not None:
        lui_source = lui_source.resolve(strict=True)
    host_target = "ocaml_host/logseq_native.so" if sys.platform == "darwin" else "ocaml_host/logseq_native.exe"
    with lui_sdk(lui_source, build_environment, build_root, workspace_lui):
        worker_build, host_build = build_targets(
            build_root, build_environment, host_target, extra_host_targets, parallel)
        if workspace_lui and not (host_build / "default/release-lui/platform/native/lui_host/lui_host.cmxa").is_file():
            raise RuntimeError("The native host did not build the workspace LUI library")
    output = output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    destination = output / ("LogseqNative.app" if sys.platform == "darwin" else "logseq-native")
    if destination.exists():
        manifest = destination / ("Contents/Resources/native-build.json" if sys.platform == "darwin"
                                  else "Resources/native-build.json")
        if not manifest.is_file() or json.loads(manifest.read_text()).get("backend") != "experimental-ocaml-native":
            raise ValueError("Refusing to replace an output not created by this builder")
    with tempfile.TemporaryDirectory(prefix=".native-stage-", dir=output) as temporary:
        staged = Path(temporary) / destination.name
        contents = staged / "Contents" if sys.platform == "darwin" else staged
        binaries = contents / ("MacOS" if sys.platform == "darwin" else "bin")
        resources = contents / "Resources"
        binaries.mkdir(parents=True)
        resources.mkdir()
        launcher = binaries / ("LogseqNative.exe" if windows else "LogseqNative")
        host = launcher
        if sys.platform == "darwin":
            frameworks = contents / "Frameworks"
            frameworks.mkdir()
            host = frameworks / "libLogseqNative.dylib"
        worker = binaries / "logseq-db-worker.exe" if windows else resources / "logseq-db-worker"
        # Dune outputs can be read-only, which prevents replacing a Windows package.
        copy_executable = shutil.copyfile if windows else shutil.copy2
        copy_executable(host_build / "default" / host_target, host)
        copy_executable(worker_build / "default/bin/main.exe", worker)
        if sdl_dir is not None:
            shutil.copy2(sdl_dir / "bin/SDL3.dll", binaries)
            shutil.copy2(sdl_dir / "share/licenses/SDL3/LICENSE.txt", resources / "SDL3-LICENSE.txt")
            opam_root = Path(subprocess.check_output(
                ["opam", "var", "root"], text=True, env=build_environment).strip())
            mingw_bin = opam_root / ".cygwin/root/usr/x86_64-w64-mingw32/sys-root/mingw/bin"
            for library in ("libffi-6.dll", "libgmp-10.dll", "libsqlite3-0.dll"):
                shutil.copy2(mingw_bin / library, binaries)
            strip = opam_root / ".cygwin/root/bin/x86_64-w64-mingw32-strip.exe"
            if not strip.is_file():
                raise ValueError("The Windows release strip tool is missing from the opam MinGW toolchain")
            run(strip, "--strip-all", host, worker, env=build_environment)
            patch_windows_gui_subsystem(host)
            patch_windows_gui_subsystem(worker)
        for path in (HERE.parent / "assets").glob("*.json"):
            shutil.copy2(path, resources / path.name)
        for source, name in [(HERE.parent / "assets/fonts", "fonts"),
                             (ROOT / "resources/img", "img"), (ROOT / "resources/dicts", "dicts")]:
            shutil.copytree(source, resources / name)
        if cli_runtime is not None:
            stage_cli_runtime(cli_runtime, resources / "cli")
        info = {"backend": "experimental-ocaml-native", "experimental": True,
                "database": "native-sqlite",
                "window_runtime": "SDL3",
                "window_runtime_version": subprocess.check_output(
                    ["pkg-config", "--modversion", "sdl3"], text=True, env=build_environment).strip(),
                "logseq_revision": subprocess.check_output(
                    ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
                "logseq_dirty": bool(subprocess.check_output(
                    ["git", "status", "--porcelain"], cwd=ROOT, text=True))}
        if sys.platform == "linux":
            # Strip only the staged ELF files, before patchelf moves sections.
            for binary in (host, worker):
                binary.chmod(binary.stat().st_mode | 0o200)
                run("strip", "--strip-unneeded", binary, env=build_environment)
            bundle_pdfium(PDFIUM_LINUX_ARCHIVES, "lib/libpdfium.so", staged / "lib", resources)
            bundle_little_cms(staged / "lib", resources, build_environment)
            bundle_linux_jpeg(host, staged / "lib", resources, build_environment)
            bundle_linux_webp(staged / "lib", resources, build_environment)
            sdl = Path(subprocess.check_output(
                ["pkg-config", "--variable=libdir", "sdl3"], text=True, env=build_environment).strip())
            shutil.copy2(sdl / "libSDL3.so.0", staged / "lib/libSDL3.so.0")
            bundle_linux_decor(staged / "lib", resources, build_environment)
            bundle_linux_file_chooser(resources)
            run("patchelf", "--set-rpath", "$ORIGIN/../lib", host, env=build_environment)
            shutil.copy2(HERE / "README-linux.md", staged / "README.md")
            (resources / "icons").mkdir()
            shutil.copy2(ROOT / "resources/icons/logseq.png", resources / "icons")
        elif windows:
            bundle_pdfium(PDFIUM_WINDOWS_ARCHIVES, "bin/pdfium.dll", binaries, resources)
            bundle_webview2_loader(binaries, resources)
            libwebp_licenses = resources / "licenses/libwebp"
            libwebp_licenses.mkdir(parents=True)
            shutil.copy2(webp_dir / "share/licenses/libwebp/COPYING", libwebp_licenses)
            (resources / "icons").mkdir()
            shutil.copy2(ROOT / "resources/icons/logseq.png", resources / "icons")
            embed_windows_icon(host, ROOT / "resources/icons/logseq.ico")
            info["webview2_sdk_version"] = WEBVIEW2_SDK
        if sys.platform in {"linux", "win32"}:
            info["pdf_runtime"] = "PDFium"
            info["pdf_runtime_version"] = PDFIUM_RELEASE
        if lui_source is not None:
            info["lui_revision"] = subprocess.check_output(
                ["git", "rev-parse", "HEAD"], cwd=lui_source, text=True).strip()
            info["lui_dirty"] = bool(subprocess.check_output(
                ["git", "status", "--porcelain"], cwd=lui_source, text=True))
        (resources / "native-build.json").write_text(json.dumps(info, indent=2) + "\n")
        if any(path.suffix.lower() == ".wasm" or "zvec" in path.name.lower()
               for path in staged.rglob("*")):
            raise ValueError("SQLite WASM and zvec binaries are forbidden in desktop packages")
        if sys.platform == "darwin":
            webp_prefix = Path(subprocess.check_output(
                ["pkg-config", "--variable=prefix", "libwebp"],
                text=True, env=build_environment).strip())
            shutil.copy2(webp_prefix / "COPYING", resources / "libwebp-LICENSE.txt")
            shutil.copy2(ROOT / "resources/icons/logseq.icns", resources / "logseq.icns")
            metadata = plistlib.loads((HERE / "Info.plist").read_bytes())
            configure_updates(metadata)
            metadata["CFBundleIconFile"] = "logseq.icns"
            metadata["LUIBackendStability"] = "experimental"
            (contents / "Info.plist").write_bytes(plistlib.dumps(metadata))
            # Launch Services treats every process in Contents/MacOS as
            # the main app. Both capture processes can outlive that app.
            helpers = contents / "Helpers"
            helpers.mkdir()
            capture = helpers / "LogseqCapture"
            shutil.copy2(host_build / "default/ocaml_host/LogseqCapture", capture)
            for binary in [host, worker, capture]:
                binary.chmod(binary.stat().st_mode | 0o200)
                run("strip", "-S", binary)
            dependencies = subprocess.check_output(["otool", "-L", host], text=True)
            if "libSDL3" not in dependencies:
                raise ValueError("The native host must link SDL3 so its runtime can be bundled")
            # CMake builds of SDL3 use an @rpath install name. Give the bundler
            # the same library directory as the linker and abort on any prompt.
            sdl_libdir = subprocess.check_output(
                ["pkg-config", "--variable=libdir", "sdl3"],
                text=True, env=build_environment).strip()
            run("dylibbundler", "-b", "-cd", "-x", host, "-x", worker, "-s", sdl_libdir,
                "-d", frameworks, "-p", "@executable_path/../Frameworks/",
                input=b"quit\n")
            # Both launchers are one directory below Contents. Load the same
            # runtime directly so argv and the process identity stay intact.
            run("install_name_tool", "-id", f"@executable_path/../Frameworks/{host.name}", host)
            ocaml_include = subprocess.check_output(
                ["opam", "exec", "--", "ocamlc", "-where"], text=True, env=build_environment).strip()
            run("cc", "-Os", "-I", ocaml_include, HERE / "macos_launcher.c", host, "-o", launcher)
            code_editor_source = host_build / "default/native/code_editor/logseq_code_editor.cmxs"
            code_editor = frameworks / code_editor_source.name
            shutil.copy2(code_editor_source, code_editor)
            code_editor.chmod(code_editor.stat().st_mode | 0o200)
            run("strip", "-S", code_editor)
            run("install_name_tool", "-id", f"@rpath/{code_editor.name}", code_editor)
            runtimes = [path for path in frameworks.glob("libSDL3*.dylib") if not path.is_symlink()]
            if len(runtimes) != 1:
                raise ValueError("The release must contain exactly one SDL3 runtime")
            alias = frameworks / "libSDL3.dylib"
            if alias != runtimes[0] and not alias.exists():
                alias.symlink_to(runtimes[0].name)
            for binary in [launcher, worker, code_editor, *frameworks.glob("*.dylib")]:
                dependencies = subprocess.check_output(["otool", "-L", binary], text=True)
                if "libSDL2" in dependencies:
                    raise ValueError("SDL2 is forbidden in SDL3 native releases")
                for line in dependencies.splitlines()[1:]:
                    dependency = line.strip().split(" (", 1)[0]
                    if not dependency.startswith(("/System/Library/", "/usr/lib/", "@")):
                        raise ValueError(f"Unbundled runtime dependency: {dependency}")
            options = ["--timestamp", "--options", "runtime"] if identity else ["--timestamp=none"]
            sign = ["codesign", "--force", *options, "--sign", identity or "-"]
            bundle_sparkle(frameworks, resources, sign)
            # A symlink resolves back into the main bundle when reopening
            # from the Dock. Sign a standalone entry with the same rpaths.
            editor = helpers / "LogseqQuickAdd"
            shutil.copy2(launcher, editor)
            for binary in [worker, capture, editor, code_editor, *frameworks.glob("*.dylib")]:
                if not binary.is_symlink():
                    run(*sign, binary)
            run(*sign, staged)
            run("codesign", "--verify", "--deep", "--strict", staged)
        if destination.exists():
            shutil.rmtree(destination)
        shutil.move(str(staged), str(destination))
    print(destination)
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lui-source", type=Path, help="Build an isolated local LUI SDK without changing opam pins")
    parser.add_argument("--workspace-lui", action="store_true",
                        help="Compile the supplied LUI checkout as part of the native host workspace")
    parser.add_argument("--build-root", type=Path, help="Place the Dune build directories under this path")
    parser.add_argument("--parallel", action="store_true", help="Build the database worker and host concurrently")
    parser.add_argument("--host-target", action="append", default=[],
                        help="Build an additional UI target in the native host invocation")
    parser.add_argument("--cli-runtime", type=Path,
                        help="Stage the portable CLI runtime directory into Resources/cli")
    parser.add_argument("--output", type=Path, default=HERE.parent / "_build/native-experimental")
    parser.add_argument("--identity", default=os.environ.get("LOGSEQ_MACOS_SIGNING_IDENTITY"),
                        help="macOS signing identity (defaults to LOGSEQ_MACOS_SIGNING_IDENTITY)")
    parser.add_argument("--windows-sdl-pkg-config-path", action="store_true",
                        help="Generate the Windows SDL3 pkg-config file and print its directory")
    options = parser.parse_args()
    if options.windows_sdl_pkg_config_path:
        print(windows_sdl_pkg_config(windows_sdl_dir()).as_posix(), end="")
        return
    build(options.output, options.lui_source, options.build_root, identity=options.identity,
          extra_host_targets=options.host_target, parallel=options.parallel, workspace_lui=options.workspace_lui,
          cli_runtime=options.cli_runtime)


if __name__ == "__main__":
    main()
