"""Synthetic Cmd-K node replay. Only opaque task IDs and UUIDs leave the runner."""

import argparse
import csv
import json
import math
import random
import statistics
import subprocess
import unicodedata
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
from uuid import UUID

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "_build/default/test/native/test_search_native.exe"
UI = ROOT.parent / "ui/_build/default/test/ui_test/test/test_main.js"
FIELDS = "task ms pool backend visible outcome candidate hit mrr ndcg recall empty_error".split()
SPLITS = ["dev", "dev", "dev", "validation", "locked"]
# Each graph owns its vocabulary, UUID range, short keys and target families.
DOMAINS = [
    ("release", "发布", "项目云端版本需求测试", "Qz", "Café"),
    ("garden", "园艺", "花木春雨庭院苗圃果树", "Rb", "Résumé"),
    ("travel", "旅行", "车站航班酒店地图行程", "Sk", "Málaga"),
    ("studio", "画室", "画笔色彩素描艺术展览", "Tv", "Crème"),
    ("finance", "财务", "账本投资银行利润成本", "Wj", "Zürich"),
]
TERMS = "budget roadmap notes review checklist draft schedule risks issues report".split()
ZH = "预算 路线 笔记 复盘 清单 草稿 日程 风险 问题 报告".split()


def quote(text):
    return json.dumps(text, ensure_ascii=False)


def ref(uid):
    return f'[:block/uuid #uuid "{uid}"]'


@dataclass(frozen=True)
class Task:
    key: str
    bucket: str
    intent: str
    query: str
    target: str
    alternative: str
    scope: str
    complete: bool

    @property
    def language(self):
        if not any("\u4e00" <= c <= "\u9fff" for c in self.query):
            return "en"
        return "mixed" if any(c.isascii() and c.isalpha() for c in self.query) else "zh"


class Graph:
    def __init__(self, number):
        self.number = number
        self.docs = {}
        self.edits = []
        self.tasks = []

    def add(self, title, page=None, parent=None, alias=None):
        uid = str(UUID(int=(self.number + 1) * 100000 + len(self.docs)))
        self.docs[uid] = (title, page, parent, alias)
        return uid

    def transaction(self):
        rows = []
        for uid, (title, page, parent, alias) in self.docs.items():
            fields = f':block/uuid #uuid "{uid}" :block/title {quote(title)}'
            if page:
                fields += f" :block/page {ref(page)} :block/parent {ref(parent or page)}"
            else:
                fields += f" :block/name {quote(title.lower())} :block/tags [:logseq.class/Page]"
            if alias:
                fields += f" :block/alias [{ref(alias)}]"
            rows.append("{" + fields + "}")
        return "[" + " ".join(rows) + "]"

    def task(self, bucket, intent, query, target="", useful="", scope="", complete=False):
        key = f"g{self.number}-{len(self.tasks):03}"
        self.tasks.append(Task(key, bucket, intent, query, target, useful, scope, complete))


