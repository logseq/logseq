type ('plan, 'receipt) t = {
  limit : int;
  entries : (string, ('plan, 'receipt) entry) Hashtbl.t;
}
and ('plan, 'receipt) entry = {
  registry : ('plan, 'receipt) t;
  key : string;
  fingerprint : string;
  mutable state : ('plan, 'receipt) state;
}
and ('plan, 'receipt) state =
  | Pending
  | Committing of 'plan
  | Uncertain of 'plan
  | Reconciling of 'plan
  | Finished of 'receipt
  | Conflict
  | Discarded

type ('plan, 'receipt) decision =
  | Start of ('plan, 'receipt) entry
  | Busy
  | Mismatch
  | Replay of 'receipt
  | Reconcile of ('plan, 'receipt) entry * 'plan
  | Full

let create ~limit =
  if limit < 0 then invalid_arg "Agent_ledger.create";
  { limit; entries = Hashtbl.create (max 1 limit) }

let is_current entry =
  match Hashtbl.find_opt entry.registry.entries entry.key with
  | Some current -> current == entry
  | None -> false

let ensure_current name entry =
  if not (is_current entry) then invalid_arg ("Agent_ledger." ^ name)

let acquire t ~key ~fingerprint =
  match Hashtbl.find_opt t.entries key with
  | Some entry ->
      if entry.fingerprint <> fingerprint then Mismatch
      else begin
        match entry.state with
        | Pending | Committing _ | Reconciling _ -> Busy
        | Uncertain plan ->
            entry.state <- Reconciling plan;
            Reconcile (entry, plan)
        | Finished receipt -> Replay receipt
        | Conflict -> Mismatch
        | Discarded -> invalid_arg "Agent_ledger.acquire"
      end
  | None ->
      if Hashtbl.length t.entries >= t.limit then Full
      else begin
        let entry = { registry = t; key; fingerprint; state = Pending } in
        Hashtbl.add t.entries key entry;
        Start entry
      end

let discard entry =
  ensure_current "discard" entry;
  match entry.state with
  | Pending ->
      entry.state <- Discarded;
      Hashtbl.remove entry.registry.entries entry.key
  | _ -> invalid_arg "Agent_ledger.discard"

let committing entry plan =
  ensure_current "committing" entry;
  match entry.state with
  | Pending | Reconciling _ -> entry.state <- Committing plan
  | _ -> invalid_arg "Agent_ledger.committing"

let uncertain entry =
  ensure_current "uncertain" entry;
  match entry.state with
  | Committing plan | Reconciling plan -> entry.state <- Uncertain plan
  | _ -> invalid_arg "Agent_ledger.uncertain"

let finish entry receipt =
  ensure_current "finish" entry;
  match entry.state with
  | Committing _ | Reconciling _ -> entry.state <- Finished receipt
  | _ -> invalid_arg "Agent_ledger.finish"

let conflict entry =
  ensure_current "conflict" entry;
  match entry.state with
  | Committing _ -> entry.state <- Conflict
  | _ -> invalid_arg "Agent_ledger.conflict"
