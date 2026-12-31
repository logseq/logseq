"""Fetch the selected Intel artifacts while JavaScript dependencies install."""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import zipfile

from desktop_toolchain import api


def download(artifact_id, destination, names):
    endpoint = f"artifacts/{int(artifact_id)}"
    metadata = api(endpoint)
    print(f"Downloading {metadata['name']} (ID: {artifact_id})", flush=True)
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as tmp:
        staging = Path(tmp)
        archive = staging / "artifact.zip"
        with archive.open("w+b") as stream:
            subprocess.run(["gh", "api", "--allow-escape-sequences",
                            f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/{endpoint}/zip"],
                           check=True, stdout=stream, timeout=180)
            stream.seek(0)
            if "sha256:" + hashlib.file_digest(stream, "sha256").hexdigest() != metadata["digest"]:
                raise ValueError(f"Digest mismatch for artifact {artifact_id}")
        with zipfile.ZipFile(archive) as bundle:
            if sorted(bundle.namelist()) != sorted(names):
                raise ValueError(f"Unexpected files in artifact {artifact_id}")
            for name in names:
                with bundle.open(name) as source, (staging / name).open("wb") as target:
                    shutil.copyfileobj(source, target)
        destination.mkdir(exist_ok=True)
        for name in names:
            (staging / name).replace(destination / name)


def restore_tree(temp):
    download(os.environ["TREE_ARTIFACT"], temp, ["native-tree.tar.zst"])
    subprocess.run(["bash", ".github/scripts/desktop-tree.sh", "restore-build"], check=True)


def main():
    temp = Path(os.environ["RUNNER_TEMP"])
    with ThreadPoolExecutor(max_workers=2) as pool, open(os.environ["GITHUB_OUTPUT"], "a") as output:
        jobs = {}
        if os.environ["TREE_ARTIFACT"]:
            jobs["tree"] = pool.submit(restore_tree, temp)
        switch = os.environ["SWITCH_ARTIFACT"]
        if switch:
            jobs["switch"] = pool.submit(download, switch, temp / "desktop-switch",
                                         ["root.tar.zst", "switch.tar.zst"])
        # A missing tree must not discard a good switch, or vice versa.
        for name, job in jobs.items():
            try:
                job.result()
            except (subprocess.SubprocessError, OSError, ValueError, zipfile.BadZipFile) as error:
                print(f"::warning::Could not restore {name}: {error}")
            else:
                print(f"{name}=true", file=output)


if __name__ == "__main__":
    main()
