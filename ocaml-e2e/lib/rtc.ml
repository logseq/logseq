(** RTC testing helpers, mirroring clj-e2e's [rtc.clj]. *)

open Fest.Promise

type rtc_tx = { local_tx : int option; remote_tx : int option }

let int_after ~label text =
  (* finds [":label <int-or-nil>"] in the EDN-ish payload *)
  let key = ":" ^ label in
  let key_len = String.length key in
  let text_len = String.length text in
  let rec find i =
    if i + key_len > text_len then None
    else if String.sub text i key_len = key then Some (i + key_len)
    else find (i + 1)
  in
  match find 0 with
  | None -> None
  | Some j ->
      let rec skip_spaces k =
        if k < text_len && text.[k] = ' ' then skip_spaces (k + 1) else k
      in
      let start = skip_spaces j in
      if start + 3 <= text_len && String.sub text start 3 = "nil" then None
      else
        let rec digits k =
          if k < text_len && text.[k] >= '0' && text.[k] <= '9' then
            digits (k + 1)
          else k
        in
        let stop = digits start in
        if stop = start then None
        else int_of_string_opt (String.sub text start (stop - start))

(** LUI publishes transaction counters in the hidden RTC indicator readout. *)
let get_rtc_tx env =
  let deadline = Js.Date.now () +. 30000. in
  let readout = Pw.q env "[data-testid='rtc-tx']" in
  let rec poll () =
    let* text = Pw.text_of_l readout in
    let tx =
      { local_tx = int_after ~label:"local-tx" text
      ; remote_tx = int_after ~label:"remote-tx" text }
    in
    if tx.local_tx <> None || tx.remote_tx <> None || Js.Date.now () > deadline
    then Js.Promise.resolve tx
    else
      let* () = Util.wait_timeout env 250. in
      poll ()
  in
  poll ()

let wait_idle env = Graph.wait_rtc_idle env ~timeout_ms:120000.

(** exec [body], then wait for the rtc-tx to advance past the previous max
    with local-tx = remote-tx. Returns the new tx numbers. The tx goal is
    checked before the idle settle — when the target is already applied,
    waiting on a full idle first only burns wall-clock (each wait_idle can
    sit 120s on a busy remote backlog). *)
let with_wait_tx_updated env body =
  let* m = get_rtc_tx env in
  let local = Option.value ~default:0 m.local_tx in
  let remote = Option.value ~default:0 m.remote_tx in
  let tx = max local remote in
  let* () = body () in
  let deadline = Js.Date.now () +. 240000. in
  let rec loop () =
    let* new_m = get_rtc_tx env in
    let new_local = Option.value ~default:0 new_m.local_tx in
    let new_remote = Option.value ~default:0 new_m.remote_tx in
    if new_local = new_remote && new_local > tx then
      Js.Promise.resolve new_m
    else if Js.Date.now () > deadline then
      Js.Promise.reject
        (Failure
           (Printf.sprintf "wait-tx-updated failed old=%d/%d new=%d/%d" local
              remote new_local new_remote))
    else
      let* () = wait_idle env in
      let* () = Util.wait_timeout env 300. in
      loop ()
  in
  loop ()

let wait_tx_update_to env new_tx =
  let deadline = Js.Date.now () +. 240000. in
  let rec loop () =
    let* m = get_rtc_tx env in
    let local = Option.value ~default:0 m.local_tx in
    if local >= new_tx then Js.Promise.resolve local
    else if Js.Date.now () > deadline then
      Js.Promise.reject
        (Failure
           (Printf.sprintf "wait-tx-update-to %d, last local-tx %d" new_tx
              local))
    else
      let* () = wait_idle env in
      let* () = Util.wait_timeout env 300. in
      loop ()
  in
  loop ()

let rtc_start env = Util.search_and_click env "(Dev) RTC Start"
let rtc_stop env = Util.search_and_click env "(Dev) RTC Stop"

(* uuid -> [title, parent-uuid, order, page-name] for every block on the
   frontend datascript state — lets a summary divergence be classified
   (missing entity vs '' title vs wrong parent/page) from the CI log. *)
let block_map_env env =
  Pw.eval_js env
    "(async () => { const q = globalThis.logseq && logseq.api && \
     logseq.api.datascript_query; if (!q) return {err:'no-q'}; \
     const rows = await q('[:find ?u ?t ?pe ?o ?pg :where \
     [?b :block/uuid ?u] [(get-else $ ?b :block/title \"\") ?t] \
     [(get-else $ ?b :block/parent -1) ?pe] \
     [(get-else $ ?b :block/order \"\") ?o] \
     [(get-else $ ?b :block/page -1) ?pg]]'); \
     const eids = await q('[:find ?e ?u :where [?e :block/uuid ?u]]'); \
     const names = await q('[:find ?e ?n :where [?e :block/name ?n]]'); \
     const e2u = new Map(eids.map(r => [r[0], r[1]])); \
     const e2n = new Map(names.map(r => [r[0], r[1]])); \
     const m = {}; for (const [u,t,pe,o,pg] of rows) \
     m[u] = [t, e2u.get(pe) ?? String(pe), String(o), \
     e2n.get(pg) ?? e2u.get(pg) ?? String(pg)]; return m; })()"

let block_map env p = Env.with_page env p (fun () -> block_map_env env)

let log_block_map_diff tag m1 m2 =
  let diffs =
    match Js.Json.decodeObject m1, Js.Json.decodeObject m2 with
    | Some d1, Some d2 ->
        Array.to_list (Js.Dict.keys d1) @ Array.to_list (Js.Dict.keys d2)
        |> List.sort_uniq String.compare
        |> List.filter_map (fun u ->
               let j u' = Option.map Js.Json.stringify u' in
               match Js.Dict.get d1 u, Js.Dict.get d2 u with
               | Some v1, Some v2
                 when Js.Json.stringify v1 = Js.Json.stringify v2 ->
                   None
               | v1, v2 ->
                   Some
                     (Printf.sprintf "  %s p1=%s p2=%s" u
                        (Option.value ~default:"MISSING" (j v1))
                        (Option.value ~default:"MISSING" (j v2))))
    | _ -> [ "block-map undecodable" ]
  in
  Js.log
    (Printf.sprintf "[validate-dbg] %s: %d block diffs\n%s" tag
       (List.length diffs)
       (String.concat "\n" (List.filteri (fun i _ -> i < 15) diffs)))

let summaries_equal s1 s2 =
  try
    E2e_assert.graph_summary_equal s1 s2;
    true
  with _ -> false

let validate_graphs_in_2_pages env page1 page2 =
  (* settle both clients fully before comparing — a local pending op is a
     legitimate one-sided difference until its echo lands, and a pull that
     is still draining leaves mid-window '' blocks on display *)
  let* () = Env.with_page env page1 (fun () -> Graph.wait_rtc_idle env ~timeout_ms:120000.) in
  let* () = Env.with_page env page2 (fun () -> Graph.wait_rtc_idle env ~timeout_ms:120000.) in
  let* s1 = Env.with_page env page1 (fun () -> Graph.validate_graph env) in
  let* s2 = Env.with_page env page2 (fun () -> Graph.validate_graph env) in
  if summaries_equal s1 s2 then Js.Promise.resolve ()
  else
    let* m1 = block_map env page1 in
    let* m2 = block_map env page2 in
    log_block_map_diff "2-pages" m1 m2;
    E2e_assert.graph_summary_equal s1 s2;
    Js.Promise.resolve ()

(** For two separate app instances — each env keeps its own console queue,
    so a failure dump shows the right instance's worker logs. *)
let validate_graphs_in_2_envs env1 env2 =
  let* () = Graph.wait_rtc_idle env1 ~timeout_ms:120000. in
  let* () = Graph.wait_rtc_idle env2 ~timeout_ms:120000. in
  let* s1 = Graph.validate_graph env1 in
  let* s2 = Graph.validate_graph env2 in
  if summaries_equal s1 s2 then Js.Promise.resolve ()
  else
    let* m1 = block_map_env env1 in
    let* m2 = block_map_env env2 in
    log_block_map_diff "2-envs" m1 m2;
    E2e_assert.graph_summary_equal s1 s2;
    Js.Promise.resolve ()
