-- Preserve a deletion tombstone for every graph id, not only UUIDv8 reservations.
INSERT OR IGNORE INTO retired_graph_reservations (graph_id)
SELECT graph_id FROM graph_asset_cleanup;

DROP TRIGGER IF EXISTS retire_graph_reservation;

CREATE TRIGGER retire_graph_reservation
AFTER DELETE ON graphs
BEGIN
  INSERT OR IGNORE INTO retired_graph_reservations (graph_id) VALUES (OLD.graph_id);
END;
