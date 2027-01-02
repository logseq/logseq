import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { generateKeyPairSync, sign } from "node:crypto";
import { once } from "node:events";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import { promisify } from "node:util";
import transit from "transit-js";

const run = promisify(execFile);
const host = "127.0.0.1";

async function listen(server) {
  server.listen(0, host);
  await once(server, "listening");
  return server.address().port;
}

async function fixture(t) {
  const { publicKey, privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const key = { ...publicKey.export({ format: "jwk" }), kid: "test", use: "sig", alg: "RS256" };
  const server = createServer((req, res) => {
    res.setHeader("Content-Type", "application/json");
    res.end(JSON.stringify(req.url === "/jwks" ? { keys: [key] } :
      { id_token: token, access_token: token, refresh_token: "fixture", expires_in: 7200 }));
  });
  const issuer = "http://" + host + ":" + await listen(server);
  t.after(() => server.close());
  const encode = value => Buffer.from(JSON.stringify(value)).toString("base64url");
  const now = Math.floor(Date.now() / 1000);
  const body = encode({ alg: "RS256", kid: key.kid, typ: "JWT" }) + "." + encode({
    sub: "302246b1-72ed-4d45-b531-e5f2e119dd75", "cognito:username": "e2etest",
    email: "e2etest@example.com", iss: issuer, aud: "local", token_use: "id",
    iat: now, exp: now + 7200,
  });
  const token = body + "." + sign("sha256", Buffer.from(body), privateKey).toString("base64url");
  return { issuer, token };
}

async function eventually(check) {
  for (let i = 0; ; i++) {
    try { return await check(); }
    catch (error) {
      if (i === 40) throw error;
      await sleep(200);
    }
  }
}

async function checkBaseline(current, page, expected) {
  const server = (await current("server list")).servers.find(item => item.graph === "Mixed");
  const get = (value, key) => value.get(transit.keyword(key));
  async function invoke(method, ...args) {
    const url = server["base-url"] + "/v1/invoke?method=" + encodeURIComponent("thread-api/" + method);
    const response = await fetch(url, {
      method: "POST",
      headers: { "Content-Type": "application/transit+json" },
      body: transit.writer("json").write([server.repo, transit.uuid(page), ...args]),
    });
    const result = await response.text();
    assert.equal(response.status, 200, result);
    return transit.reader("json").read(result);
  }
  const versions = await invoke("list-page-history", null, 50);
  const baseline = versions.find(row => get(row, "baseline?"));
  assert.ok(baseline, "the page existed before the server upgrade");
  const version = get(baseline, "t");
  const preview = await invoke("get-page-history-preview", version);
  const full = await invoke("get-page-history-version", version);
  assert.deepEqual(get(preview, "rows").map(row => get(row, "title")).sort(), expected);
  assert.deepEqual(get(full, "tree").map(row => get(row, "block/title")).sort(), expected);
}

const masterRoot = process.env.MASTER_ROOT && resolve(process.env.MASTER_ROOT);
const options = {
  skip: !masterRoot && "Set MASTER_ROOT to a built master checkout",
  timeout: 120000,
};

test("master and current clients keep syncing through a history failure", options,
  t => verifySync(t, "rollback"));
test("master and current clients keep syncing across server downgrade and re-upgrade", options,
  t => verifySync(t, "downgrade"));

async function verifySync(t, scenario) {
  const dir = await mkdtemp(join(tmpdir(), "history-sync-"));
  const { issuer, token } = await fixture(t);
  const candidate = resolve(import.meta.dirname, "../../..");
  const reservation = createServer();
  const port = await listen(reservation);
  await new Promise(done => reservation.close(done));
  const base = "http://" + host + ":" + port;
  let adapter;
  async function stop() {
    if (adapter?.exitCode === null && !adapter.signalCode) {
      adapter.kill();
      await once(adapter, "exit");
    }
  }
  async function start(root) {
    adapter = spawn(process.execPath, [join(root, "deps/db-sync/worker/dist/node-adapter.js")], {
      cwd: root, stdio: ["ignore", "ignore", "inherit"],
      env: { ...process.env, DB_SYNC_HOST: host, DB_SYNC_PORT: String(port),
        DB_SYNC_DATA_DIR: join(dir, "data"), NODE_PATH: join(root, "deps/db-sync/node_modules"),
        COGNITO_ISSUER: issuer, COGNITO_CLIENT_ID: "local", COGNITO_JWKS_URL: issuer + "/jwks" },
    });
    await eventually(async () => assert.equal((await fetch(base + "/health")).status, 200));
  }

  async function client(name, root, dist = join(root, "static")) {
    const home = join(dir, name);
    const data = join(home, "logseq");
    const config = join(data, "cli.edn");
    await mkdir(data, { recursive: true });
    await writeFile(join(data, "auth.json"), JSON.stringify({
      "id-token": token, "access-token": token, "refresh-token": "fixture",
    }));
    await writeFile(config, '{:http-base "' + base + '" :ws-url "' + base.replace("http:", "ws:") +
      '/sync/%s" :oauth-token-endpoint "' + issuer + '/token" :output-format :json}');
    return async (args, graph = "Mixed") => {
      const { stdout } = await run(process.execPath, [join(dist, "logseq-cli.js"), "--root-dir",
        data, "--config", config, "--output", "json", "--graph", graph,
        ...(Array.isArray(args) ? args : args.split(" "))], {
        cwd: root, timeout: 30000, env: { ...process.env, CLI_E2E_TEST: "true", HOME: home,
          LOGSEQ_DB_WORKER_NODE_SCRIPT: join(dist, "db-worker-node.js") },
      });
      const result = JSON.parse(stdout);
      assert.equal(result.status, "ok");
      return result.data;
    };
  }
  const master = await client("master", masterRoot);
  const current = await client("current", candidate, process.env.CURRENT_DIST);
  const fresh = await client("fresh", masterRoot);
  t.after(async () => {
    await Promise.allSettled([master("server stop", "Bootstrap"), ...[master, current, fresh].map(c => c("server stop"))]);
    await stop();
    await rm(dir, { force: true, recursive: true });
  });

  const pwd = " --e2ee-password 11111";
  const expected = [];
  async function add(c, title) {
    await c("upsert block --target-page Both --content " + title);
    expected.push(title);
  }
  async function blockId(c, title) {
    const { root } = await c("show --page Both");
    const block = root["block/children"].find(row => row["block/title"] === title);
    assert.ok(block, title);
    return block["db/id"];
  }
  async function edit(c, title, replacement) {
    await c(`upsert block --id ${await blockId(c, title)} --content ${replacement}`);
    expected[expected.indexOf(title)] = replacement;
  }
  async function remove(c, title) {
    await c("remove block --id " + await blockId(c, title));
    expected.splice(expected.indexOf(title), 1);
  }
  async function download(c) {
    await c("sync download" + pwd);
    await c("sync start" + pwd);
  }
  const check = (...clients) => eventually(async () => {
    const states = await Promise.all(clients.map(c => c("sync status")));
    const first = states[0];
    assert.ok(first["local-checksum"]);
    for (const s of states) {
      assert.equal(s["ws-state"], "open");
      assert.equal(s["last-error"], null);
      for (const k of ["pending-local", "pending-server", "failed-local"]) assert.equal(s[k], 0);
      for (const k of ["local", "remote"]) {
        assert.equal(s[k + "-tx"], first["local-tx"]);
        assert.equal(s[k + "-checksum"], first["local-checksum"]);
      }
    }
    for (const c of clients) {
      const page = await c("show --page Both");
      assert.deepEqual(page.root["block/children"].map(b => b["block/title"]).sort(), [...expected].sort());
    }
    t.diagnostic(clients.length + " clients at tx " + first["local-tx"] + " with " + expected.length + " blocks");
    return first;
  });

  await start(masterRoot);
  await master("graph create", "Bootstrap");
  await master("sync ensure-keys --upload-keys" + pwd, "Bootstrap");
  await master("server stop", "Bootstrap");
  await master("graph create --enable-sync" + pwd);
  await master("upsert page --page Both");
  await add(master, "Initial");
  const id = (await check(master))["graph-id"];
  await download(current);
  await check(master, current);
  await add(current, "BeforeUpgrade");
  await check(master, current);
  const baseline = [...expected].sort();
  async function switchServer(root) {
    await current("server stop");
    await master("server stop");
    await stop();
    await start(root);
    await master("sync start" + pwd);
    await current("sync start" + pwd);
    await check(master, current);
  }

  await switchServer(candidate);
  await add(current, "FromCurrent");
  await check(master, current);
  await master("sync stop");
  await add(master, "Offline");
  await add(current, "WhileAway");
  await master("sync start" + pwd);
  await check(master, current);

  await edit(current, "Initial", "Updated🛶");
  await check(master, current);
  const pageId = (await current("show --page Both")).root["db/id"];
  const page = (await current(["query", "--query", `[:find ?u . :where [${pageId} :block/uuid ?u]]`])).result;
  await checkBaseline(current, page, baseline);
  const file = join(dir, "data/graphs", id, "db.sqlite");
  const db = new DatabaseSync(file);
  if (scenario === "rollback") {
    db.exec("create trigger fail_history before insert on history_entity_version begin select raise(rollback,'test projection failure'); end");
  }
  db.close();
  const history = () => fetch(base + "/sync/" + id + "/history/page-projection?page=" + page,
    { headers: { Authorization: "Bearer " + token } });
  const response = await history();
  assert.equal(response.status, 200);
  const projection = await response.json();
  assert.ok(projection["open-version"] > 0);
  if (scenario === "downgrade") await switchServer(masterRoot);
  await add(master, "FromMaster");
  await check(master, current);
  if (scenario === "downgrade") await switchServer(candidate);
  assert.equal((await history()).status, 503);
  await add(current, "AfterFault");
  await download(fresh);
  await check(master, current, fresh);
  await edit(master, "FromCurrent", "EditedByMaster");
  await check(master, current, fresh);
  await remove(current, "EditedByMaster");
  await check(master, current, fresh);
  await remove(fresh, "Updated🛶");
  const final = await check(master, current, fresh);
  const journal = new DatabaseSync(file, { readOnly: true });
  try {
    const entries = journal.prepare("select t from tx_log order by t").all();
    assert.deepEqual(entries.map(row => row.t),
      Array.from({ length: final["remote-tx"] }, (_, i) => i + 1));
    assert.deepEqual(journal.prepare("pragma table_info(tx_log)").all().map(row => row.name),
      ["t", "tx", "created_at", "outliner_op", "tx_id"]);
  } finally {
    journal.close();
  }
}
