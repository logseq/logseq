"""Find reusable switches from desktop releases and LUI CI."""

import argparse
import json
import os
import subprocess
import sys
import time


RELEASE = (".github/workflows/build-desktop-release.yml", "workflow_dispatch")
CI = (".github/workflows/refactor-lui.yml", "push")


def select_toolchain(artifacts, runs, *, repo, branch, prefix, key, source=RELEASE):
    trusted = {
        (run["id"], run["head_sha"])
        for run in runs
        if (run["path"], run["event"]) == source
        and run["head_branch"] == branch and run["head_repository"]
        and run["head_repository"]["full_name"] == repo
    }
    compatible = None
    for artifact in artifacts:
        if artifact["expired"]:
            continue
        origin = artifact["workflow_run"]
        if origin is None or (origin["id"], origin["head_sha"]) not in trusted:
            continue
        if artifact["name"] == key:
            return artifact
        if compatible is None and source == RELEASE and prefix and artifact["name"].startswith(prefix):
            compatible = artifact
    return compatible


def api(endpoint, **fields):
    args = ["gh", "api", "-X", "GET", f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/{endpoint}"]
    for name, value in fields.items():
        args.extend(["-f", f"{name}={value}"])
    # A transient GitHub outage can otherwise trigger a full compiler rebuild.
    for delay in (2, 4, 0):
        try:
            return json.loads(subprocess.check_output(args, stderr=subprocess.PIPE, encoding="utf-8"))
        except subprocess.CalledProcessError as error:
            print(error.stderr.strip(), file=sys.stderr)
            if not delay or "(HTTP 5" not in error.stderr:
                raise
            time.sleep(delay)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--ci", action="store_true")
    parser.add_argument("--compiler", action="store_true")
    parser.add_argument("--tree", help="Exact native build snapshot key")
    args = parser.parse_args()
    source = CI if args.ci else RELEASE
    workflow, event = source
    branch = os.environ["GITHUB_REF_NAME"]
    if source == CI:
        branch = os.environ.get("GITHUB_BASE_REF") or branch
    if args.tree:
        family = "native-tree-"
        prefix = None
    elif args.ci or args.compiler:
        family = "toolchain-"
        prefix = None
    else:
        family = "toolchain-" + os.environ["SWITCH_FAMILY"]
        switch_prefix = os.environ["SWITCH_PREFIX"]
        prefix = family + switch_prefix if switch_prefix else None
    key = family + (args.tree or os.environ["SWITCH_KEY"])
    runs = api(f"workflows/{os.path.basename(workflow)}/runs", branch=branch,
               event=event, per_page=100)["workflow_runs"]

    conclusions = {run["id"]: run["conclusion"] for run in runs}

    def select(artifacts, *, name=key, compatible=prefix):
        return select_toolchain(artifacts, runs, repo=os.environ["GITHUB_REPOSITORY"],
                                branch=branch, prefix=compatible, key=name, source=source)

    # The repository can produce hundreds of unrelated artifacts per day.
    def exact(name):
        artifacts = api("artifacts", name=name, per_page=100)["artifacts"]
        match = select(artifacts, name=name, compatible=None)
        if match or args.ci or args.tree or branch in ("master", "refactor/lui"):
            return match

        # Only unsigned desktop branches may import an exact release toolchain.
        # Validate the producing run independently of the artifact metadata.
        for artifact in artifacts:
            origin = artifact["workflow_run"]
            if not artifact["expired"] and origin and origin.get("head_branch") == "refactor/lui":
                run = api(f"runs/{origin['id']}")
                seed = select_toolchain([artifact], [run], repo=os.environ["GITHUB_REPOSITORY"],
                                        branch="refactor/lui", prefix=None, key=name)
                if seed:
                    conclusions[run["id"]] = run["conclusion"]
                    return seed
        return None

    # A fully pinned switch can seed the source-based build on the first run.
    base = os.environ.get("SWITCH_BASE") if not (args.tree or args.compiler or args.ci) else None
    worker = os.environ.get("SWITCH_WORKER") if base else None
    match = exact(f"{family}{base}-{worker}") if worker else None
    restored_key = base if match else None
    if not match and base:
        match = exact(family + base)
    if not match:
        match = exact(key)
    if not match and (prefix or worker):
        # Prefer an exact worker to a partial SDK match. Both still require
        # the UI installer. Only accept switches from trusted desktop runs.
        compatible = None
        for run in runs[:10]:
            if str(run["id"]) == os.environ["GITHUB_RUN_ID"]:
                continue
            artifacts = api(f"runs/{run['id']}/artifacts")["artifacts"]
            if worker:
                candidates = [a for a in artifacts if a["name"].startswith("toolchain-")
                              and a["name"].endswith("-" + worker)]
                match = select(candidates, compatible="toolchain-")
                if match:
                    restored_key = worker
                    break
            if prefix and not compatible:
                compatible = select(artifacts)
                if compatible and not worker:
                    break
        match = match or compatible
    if match:
        print(f"Found {match['name']} from run {match['workflow_run']['id']}")
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            print(f"run={match['workflow_run']['id']}", file=output)
            print(f"artifact={match['id']}", file=output)
            if args.tree:
                print(f"sha={match['workflow_run']['head_sha']}", file=output)
            else:
                # A failed or still-running producer may be deleted along with its artifacts.
                if worker and match["name"] in (family + base, f"{family}{base}-{worker}"):
                    origin = match["workflow_run"]["id"]
                    annotated = match["name"].endswith("-" + worker)
                    if not annotated and os.environ["RUNNER_OS"] == "Windows":
                        print("reindex=true", file=output)
                    elif conclusions[origin] != "success" and str(origin) != os.environ.get("GITHUB_RUN_ID"):
                        # A legacy non-Windows base lacks part of the SDK fingerprint.
                        print("reindex=true" if annotated else "copy=true", file=output)
                print(f"key={restored_key or match['name'].removeprefix(family)}", file=output)


if __name__ == "__main__":
    main()
