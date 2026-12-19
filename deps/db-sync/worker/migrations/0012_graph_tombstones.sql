create table if not exists graph_tombstones (
  graph_id text primary key
);

create trigger if not exists record_graph_tombstone
after delete on graphs
begin
  insert or ignore into graph_tombstones (graph_id)
  values (old.graph_id);
end;

-- Also protect against inserts from an older worker during rollout or rollback.
create trigger if not exists prevent_graph_recreation
before insert on graphs
when exists (select 1 from graph_tombstones where graph_id = new.graph_id)
begin
  select raise(ignore);
end;

-- Before this migration a retry could recreate a graph with cleanup still
-- queued. Do not delete that live graph's assets or mark it as deleted.
delete from graph_asset_cleanup
where exists (select 1 from graphs where graphs.graph_id = graph_asset_cleanup.graph_id);

-- Cleanup rows expire. Keep the deleted identities after the assets are gone.
insert or ignore into graph_tombstones (graph_id)
select graph_id from graph_asset_cleanup;
