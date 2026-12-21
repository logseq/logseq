import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import Database from "better-sqlite3";
import { unstable_dev } from "wrangler";

const local = path => fileURLToPath(new URL(path, import.meta.url));

test("mobile can import a published snapshot after a single gzip decode", { timeout: 60_000 }, async t => {
  const worker = await unstable_dev(local("../test/sync_fixture.mjs"), {
    config: local("./wrangler.toml"), env: "", local: true, ip: "127.0.0.1",
    port: 0, inspectorPort: 0, persist: false,
    experimental: { disableExperimentalWarning: true, watch: false },
  });
  t.after(() => worker.stop());
  const base = `http://${worker.address}:${worker.port}`;
  assert.equal((await fetch(base + "/setup")).status, 200);

  // Frame the released client's Transit rows as a single receiptless mobile upload.
  const rows = Buffer.from((await readFile(local("../test/snapshot-2.0.3.json"), "utf8")).trim());
  const header = Buffer.alloc(4);
  header.writeUInt32BE(rows.length);
  const path = base + "/sync/mobile/snapshot";
  const upload = await fetch(path + "/upload?reset=true&finished=true&checksum=83200b37269b5a55", {
    method: "POST", body: Buffer.concat([header, rows]),
  });
  assert.equal(upload.status, 200, await upload.text());
  const metadata = await (await fetch(path + "/download")).json();
  assert.equal(metadata.t, 0);
  assert.equal(metadata["content-encoding"], "gzip");

  // Fetch consumes the HTTP gzip layer. A second gzip layer would hide the frame length.
  const response = await fetch(metadata.url);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("content-encoding"), "gzip");
  const bytes = Buffer.from(await response.arrayBuffer());
  const decoded = [];
  for (let offset = 0; offset < bytes.length;) {
    const size = bytes.readUInt32BE(offset);
    offset += 4;
    assert.ok(size > 0 && size <= bytes.length - offset);
    decoded.push(...JSON.parse(bytes.subarray(offset, offset + size)));
    offset += size;
  }
  assert.deepEqual(decoded, JSON.parse(rows));
});

test("retired reservations survive the asset cleanup queue and rolling upgrades", async t => {
  const db = new Database(":memory:");
  t.after(() => db.close());
  const migrate = async name => db.exec(await readFile(local(`./migrations/${name}.sql`), "utf8"));
  await migrate("0001_init");
  await migrate("0011_graph_asset_cleanup");
  const before = "dc4981ed-79e8-8ff3-aa9f-2480bde4538f";
  const after = "0e18dfba-125c-8d38-a66c-0b33705950c3";
  const remove = id => {
    db.prepare("INSERT INTO graphs (graph_id) VALUES (?)").run(id);
    db.prepare("DELETE FROM graphs WHERE graph_id = ?").run(id);
  };
  remove(before);
  await migrate("0012_retired_graph_reservations");
  remove(after);
  remove("23a545c5-7384-4ea8-b2e3-384ae657b235");
  assert.equal(db.prepare("DELETE FROM graph_asset_cleanup").run().changes, 3);
  assert.deepEqual(db.prepare("SELECT graph_id FROM retired_graph_reservations ORDER BY graph_id").pluck().all(),
    [after, before]);
});
