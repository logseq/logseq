CREATE TABLE graph_asset_cleanup (
  graph_id TEXT PRIMARY KEY,
  due_at INTEGER NOT NULL
);

CREATE INDEX idx_graph_asset_cleanup_due ON graph_asset_cleanup(due_at);

CREATE TRIGGER enqueue_graph_asset_cleanup
AFTER DELETE ON graphs
BEGIN
  INSERT INTO graph_asset_cleanup(graph_id, due_at)
  VALUES (OLD.graph_id, unixepoch());
END;
