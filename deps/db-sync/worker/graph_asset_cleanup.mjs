// Claim one page per graph. An interrupted run leaves the lease to expire.
export async function processGraphAssetCleanup({ DB, LOGSEQ_SYNC_ASSETS: bucket }) {
  const { results } = await DB.prepare(`
    UPDATE graph_asset_cleanup SET due_at = unixepoch() + 300
    WHERE graph_id IN (
      SELECT graph_id FROM graph_asset_cleanup
      WHERE due_at <= unixepoch() ORDER BY due_at LIMIT 4
    )
    RETURNING graph_id, due_at
  `).all();

  for (const { graph_id: graphId, due_at: lease } of results) {
    try {
      // R2 lists are strongly consistent. Restarting at the prefix avoids
      // saving a cursor across partial deletes and retries.
      const page = await bucket.list({ prefix: graphId + "/", limit: 1000 });
      if (page.objects.length) {
        await bucket.delete(page.objects.map(object => object.key));
      }
      const sql = page.truncated
        ? "UPDATE graph_asset_cleanup SET due_at = unixepoch() WHERE graph_id = ? AND due_at = ?"
        : "DELETE FROM graph_asset_cleanup WHERE graph_id = ? AND due_at = ?";
      await DB.prepare(sql).bind(graphId, lease).run();
    } catch (error) {
      console.error("Graph asset cleanup failed", graphId, error);
    }
  }
}
