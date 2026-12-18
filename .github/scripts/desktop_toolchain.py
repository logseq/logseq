"""Find reusable switches from this branch's desktop workflow dispatches."""

import json
import os
import subprocess


WORKFLOW = ".github/workflows/build-desktop-release.yml"


def select_toolchain(artifacts, runs, *, repo, branch, prefix, key):
    trusted = {
        (run["id"], run["head_sha"])
        for run in runs
        if run["event"] == "workflow_dispatch" and run["path"] == WORKFLOW
        and run["head_branch"] == branch and run["head_repository"]
        and run["head_repository"]["full_name"] == repo
    }
    compatible = None
    for artifact in artifacts:
        if artifact["expired"] or not artifact["name"].startswith(prefix):
            continue
        source = artifact["workflow_run"]
        if (source["id"], source["head_sha"]) not in trusted:
            continue
        if artifact["name"] == key:
            return artifact
        if compatible is None:
            compatible = artifact
    return compatible


def api(endpoint, **fields):
    args = ["gh", "api", "-X", "GET", f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/{endpoint}"]
    for name, value in fields.items():
        args.extend(["-f", f"{name}={value}"])
    return json.loads(subprocess.check_output(args))


def main():
    branch = os.environ["GITHUB_REF_NAME"]
    family = "toolchain-" + os.environ["SWITCH_FAMILY"]
    prefix = family + os.environ["SWITCH_PREFIX"]
    key = family + os.environ["SWITCH_KEY"]
    runs = api("workflows/build-desktop-release.yml/runs", branch=branch,
               event="workflow_dispatch", per_page=100)["workflow_runs"]

    def select(artifacts):
        return select_toolchain(artifacts, runs, repo=os.environ["GITHUB_REPOSITORY"],
                                branch=branch, prefix=prefix, key=key)

    # The repository can produce hundreds of unrelated artifacts per day.
    match = select(api("artifacts", name=key, per_page=100)["artifacts"])
    if not match:
        # Reuse the compiler after a pin change. The caller reinstalls the
        # locked dependencies unless the entire key matched.
        for run in runs[:10]:
            if str(run["id"]) != os.environ["GITHUB_RUN_ID"]:
                match = select(api(f"runs/{run['id']}/artifacts")["artifacts"])
                if match:
                    break
    if match:
        print(f"Restoring {match['name']} from run {match['workflow_run']['id']}")
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            print(f"run={match['workflow_run']['id']}", file=output)
            print(f"artifact={match['id']}", file=output)
            print(f"key={match['name'].removeprefix(family)}", file=output)


if __name__ == "__main__":
    main()