def corpus(n):
    g = Graph(n)
    en, zh, chars, prefix, accent = DOMAINS[n]
    journal = g.add(f"{en} journal")
    other = g.add(f"{zh}收件箱")
    for i in range(10):
        chinese = "项目复盘" if n == 0 and i == 3 else zh + ZH[i]
        for title in [f"{en} {TERMS[i]}", chinese, f"{en} {ZH[i]}"]:
            alias = g.add(f"{title} HQ") if i % 3 == 1 else None
            page = g.add(title, alias=alias)
            g.task("page", "alias" if alias else "canonical",
                   g.docs[alias][0] if alias else title, page, alias or "")

    # A phrase hit can suppress the only same-block all-term target.
    for i in range(8):
        for a, b in [(en, TERMS[i]), (zh, ZH[i]), (en, ZH[i])]:
            phrase = f"{a} {b}"
            direct = g.add(f"2026: {phrase} / {prefix}", journal)
            apart = g.add(f"{a} weekly team {b}", journal)
            if i % 2:
                g.task("block", "separated", phrase, apart, direct)
            else:
                g.task("block", "phrase", phrase, direct, apart)
    for term in ["page 15", "C++", "%", "_", "中😀x"]:
        title = term if n == 0 else f"{term} {prefix}"
        g.task("block", "literal", title, g.add(title, journal))
    common = f"{en} milestone"
    for i in range(125):
        g.add(f"{common} archive {i}", journal)
    g.task("block", "late", common, g.add(f"{common} final", journal))

    for i, char in enumerate(chars):
        for term in [char, chars[i:i+2] if i < 9 else char + chars[0]]:
            body = g.add(f"记录：{term}详情", journal)
            if i % 2:
                g.task("short", "body", term, body)
            else:
                g.task("short", "exact", term, g.add(term), body)

    base = f"{prefix} {'Project' if n == 0 else en}"
    for i in range(105):
        g.add(f"{base} Archive {i}")
    late = g.add(("Qz Próject" if n == 0 else base) + " Z")
    for query in [prefix.lower(), base.lower()]:
        g.task("mixed", "prefix", query, late)
    for i in range(7):
        name = f"{accent} {TERMS[i]}"
        folded = "".join(c for c in unicodedata.normalize("NFD", name)
                         if not unicodedata.combining(c))
        g.task("mixed", "accent", folded, g.add(name), complete=True)
        path = f"{zh}/{TERMS[i]}"
        g.task("mixed", "namespace", path, g.add(path))
    for i in range(4):
        for title, query in [
            (f"{en} planning {TERMS[i]}", f"{en[0]}p{TERMS[i][0]}"),
            (f"{zh}团队{ZH[i]}", zh[0] + ZH[i][0]),
            (f"{en} sprint {ZH[i]}", f"{en} sprnit {ZH[i]}"),
        ]:
            g.task("typo", "typo" if "sprnit" in query else "initials", query, g.add(title))

    for term in [f"{en} private", f"{zh}内部", f"{en} 密件"]:
        g.add(term + " restricted", other)
        g.task("scope", "outside", term + " restricted", scope=journal)
        local = term + " 42"
        g.add(local, other)
        g.task("scope", "inside", local, g.add(local, journal), scope=journal, complete=True)
        parent = g.add(f"{term} folder", other)
        hidden = term + " hidden"
        g.add(hidden, other, parent=parent)
        g.edits.append(f"[:db/add {ref(parent)} :logseq.property/hide? true]")
        g.task("scope", "hidden", hidden)
        old = term + " obsolete"
        alias = g.add(old)
        g.add(term + " active", alias=alias)
        g.edits.extend([f'[:db/add {ref(alias)} :block/title {quote(term + " new")}]',
                        f'[:db/add {ref(alias)} :block/name {quote(term.lower() + " new")}]'])
        g.task("scope", "renamed", old)
    return g


def replay(g, grades, repeats):
    lines = [g.transaction(), "[" + " ".join(g.edits) + "]"]
    tasks = {}
    for task in g.tasks:
        labels = grades.get(task.key, {})
        intended = [uid for uid, grade in labels.items() if grade == 3]
        if intended != ([task.target] if task.target else []):
            raise ValueError(f"Invalid intended grade: {task.key}")
        judgments = ",".join(f"{uid}:{grade}" for uid, grade in labels.items())
        tasks[task.key] = "\t".join([task.key, task.query, task.scope, task.target,
                                     judgments, str(task.complete).lower()])
    exported = subprocess.run(
        [BIN, "--baseline-rows"], text=True, stdout=subprocess.PIPE, check=True,
        input="\n".join(lines + [line + "\t\t" for line in tasks.values()]) + "\n")
    inputs = []
    for row in exported.stdout.splitlines():
        key, payload = row.split("\t", 1)
        inputs.append("\t".join(tasks[key].split("\t")[:3] + [payload]))
    ui = subprocess.run(["node", UI, "--search-baseline"], text=True, check=True,
                        input="\n".join(inputs), stdout=subprocess.PIPE)
    for row in ui.stdout.splitlines():
        key, orders = row.split("\t", 1)
        tasks[key] += "\t" + orders
    rng = random.Random(g.number)
    for _ in range(repeats + 1):
        lines.extend(rng.sample(list(tasks.values()), len(tasks)))
    run = subprocess.run([BIN, "--baseline"], input="\n".join(lines) + "\n",
                         text=True, stdout=subprocess.PIPE, check=True)
    rows = list(csv.DictReader(run.stdout.splitlines(), fieldnames=FIELDS, delimiter="\t"))
    if Counter(r["task"] for r in rows) != Counter(dict.fromkeys(tasks, repeats + 1)):
        raise ValueError("Incomplete replay")
    return rows[len(tasks):]


