// A single unpublished graph, with D1 and SQLite-backed Durable Object storage.
export { SyncDO } from "../worker/dist/worker/main.js";

export default {
  async fetch(request, env) {
    const id = "mobile";
    const url = new URL(request.url);
    if (url.pathname === "/setup") {
      await env.DB.batch([
        env.DB.prepare("CREATE TABLE graphs (graph_id TEXT PRIMARY KEY, graph_ready_for_use INTEGER, graph_e2ee INTEGER, updated_at INTEGER)"),
        env.DB.prepare("INSERT INTO graphs VALUES (?, 0, 0, 0)").bind(id),
      ]);
      return new Response("ready");
    }
    url.searchParams.set("graph-id", id);
    const stub = env.LOGSEQ_SYNC_DO.get(env.LOGSEQ_SYNC_DO.idFromName(id));
    return stub.fetch(new Request(url, request));
  },
};
