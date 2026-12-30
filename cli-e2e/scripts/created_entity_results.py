#!/usr/bin/env python3

import argparse
import json
import os
import pathlib
import re
import subprocess
import uuid


def main():
    parser = argparse.ArgumentParser()
    for name in ("cli", "root-dir", "config", "graph", "case"):
        parser.add_argument("--" + name, required=True)
    args = parser.parse_args()
    suffix = os.environ.get("CLI_E2E_UNICODE", "")
    command = ["node", args.cli, "--root-dir", args.root_dir,
               "--config", args.config, "--graph", args.graph]

    def run(*argv, output="json"):
        result = subprocess.run(command + ["--output", output, *argv],
                                text=True, capture_output=True)
        assert result.returncode == 0, (argv, result.stdout, result.stderr)
        if output == "edn":
            assert ":status :ok" in result.stdout, result.stdout
            match = re.search(r":result\s+\[([\d\s,]*)\]", result.stdout)
            assert match, result.stdout
            return [int(value) for value in re.findall(r"\d+", match[1])]
        payload = json.loads(result.stdout)
        assert payload["status"] == "ok", payload
        return payload["data"]

    def query(expression):
        return run("query", "--query", expression)["result"]

    def entity(entity_id):
        value = run("query", "--query",
                    "[:find (pull ?e [*]) . :in $ ?e :where [?e :block/uuid]]",
                    "--inputs", f"[{entity_id}]")["result"]
        assert value, entity_id
        return value

    def page(name):
        run("upsert", "page", "--page", name)
        return query(f'[:find ?e . :where [?e :block/title {json.dumps(name)}]]')

    def title_id(title):
        return query(f'[:find ?e . :where [?e :block/title {json.dumps(title)}]]')

    if args.case == "after-empty":
        page("Home")
        parent, = run("upsert", "block", "--target-page", "Home",
                      "--content", "Parent")["result"]
        position = ("--target-id", str(parent), "--pos", "last-child")
        empty, = run("upsert", "block", *position, "--content", "Placeholder")["result"]
        run("upsert", "block", "--id", str(empty), "--content", "")
        original = entity(empty)
        assert original["block/title"] == "", original

        ids = run("upsert", "block", *position, "--blocks", f"- One{suffix}\n- Two{suffix}")["result"]
        assert len(set(ids)) == 2 and empty not in ids, ids
        run("server", "restart")
        assert entity(empty) == original, "Append changed the original untitled block"
        blocks = [entity(entity_id) for entity_id in ids]
        assert [block["block/title"] for block in blocks] == [f"One{suffix}", f"Two{suffix}"], blocks
        assert all(block["block/parent"]["db/id"] == parent for block in blocks), blocks
        assert original["block/order"] < blocks[0]["block/order"] < blocks[1]["block/order"], blocks
        return

    page("Home")
    reference = page("ExistingReference")
    before = entity(reference)

    if args.case in ("task", "asset"):
        extra = ["--status", "todo"]
        if args.case == "asset":
            asset = pathlib.Path(args.root_dir) / f"result{suffix}.txt"
            asset.write_text(f"Created entity result fixture{suffix}\n")
            extra = ["--path", str(asset)]
        ids = run("upsert", args.case, "--target-page", "Home", "--content",
                  f"Requested{suffix} [[ExistingReference]]", *extra)["result"]
        print(f"{args.case} create result: {ids}; reference: {reference}", flush=True)
        assert entity(reference) == before, "Creation changed the reference page"
        if args.case == "task":
            # Exercise an ordinary caller using every returned ID, even on a bad result.
            for entity_id in ids:
                run("upsert", "task", "--id", str(entity_id), "--status", "done")
            after = entity(reference)
            run("server", "restart")
            restarted = entity(reference)
            assert after == before and restarted == before, (before, after, restarted)
            assert all(entity(entity(i)["logseq.property/status"]["db/id"])["db/ident"]
                       == "logseq.property/status.done" for i in ids)
            # Explicitly converting a page to a task remains supported.
            explicit = page("ExplicitTaskPage")
            run("upsert", "task", "--id", str(explicit), "--status", "done")
            assert "logseq.property/status" in entity(explicit)
        assert len(ids) == 1 and ids[0] != reference, ids
        return

    run("upsert", "property", "--name", "Result Note", "--type", "number")
    property_ident = query('[:find ?ident . :where [?e :block/title "Result Note"] [?e :db/ident ?ident]]')
    property_key = property_ident.lstrip(":")

    def property_value(created):
        value = created.get(property_key)
        return entity(value["db/id"])["logseq.property/value"] if value else None

    run("upsert", "tag", "--name", "ResultTag")
    tag = query('[:find ?e . :where [?e :block/title "ResultTag"]]')

    for source in ("--blocks", "--blocks-file"):
        for output in ("json", "edn"):
            for refs in (False, True):
                marker = uuid.uuid4().hex + suffix
                new_page = "AutoReference" + uuid.uuid4().hex
                titles = [title + " " + marker
                          for title in ("Root", "Child", "Grandchild", "Sibling")]
                if refs:
                    titles = [title + f" [[ExistingReference]] [[{new_page}]] [[ExistingReference]]"
                              for title in titles]

                tree = "\n".join((
                    f"- {titles[0]}",
                    f"  - {titles[1]}",
                    f"    - {titles[2]}",
                    f"- {titles[3]}",
                ))
                value = tree
                if source == "--blocks-file":
                    path = pathlib.Path(args.root_dir) / "blocks.md"
                    path.write_text(tree)
                    value = str(path)
                result = run("upsert", "block", "--target-page", "Home", source, value,
                             "--update-tags", '["ResultTag"]',
                             "--update-properties", '{"Result Note" 1}', output=output)
                ids = result if output == "edn" else result["result"]
                stored_titles = titles
                if refs:
                    existing_uuid = entity(reference)["block/uuid"]
                    new_uuid = entity(title_id(new_page))["block/uuid"]
                    stored_titles = [title.replace("[[ExistingReference]]", f"[[{existing_uuid}]]")
                                     .replace(f"[[{new_page}]]", f"[[{new_uuid}]]") for title in titles]
                expected = [query('[:find ?e . :where [?e :block/title ?title] '
                                  f'[(clojure.string/starts-with? ?title {json.dumps(title.split(" [[", 1)[0], ensure_ascii=False)})]]')
                            for title in titles]
                print(f"{args.case} {source} {output} refs={refs}: {ids}; expected {expected}", flush=True)
                assert all(expected), expected
                assert entity(reference) == before, "Command metadata changed the reference page"
                for index, entity_id in enumerate(expected):
                    created = entity(entity_id)
                    assert created["block/title"] == stored_titles[index], created
                    is_root = index in (0, 3)
                    assert (property_value(created) == 1) == is_root, created
                    assert any(t["db/id"] == tag for t in created.get("block/tags", [])) == is_root, created
                if args.case == "metadata":
                    continue
                assert ids == expected, (ids, expected)
                reference_ids = [reference]
                if refs:
                    reference_ids.append(query(f'[:find ?e . :where [?e :block/title "{new_page}"]]'))
                snapshots = [entity(i) for i in reference_ids]
                for entity_id in ids:
                    run("upsert", "block", "--id", str(entity_id),
                        "--update-properties", f'{{:{property_key} 2}}')
                assert all(property_value(entity(i)) == 2 for i in expected)
                assert [entity(i) for i in reference_ids] == snapshots
                run("remove", "block", "--id", json.dumps([expected[0], reference]))
                assert entity(reference) == before, "Mixed block deletion changed the page"


if __name__ == "__main__":
    main()
