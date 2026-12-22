-- UUIDv8 reservations can be replayed long after the R2 cleanup lease expires.
CREATE TABLE retired_graph_reservations (graph_id TEXT PRIMARY KEY);

INSERT INTO retired_graph_reservations (graph_id)
SELECT graph_id FROM graph_asset_cleanup WHERE substr(graph_id, 15, 1) = '8';

-- Cover deletions by older Workers during rollout and direct maintenance jobs.
CREATE TRIGGER retire_graph_reservation
AFTER DELETE ON graphs
WHEN substr(OLD.graph_id, 15, 1) = '8'
BEGIN
  INSERT OR IGNORE INTO retired_graph_reservations (graph_id) VALUES (OLD.graph_id);
END;