def blind_pool(graphs, results, path):
    # Pool both orders and the known positives, without scores, query text,
    # system identity, rank, split, or UUIDs encoding insertion order.
    pools = {}
    for row in results:
        pool = pools.setdefault(row["task"], set())
        for field in ["backend", "visible"]:
            pool.update(filter(None, row[field].split(",")))
    rows = []
    for g in graphs:
        def describe(uid):
            if uid not in g.docs:
                return "Built-in"
            title, page, _, alias = g.docs[uid]
            if alias:
                return f"Page: {title} (alias {g.docs[alias][0]})"
            return ("Block: " if page else "Page: ") + title

        for task in g.tasks:
            pool = pools[task.key] | {task.target, task.alternative}
            for uid in sorted(pool - {""}):
                goal = describe(task.target) if task.target else "None"
                rows.append((task.key, uid, task.intent, goal, describe(uid)))
    random.Random(795).shuffle(rows)
    with path.open("w") as out:
        writer = csv.writer(out, delimiter="\t")
        writer.writerow(["pair", "intent", "goal", "document"])
        for i, (_, _, *fields) in enumerate(rows):
            writer.writerow([i, *fields])
    with path.with_suffix(".key.tsv").open("w") as out:
        writer = csv.writer(out, delimiter="\t")
        writer.writerow(["pair", "task", "uuid"])
        for i, (key, uid, *_) in enumerate(rows):
            writer.writerow([i, key, uid])


def percentile(values, p):
    return sorted(values)[math.ceil(len(values) * p / 100) - 1]


def summary(label, rows, repeats):
    def mean(field):
        values = [float(r[field]) for r in rows if r[field]]
        return f"{statistics.mean(values):.3f}" if values else "-"

    times = [float(r["ms"]) for r in rows]
    p = [f"{percentile(times, k):.2f}" for k in [50, 95, 99]]
    return [label, len(rows) // repeats, *(mean(k) for k in ["candidate", "hit", "mrr", "ndcg", "recall"]),
            sum(bool(r["recall"]) for r in rows) // repeats, *p]


def report(graphs, rows, repeats, traces):
    metadata = {t.key: (SPLITS[g.number], t.bucket, t.intent, t.language)
                for g in graphs for t in g.tasks}
    for row in rows:
        row.update(zip(["split", "bucket", "intent", "language"], metadata[row["task"]]))
    if traces:
        with traces.open("w") as out:
            writer = csv.DictWriter(out, fieldnames=list(rows[0]))
            writer.writeheader()
            writer.writerows(rows)

    def show(label, subset):
        fields = summary(label, subset, repeats)
        print("| " + " | ".join(map(str, fields)) + " |")

    print("| Group | N | Candidate | Hit@1 | MRR@10 | nDCG@10 | Recall@10 | Labeled | p50 | p95 | p99 |")
    print("|" + "---|" * 11)
    show("All", rows)
    for field in ["split", "bucket", "language", "intent"]:
        for value in sorted({r[field] for r in rows}):
            show(f"{field}: {value}", [r for r in rows if r[field] == value])

    unique = {r["task"]: r for r in rows}
    print("Outcomes:", dict(Counter(r["outcome"] for r in unique.values())))
    print("Zero-result errors:", sum(r["empty_error"] == "true" for r in unique.values()))
    dev = [r for r in rows if r["split"] == "dev"]
    misses = [r for r in unique.values() if r["split"] == "dev" and r["hit"] == "0.000000"]
    for label, subset, order in [
        ("Worst misses", misses, lambda r: (float(r["ndcg"]), r["task"])),
        ("Slowest events", dev, lambda r: -float(r["ms"])),
    ]:
        print(label)
        for r in sorted(subset, key=order)[:10]:
            print(*(r[k] for k in ["task", "intent", "outcome", "pool", "ndcg", "ms"]))


def load_grades(graphs):
    # Document ordinals are local to each frozen graph, not search ranks.
    ids = {g.number: list(g.docs) for g in graphs}
    grades = {}
    with Path(__file__).with_name("search-judgments.tsv").open() as source:
        for row in csv.DictReader(source, delimiter="\t"):
            key = row["task"]
            docs = ids[int(key[1])]
            labels = {}
            for grade in (3, 2, 1):
                indices = row[f"grade{grade}"]
                if indices != "-":
                    for i in indices.split(","):
                        uid = docs[int(i)]
                        if uid in labels:
                            raise ValueError(f"Duplicate judgment: {key}")
                        labels[uid] = grade
            grades[key] = labels
    return grades


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--split", choices=["dev", "validation", "locked", "all"], default="dev")
    parser.add_argument("--repeats", type=int, default=5)
    parser.add_argument("--traces", type=Path, help="Write per-event CSV including locked IDs")
    parser.add_argument("--pool", type=Path, help="Export blinded synthetic judgments for review")
    args = parser.parse_args()
    if args.repeats < 1:
        parser.error("--repeats must be positive")
    graphs = [corpus(i) for i in range(len(SPLITS))]
    grades = load_grades(graphs)
    graphs = [g for g in graphs if args.split in ("all", SPLITS[g.number])]
    rows = [row for g in graphs for row in replay(g, grades, args.repeats)]
    if args.pool:
        blind_pool(graphs, rows, args.pool)
    report(graphs, rows, args.repeats, args.traces)


if __name__ == "__main__":
    main()
