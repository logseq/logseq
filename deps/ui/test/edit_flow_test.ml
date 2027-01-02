module U = Unicode_samples

(* Behavior regressions for the shared editing pipeline — the same
   source compiles under Melange (test_main.js) and under the native
   native test entry. Scenarios drive the REAL call path:

     Editor_keys.apply_input ~-> Edit_input.handle ~-> Edit_model
                                ~-> Edit_input.route ~-> editor_actions
                                ~-> Outliner_ops ~-> worker (faked)

   so the boundary defects the migration targets fail loudly:

   - composition: preedit never reaches the model nor the worker;
     commit schedules exactly one save; cancel/blur keep source+selection
   - save ordering: the 400ms debounce saves the latest buffer only;
     a pending text save flushes BEFORE structural ops and before
     undo/redo; input queued while a structure op is in flight is
     replayed; a failed apply does not advance the committed base
   - dirty-buffer refresh: resync replaces the open buffer only when
     clean; force (undo/redo) resynchronizes to worker truth even over
     typed text; committed-but-unrefreshed titles are not clobbered
   - deferred geometry: measure returns no caret before a reply exists;
     stale/incomplete host line measurements are rejected
     (measured_partitions)
   - structural input: Enter / repeated Enter / Delete merge /
     Backspace merge / indent / outdent preserve ordering, focus,
     caret, and editing session identity

   Per-runtime plumbing is injected through [host]; the test bodies are
   identical. *)

open Test_check
open Promise_ext
module S = Editor_state
module A = Editor_actions
module Ops = Outliner_ops
module EI = Edit_input
module EM = Edit_model
module W = Wire

(* ---------- per-runtime plumbing ---------- *)

type host =
  { repo : string
      (* the repo id every worker-facing call must carry *)
  ; stage : Model.page option -> unit
      (* the drive harness's Runtime.model stub is decoupled from the
         mounted app model: stage the page (plus repo + route) that
         S.find / page_blocks read *)
  ; sync_page : unit -> unit
      (* mirror !Runtime.current_page into the Runtime.model stub *)
  ; wait_ms : int -> unit Js.Promise.t
      (* outlast the 400ms save debounce and 0ms focus timers.
         web: real setTimeout. native: sleep + Host.drain *)
  ; reject_promise : string -> W.t Js.Promise.t
      (* a promise that rejects — for the failed-apply path; the two
         runtimes construct rejections differently *)
  ; base_handler : string -> W.t list -> W.t
      (* the harness's canned worker — calls outside the editing
         surface delegate to it so in-flight suite work keeps
         resolving *)
  ; snapshot : unit -> Model.t
  ; restore : Model.t -> unit
  ; native : bool  (* byte-offset runtime — widget pushback semantics *)
  }

(* poll until no structure op holds the input gate and nothing is
   queued — a prior test's in-flight run_structure otherwise silently
   swallows this test's key events (they queue, never apply) *)
let rec settle (h : host) n : unit Js.Promise.t =
  if
    n <= 0
    || ((not (S.structure_pending ()))
        && Queue.is_empty S.pending_edit_actions
        && Option.is_none !S.merge_plan_seq)
  then Js.Promise.resolve ()
  else
    let* () = h.wait_ms 25 in
    settle h (n - 1)

(* Hold the structural input gate without depending on a particular
   structural operation; these tests exercise queued input ordering. *)
let hold_structure_input () =
  let token = ref () in
  S.structure_owner := Some
    { S.structure_token = token
    ; S.structure_completion = Js.Promise.resolve ()
    ; S.structure_phase = S.Structure_committing
    }

let release_structure_input () = S.structure_owner := None

(* ---------- model <-> wire fixtures ---------- *)

let rec block_w (b : Model.block) : W.t =
  W.Map
    ([ W.Keyword "block/uuid", W.Uuid (Option.get b.Model.block_uuid)
    ; W.Keyword "block/title", W.String b.Model.block_title
    ; W.Keyword "block/children",
      W.List (List.map block_w b.Model.block_children)
    ] @ (if b.block_is_page then [W.Keyword "block/name", W.String b.block_title] else [])
      @ Option.to_list (Option.map (fun order_type ->
      W.Keyword "logseq.property/order-list-type", W.String order_type) b.block_order_list))

let page_w (p : Model.page) : W.t =
  W.List (List.map block_w p.Model.page_blocks)

(* ---------- fake worker ---------- *)

let calls : string list ref = ref []
let ops : W.t list ref = ref []
let repo_ok = ref true

(* answers every surface the editing paths touch; get-page-blocks-tree
   re-encodes the CURRENT app page so native synchronous resolution and
   web microtask resolution see the same post-op truth *)
(* the fake worker's only truth mutation: save-block retitles by uuid,
   delete-blocks drops rows recursively.  idempotent by uuid — the
   optimistic splice already published the same rows *)
let apply_ops (h : host) (os : W.t list) =
  let get m k =
    match m with
    | W.Map kvs -> (
        match List.assoc_opt (W.Keyword k) kvs with
        | Some v -> Some v
        | None -> List.assoc_opt (W.String k) kvs)
    | _ -> None
  in
  let title_of bm =
    match get bm "block/title" with Some (W.String t) -> t | _ -> ""
  in
  let uuid_of bm =
    match get bm "block/uuid" with
    | Some (W.Uuid u) -> u
    | Some (W.String u) -> u
    | _ -> ""
  in
  let rec rename u t blocks =
    List.map
      (fun (b : Model.block) ->
        let b =
          if b.Model.block_uuid = Some u then
            { b with Model.block_title = t }
          else b
        in
        { b with Model.block_children = rename u t b.Model.block_children })
      blocks
  in
  let rec drop us blocks =
    List.filter_map
      (fun (b : Model.block) ->
        match b.Model.block_uuid with
        | Some u when List.mem u us -> None
        | _ -> Some { b with Model.block_children = drop us b.Model.block_children })
      blocks
  in
  let apply_one blocks = function
    | W.Array [ W.Keyword "save-block"; W.Array (bm :: _) ] ->
        rename (uuid_of bm) (title_of bm) blocks
    | W.Array [ W.Keyword "delete-blocks"; W.Array (W.List us :: _) ] ->
        drop
          (List.filter_map
             (fun w ->
               match w with
               | W.Uuid u -> Some u
               | W.String u -> Some u
               | _ -> None)
             us)
          blocks
    | _ -> blocks
  in
  match !Runtime.current_page with
  | None -> ()
  | Some p ->
      Runtime.current_page :=
        Some
          { p with
            Model.page_blocks = List.fold_left apply_one p.Model.page_blocks os
          };
      h.sync_page ()

let worker_handler (h : host) name args : W.t =
  calls := !calls @ [ name ];
  match name with
  | "thread-api/get-block-property-areas" -> Fake_worker.empty_property_areas
  | "thread-api/apply-outliner-ops" -> (
      (match args with
       | [ W.String _repo; W.Array os; _ ] -> ops := !ops @ os
       | _ -> ());
      (match args with
       | [ W.String _repo; W.Array os; _ ] -> apply_ops h os
       | _ -> ());
      W.Map [ W.Keyword "result", W.Nil ])
  | "thread-api/get-page-blocks-tree" -> (
      match !Runtime.current_page with
      | Some p -> page_w p
      | None -> W.List [])
  | "thread-api/get-block-parents" -> W.List []
  | "thread-api/get-render-snapshots" -> W.Map []
  | "thread-api/get-file-content" -> W.String "{}"
  | "thread-api/undo-redo-undo" | "thread-api/undo-redo-redo" -> W.Nil
  | _ -> W.Nil

let owned_call = function
  | "thread-api/apply-outliner-ops" | "thread-api/get-page-blocks-tree"
  | "thread-api/get-block-parents" | "thread-api/get-render-snapshots"
  | "thread-api/get-file-content" | "thread-api/undo-redo-undo"
  | "thread-api/undo-redo-redo" -> true
  | _ -> false

let install_worker ~repo (h : host) =
  calls := [];
  ops := [];
  repo_ok := true;
  ignore
    (Fake_worker.install (fun name args ->
         if name = "thread-api/apply-outliner-ops" then (
           calls := !calls @ [ name ];
           (match args with
            | W.String r :: _ -> if r <> repo then repo_ok := false
            | _ -> repo_ok := false);
           (match args with
            | [ _; W.Array os; _ ] -> ops := !ops @ os; apply_ops h os
            | _ -> ());
           (* record then delegate — the harness handler keeps its own
              op logs (sdk_ops_log etc.) up to date for deferred
              assertions elsewhere in the suite *)
           h.base_handler name args)
         else if owned_call name then worker_handler h name args
         else h.base_handler name args))

let install_rejecting_worker (h : host) =
  calls := [];
  ops := [];
  Runtime.worker :=
    Some
      { Worker_client.invoke_fn =
          (fun name args ->
            calls := !calls @ [ name ];
            if owned_call name then h.reject_promise ("worker rejects: " ^ name)
            else Js.Promise.resolve (h.base_handler name args))
      ; on_message = (fun _ _ -> ())
      ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())
      }

(* ---------- op/call inspection ---------- *)

let op_name (o : W.t) =
  match o with
  | W.Array (W.Array (W.Keyword n :: _) :: _)
  | W.List (W.Array (W.Keyword n :: _) :: _)
  | W.Array (W.Keyword n :: _) -> n
  | _ -> "?"

let op_names () = List.map op_name !ops

let rec wire_has s (w : W.t) =
  match w with
  | W.String t -> t = s
  | W.Array xs | W.List xs | W.Set xs -> List.exists (wire_has s) xs
  | W.Map kvs -> List.exists (fun (k, v) -> wire_has s k || wire_has s v) kvs
  | W.Tagged (_, x) -> wire_has s x
  | _ -> false

let save_ops () = List.filter (fun o -> op_name o = "save-block") !ops

(* ---------- staging ---------- *)

let stage_page (h : host) blocks =
  let p = Test_check.page blocks in
  h.stage (Some p);
  Runtime.send (Action.Page_loaded p)

let editing_now () = Option.get (S.editing ())

let set_editing ~uuid ~buffer ~caret ~base =
  S.set (fun st ->
      { st with
        S.editing =
          Some (S.mk_editing ~caret ~uuid ~buffer ~scope:"main" ~base ())
      })

let titles_of (p : Model.page) =
  List.map (fun (b : Model.block) -> b.Model.block_title) p.Model.page_blocks

let current_titles () =
  match !Runtime.current_page with
  | Some p ->
      List.map
        (fun (b : Model.block) ->
          S.title_for (Option.get b.Model.block_uuid) b.Model.block_title)
        p.Model.page_blocks
  | None -> []

let reset_editor () =
  Ops.cancel_pending_save ();
  release_structure_input ();
  Queue.clear S.pending_edit_actions;
  S.pending_focus := None;
  S.set (fun st -> { st with S.editing = None })

(* ---------- composition ---------- *)

let test_composition (h : host) ~preview ~commit =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "hello" ];
  set_editing ~uuid:"b1" ~buffer:"hello" ~caret:5 ~base:"hello";
  install_worker ~repo:h.repo h;
  let m () = (editing_now ()).S.model in
  (* preedit: never reaches the model source, never reaches the worker *)
  Editor_keys.apply_input "b1" (EI.Composition (EI.Comp_start, ""));
  check "comp start keeps source" ((m ()).EM.source = "hello");
  check "comp start composing" (EM.composing (m ()));
  Editor_keys.apply_input "b1" (EI.Composition (EI.Comp_update, preview));
  check "comp update keeps source" ((m ()).EM.source = "hello");
  check "comp update keeps composing" (EM.composing (m ()));
  check "comp update keeps caret" ((m ()).EM.caret = 5);
  (* flushing during preedit emits no save — preedit is inert *)
  let* () = Ops.flush_pending_save () in
  check "preedit schedules no save" (save_ops () = []);
  (* commit: model gains the text once, and exactly one save is queued *)
  Editor_keys.apply_input "b1" (EI.Composition (EI.Comp_end, commit));
  check "comp end commits once" ((m ()).EM.source = ("hello" ^ commit));
  check "comp end clears composing" (not (EM.composing (m ())));
  let* () = Ops.flush_pending_save () in
  (match save_ops () with
   | [ sop ] -> check "commit saves once" (wire_has ("hello" ^ commit) sop)
   | sos ->
       check "commit saves once" false;
       Js.log ("save ops: " ^ string_of_int (List.length sos)));
  (* cancel: source + selection preserved, no save *)
  set_editing ~uuid:"b1" ~buffer:"hello" ~caret:5 ~base:"hello";
  ops := [];
  Editor_keys.apply_input "b1" (EI.Composition (EI.Comp_start, ""));
  Editor_keys.apply_input "b1" (EI.Composition (EI.Comp_update, preview));
  Editor_keys.apply_input "b1" (EI.Composition (EI.Comp_cancel, ""));
  check "comp cancel keeps source" ((m ()).EM.source = "hello");
  check "comp cancel keeps caret" ((m ()).EM.caret = 5);
  check "comp cancel not composing" (not (EM.composing (m ())));
  let* () = Ops.flush_pending_save () in
  check "comp cancel schedules no save" (save_ops () = []);
  (* blur mid-composition: cancels the composition, keeps source +
     caret, reports the blur *)
  Editor_keys.apply_input "b1" (EI.Composition (EI.Comp_start, ""));
  Editor_keys.apply_input "b1" (EI.Composition (EI.Comp_update, preview));
  Editor_keys.apply_input "b1" EI.Blur;
  check "blur ends composition" (not (EM.composing (m ())));
  check "blur keeps source" ((m ()).EM.source = "hello");
  check "blur keeps caret" ((m ()).EM.caret = 5);
  check "blur routed to focused=false" (!S.focused_block = None);
  let* () = Ops.flush_pending_save () in
  check "blur schedules no save" (save_ops () = []);
  reset_editor ();
  Js.Promise.resolve ()

(* ---------- save ordering ---------- *)

let test_save_debounce (h : host) first second =
  let expected = "hello" ^ first ^ second in
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "hello" ];
  set_editing ~uuid:"b1" ~buffer:"hello" ~caret:5 ~base:"hello";
  install_worker ~repo:h.repo h;
  (* Two keystrokes collapse to one save of the latest buffer. *)
  Editor_keys.apply_input "b1" (EI.Insert first);
  Editor_keys.apply_input "b1" (EI.Insert second);
  check "typing publishes buffer" ((editing_now ()).S.buffer = expected);
  let* () = h.wait_ms 500 in
  (match save_ops () with
   | [ sop ] -> check "debounce saves latest once" (wire_has expected sop)
   | sos ->
       check "debounce saves latest once" false;
       Js.log ("save ops: " ^ string_of_int (List.length sos)));
  check "commit advances base" ((editing_now ()).S.base = expected);
  check "commit displays saved title" (current_titles () = [ expected ]);
  check "ops carry the repo" !repo_ok;
  reset_editor ();
  let raw = "[[Reference alias]]" in
  let canonical = "[[11111111-2222-4333-8444-555555555555]]" in
  stage_page h [ Test_check.block "b1" canonical ];
  set_editing ~uuid:"b1" ~buffer:"" ~caret:0 ~base:canonical;
  let revision = ref 0 in
  let canonical_host =
    { h with base_handler = (fun name args ->
        let result = h.base_handler name args in
        if name <> "thread-api/apply-outliner-ops" then result
        else begin
          (* The worker already holds the canonical reference. Alias
             normalization makes this save a no-op, with no touched row. *)
          apply_ops h
            [ Ops.op "save-block"
                [ W.Map
                    [ W.kw "block/uuid", W.Uuid "b1"
                    ; W.kw "block/title", W.String canonical ]
                ; W.Map [] ] ];
          incr revision;
          W.Map
            [ W.kw "result", W.Nil
            ; W.kw "delta", W.Map
                [ W.kw "rev", W.Int !revision
                ; W.kw "blocks", W.Map []
                ; W.kw "deleted", W.Map []
                ; W.kw "children", W.Map [] ] ]
        end) }
  in
  install_worker ~repo:h.repo canonical_host;
  Editor_keys.apply_input "b1" (EI.Insert raw);
  let* () = h.wait_ms 500 in
  check "canonical acknowledgement advances the editable base"
    ((editing_now ()).S.base = raw);
  check "autosave does not mask the canonical reference"
    (current_titles () = [ canonical ]);
  let* () = A.commit_result "b1" raw in
  check "no-op commit does not restore the reference alias"
    (current_titles () = [ canonical ]);
  reset_editor ();
  Js.Promise.resolve ()

let test_leading_blank_line (h : host) =
  let title = (U.han_grin ^ " text") in
  let uuid = "b1" in
  stage_page h [Test_check.block uuid title];
  set_editing ~uuid ~buffer:title ~caret:0 ~base:title;
  install_worker ~repo:h.repo h;
  Editor_keys.apply_input uuid (EI.Key (EM.key_ev ~shift:true "Enter", false));
  Editor_keys.apply_input uuid (EI.Insert "New ");
  let* () = Ops.flush_pending_save () in
  check "Autosave retains the leading blank line during editing"
    (current_titles () = ["\nNew " ^ title]);
  A.exit_edit ~select:true;
  let* () = settle h 40 in
  check "Exiting after autosave removes the leading blank line from the stored title"
    (A.model_title uuid = "New " ^ title);
  reset_editor ();
  let stored = "\n" ^ title in
  stage_page h [Test_check.block uuid stored];
  A.enter_edit uuid 1;
  let* () = settle h 40 in
  check "An existing leading blank line is reachable in the editor"
    ((editing_now ()).S.buffer = stored);
  Editor_keys.apply_input uuid (EI.Key (EM.key_ev "Backspace", false));
  check "Backspace removes only the leading line break"
    ((editing_now ()).S.buffer = title && (editing_now ()).S.model.EM.caret = 0);
  A.blur_commit ();
  let* () = settle h 40 in
  check "The blank line stays removed on blur" (A.model_title uuid = title);
  reset_editor ();
  Js.Promise.resolve ()

let test_acknowledged_save_before_broadcast (h : host) =
  let* () = settle h 40 in
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | (title, reject_refresh) :: rest ->
        reset_editor ();
        stage_page h [Test_check.block "b1" "old"];
        set_editing ~uuid:"b1" ~buffer:title ~caret:(String.length title) ~base:"old";
        let writes = ref 0 in
        Runtime.worker := Some
          { Worker_client.invoke_fn = (fun name args ->
              if name = "thread-api/apply-outliner-ops" then begin
                incr writes;
                Js.Promise.resolve (W.Map [W.kw "result", W.Nil])
              end else if name = "thread-api/get-page-blocks-tree" then
                if reject_refresh then h.reject_promise "deferred save refresh failed"
                else Js.Promise.resolve (page_w (Test_check.page [Test_check.block "b1" title]))
              else Js.Promise.resolve (h.base_handler name args))
          ; on_message = (fun _ _ -> ())
          ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
        Ops.schedule_save "b1" title;
        let* () = Ops.flush_pending_save () in
        check "Acknowledged autosave can precede the throttled page broadcast"
          ((editing_now ()).S.base = title && A.model_title "b1" = "old" && !writes = 1);
        A.blur_commit ();
        let* () = settle h 40 in
        check "Blur does not add a history transaction for an acknowledged buffer"
          (!writes = 1);
        check "A clean blur refreshes deferred truth or retains editing on refresh failure"
          (if reject_refresh then Option.is_some (S.editing ())
           else S.editing () = None && A.model_title "b1" = title);
        stage_page h [Test_check.block "b1" "old"];
        set_editing ~uuid:"b1" ~buffer:title ~caret:0 ~base:title;
        A.flush_edit ();
        let* () = h.wait_ms 25 in
        check "Navigation does not resave an acknowledged buffer before its broadcast"
          (!writes = 1 && S.editing () = None);
        stage_page h [Test_check.block "b1" "old"];
        set_editing ~uuid:"b1" ~buffer:"old" ~caret:3 ~base:title;
        A.flush_edit ();
        let* () = h.wait_ms 25 in
        check "Returning to the stale page title still saves a changed buffer"
          (!writes = 2 && S.editing () = None);
        run rest
  in
  let* () = run ["saved", false; "", false; "saved", true;
                 U.rare_nfd_emoji, false; (U.arabic ^ U.jamo ^ U.un_flag), true] in
  reset_editor ();
  Js.Promise.resolve ()

let test_embed_persists_erased_buffer (h : host) =
  let* () = settle h 40 in
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | prefix :: rest ->
        let query = "Embed destination" in
        let saved_query = prefix ^ query in
        stage_page h [ Test_check.block "b1" saved_query ];
        set_editing ~uuid:"b1" ~buffer:saved_query
          ~caret:(String.length saved_query) ~base:saved_query;
        let inserted_title = ref None in
        let embed_host =
          { h with base_handler = (fun name args ->
              match name, args with
              | "thread-api/apply-outliner-ops", [ _; W.Array os; _ ] ->
                  if List.exists (fun o -> op_name o = "insert-blocks") os then
                    inserted_title :=
                      Option.map (fun p -> titles_of p) !Runtime.current_page;
                  h.base_handler name args
              | _ -> h.base_handler name args) }
        in
        install_worker ~repo:h.repo embed_host;
        (* Autocomplete erases the query in the live editor, after the
           worker has already persisted it. *)
        A.update_model "b1" (fun m -> EM.set_source m prefix);
        A.insert_embed ~target_id:197;
        let rec wait remaining =
          if Option.is_some !inserted_title || remaining = 0 then
            Js.Promise.resolve ()
          else let* () = h.wait_ms 25 in wait (remaining - 1)
        in
        let* () = wait 40 in
        check "embed sees the persisted post-erase buffer, preserving its prefix"
          (!inserted_title = Some [ prefix ]);
        reset_editor ();
        run rest
  in
  run [ ""; "kept prefix " ]

let test_pending_save_order (h : host) =
  let* () = settle h 40 in
  stage_page h
    [ Test_check.block "b1" "hello"; Test_check.block "b2" "next" ];
  set_editing ~uuid:"b1" ~buffer:"hello" ~caret:5 ~base:"hello";
  install_worker ~repo:h.repo h;
  (* a structural op flushes the pending text save first — typed text
     inside the debounce window is not dropped *)
  Editor_keys.apply_input "b1" (EI.Insert "z");
  check "typed buffer pending" ((editing_now ()).S.buffer = "helloz");
  let* () = Ops.apply [ Ops.create_page "someday" ] in
  (match op_names () with
   | "save-block" :: "create-page" :: _ ->
       check "pending save precedes structural op" true
   | names ->
       check "pending save precedes structural op" false;
       Js.log ("ops: " ^ String.concat "," names));
  check "flush saved the buffer" (List.exists (wire_has "helloz") !ops);
  (* and before undo/redo as well — schedule_save is the public
     entry the input paths call; using it directly keeps the pending
     state deterministic regardless of reveal_dirty gating *)
  ops := [];
  calls := [];
  Ops.schedule_save "b1" "hellozq";
  (match !Ops.pending_save with
   | Some { Ops.uuid = "b1"; title = "hellozq"; _ } -> check "save queued pending" true
   | _ -> check "save queued pending" false);
  let* () = Ops.undo () in
  (match !calls with
   | "thread-api/apply-outliner-ops" :: "thread-api/undo-redo-undo" :: _ ->
       check "pending save precedes undo" true
   | names ->
       check "pending save precedes undo" false;
       Js.log ("calls: " ^ String.concat "," names));
  reset_editor ();
  Js.Promise.resolve ()

let test_fast_switch_waits_for_submitted_text (h : host) =
  let* () = settle h 40 in
  stage_page h [Test_check.block "b1" "old"; Test_check.block "b2" "second"];
  set_editing ~uuid:"b1" ~buffer:"first edit" ~caret:10 ~base:"old";
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let release = ref None in
  let submitted = ref [] in
  Runtime.worker := Some { worker with Worker_client.invoke_fn = (fun name args ->
      match name, args with
      | "thread-api/apply-outliner-ops", [_; W.Array operations; _]
        when List.exists (fun op -> op_name op = "save-block") operations ->
          submitted := !submitted @ operations;
          if List.exists (wire_has "first edit") operations then
            Js.Promise.make (fun ~resolve ~reject:_ ->
                release := Some (fun () ->
                    ignore (let* result = worker.Worker_client.invoke_fn name args in
                      resolve result [@u];
                      Js.Promise.resolve ())))
          else worker.Worker_client.invoke_fn name args
      | _ -> worker.Worker_client.invoke_fn name args) };
  let controlled = !Runtime.worker in
  let first = A.commit_result "b1" "first edit" in
  let rec wait_for_submit remaining =
    if Option.is_some !release || remaining = 0 then Js.Promise.resolve ()
    else let* () = h.wait_ms 10 in wait_for_submit (remaining - 1)
  in
  let* () = wait_for_submit 40 in
  set_editing ~uuid:"b2" ~buffer:"edit on second" ~caret:14 ~base:"second";
  let second = A.commit_result "b2" "edit on second" in
  set_editing ~uuid:"b1" ~buffer:"latest edit" ~caret:11 ~base:"first edit";
  let latest = A.commit_result "b1" "latest edit" in
  let undo = Ops.undo () in
  let* () = h.wait_ms 20 in
  S.prune_overrides ["b1"];
  check "an older render delta preserves the latest submitted title"
    (S.title_for "b1" "old" = "latest edit");
  check "later block edits wait for the older worker write"
    (List.length !submitted = 1);
  check "undo waits for accepted edits"
    (not (List.mem "thread-api/undo-redo-undo" !calls));
  Option.iter (fun finish -> finish ()) !release;
  let* () = first in
  let* () = second in
  let* () = latest in
  let* () = undo in
  check "the database receives the latest title after the earlier edit"
    (match !submitted with
     | [a; b; c] -> wire_has "first edit" a && wire_has "edit on second" b && wire_has "latest edit" c
     | _ -> false);
  (* The persisted base is stale while the first save is outstanding. *)
  reset_editor ();
  stage_page h [Test_check.block "b1" "latest edit"];
  Runtime.worker := controlled;
  submitted := [];
  release := None;
  set_editing ~uuid:"b1" ~buffer:"first edit" ~caret:10 ~base:"latest edit";
  let first = A.commit_result "b1" "first edit" in
  let* () = wait_for_submit 40 in
  check "The first edit reached the worker" (Option.is_some !release);
  A.update_model "b1" (fun m -> EM.set_source m "latest edit");
  A.flush_edit ();
  let exited = ref false in
  let close = A.after_pending_input (fun () -> exited := true; Js.Promise.resolve ()) in
  let* () = h.wait_ms 20 in
  check "Context changes wait for a submitted save after the editor unmounts" (not !exited);
  Option.iter (fun finish -> finish ()) !release;
  let* () = first in
  let* () = close in
  check "Reverting to the original title during an older write survives exit"
    (!exited && match !submitted with
     | [a; b] -> wire_has "first edit" a && wire_has "latest edit" b
     | _ -> false);
  Runtime.worker := Some worker;
  reset_editor ();
  Js.Promise.resolve ()

let test_suggestion_selection_commits_pending_save (h : host) =
  let* () = settle h 40 in
  let source = "前缀 [图谱别名]([[Project Atlas]])" in
  let target_start = String.length "前缀 [图谱别名](" in
  let target_uuid = "00000001-2026-1116-0000-000000000000" in
  let target_title = "Nov 16th, 2026" in
  let selected_source =
    "前缀 [图谱别名]([[" ^ target_uuid ^ "]])"
  in
  stage_page h [ Test_check.block "b1" source ];
  set_editing ~uuid:"b1" ~buffer:source ~caret:(target_start + 2) ~base:source;
  let target_entity =
    W.Map
      [ W.kw "block/uuid", W.Uuid target_uuid
      ; W.kw "block/title", W.String target_title
      ; W.kw "block/name", W.String "nov 16th, 2026" ]
  in
  let page_host =
    { h with base_handler = (fun name args ->
        match name, args with
        | "thread-api/get-case-page", [ W.String _; W.String title ]
          when title = target_title -> target_entity
        | "thread-api/get-blocks",
          [ W.String _; W.Array [ W.Map query ] ]
          when W.get (W.Map query) "id" = Some (W.Uuid target_uuid) ->
            W.List
              [ W.Map
                  [ W.kw "id", W.Uuid target_uuid
                  ; W.kw "block", target_entity ] ]
        | _ -> h.base_handler name args) }
  in
  install_worker ~repo:h.repo page_host;
  let previous_popup = !Popups_state.active in
  let popup = Popups_state.make (Signal.scheduler ()) in
  Popups_state.open_ac ~tpos:target_start ~autopair:false popup Popups_state.Page_ref;
  Editor_keys.apply_input "b1" (EI.Insert "Nov");
  let* () = h.wait_ms 450 in
  let query_before =
    match !Ops.pending_save with
    | Some save -> W.map_get save.Ops.opts "undo-redo/editor-info"
    | None -> None
  in
  check "autocomplete debounce retains the typed save"
    (match !Ops.pending_save with
     | Some save -> save.Ops.uuid = "b1" && save.title = A.live_buffer "b1"
     | None -> false);
  check "autocomplete debounce waits for its owner to close"
    (Option.is_some !Ops.pending_save_ready);
  check "autocomplete deadline does not persist the intermediate query"
    (save_ops () = []
     && not (List.mem "thread-api/apply-outliner-ops" !calls));
  check "typed query save keeps its original history before"
    (Option.is_some query_before);
  let row =
    W.Map
      [ W.kw "block/uuid", W.Uuid target_uuid
      ; W.kw "block/title", W.String target_title
      ; W.kw "page?", W.Bool true ]
  in
  let item = Popups_state.page_item_of_row 0 row in
  (match (Popups_state.get popup).Popups_state.ac with
   | Some ac ->
       check "page suggestion query tracks typed input" (ac.query = "Nov");
       Popups_state.set_ac popup (Some { ac with items = [ item ]; chosen = 0 });
       let ac = Option.get (Popups_state.get popup).Popups_state.ac in
       Popups_state.apply_item popup ac ~meta:false item
   | None -> check "page suggestion popup opens" false);
  check "page selection preserves the alias wrapper"
    (A.live_buffer "b1" = "前缀 [图谱别名]([[Nov 16th, 2026]])");
  let selected_before =
    match !Ops.pending_save with
    | Some save -> W.map_get save.Ops.opts "undo-redo/editor-info"
    | None -> None
  in
  check "page selection keeps the original history before"
    (Option.is_some query_before && selected_before = query_before);
  check "page selection replaces the deferred query payload"
    (match !Ops.pending_save with
     | Some save -> save.Ops.uuid = "b1" && save.title = A.live_buffer "b1"
     | None -> false);
  let* () = h.wait_ms 450 in
  check "page selection writes one canonical save"
    (match save_ops () with
     | [ sop ] -> wire_has selected_source sop
     | _ -> false);
  check "page selection clears its pending debounce"
    (Option.is_none !Ops.pending_save && Option.is_none !Ops.pending_save_ready);
  let* () = Ops.undo () in
  check "page selection is persisted before undo"
    (let persisted = current_titles () = [ selected_source ] in
     let saved = List.exists (wire_has selected_source) (save_ops ()) in
     if not (persisted && saved) then
       Js.log
         ("autocomplete persisted titles: "
          ^ String.concat " | " (current_titles ())
          ^ "; save ops: " ^ string_of_int (List.length (save_ops ())));
     persisted && saved);
  Popups_state.close_ac popup;
  Popups_state.active := previous_popup;
  reset_editor ();
  Js.Promise.resolve ()

let popup_key key =
  { Ui_services.x=0.;y=0.;shift=false;meta=false;ctrl=false;alt=false;
    composing=false;key=Some key;key_char=Some key;buttons=0;button=0;repeat=false;
    movement_x=0.;movement_y=0.;default_prevented=false;target=None;touches=[];
    detail=(fun _ -> None);detail_json=(fun _ -> None);clipboard_get=(fun _ -> "");
    clipboard_snapshot=(fun () -> Ui_services.empty_clipboard_snapshot);
    clipboard_set=(fun _ _ -> ());data_transfer_get=(fun _ -> "");files=[];has_files=false;
    prevent_default=(fun () -> ());stop_propagation=(fun () -> ());stop_immediate=(fun () -> ()) }

let test_pending_embed_selection (h : host) =
  let popup = Option.get !Popups_state.active in
  let row id title =
    W.Map [W.kw "block/uuid", W.Uuid (string_of_int id);
           W.kw "block/title", W.String title; W.kw "page?", W.Bool true;
           W.kw "db/id", W.Int id]
  in
  let first = row 197 "Target" and second = row 198 "Target Page" in
  let run ?(suffix = "") choose results =
    let* () = settle h 40 in
    stage_page h [ Test_check.block "b1" suffix ];
    set_editing ~uuid:"b1" ~buffer:("Tar" ^ suffix) ~caret:3 ~base:suffix;
    install_worker ~repo:h.repo h;
    let worker = Option.get !Runtime.worker in
    let finish = ref None in
    Runtime.worker := Some { worker with invoke_fn = (fun name args ->
      match name, args with
      | "thread-api/search-blocks", [_; W.String "Tar"; _] ->
          Js.Promise.resolve (W.List [first; second])
      | "thread-api/search-blocks", [_; W.String "Targ"; _] ->
          Js.Promise.make (fun ~resolve ~reject:_ ->
            finish := Some (fun () -> resolve (W.List results) [@u]))
      | _ -> worker.invoke_fn name args) };
    Popups_state.open_ac ~tpos:0 ~autopair:false ~query:"Tar" popup Popups_state.Embed_ref;
    let* () = h.wait_ms 25 in
    Editor_keys.apply_input "b1" (EI.Insert "g");
    let* () = h.wait_ms 180 in
    let resolve = Option.get !finish in
    choose ();
    resolve ();
    let* () = h.wait_ms 40 in
    let links = List.filter_map (function
      | W.Array [W.Keyword "insert-blocks"; W.Array (W.List [block] :: _)] ->
          W.map_get_int block "block/link"
      | _ -> None) !ops in
    let open_ = Option.is_some (Popups_state.get popup).ac in
    let text = A.live_buffer "b1" in
    Popups_state.close_ac popup;
    reset_editor ();
    Js.Promise.resolve (links, open_, text)
  in
  let key name = ignore (Popups_state.ac_keydown popup (popup_key name)) in
  let enter () = key "Enter" and click () = Popups_state.apply_index popup 1 in
  let* links, _, _ = run enter [second] in
  check "Enter embeds the first fresh match once" (links = [198]);
  let* links, _, _ = run click [second] in
  check "A pending click follows its node to a different row" (links = [198]);
  let* result = run click [first] in
  check "A vanished embed target leaves the search open" (result = ([], true, "Targ"));
  let* result = run enter [] in
  check "Enter dismisses an empty embed search" (result = ([], false, "Targ"));
  let* result = run (fun () -> enter (); key "Escape") [first] in
  check "Escape cancels a pending embed" (result = ([], false, "Targ"));
  let* result = run (fun () -> enter (); Editor_keys.apply_input "b1" (EI.Insert "e")) [first] in
  check "Typing cancels a pending embed" (result = ([], true, "Targe"));
  let* links, _, text = run (fun () -> enter (); A.set_caret "b1" 2) [first] in
  check "Moving the caret cancels a pending embed" (links = [] && text = "Targ");
  let suffix = "Keep this" in
  let* result = run ~suffix (fun () ->
    A.set_caret "b1" (String.length ("Targ" ^ suffix));
    enter ()) [first] in
  check "End before Enter preserves the text following an embed query"
    (result = ([], false, "Targ" ^ suffix));
  install_worker ~repo:h.repo h;
  Js.Promise.resolve ()

let test_node_reference_suggestions (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "" ];
  install_worker ~repo:h.repo h;
  let previous_popup = !Popups_state.active in
  let popup = Popups_state.make (Signal.scheduler ()) in
  let failed = ref false and searches = ref 0 in
  let finish_old = ref None in
  let target = "00000000-0000-0000-0000-000000000006" in
  let row uuid title page extra = W.Map
    ([W.kw "block/uuid",W.Uuid uuid;W.kw "block/title",W.String title;
      W.kw "page?",W.Bool page] @ extra) in
  let results = [
    row "target-page" "Target Page" true [W.kw "page-ref", W.Uuid "target-page"];
    row "class-page" "Whiteboard" true [W.kw "tag?",W.Bool true];
    row target "Target linked title" false
      [W.kw "block.temp/original-title",W.String "[[raw-reference-uuid]]"];
    row "b1" "Target editing block" false []] in
  Runtime.worker := Some { Worker_client.invoke_fn = (fun name args ->
    match name with
    | "thread-api/get-all-page-titles" ->
        Js.Promise.resolve (W.List [W.String "Tar private property"])
    | "thread-api/q" -> Js.Promise.resolve (W.List [])
    | "thread-api/search-blocks" ->
        incr searches;
        (match args with
         | [_; W.String "Targ"; _] ->
             Js.Promise.make (fun ~resolve ~reject:_ ->
               finish_old := Some (fun () -> resolve (W.List []) [@u]))
         | [_; W.String "Target"; _] -> Js.Promise.resolve (W.List results)
         | _ ->
             check "node search trims its query without changing the insertion range"
               (match args with [_;W.String query;_] -> query = "Tar" | _ -> false);
             if !failed then h.reject_promise "node search transport"
             else Js.Promise.resolve (W.List results))
    | _ -> Js.Promise.resolve (h.base_handler name args));
    on_message = (fun _ _ -> ());
    dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  let open_query buffer caret query =
    set_editing ~uuid:"b1" ~buffer ~caret ~base:"";
    Popups_state.open_ac ~tpos:0 ~autopair:false ~query popup Popups_state.Page_ref in
  set_editing ~uuid:"b1" ~buffer:"Tar" ~caret:3 ~base:"";
  A.update_model "b1" EM.select_all;
  Editor_keys.apply_input "b1" (EI.Insert "[");
  Editor_keys.apply_input "b1" (EI.Insert "[");
  let* () = h.wait_ms 25 in
  (match (Popups_state.get popup).Popups_state.ac with
   | Some ac ->
       let item = List.nth ac.items ac.chosen in
       check "a prefix match from the worker does not replace wrapped text"
         (List.exists (fun it -> it.Popups_state.ai_label = "Target Page") ac.items
          && item.ai_act = Popups_state.Emit ("[[Tar]]", 0));
       Popups_state.apply_item popup ac ~meta:false item;
       check "accepting the wrapped name preserves the selection text"
         (A.live_buffer "b1" = "[[Tar]]")
   | None -> check "wrapped text starts a node search" false);
  Ops.cancel_pending_save ();
  Popups_state.close_ac popup;
  open_query "[[ Tar ]]" 7 " Tar ";
  let* () = h.wait_ms 25 in
  (match (Popups_state.get popup).Popups_state.ac with
   | Some ac ->
       check "node search retains backend nodes and complete NLP suggestions"
         (!searches > 0
          && List.exists (fun item -> item.Popups_state.ai_label = "Whiteboard") ac.items
          && List.for_all (fun term -> List.exists
              (fun item -> item.Popups_state.ai_key = "nlp:" ^ term) ac.items)
            ["Next year";"This year";"Last year";"Last Saturday";"This Saturday";"Next Saturday"]);
       check "node search does not invent private pages or suggest its editing block"
         (not (List.exists (fun item ->
            item.Popups_state.ai_label = "Tar private property"
            || item.ai_label = "Target editing block") ac.items));
       check "node search inserts the worker-provided page reference target"
         (List.exists (fun item ->
            item.Popups_state.ai_act = Popups_state.Emit ("[[target-page]]", 0))
            ac.items);
       (match List.find_opt (fun item ->
          item.Popups_state.ai_act = Popups_state.Emit ("[[" ^ target ^ "]]",0)) ac.items with
        | Some item ->
            check "node search displays resolved titles rather than raw UUID markup"
              (item.ai_label = "Target linked title");
            Popups_state.apply_item popup ac ~meta:false item;
            check "choosing a resolved block title still inserts its UUID reference"
              (A.live_buffer "b1" = "[[" ^ target ^ "]]")
        | None -> check "node search retains block results below pages and dates" false)
   | None -> check "node search keeps its owning autocomplete" false);
  Ops.cancel_pending_save ();
  Popups_state.close_ac popup;
  let before = !searches in
  open_query "[[Tar]]" 5 "Tar";
  let* () = h.wait_ms 25 in
  let current () = Option.get (Popups_state.get popup).Popups_state.ac in
  let displayed () = Popups_state.displayed_results (current ()) in
  let first = displayed () in
  Editor_keys.apply_input "b1" (EI.Insert "g");
  let* () = h.wait_ms 180 in
  check "A pending search retains the complete result list and its highlights"
    (Option.is_some !finish_old && displayed () = first);
  Editor_keys.apply_input "b1" (EI.Insert "e");
  Editor_keys.apply_input "b1" (EI.Insert "t");
  check "Repeated edits never publish the local-only list" (displayed () = first);
  let* () = h.wait_ms 180 in
  let latest = displayed () in
  check "Rapid edits issue only the last search and publish its results together"
    (!searches = before + 3 && fst latest = "Target" && (current ()).previous_results = None);
  Option.iter (fun finish -> finish ()) !finish_old;
  let* () = h.wait_ms 25 in
  check "An older response cannot clear newer node matches" (displayed () = latest);
  Popups_state.close_ac popup;
  Ops.cancel_pending_save ();
  let open_slash prefix =
    let source = prefix ^ "/Node reference" in
    set_editing ~uuid:"b1" ~buffer:source ~caret:(String.length source) ~base:prefix;
    Popups_state.open_ac ~tpos:(String.length prefix) ~autopair:false popup Popups_state.Slash;
    let ac = Option.get (Popups_state.get popup).Popups_state.ac in
    let item = Popups_state.mk_item ~key:"node-reference" ~label:"Node reference"
      (Popups_state.Switch Popups_state.Page_ref) in
    Popups_state.apply_item popup ac ~meta:false item in
  let rec slash_cases = function
    | [] -> Js.Promise.resolve ()
    | prefix :: rest ->
        open_slash prefix;
        check "Node reference slash conversion retains its prefix and opens balanced brackets"
          (A.live_buffer "b1"=prefix ^ "[[]]"
           && match (Popups_state.get popup).Popups_state.ac with
              | Some ac -> ac.tpos=String.length prefix && ac.tlen=2 && ac.query=""
                  && List.length ac.items=10
              | None -> false);
        Editor_keys.apply_input "b1" (EI.Insert "Tar");
        let* () = h.wait_ms 180 in
        (match (Popups_state.get popup).Popups_state.ac with
         | Some ac ->
             check "Node reference searches only the post-command term on a nonempty host"
               (ac.query="Tar");
             (match List.find_opt (fun item -> item.Popups_state.ai_act
                =Popups_state.Emit ("[[" ^ target ^ "]]",0)) ac.items with
              | Some item ->
                  Popups_state.apply_item popup ac ~meta:false item;
                  check "Choosing a node preserves the nonempty host and removes the ghost pair"
                    (A.live_buffer "b1"=prefix ^ "[[" ^ target ^ "]]")
              | None -> check "Slash node reference retains existing node choices" false)
         | None -> check "Slash node reference keeps its picker after typing" false);
        Ops.cancel_pending_save ();
        Popups_state.close_ac popup;
        slash_cases rest in
  let* () = slash_cases ["Keep host retake "; ""] in
  failed := true;
  open_query "[[Tar]]" 5 "Tar";
  let* () = h.wait_ms 25 in
  check "failed node search retains the query and local suggestions without cached private pages"
    (match (Popups_state.get popup).Popups_state.ac with
     | Some ac -> ac.query = "Tar"
         && List.exists (fun item -> item.Popups_state.ai_key = "new:Tar") ac.items
         && not (List.exists (fun item -> item.Popups_state.ai_label = "Tar private property") ac.items)
     | None -> false);
  Popups_state.close_ac popup;
  failed := false;
  let before = !searches in
  open_query "[[ ]]" 3 " ";
  let* () = h.wait_ms 25 in
  check "empty node-reference query offers the first 10 NLP dates without a graph search"
    (match (Popups_state.get popup).Popups_state.ac with
     | Some ac -> !searches = before && List.length ac.items = 10
         && List.for_all (fun item -> Str_util.starts_with_ci item.Popups_state.ai_key "nlp:") ac.items
         && List.exists (fun item -> item.Popups_state.ai_key = "nlp:Today") ac.items
         && not (List.exists (fun item -> item.Popups_state.ai_key = "nlp:Last year") ac.items)
     | None -> false);
  Popups_state.close_ac popup;
  Popups_state.active := previous_popup;
  Ops.cancel_pending_save ();
  install_worker ~repo:h.repo h;
  reset_editor ();
  Js.Promise.resolve ()

let test_reference_preview (h : host) =
  let* () = settle h 40 in
  let target = "00000000-0000-0000-0000-000000000001"
  and child = "00000000-0000-0000-0000-000000000002"
  and parent = "00000000-0000-0000-0000-000000000003" in
  let previous_worker = !Runtime.worker in
  let empty = ref false and failed_counts = ref false and failed_tree = ref false in
  let parent_lookups = ref 0 and requested_counts = ref [] in
  let large_preview = ref false in
  let summary uuid title = W.Map
    [W.kw "block/uuid",W.Uuid uuid; W.kw "block/title",W.String title] in
  let fetch_preview name =
    let* result = Popups_state.fetch_preview ~current:(fun () -> true) h.repo name in
    Js.Promise.resolve (Option.get result) in
  let body = W.Array [W.Map
    [W.kw "block/uuid",W.Uuid target; W.kw "block/title",W.String "Target block";
     W.kw "block/children",W.Array [summary child "Nested block"]]] in
  Runtime.worker := Some {Worker_client.invoke_fn=(fun name args ->
    match name,args with
    | "thread-api/get-page-route-info",[_;W.Uuid uuid] when uuid=target ->
        Js.Promise.resolve (W.Map [W.kw "page-uuid",W.Uuid target;
          W.kw "page-title",W.String "Target block"; W.kw "block-page-uuid",W.Uuid parent])
    | "thread-api/get-page-route-info",_ ->
        Js.Promise.resolve (summary parent "Containing Page")
    | "thread-api/get-block-page-info",_ ->
        incr parent_lookups; Js.Promise.resolve (summary parent "Containing Page")
    | "thread-api/get-blocks",_ ->
        Js.Promise.resolve (W.Array [W.Map [W.kw "block",summary target "Target block";
          W.kw "children",W.Array []]])
    | "thread-api/get-render-snapshots",[_;request]
      when W.get request "resources" =
        Some (W.Array [W.Array [W.kw "block-breadcrumb"; W.Uuid target; W.Int 8]]) ->
        let key = List.hd (W.elems (Option.get (W.get request "resources"))) in
        let path = W.Map [W.kw "ancestors", W.Array [summary parent "Containing Page"];
                          W.kw "ref-titles", W.Map []] in
        Js.Promise.resolve (W.Map [W.kw "slots", W.Map
          [W.Array [W.kw "resource"; key], W.Map [W.kw "value", path;
             W.kw "watch", W.Map [W.kw "all?", W.Bool false;
               W.kw "keys", W.Array [Subs_state.watch_key_uuid "entity" parent]]]]])
    | "thread-api/get-page-blocks-tree",[_;W.Int 61;_] ->
        Js.Promise.resolve (W.Array [W.Map [
          W.kw "db/id", W.Int 61; W.kw "block/uuid", W.Uuid target;
          W.kw "logseq.property/heading", W.Bool true;
          W.kw "block/children", W.Array [summary child "Nested block"] ]])
    | "thread-api/get-page-blocks-tree",_ ->
        if !failed_tree then h.reject_promise "preview tree transport"
        else if !large_preview then Js.Promise.resolve (W.Array (List.init 201 (fun index ->
          summary (Printf.sprintf "00000000-0000-0000-0001-%012d" index) "Row")))
        else Js.Promise.resolve (if !empty then W.Array [] else body)
    | "thread-api/get-render-snapshots",[_;request] ->
        let keys = Option.value (Option.map W.elems (W.get request "resources")) ~default:[] in
        requested_counts := keys :: !requested_counts;
        if !failed_counts then h.reject_promise "preview count transport"
        else (match keys with
          | [W.Array [W.Keyword "block-ref-counts"; W.Array uuids] as key]
            when List.length uuids <= 100 ->
              let counts = List.map (fun u -> u, W.Int (if u=W.Uuid child then 3 else 0)) uuids in
              Js.Promise.resolve (W.Map [W.kw "slots",W.Map
                [W.Array [W.kw "resource";key], W.Map [W.kw "value",W.Map counts]]])
          | _ -> failwith "Invalid tree reference count batch")
    | _ -> Js.Promise.resolve (h.base_handler name args));
    on_message=(fun _ _ -> ()); dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
  let* preview = fetch_preview target in
  check "A block preview uses its containing page for the header, not the block's title"
    (!parent_lookups=0 && preview.Popups_state.pc_title="Containing Page"
     && Option.bind preview.pc_page (fun page -> page.Model.page_uuid)=Some parent);
  check "A block preview retains its target as the insertion root and keeps descendants"
    (preview.pc_root_uuid=Some target
     && List.map (fun block -> block.Model.block_uuid) preview.pc_blocks=[Some target]
     && match preview.pc_blocks with
        | [block] -> List.map (fun child -> child.Model.block_uuid) block.block_children=[Some child]
        | _ -> false);
  check "Preview reference counts include nested blocks and omit zero badges"
    (preview.pc_ref_counts=Some [child,3]
     && !requested_counts = [[Views_wire.key_ref_counts [target;child]]]);
  let module Counts = Views_db.Journal_refs in
  let saved_counts = !Counts.current in
  Counts.current := None;
  requested_counts := [];
  let row = { (Test_check.block child "Visible") with block_db_id = Some 42;
    block_children = [Test_check.block target "Collapsed"] } in
  let* () = Counts.prime_page h.repo [row; row] in
  let* () = Counts.prime_page h.repo [row] in
  check "Page preparation resolves visible reference badges once before mount"
    (!requested_counts = [[Views_wire.key_ref_counts [child]]] &&
     match !Counts.current with
     | Some (repo, _, counts) -> repo = h.repo && Hashtbl.find_opt counts child = Some (Counts.Block_count 3)
     | None -> false);
  Counts.current := saved_counts;
  let link = {(Test_check.block "link" "") with Model.block_link=Some 61} in
  let* outline = Ops.fill_embed_children h.repo [] (ref Editor_state.String_set.empty)
      [Test_check.block ~children:[link] parent "Containing Page"] in
  check "Initial embed loading places the heading at its host depth and nests its child"
    (match outline with
     | [{block_children=[{block_embed_children=[root]; _}]; _}] ->
         Model.heading_level root = Some 3 &&
         List.map (fun (b : Model.block) -> b.block_level) root.block_children = [3]
     | _ -> false);
  let check_embed size =
    requested_counts := [];
    let nested = List.init (size - 2) (fun index ->
      Test_check.block (Printf.sprintf "00000000-0000-0000-0001-%012d" index) "") in
    let children = Test_check.block child "Nested" :: nested in
    let* roots = Ops.resolve_embed_ref_counts h.repo [Test_check.block ~children target "Root"] in
    check (Printf.sprintf "An embedded tree with %d blocks respects both snapshot limits" size)
      (List.length !requested_counts = (size + 99) / 100 &&
       match roots with
       | [root] -> root.Model.block_ref_count = 0 &&
           List.length root.block_children = size - 1 &&
           (List.hd root.block_children).block_ref_count = 3
       | _ -> false);
    Js.Promise.resolve ()
  in
  let* () = check_embed 49 in
  let* () = check_embed 201 in
  large_preview := true;
  requested_counts := [];
  let* closed = Popups_state.fetch_preview ~current:(fun () -> !requested_counts = []) h.repo target in
  check "Closing during the first preview count request stops the remaining batches"
    (closed = None && List.length !requested_counts = 1);
  requested_counts := [];
  let* complete = fetch_preview target in
  check "An open preview retains all rows and finishes every count batch"
    (List.length complete.pc_blocks = 201 && List.length !requested_counts = 3);
  large_preview := false;
  let lookups = !parent_lookups in
  let* page = fetch_preview "Containing Page" in
  check "Named page previews retain their own root without looking up a block parent"
    (page.pc_root_uuid=Some parent && page.pc_title="Containing Page"
     && !parent_lookups=lookups);
  let* document = Pane_document.load h.repo target in
  let document = Option.get document in
  check "A block pane shows its own block"
    (document.kind = Block && document.title = "Target block"
     && List.map (fun block -> block.Model.block_uuid) document.blocks = [Some target]);
  let leaf = List.hd (Layout_model.all_leaves (Layout_model.of_page (Layout_model.Block target))) in
  let pane document = Some (Pane_items.Pane (leaf, Some document)) in
  check "Outline updates keep the pane mounted while title changes refresh it"
    (Pane_items.same_document (pane document) (pane { document with blocks = [] })
     && not (Pane_items.same_document (pane document) (pane { document with title = "Renamed" })));
  empty := true;
  let batches = List.length !requested_counts in
  let* blank = fetch_preview "Containing Page" in
  check "Empty previews keep page metadata without requesting any reference counts"
    (blank.pc_blocks=[] && blank.pc_ref_counts=Some []
     && blank.pc_title="Containing Page" && List.length !requested_counts=batches);
  empty := false; failed_counts := true;
  let* partial = fetch_preview target in
  check "A failed count resource retains the preview body without inventing zero counts"
    (partial.pc_ref_counts=None && partial.pc_blocks<>[] && partial.pc_title="Containing Page");
  failed_tree := true;
  let* rejected =
    (let* _ = fetch_preview target in Js.Promise.resolve false)
    |> Js.Promise.catch (fun _ -> Js.Promise.resolve true) in
  check "A failed preview tree is rejected instead of displaying an empty valid page" rejected;
  Runtime.worker := previous_worker;
  Js.Promise.resolve ()

let test_autocomplete_dismiss_resumes_pending_save (h : host) =
  let* () = settle h 40 in
  let source = "[[P]]" in
  stage_page h [ Test_check.block "b1" source ];
  set_editing ~uuid:"b1" ~buffer:source ~caret:3 ~base:source;
  install_worker ~repo:h.repo h;
  let previous_popup = !Popups_state.active in
  let popup = Popups_state.make (Signal.scheduler ()) in
  Popups_state.open_ac ~tpos:0 ~autopair:false popup Popups_state.Page_ref;
  Editor_keys.apply_input "b1" (EI.Insert "roject");
  let* () = h.wait_ms 450 in
  check "dismissal test save is retained at the debounce deadline"
    (Option.is_some !Ops.pending_save && Option.is_some !Ops.pending_save_ready);
  check "dismissal test does not save while autocomplete is open"
    (save_ops () = []
     && not (List.mem "thread-api/apply-outliner-ops" !calls));
  Popups_state.close_ac popup;
  let* () = h.wait_ms 25 in
  check "dismissing autocomplete resumes the pending save"
    (match save_ops () with [ _ ] -> true | _ -> false);
  check "dismissal clears the resumed pending save"
    (Option.is_none !Ops.pending_save && Option.is_none !Ops.pending_save_ready);
  Popups_state.active := previous_popup;
  reset_editor ();
  Js.Promise.resolve ()

let test_autocomplete_explicit_flush (h : host) =
  let* () = settle h 40 in
  let source = "[[P]]" in
  stage_page h [ Test_check.block "b1" source ];
  set_editing ~uuid:"b1" ~buffer:source ~caret:3 ~base:source;
  install_worker ~repo:h.repo h;
  let previous_popup = !Popups_state.active in
  let popup = Popups_state.make (Signal.scheduler ()) in
  Popups_state.open_ac ~tpos:0 ~autopair:false popup Popups_state.Page_ref;
  Editor_keys.apply_input "b1" (EI.Insert "roject");
  let* () = h.wait_ms 450 in
  check "flush test save is retained at the debounce deadline"
    (Option.is_some !Ops.pending_save && Option.is_some !Ops.pending_save_ready);
  check "flush test autocomplete remains active"
    (match (Popups_state.get popup).Popups_state.ac with
     | Some ac -> ac.auuid = "b1"
     | None -> false);
  let* () = Ops.flush_pending_save () in
  check "explicit flush persists while autocomplete is open"
    (match save_ops () with [ _ ] -> true | _ -> false);
  check "explicit flush clears pending debounce state"
    (Option.is_none !Ops.pending_save && Option.is_none !Ops.pending_save_ready);
  Popups_state.close_ac popup;
  let* () = h.wait_ms 25 in
  check "autocomplete close does not duplicate the explicit flush"
    (List.length (save_ops ()) = 1);
  Popups_state.active := previous_popup;
  reset_editor ();
  Js.Promise.resolve ()

let test_page_selection_preserves_immediate_typing (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "" ];
  install_worker ~repo:h.repo h;
  let previous_popup = !Popups_state.active in
  let popup = Popups_state.make (Signal.scheduler ()) in
  let query = "Orchid Launch" in
  let typed = "[[" ^ query in
  set_editing ~uuid:"b1" ~buffer:typed ~caret:(String.length typed) ~base:"";
  Popups_state.open_ac ~tpos:0 ~autopair:false ~query popup Popups_state.Page_ref;
  (match (Popups_state.get popup).Popups_state.ac with
   | Some ac ->
       let item =
         Popups_state.mk_item ~key:("new:" ^ query) ~label:query
           (Popups_state.Emit ("[[" ^ query ^ "]]", 0))
       in
       Popups_state.apply_item popup ac ~meta:false item;
       Editor_keys.apply_input "b1" (EI.Insert " #Research");
       let expected = "[[" ^ query ^ "]] #Research" in
       check "typing immediately after page completion is retained"
         (A.live_buffer "b1" = expected
          && match !Ops.pending_save with
             | Some save -> save.Ops.uuid = "b1" && save.title = expected
             | None -> false)
   | None -> check "page completion popup opens" false);
  Ops.cancel_pending_save ();
  Popups_state.close_ac popup;
  Popups_state.active := previous_popup;
  reset_editor ();
  Js.Promise.resolve ()

let test_autocomplete_save_gate_is_block_scoped (h : host) =
  let* () = settle h 40 in
  stage_page h
    [ Test_check.block "b1" "hello"
    ; Test_check.block "b2" "[[P]]" ];
  set_editing ~uuid:"b1" ~buffer:"hello" ~caret:5 ~base:"hello";
  install_worker ~repo:h.repo h;
  Editor_keys.apply_input "b1" (EI.Insert "x");
  set_editing ~uuid:"b2" ~buffer:"[[P]]" ~caret:3 ~base:"[[P]]";
  let previous_popup = !Popups_state.active in
  let popup = Popups_state.make (Signal.scheduler ()) in
  Popups_state.open_ac ~tpos:0 ~autopair:false popup Popups_state.Page_ref;
  let* () = h.wait_ms 450 in
  check "another block's autocomplete does not hold the pending save"
    (match save_ops () with
     | [ sop ] -> wire_has "hellox" sop
     | _ -> false);
  check "different-block save clears its debounce state"
    (Option.is_none !Ops.pending_save && Option.is_none !Ops.pending_save_ready);
  Popups_state.close_ac popup;
  Popups_state.active := previous_popup;
  reset_editor ();
  Js.Promise.resolve ()

let test_queued_input (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "hello" ];
  set_editing ~uuid:"b1" ~buffer:"hello" ~caret:5 ~base:"hello";
  install_worker ~repo:h.repo h;
  (* text-level input paints live while a structure op holds the gate;
     structural intents still queue and replay in order *)
  hold_structure_input ();
  Editor_keys.apply_input "b1" (EI.Insert "q");
  check "input paints live" ((editing_now ()).S.buffer = "helloq");
  Editor_keys.apply_input "b1" (EI.Delete EI.Del_backward);
  check "structural op still queued" ((editing_now ()).S.buffer = "helloq");
  release_structure_input ();
  S.drain_edit_actions ();
  check "queued op replays" ((editing_now ()).S.buffer = "hello");
  let* () = Ops.flush_pending_save () in
  check "replayed input saves" (List.exists (wire_has "hello") !ops);
  (* A retired sink must be retargeted before shadow bookkeeping, so a
     later session restore receives its first character exactly once. *)
  let restore = editing_now () in
  set_editing ~uuid:"b1" ~buffer:"hello" ~caret:5 ~base:"hello";
  hold_structure_input ();
  Editor_keys.apply_input "retired-sink" (EI.Insert "r");
  check "retired sink input paints live" ((editing_now ()).S.buffer = "hellor");
  S.set (fun st -> { st with S.editing = Some restore });
  release_structure_input ();
  S.drain_edit_actions ();
  check "restored session replays retired input once" ((editing_now ()).S.buffer = "hellor");
  check "replay drains real input count" (!S.pending_edit_real = 0);
  reset_editor ();
  Js.Promise.resolve ()

let test_failed_apply_keeps_base (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "hello" ];
  set_editing ~uuid:"b1" ~buffer:"hellotyped" ~caret:10 ~base:"hello";
  install_rejecting_worker h;
  (* drive the save through apply directly — schedule_save's timer path
     also resolves Title_refs against the worker, and that rejection is
     swallowed by nobody upstream of apply_result's own catch *)
  let sop =
    Ops.op "save-block"
      [ W.Map
          [ W.Keyword "block/uuid", W.Uuid "b1"
          ; W.Keyword "block/title", W.String "hellotyped"
          ]
      ; W.Map []
      ]
  in
  let* () =
    Ops.apply [ sop ]
    |> Js.Promise.catch (fun _ -> Js.Promise.resolve ())
  in
  check "failed commit keeps base" ((editing_now ()).S.base = "hello");
  eqs "failed commit sets no override" "?" (S.title_for "b1" "?");
  check "failed commit saw the save attempt" (!calls <> []);
  reset_editor ();
  Js.Promise.resolve ()

(* ---------- dirty-buffer refresh ---------- *)

let test_resync_clean_dirty (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "remote-v2" ];
  (* clean buffer: remote title replaces both buffer and base *)
  set_editing ~uuid:"b1" ~buffer:"remote-v1" ~caret:0 ~base:"remote-v1";
  let* () = Ops.resync_open_editor () in
  eqs "clean resync buffer" "remote-v2" (editing_now ()).S.buffer;
  eqs "clean resync base" "remote-v2" (editing_now ()).S.base;
  (* dirty buffer: remote title must not clobber typed text *)
  stage_page h [ Test_check.block "b1" "remote-v3" ];
  set_editing ~uuid:"b1" ~buffer:"typed" ~caret:5 ~base:"remote-v2";
  let* () = Ops.resync_open_editor () in
  eqs "dirty resync keeps buffer" "typed" (editing_now ()).S.buffer;
  eqs "dirty resync keeps base" "remote-v2" (editing_now ()).S.base;
  (* force (undo/redo) resynchronizes anyway *)
  let* () = Ops.resync_open_editor ~force:true () in
  eqs "forced resync buffer" "remote-v3" (editing_now ()).S.buffer;
  eqs "forced resync base" "remote-v3" (editing_now ()).S.base;
  (* a committed-but-unrefreshed title (display override) wins over a
     stale store read — resync must not resurrect the old title *)
  stage_page h [ Test_check.block "b1" "stale-store" ];
  set_editing ~uuid:"b1" ~buffer:"committed" ~caret:9 ~base:"committed";
  S.override_title "b1" "committed";
  let* () = Ops.resync_open_editor () in
  eqs "override survives resync" "committed" (editing_now ()).S.buffer;
  S.clear_overrides ();
  stage_page h [ Test_check.block "b1" "HXello" ];
  set_editing ~uuid:"b1" ~buffer:"HXello" ~caret:2 ~base:"HXello";
  let accepted = editing_now () in
  S.override_title "b1" "Hello";
  let* () = Ops.resync_open_editor () in
  let current = editing_now () in
  check "caught-up canonical title keeps accepted source, base and session"
    (current.S.model.EM.source = accepted.S.model.EM.source
     && current.S.buffer = accepted.S.buffer
     && current.S.base = accepted.S.base
     && current.S.epoch == accepted.S.epoch);
  S.clear_overrides ();
  reset_editor ();
  Js.Promise.resolve ()

let test_quick_add_resync_preserves_saved_draft (h : host) =
  let* () = settle h 40 in
  let previous_quick_add = Quick_add_state.value () in
  let previous_worker = !Runtime.worker in
  let uuid = "quick-note" in
  let tag_uuid = "cf8930ea-8c00-40d0-a000-000000000123" in
  let short_tag_uuid = "cf8930ea-8c00-40d0-a000-000000000125" in
  let bracket_tag_uuid = "cf8930ea-8c00-40d0-a000-000000000124" in
  let bracket_ref = "#[[" ^ bracket_tag_uuid ^ "]]" in
  let title = "Saved Quick Add draft #[[Project Alpha]] #[[Task]]next " ^ bracket_ref in
  let stored_title = "Saved Quick Add draft #[[" ^ tag_uuid ^ "]] #[["
    ^ short_tag_uuid ^ "]]next " ^ bracket_ref in
  Quick_add_state.set (fun _ ->
    { page_uuid = Some "quick-page"; blocks = [Test_check.block uuid ""] });
  S.set (fun st ->
    { st with S.editing =
        Some (S.mk_editing ~uuid ~buffer:title ~base:title
          ~scope:"quick-add" ~caret:(String.length title) ()) });
  let worker = Option.get previous_worker in
  Runtime.worker := Some { worker with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/get-blocks", [_; W.Array [request]]
      when W.get request "id" = Some (W.Uuid uuid) ->
        Js.Promise.resolve (W.List [W.Map [W.kw "block", W.Map
          [W.kw "block/uuid", W.Uuid uuid;
           W.kw "block/title", W.String stored_title]]])
    | "thread-api/pull", [_; _; W.Array [W.Keyword "block/uuid"; W.Uuid tag]]
      when tag = tag_uuid ->
        Js.Promise.resolve (W.Map
          [W.kw "block/title", W.String "Project Alpha";
           W.kw "block/name", W.String "project alpha"])
    | "thread-api/pull", [_; _; W.Array [W.Keyword "block/uuid"; W.Uuid tag]]
      when tag = short_tag_uuid ->
        Js.Promise.resolve (W.Map
          [W.kw "block/title", W.String "Task";
           W.kw "block/name", W.String "task"])
    | "thread-api/pull", [_; _; W.Array [W.Keyword "block/uuid"; W.Uuid tag]]
      when tag = bracket_tag_uuid ->
        Js.Promise.resolve (W.Map
          [W.kw "block/title", W.String "[QA]";
           W.kw "block/name", W.String "[qa]"])
    | _ -> worker.Worker_client.invoke_fn name args) };
  let* () = Ops.resync_open_editor () in
  let current = editing_now () in
  Runtime.worker := previous_worker;
  Quick_add_state.set (fun _ -> previous_quick_add);
  reset_editor ();
  check "Quick Add resync preserves the saved draft, tag identities and caret"
    (current.S.buffer = title && current.S.model.EM.caret = String.length title);
  Js.Promise.resolve ()

let test_quick_add_markup_conversion (h : host) =
  let* () = settle h 40 in
  let previous_quick_add = Quick_add_state.value () in
  let uuid = "quick-note" in
  let editor_owner = Signal.signal_owner (S.editing_sig ()) in
  ignore (Quick_add_state.get_or_init editor_owner Quick_add_state.empty);
  let quick_owner = Signal.signal_owner (Quick_add_state.signal ()) in
  let scope = Signal.scope "quick-add" in
  S.bind_edit_markup scope (Quick_add_state.signal ());
  Quick_add_state.set (fun _ ->
    { page_uuid = Some "quick-page"; blocks = [Test_check.block uuid "[[x]]"] });
  S.set (fun st ->
    { st with S.editing =
        Some (S.mk_editing ~uuid ~buffer:"[[x]]" ~base:"[[x]]"
          ~scope:"quick-add" ~caret:0 ()) });
  Signal.stabilize editor_owner;
  Signal.enqueue_effect quick_owner (fun () ->
    let e = editing_now () in
    let typed = S.with_model e (EM.insert_text e.model "a") in
    S.set (fun st -> { st with S.editing = Some typed }));
  Quick_add_state.set (fun state ->
    { state with Quick_add_state.blocks =
        [{(Test_check.block uuid "[[x]]") with Model.block_display_type = Some "math"}] });
  Signal.stabilize quick_owner;
  Signal.stabilize quick_owner;
  let converted = editing_now () in
  check "Quick Add display-type conversion updates the active editor markup mode"
    (not converted.model.markup);
  eqs "Quick Add conversion keeps input staged during the same update" "a[[x]]" converted.buffer;
  Signal.dispose_scope scope;
  Quick_add_state.set (fun state ->
    { state with Quick_add_state.blocks = [Test_check.block uuid "[[x]]"] });
  Signal.stabilize quick_owner;
  check "Closing Quick Add stops tracking display changes" (not (editing_now ()).S.model.EM.markup);
  reset_editor ();
  Quick_add_state.set (fun _ -> previous_quick_add);
  Js.Promise.resolve ()

let test_undo_redo_resync (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "undone-title" ];
  (* the open buffer is dirty — typed text masks the title undo
     restores *)
  set_editing ~uuid:"b1" ~buffer:"typed-over" ~caret:10 ~base:"orig";
  install_worker ~repo:h.repo h;
  let* () = Ops.undo () in
  eqs "undo forces buffer resync" "undone-title" (editing_now ()).S.buffer;
  eqs "undo forces base resync" "undone-title" (editing_now ()).S.base;
  check "undo op reached worker"
    (List.mem "thread-api/undo-redo-undo" !calls);
  (* redo follows the same chain *)
  stage_page h [ Test_check.block "b1" "redone-title" ];
  set_editing ~uuid:"b1" ~buffer:"typed-again" ~caret:11 ~base:"orig";
  let* () = Ops.redo () in
  eqs "redo forces buffer resync" "redone-title" (editing_now ()).S.buffer;
  check "redo op reached worker"
    (List.mem "thread-api/undo-redo-redo" !calls);
  let worker = Option.get !Runtime.worker in
  Runtime.worker := Some {worker with Worker_client.invoke_fn=(fun name args ->
      match name with
      | "thread-api/undo-redo-undo" | "thread-api/undo-redo-redo" ->
          Js.Promise.resolve (W.Map [W.kw "applied?", W.Bool false;
                                      W.kw "reason", W.kw "history-conflict"])
      | _ -> worker.invoke_fn name args)};
  set_editing ~uuid:"b1" ~buffer:"keep draft" ~caret:10 ~base:"orig";
  let* () = Ops.undo () in
  eqs "blocked undo preserves the buffer" "keep draft" (editing_now ()).S.buffer;
  let* () = Ops.redo () in
  eqs "blocked redo preserves the buffer" "keep draft" (editing_now ()).S.buffer;
  Runtime.worker := Some worker;
  reset_editor ();
  Js.Promise.resolve ()

(* ---------- deferred geometry ---------- *)

(* before a measurement reply exists the frame must carry no caret —
   no fabricated geometry; a partially-answered conduit reports no
   caret either *)
let test_measure_deferred () =
  let m = EM.create "hello" in
  let f = EI.measure EI.no_conduit m in
  check "measure without conduit has no caret" (f.EI.caret = None);
  let conduit =
    { EI.no_conduit with EI.caret_rect = (fun ?upstream:_ _ -> None) }
  in
  let f = EI.measure conduit m in
  check "pending reply yields no caret" (f.EI.caret = None);
  let conduit =
    { EI.no_conduit with
      EI.caret_rect =
          (fun ?upstream:_ off ->
            if off = m.EM.caret then Some { EI.x = 4; y = 2; w = 0; h = 8 }
            else None)
    }
  in
  let f = EI.measure conduit m in
  check "arrived reply completes" (f.EI.caret <> None)

(* stale/incomplete host line measurements are rejected before they can
   move the caret table — replies that drop text, skip the start, or
   overreach the source length never become model lines *)
let test_stale_line_ranges () =
  check "full partition accepted"
    (A.measured_partitions "abc def" [ (0, 3); (4, 7) ]);
  check "whitespace gaps allowed"
    (A.measured_partitions "a b c" [ (0, 1); (2, 3); (4, 5) ]);
  check "empty measurement rejected"
    (not (A.measured_partitions "abc" []));
  check "nonzero start rejected"
    (not (A.measured_partitions "abc" [ (1, 3) ]));
  check "dropped text rejected"
    (not (A.measured_partitions "abc" [ (0, 2) ]));
  check "non-whitespace gap rejected"
    (not (A.measured_partitions "abcdef" [ (0, 3); (4, 6) ]));
  check "stale overlong reply rejected"
    (not (A.measured_partitions "abc" [ (0, 3); (3, 9) ]));
  check "unordered reply rejected"
    (not (A.measured_partitions "abc" [ (1, 3); (0, 1) ]))

(* ---------- external paste text ---------- *)

let paste_result source lo hi ~text =
  let model = EM.select (EM.create source) ~anchor:lo ~focus:hi in
  let inserted = A.paste_editor_text model ~text ~html:"" in
  inserted, (EM.splice model lo hi inserted).EM.source

(* frontend.handler.paste-test external-text cases that map onto LUI's
   paste_editor_text/paste_source_text pipeline. *)
let test_external_paste_text_transforms () =
  let youtube = "https://www.youtube.com/watch?v=xu9p5ynlhZk" in
  let twitter = "https://x.com/chiefnoah13/status/1792677792506843462" in
  eqs "formatted paste wraps a video url"
    ("{{video " ^ youtube ^ "}}")
    (A.paste_source_text ~text:youtube ~html:"");
  eqs "formatted paste wraps an x url"
    ("{{twitter " ^ twitter ^ "}}")
    (A.paste_source_text ~text:twitter ~html:"");
  eqs "paste text preserves multiline plaintext" "a\n\na"
    (A.paste_source_text ~text:"a\n\na" ~html:"");
  let url = "https://logseq.com" in
  let prefix = "[Preview](https://example.org/item(1)?next=" in
  let start = String.length prefix in
  let inserted, _ = paste_result (prefix ^ "REPLACE)") start (start + 7) ~text:url in
  eqs "URL paste after a nested parenthesis stays inside its link" url inserted;
  List.iter (fun suffix ->
    let target = url ^ suffix in
    let _, replaced = paste_result ("[x](" ^ url ^ ")") 4 (4 + String.length url) ~text:target in
    check "replacement destinations round-trip inside a link"
      (Editor_keys.link_at_caret replaced 1 = Some (`Url target));
    let _, plain = paste_result url 0 (String.length url) ~text:target in
    eqs "bare URLs stay plain" target plain;
    let _, link = paste_result "#123" 0 4 ~text:target in
    check "pasted destinations round-trip with a hashtag label"
      (Editor_keys.link_at_caret link 2 = Some (`Url target));
    let _, tags, _ = Title_refs.scan_title link in
    check "pasted link label does not become a tag" (tags = []))
    ["/search?q=foo("; "/search?q=foo)"; "/foo(1)bar"];
  let link = "[logseq](" ^ url ^ ") is awesome" in
  let url_start = 9 and url_end = 9 + String.length url in
  let inserted, result = paste_result link url_start url_end ~text:"logseq" in
  eqs "plain text over the destination inside a markdown link stays plain"
    "logseq" inserted;
  eqs "plain text replacement inside a markdown link splices in place"
    "[logseq](logseq) is awesome" result;
  let plain_source = url ^ " is awesome" in
  let inserted, result = paste_result plain_source 0 (String.length url) ~text:"logseq" in
  eqs "plain text over a bare url becomes a markdown link"
    ("[logseq](" ^ url ^ ")") inserted;
  eqs "bare url link replacement preserves trailing text"
    ("[logseq](" ^ url ^ ") is awesome") result;
  List.iter (fun text ->
    let lines = text ^ "\n\n" ^ text in
    eqs "Unicode multiline paste" lines (A.paste_source_text ~text:lines ~html:"");
    let inserted, result = paste_result (text ^ " tail") 0 (String.length text) ~text:youtube in
    let link = "[" ^ text ^ "](" ^ youtube ^ ")" in
    eqs "Unicode selection becomes link label" link inserted;
    eqs "Unicode selection preserves suffix" (link ^ " tail") result)
    [(U.jamo ^ " " ^ U.e_nfd); (U.rtl_spaced); (U.yosh ^ U.woman_technologist_medium ^ U.un_flag)];
  let selected_source = "great song - Obaluaê!" in
  let inserted, result =
    paste_result selected_source 0 (String.length "great song") ~text:youtube
  in
  eqs "special url over selected text becomes a markdown link"
    ("[great song](" ^ youtube ^ ")") inserted;
  eqs "selected-text link replacement preserves trailing text"
    ("[great song](" ^ youtube ^ ") - Obaluaê!") result;
  let uuid = "647f90f4-d733-4ee2-bbf5-907e820a23d3" in
  let _, block_ref_result =
    paste_result "(())" 2 2 ~text:("((" ^ uuid ^ "))")
  in
  check "block ref paste inside an existing ref pair reuses its delimiters"
    (block_ref_result = "((" ^ uuid ^ "))")

(* frontend.handler.paste-test clipboard-lifetime cases, driven through
   the real asynchronous paste_clipboard_text path. *)
let test_clipboard_text_paste_editor_lifetime (h : host) =
  let editing_is uuid buffer =
    match S.editing () with
    | Some e -> e.S.uuid = uuid && e.S.buffer = buffer
    | None -> false
  in
  let run_case label change expected outcome =
    let* () = settle h 40 in
    stage_page h [ Test_check.block "b1" ""; Test_check.block "b2" "other" ];
    install_worker ~repo:h.repo h;
    set_editing ~uuid:"b1" ~buffer:"" ~caret:0 ~base:"";
    let text = "pasted-" ^ label in
    ignore (Ui_services.clipboard_write_text text);
    ignore (A.paste_clipboard_text "b1");
    change ();
    let* () = h.wait_ms 30 in
    check (label ^ ": " ^ expected) (outcome text);
    reset_editor ();
    Js.Promise.resolve ()
  in
  let* () = run_case "editor exits" reset_editor "late clipboard text is dropped"
      (fun _ -> S.editing () = None && current_titles () = [ ""; "other" ]) in
  let* () = run_case "another editor opens"
      (fun () -> set_editing ~uuid:"b2" ~buffer:"other" ~caret:5 ~base:"other")
      "late clipboard text is dropped"
      (fun _ -> editing_is "b2" "other" && current_titles () = [ ""; "other" ]) in
  let* () = run_case "same block editor reopens"
      (fun () -> set_editing ~uuid:"b1" ~buffer:"" ~caret:0 ~base:"")
      "late clipboard text is dropped"
      (fun _ -> editing_is "b1" "") in
  run_case "editor stays open" (fun () -> ()) "clipboard text inserts"
    (fun text ->
       match S.editing () with
       | Some e ->
           e.S.uuid = "b1" && e.S.buffer = text
           && e.S.model.EM.caret = String.length text
       | None -> false)

(* frontend.handler.paste-test copied-block clipboard cases: when the
   custom clipboard mime is absent, a matching in-memory payload still
   drives the internal block paste; the payload's own cut bit decides
   keep-uuid. *)
let test_memory_clipboard_block_paste (h : host) =
  let insert_keep_uuid_values () =
    List.filter_map
      (fun op ->
        match op with
        | W.Array [ W.Keyword "insert-blocks"; W.Array [ _; _; W.Map fields ] ] ->
            List.assoc_opt (W.Keyword "keep-uuid?") fields
        | _ -> None)
      !ops
  in
  let run_case ~cut =
    let* () = settle h 40 in
    stage_page h [ Test_check.block "paste-target" "" ];
    set_editing ~uuid:"paste-target" ~buffer:"" ~caret:0 ~base:"";
    install_worker ~repo:h.repo h;
    let copied =
      W.Map
        [ W.kw "block/uuid", W.Uuid "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        ; W.kw "block/title", W.String "Memory cache block" ]
    in
    let text = "Memory cache block" in
    let cached =
      Some
        { Ui_services.text
        ; html = ""
        ; logseq = A.encode_block_clipboard ~repo:h.repo ~cut [ copied ] }
    in
    let ev = popup_key "" in
    A.paste_from_clipboard ~cached
      { ev with
        Ui_services.clipboard_get =
          (fun mime -> if mime = "text/plain" then text else "") };
    let* () = h.wait_ms 30 in
    let values = insert_keep_uuid_values () in
    check
      ((if cut then "cut" else "copy")
       ^ " memory clipboard payload drives internal paste with its own keep-uuid")
      (values = [ W.Bool cut ]);
    reset_editor ();
    Js.Promise.resolve ()
  in
  let* () = run_case ~cut:false in
  run_case ~cut:true

(* The UI half of master's paste-text-parseable coverage: markdown
   clipboard text goes through paste-extract-blocks, and the extraction
   result is inserted as paste-text only while the originating editor
   session is still current. Display-type/page-ref conversion itself is
   worker logic covered in deps/db-worker. *)
let test_markdown_paste_extract_lifetime (h : host) =
  let markdown = "- ## [[Existing Page]]" in
  let extracted =
    W.Map
      [ W.kw "block/uuid", W.Uuid "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
      ; W.kw "block/title", W.String "## [[Existing Page]]" ]
  in
  let insert_ops () =
    List.filter
      (fun op ->
        match op with
        | W.Array [ W.Keyword "insert-blocks"; W.Array (_ :: _) ] -> true
        | _ -> false)
      !ops
  in
  let paste_text_op_correct () =
    match insert_ops () with
    | [ W.Array [ W.Keyword "insert-blocks"
                ; W.Array [ _; _; W.Map fields ] ] ] ->
        List.assoc_opt (W.Keyword "keep-uuid?") fields = Some (W.Bool true)
        && List.assoc_opt (W.Keyword "outliner-real-op") fields
           = Some (W.Keyword "paste-text")
        && List.assoc_opt (W.Keyword "replace-empty-target?") fields
           = Some (W.Bool true)
    | _ -> false
  in
  let run_case label change expect_insert =
    let* () = settle h 40 in
    stage_page h [ Test_check.block "paste-target" ""; Test_check.block "other" "other" ];
    set_editing ~uuid:"paste-target" ~buffer:"" ~caret:0 ~base:"";
    install_worker ~repo:h.repo h;
    let worker = Option.get !Runtime.worker in
    let release = ref (fun () -> ()) in
    let extraction_calls = ref [] in
    Runtime.worker := Some
      { worker with
        Worker_client.invoke_fn = (fun name args ->
          match name, args with
          | "thread-api/paste-extract-blocks", [ W.String _; W.String text; W.String target ] ->
              extraction_calls := !extraction_calls @ [ text, target ];
              Js.Promise.make (fun ~resolve ~reject:_ ->
                  release := (fun () -> resolve (W.Array [ extracted ]) [@u]))
          | _ -> worker.Worker_client.invoke_fn name args)
      };
    let ev = popup_key "" in
    A.paste_into_editor ~clipboard:None
      { ev with
        Ui_services.clipboard_get =
          (fun mime -> if mime = "text/plain" then markdown else "") };
    change ();
    !release ();
    let* () = h.wait_ms 30 in
    check (label ^ ": markdown paste extraction target")
      (!extraction_calls = [ markdown, "paste-target" ]);
    check (label ^ ": markdown paste insertion lifetime")
      ((insert_ops () <> []) = expect_insert);
    if expect_insert then
      check (label ^ ": markdown paste insert keeps paste-text semantics")
        (paste_text_op_correct ());
    reset_editor ();
    Js.Promise.resolve ()
  in
  let* () = run_case "editor stays open" (fun () -> ()) true in
  run_case "another editor opens"
    (fun () -> set_editing ~uuid:"other" ~buffer:"other" ~caret:5 ~base:"other")
    false

(* frontend.handler.editor-async-test copy/cut collapsed-parent cases:
   a structured clipboard export must ask the worker for hidden collapsed
   descendants and preserve the complete preorder tree. *)
let test_collapsed_parent_structured_clipboard (h : host) =
  let root_uuid = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa" in
  let child_uuid = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb" in
  let grandchild_uuid = "cccccccc-cccc-cccc-cccc-cccccccccccc" in
  let entity uuid title =
    W.Map [ W.kw "block/uuid", W.Uuid uuid; W.kw "block/title", W.String title ]
  in
  let child_of parent uuid title =
    W.Map
      [ W.kw "block/uuid", W.Uuid uuid
      ; W.kw "block/title", W.String title
      ; W.kw "block/parent",
        W.Map [ W.kw "db/id", W.Int 7; W.kw "block/uuid", W.Uuid parent ] ]
  in
  let root = entity root_uuid "Parent" in
  let child = child_of root_uuid child_uuid "Child" in
  let grandchild = child_of child_uuid grandchild_uuid "Grandchild" in
  let lookup uuid = W.Array [ W.kw "block/uuid"; W.Uuid uuid ] in
  let run_case ~cut =
    let* () = settle h 40 in
    stage_page h [ Test_check.block "clipboard-host" "host" ];
    install_worker ~repo:h.repo h;
    let worker = Option.get !Runtime.worker in
    let requested_opts = ref None in
    Runtime.worker := Some
      { worker with
        Worker_client.invoke_fn = (fun name args ->
          match name, args with
          | "thread-api/get-blocks", [ _; W.Array [ W.Map request ] ] ->
              requested_opts := List.assoc_opt (W.Keyword "opts") request;
              Js.Promise.resolve
                (W.Array
                   [ W.Map
                       [ W.kw "block", root
                       ; W.kw "children", W.Array [ child; grandchild ] ] ])
          | "thread-api/export-blocks-as-format", [ _; _; W.Keyword format; _; _ ] ->
              Js.Promise.resolve
                (W.String
                   (if format = "html" then "<ul><li>Parent</li></ul>"
                    else "- Parent
	- Child
		- Grandchild"))
          | _ -> worker.Worker_client.invoke_fn name args)
      };
    let* payload =
      Subs_state.promise_of_task (A.block_clipboard ~repo:h.repo ~cut [ root_uuid ])
      |> Js.Promise.then_ (fun payload -> Js.Promise.resolve (Some payload))
      |> Js.Promise.catch (fun _ -> Js.Promise.resolve None)
    in
    let collapsed_requested =
      match !requested_opts with
      | Some opts -> Wire.get opts "include-collapsed-children?" = Some (W.Bool true)
      | None -> false
    in
    check
      ((if cut then "cut" else "copy")
       ^ " collapsed parent clipboard requests hidden descendants")
      collapsed_requested;
    (match payload with
     | Some payload -> (
         check "structured clipboard carries plain and html exports"
           (payload.Ui_services.text = "- Parent
	- Child
		- Grandchild"
            && payload.Ui_services.html = "<ul><li>Parent</li></ul>");
         match A.decode_block_clipboard ~repo:h.repo payload.Ui_services.logseq with
         | Some (A.Clipboard_blocks (payload_cut, blocks)) ->
             let titles =
               List.filter_map (fun block -> Wire.map_get_string block "block/title") blocks
             in
             check
               ((if cut then "cut" else "copy")
                ^ " collapsed parent clipboard preserves complete preorder tree")
               (payload_cut = cut && titles = [ "Parent"; "Child"; "Grandchild" ]);
             check "structured clipboard normalizes parent references"
               (match blocks with
                | [ _; child; grandchild ] ->
                    Wire.get child "block/parent" = Some (lookup root_uuid)
                    && Wire.get grandchild "block/parent" = Some (lookup child_uuid)
                | _ -> false)
         | _ -> check "structured clipboard decodes copied blocks" false)
     | None -> check "structured clipboard task resolves" false);
    Js.Promise.resolve ()
  in
  let* () = run_case ~cut:false in
  run_case ~cut:true

(* frontend.handler.editor-test/cutting-selected-blocks-waits-for-the-
   structured-copy-test: the delete operation starts only after the clipboard
   write itself completes, not merely after copy selection begins. *)
let test_cut_selection_waits_for_clipboard_write (h : host) =
  let root_uuid = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa" in
  let root =
    W.Map [ W.kw "block/uuid", W.Uuid root_uuid; W.kw "block/title", W.String "Cut me" ]
  in
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [ Test_check.block root_uuid "Cut me" ];
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  Runtime.worker := Some
    { worker with
      Worker_client.invoke_fn = (fun name args ->
        match name, args with
        | "thread-api/get-blocks", _ ->
            Js.Promise.resolve (W.Array [ W.Map [ W.kw "block", root; W.kw "children", W.Array [] ] ])
        | "thread-api/export-blocks-as-format", [ _; _; W.Keyword format; _; _ ] ->
            Js.Promise.resolve
              (W.String
                 (if format = "html" then "<ul><li>Cut me</li></ul>" else "- Cut me"))
        | _ -> worker.Worker_client.invoke_fn name args)
    };
  let navigator : Js.Json.t = Stub_dom.get_field Stub_dom.global "navigator" in
  let previous_clipboard : Js.Json.t = Stub_dom.get_field navigator "clipboard" in
  let clipboard = Js.Json.object_ (Js.Dict.empty ()) in
  let write_started = ref false in
  let finish_write = ref None in
  Stub_dom.set_field clipboard "writeText" (fun (_ : string) ->
    write_started := true;
    Js.Promise.make (fun ~resolve ~reject:_ ->
      finish_write := Some (fun () -> let value = () in resolve value [@u])));
  Stub_dom.set_field navigator "clipboard" clipboard;
  let restore_clipboard () = Stub_dom.set_field navigator "clipboard" previous_clipboard in
  S.set (fun st ->
    { st with
      S.selection_scope = "main"
    ; anchor = Some root_uuid
    ; selected = S.String_set.singleton root_uuid
    ; selected_hosts = S.Hosts.empty
    });
  ops := [];
  A.cut_selection_text ();
  let* () = h.wait_ms 40 in
  check "cut starts its clipboard write before deleting"
    !write_started;
  check "cut does not delete while the clipboard write is pending"
    (not (List.mem "delete-blocks" (op_names ())));
  (match !finish_write with
   | Some finish -> finish ()
   | None -> check "cut clipboard write can finish" false);
  let* () = h.wait_ms 25 in
  let* () = settle h 80 in
  check "cut deletes the selected block after the clipboard write"
    (List.mem "delete-blocks" (op_names ()));
  restore_clipboard ();
  reset_editor ();
  Js.Promise.resolve ()

(* frontend.handler.editor-test/select-parent-target-uses-page-ness:
   a nested selection expands to its parent block, while a top-level block
   expands to the whole page rather than treating the page as a nested block. *)
let test_select_parent_block_targets (h : host) =
  let child = Test_check.block "child" "Child" in
  let parent = Test_check.block ~children:[ child ] "parent" "Parent" in
  stage_page h [ parent; Test_check.block "sibling" "Sibling" ];
  install_worker ~repo:h.repo h;
  A.select_single_in ~scope:"main" "child";
  A.select_parent ();
  check "select-parent on a nested block selects its parent block"
    (S.selected () = S.String_set.singleton "parent");
  A.select_parent ();
  check "select-parent on a top-level block selects the whole page"
    (S.selected () = S.String_set.of_list [ "parent"; "child"; "sibling" ]);
  reset_editor ();
  Js.Promise.resolve ()

(* ---------- structural input ---------- *)

let menu_anchor_element ~x ~y ~width ~height =
  let el = Stub_dom.make_element "div" in
  let rect = Stub_dom.rect_obj () in
  List.iter (fun (key, value) -> Stub_dom.set_field rect key value)
    [ "x", x; "y", y; "width", width; "height", height ];
  Stub_dom.set_field el "getBoundingClientRect" (fun () -> rect);
  el

let test_keyboard_context_menu (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "abcd"; Test_check.block "b2" "efgh" ];
  A.clear_selection ();
  install_worker ~repo:h.repo h;
  let document = Stub_dom.document () in
  let body = Stub_dom.get_field document "body" in
  let row = menu_anchor_element ~x:80. ~y:140. ~width:360. ~height:24. in
  let draft_wrapper = menu_anchor_element ~x:120. ~y:215. ~width:300. ~height:26. in
  let next_row = menu_anchor_element ~x:80. ~y:164. ~width:360. ~height:24. in
  Stub_dom.set_field next_row "id" "ls-block-b2";
  Stub_dom.set_field row "id" "ls-block-b1";
  Stub_dom.append_child body row;
  let previous_by_id : string -> Js.Json.t = Stub_dom.get_field document "getElementById" in
  Stub_dom.set_field document "getElementById"
    (function
      | "editor-edit-block-comment-draft" -> draft_wrapper
      | id -> previous_by_id id);
  let previous_popup = !Popups_state.active in
  let popup = Popups_state.make (Signal.scheduler ()) in
  let menu action multi =
    match (Popups_state.get popup).Popups_state.cm with
    | Some cm ->
        cm.block_id = "b1" && cm.multi = multi
        && (cm.cx, cm.atop, cm.abot) = (260., 140., 164.)
        && (match cm.highlighted with
            | Some (Popups_state.Main_item index) ->
                action (List.nth cm.entries index)
            | _ -> false)
    | None -> false
  in
  let key_event ?(alt = false) ?(shift = false) key =
    { Ui_services.x = 0.; y = 0.; shift; meta = false; ctrl = false; alt;
        composing = false; key = Some key; key_char = None;
        buttons = 0; button = 0; repeat = false; movement_x = 0.; movement_y = 0.;
        default_prevented = false; target = None; touches = [];
        detail = (fun _ -> None); detail_json = (fun _ -> None);
        clipboard_get = (fun _ -> "");
        clipboard_snapshot = (fun () -> Ui_services.empty_clipboard_snapshot);
        clipboard_set = (fun _ _ -> ()); data_transfer_get = (fun _ -> "");
        files = []; has_files = false; prevent_default = (fun () -> ());
        stop_propagation = (fun () -> ()); stop_immediate = (fun () -> ()) }
  in
  let send_selection_key ?alt ?shift key = Editor_keys.on_normal_key (key_event ?alt ?shift key) in
  let cleanup () =
    Stub_dom.detach row;
    Stub_dom.detach next_row;
    Stub_dom.set_field document "getElementById" previous_by_id;
    Popups_state.active := previous_popup;
    reset_editor ();
    A.clear_selection ()
  in
  let run () =
      let rec check_edit_keys = function
        | [] -> Js.Promise.resolve ()
        | (key, alt, shift) :: rest ->
        set_editing ~uuid:"b1" ~buffer:"abcd" ~caret:2 ~base:"abcd";
        Editor_keys.apply_input "b1" (EI.Key (EM.key_ev ~alt ~shift key, false));
        let* () = h.wait_ms 1 in
        check (key ^ " anchors the text menu to the edited block without splitting")
          (menu (function Popups_state.Ci_item (_, _, "edit-cut") -> true | _ -> false) false
           && S.editing_uuid () = Some "b1"
           && current_titles () = [ "abcd"; "efgh" ]);
        Popups_state.close_cm popup;
        check_edit_keys rest
      in
      let* () = check_edit_keys
        [ "F10", false, true; "ContextMenu", false, false ]
      in
      set_editing ~uuid:"b1" ~buffer:"abcd/" ~caret:5 ~base:"abcd";
      Popups_state.open_ac popup Popups_state.Slash;
      check "slash autocomplete belongs to the edited block" (Popups_state.ac_attached ());
      Editor_keys.apply_input "b1" (EI.Key (EM.key_ev ~shift:true "F10", false));
      let* () = h.wait_ms 1 in
      check "Shift+F10 replaces autocomplete with the editing context menu"
        (not (Popups_state.ac_attached ())
         && menu (function Popups_state.Ci_item (_, _, "edit-cut") -> true | _ -> false) false
         && A.live_buffer "b1" = "abcd/");
      Popups_state.close_cm popup;
      let owner = object
        method asset_target = "comments-area"
        method changed _ = ()
        method current = true
        method dismiss = ()
        method submit _ = ()
      end in
      let draft = S.mk_editing ~owner:(S.Explicit_draft owner)
        ~uuid:"comment-draft" ~scope:"main" ~buffer:"draft" ~base:"" () in
      S.set (fun st -> { st with S.editing = Some draft });
      Editor_keys.apply_input "comment-draft" (EI.Key (EM.key_ev ~shift:true "F10", false));
      let* () = h.wait_ms 1 in
      check "Shift+F10 anchors the text menu to a comment draft without a block row"
        (match (Popups_state.get popup).Popups_state.cm with
         | Some cm -> cm.block_id = "comment-draft" && cm.highlighted <> None
             && (cm.cx, cm.atop, cm.abot) = (270., 215., 241.)
         | None -> false);
      Popups_state.close_cm popup;
      reset_editor ();
      send_selection_key "m";
      check "m without a selected block does not open a context menu"
        ((Popups_state.get popup).Popups_state.cm = None);
      A.select_single_in ~scope:"main" "b1";
      A.extend_selection false;
      send_selection_key ~shift:true "m";
      check "shift+m does not open the selection context menu"
        ((Popups_state.get popup).Popups_state.cm = None);
      let rec check_selection_keys = function
        | [] -> Js.Promise.resolve ()
        | (key, alt, shift) :: rest ->
            send_selection_key ~alt ~shift key;
            let* () = h.wait_ms 1 in
            check (key ^ " opens the block menu without changing the selection")
              (menu (function Popups_state.Ci_item _ | Popups_state.Ci_sub _ -> true | _ -> false) true
               && S.editing () = None && A.selected_uuids () = [ "b1"; "b2" ]);
            Popups_state.close_cm popup;
            check_selection_keys rest
      in
      let* () = check_selection_keys
        [ "m", false, false; "F10", false, true; "ContextMenu", false, false ] in
      Stub_dom.detach row;
      Stub_dom.append_child body next_row;
      send_selection_key "m";
      let* () = h.wait_ms 1 in
      check "the first mounted row anchors a virtualized selection"
        (match (Popups_state.get popup).Popups_state.cm with
         | Some cm -> cm.block_id = "b2" && cm.multi && cm.atop = 164.
         | None -> false);
      Popups_state.close_cm popup;
      Stub_dom.append_child body row;
      send_selection_key "m";
      A.clear_selection ();
      let* () = h.wait_ms 1 in
      check "a cleared selection cancels a pending keyboard menu"
        ((Popups_state.get popup).Popups_state.cm = None);
      A.select_single_in ~scope:"main" "b1";
      A.extend_selection false;
      send_selection_key "m";
      let* () = h.wait_ms 1 in
      Popups_view.handle_keydown popup (key_event "Escape");
      let* () = h.wait_ms 40 in
      check "Escape closes the multi-block context menu and preserves both selected blocks"
        ((Popups_state.get popup).Popups_state.cm = None
         && A.selected_uuids () = [ "b1"; "b2" ]);
      Js.Promise.resolve ()
  in
  let result = run () in
  let* () = Js.Promise.catch (fun _ -> cleanup (); result) result in
  cleanup ();
  Js.Promise.resolve ()

let test_keyboard_favorite_context_menu (h : host) =
  let st = Sidebar_state.ensure (Signal.constant (Signal.scheduler ()) Model.initial) in
  let previous_ctx = !Sidebar_state.lp_ctx in
  let previous_menu = Runtime.signal_get st.Sidebar_state.open_menu in
  let document = Stub_dom.document () in
  let body : Js.Json.t = Stub_dom.get_field document "body" in
  let sidebar = Stub_dom.make_element "div" in
  Stub_dom.set_field sidebar "id" "left-sidebar";
  let row = menu_anchor_element ~x:18. ~y:182. ~width:206. ~height:28. in
  Stub_dom.set_field row "className" "favorite-item";
  let link = Stub_dom.make_element "div" in
  let set_attr : string -> string -> unit = Stub_dom.get_field link "setAttribute" in
  set_attr "data-lp-ref" "favorite-page";
  Stub_dom.append_child row link;
  Stub_dom.append_child sidebar row;
  Stub_dom.append_child body sidebar;
  let cleanup () =
    Stub_dom.detach sidebar;
    Sidebar_state.lp_ctx := previous_ctx;
    Runtime.signal_set st.Sidebar_state.open_menu previous_menu
  in
  let run () =
    Stub_dom.fire_on ~fields:[ "key", Js.Json.string "Enter"; "altKey", Js.Json.boolean true ]
      row "keydown";
    let* () = h.wait_ms 1 in
    check "Option+Enter leaves the favorite menu closed"
      (!Sidebar_state.lp_ctx = previous_ctx && Runtime.signal_get st.Sidebar_state.open_menu = previous_menu);
    Stub_dom.fire_on ~fields:[ "key", Js.Json.string "F10"; "shiftKey", Js.Json.boolean true ]
      row "keydown";
    let* () = h.wait_ms 1 in
    check "Shift+F10 anchors the favorite menu to the focused row, not the key event"
      (!Sidebar_state.lp_ctx = Some ("favorite-page", 121., 182., 210.)
       && Runtime.signal_get st.Sidebar_state.open_menu = "lp-favorite-page");
    Js.Promise.resolve ()
  in
  let result = run () in
  let* () = Js.Promise.catch (fun _ -> cleanup (); result) result in
  cleanup ();
  Js.Promise.resolve ()

let test_enter_split (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "abcd" ];
  set_editing ~uuid:"b1" ~buffer:"abcd" ~caret:2 ~base:"abcd";
  install_worker ~repo:h.repo h;
  Editor_keys.apply_input "b1" (EI.Key (EM.key_ev "Enter", false));
  let e = editing_now () in
  check "enter moves editing to new block" (e.S.uuid <> "b1");
  check "enter keeps buffer suffix" (e.S.buffer = "cd");
  check "enter caret at 0" (e.S.model.EM.caret = 0);
  check "enter splits ordering" (current_titles () = [ "ab"; "cd" ]);
  (match !S.pending_focus with
   | Some request when request.S.focus_caret = 0 ->
       check "enter re-targets focus" (request.S.focus_uuid = e.S.uuid)
   | _ -> check "enter re-targets focus" false);
  Editor_keys.apply_input "b1" (EI.Key (EM.key_ev "Enter", false));
  Editor_keys.apply_input e.S.uuid (EI.Key (EM.key_ev "Enter", false));
  check "rapid Enter input splits once per key while inserts are pending"
    (current_titles () = ["ab"; ""; ""; "cd"]
     && (editing_now ()).S.uuid <> e.S.uuid
     && (editing_now ()).S.buffer = ""
     && (editing_now ()).S.model.EM.caret = 0);
  Editor_keys.apply_input "b1" (EI.Key (EM.key_ev "Backspace", false));
  check "Backspace in the old sink preserves an untouched pending insertion"
    (current_titles () = ["ab"; ""; ""; "cd"]);
  Editor_keys.apply_input "b1" (EI.Insert "x");
  Editor_keys.apply_input "b1" (EI.Key (EM.key_ev "Backspace", false));
  check "Backspace in the old sink can still erase text typed during an insertion"
    ((editing_now ()).S.buffer = "" && (editing_now ()).S.model.EM.caret = 0);
  let* () = settle h 40 in
  check "each rapid Enter emitted one insert"
    (List.length (List.filter ((=) "insert-blocks") (op_names ())) = 3);
  h.sync_page ();
  check "rapid enter ordering survives refresh"
    (current_titles () = [ "ab"; ""; ""; "cd" ]);
  check "editing stays on the pending new block" ((editing_now ()).S.buffer = "");
  (* Enter still splits normally after the ordered insertion batch settles. *)
  let settled = editing_now () in
  Editor_keys.apply_input settled.S.uuid (EI.Key (EM.key_ev "Enter", false));
  let e2 = editing_now () in
  check "settled enter makes empty sibling" (e2.S.buffer = "");
  check "settled enter ordering" (current_titles () = [ "ab"; ""; ""; ""; "cd" ]);
  let* () = settle h 40 in
  h.sync_page ();
  reset_editor ();
  Js.Promise.resolve ()

let test_new_block_command_ignores_quick_add_binding (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "abcd" ];
  set_editing ~uuid:"b1" ~buffer:"abcd" ~caret:4 ~base:"abcd";
  install_worker ~repo:h.repo h;
  let previous_shortcuts = Ui_services.storage_get "ls-shortcuts" in
  Ui_services.storage_set "ls-shortcuts" "{:editor/quick-add [\"enter\"]}";
  Keymap_data.reload_shortcuts ();
  Editor_keys.dispatch_command "editor/new-block";
  check "Create new block command is not treated as a physical Quick Add key"
    ((editing_now ()).S.uuid <> "b1" && current_titles () = [ "abcd"; "" ]
     && not (Dialogs_state.is_open "quick-add"));
  (match previous_shortcuts with
   | Some value -> Ui_services.storage_set "ls-shortcuts" value
   | None -> Ui_services.storage_remove "ls-shortcuts");
  Keymap_data.reload_shortcuts ();
  let* () = settle h 40 in
  reset_editor ();
  Js.Promise.resolve ()

let test_exit_during_input (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "A" ];
  set_editing ~uuid:"b1" ~buffer:"A" ~caret:1 ~base:"A";
  install_worker ~repo:h.repo h;
  let e = editing_now () in
  Editor_keys.start_vertical "b1" e.S.scope e.S.epoch (EI.Key (EM.key_ev "End", false)) 1;
  Editor_keys.apply_input "b1" (EI.Insert "B");
  A.flush_edit ();
  let* () = A.after_pending_input (fun () -> Js.Promise.resolve ()) in
  check "Opening a dialog drains text queued behind native caret measurement"
    (List.exists (wire_has "AB") !ops && Option.is_none !Editor_keys.pending_vertical);
  reset_editor ();
  stage_page h [ Test_check.block "b1" "A" ];
  set_editing ~uuid:"b1" ~buffer:"A" ~caret:1 ~base:"A";
  install_worker ~repo:h.repo h;
  let input event = Editor_keys.apply_input (editing_now ()).S.uuid event in
  let enter () = input (EI.Key (EM.key_ev "Enter", false)) in
  enter ();
  input (EI.Insert "B");
  enter ();
  input (EI.Insert "C");
  let* () = A.after_pending_input (fun () -> Js.Promise.resolve ()) in
  h.sync_page ();
  check "Exit persists each line of a burst without waiting between Enter and text"
    (current_titles () = ["A"; "B"; "C"] && S.editing () = None);
  reset_editor ();
  Js.Promise.resolve ()

let test_fast_numbered_enter (h : host) =
  let* () = settle h 40 in
  let item uuid title index =
    { (Test_check.block uuid title) with
      Model.block_order_list = Some "number"; block_order_index = Some index } in
  stage_page h [item "numbered-start" "test" 1; item "numbered-following" "next" 2];
  set_editing ~uuid:"numbered-start" ~buffer:"test" ~caret:4 ~base:"test";
  install_worker ~repo:h.repo h;
  let enter uuid = Editor_keys.apply_input uuid (EI.Key (EM.key_ev "Enter", false)) in
  let numbers () = List.map (fun b -> b.Model.block_order_index)
      (Option.get !Runtime.current_page).Model.page_blocks in
  enter "numbered-start";
  let inserted = (editing_now ()).S.uuid in
  check "Enter publishes the inserted marker and shifted siblings together"
    (numbers () = [Some 1; Some 2; Some 3] && current_titles () = ["test"; ""; "next"]);
  enter "numbered-start";
  let* () = settle h 40 in
  check "Rapid second Enter clears numbering and stays in the new item"
    ((editing_now ()).S.uuid = inserted && List.mem "remove-block-property" (op_names ())
     && Option.is_some (S.find inserted) && current_titles () = ["test"; ""; "next"]
     && List.length (List.filter ((=) "insert-blocks") (op_names ())) = 1);
  reset_editor ();
  Js.Promise.resolve ()

let test_library_empty_entry_discard_ops (h : host) =
  let* () = settle h 40 in
  let stage_library blocks =
    let p = { (Test_check.page blocks) with Model.page_is_library = true } in
    h.stage (Some p);
    Runtime.send (Action.Page_loaded p)
  in
  let entry uuid title =
    { (Test_check.block uuid title) with Model.block_is_page = true }
  in
  let discard_delete_ops uuid =
    List.filter
      (fun op ->
        match op with
        | W.Array
            [ W.Keyword "delete-blocks"
            ; W.Array [ W.List ids; opts ] ] ->
            List.mem (W.Uuid uuid) ids
            && W.get opts "discard-empty-library-page?" = Some (W.Bool true)
        | _ -> false)
      !ops
  in
  stage_library [ entry "library-draft" "" ];
  set_editing ~uuid:"library-draft" ~buffer:"" ~caret:0 ~base:"";
  install_worker ~repo:h.repo h;
  Editor_keys.apply_input "library-draft" (EI.Key (EM.key_ev "Enter", false));
  let* () = h.wait_ms 25 in
  let* () = settle h 80 in
  check "Enter on an untouched Library entry exits editing"
    (S.editing () = None);
  check "Enter on an untouched Library entry emits a safe discard"
    (List.length (discard_delete_ops "library-draft") = 1
     && not (List.mem "insert-blocks" (op_names ())));
  check "Enter on an untouched Library entry removes the row"
    (current_titles () = []);
  reset_editor ();
  stage_library [ entry "library-existing" "Existing"; entry "library-backspace" "" ];
  set_editing ~uuid:"library-backspace" ~buffer:"" ~caret:0 ~base:"";
  install_worker ~repo:h.repo h;
  Editor_keys.apply_input "library-backspace" (EI.Key (EM.key_ev "Backspace", false));
  let* () = h.wait_ms 25 in
  let* () = settle h 80 in
  check "Backspace on an untouched Library entry emits a safe discard"
    (List.length (discard_delete_ops "library-backspace") = 1);
  check "Backspace on an untouched Library entry removes only that row"
    (current_titles () = [ "Existing" ]);
  reset_editor ();
  Js.Promise.resolve ()

(* frontend.handler.editor-test/library-enter-inserts-sibling-for-page-blocks-test:
   Library page rows are page nodes, so Enter must create a sibling even when
   the row has children; outside Library the same expanded row nests a child. *)
let test_library_enter_sibling_placement (h : host) =
  let entry uuid title children =
    { (Test_check.block ~children uuid title) with Model.block_is_page = true }
  in
  let insert_sibling target =
    List.find_map
      (function
        | W.Array [ W.Keyword "insert-blocks"; W.Array [ _; W.Uuid uuid; opts ] ]
          when uuid = target ->
            Wire.map_get opts "sibling?"
        | _ -> None)
      !ops
  in
  let child = entry "library-child" "Child" [] in
  let parent = entry "library-parent" "Library Parent" [ child ] in
  let library_page =
    { (Test_check.page [ parent ]) with Model.page_is_library = true }
  in
  let* () = settle h 40 in
  reset_editor ();
  h.stage (Some library_page);
  Runtime.send (Action.Page_loaded library_page);
  install_worker ~repo:h.repo h;
  set_editing ~uuid:"library-parent" ~buffer:"Library Parent" ~caret:14 ~base:"Library Parent";
  Editor_keys.apply_input "library-parent" (EI.Key (EM.key_ev "Enter", false));
  let* () = h.wait_ms 25 in
  let* () = settle h 80 in
  check "Enter on a Library page row inserts a sibling"
    (insert_sibling "library-parent" = Some (W.Bool true)
     && (match S.editing () with
         | Some editing -> editing.S.uuid <> "library-parent"
         | None -> false));
  reset_editor ();
  let plain_child = Test_check.block "plain-child" "Child" in
  stage_page h [ Test_check.block ~children:[ plain_child ] "plain-parent" "Plain Parent" ];
  install_worker ~repo:h.repo h;
  set_editing ~uuid:"plain-parent" ~buffer:"Plain Parent" ~caret:12 ~base:"Plain Parent";
  Editor_keys.apply_input "plain-parent" (EI.Key (EM.key_ev "Enter", false));
  let* () = h.wait_ms 25 in
  let* () = settle h 80 in
  check "Enter on an expanded non-Library row nests a child"
    (insert_sibling "plain-parent" = Some (W.Bool false)
     && (match S.editing () with
         | Some editing -> editing.S.uuid <> "plain-parent"
         | None -> false));
  reset_editor ();
  Js.Promise.resolve ()

(* frontend.handler.editor-test/enter-on-url-property-value-saves-and-exits:
   a property-value editor marked submit-on-enter persists its edit and closes
   instead of splitting or inserting an outliner sibling. *)
let test_submit_on_enter_exits_without_insert (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  let original = "https://example.com/path" in
  let edited = "https://example.com/path-updated" in
  stage_page h [ Test_check.block "url-value" original ];
  install_worker ~repo:h.repo h;
  S.set (fun st ->
    { st with
      S.editing =
        Some
          (S.mk_editing ~submit_on_enter:true ~caret:(String.length edited)
             ~uuid:"url-value" ~buffer:edited ~scope:"main" ~base:original ())
    });
  Editor_keys.apply_input "url-value" (EI.Key (EM.key_ev "Enter", false));
  let* () = h.wait_ms 25 in
  let* () = settle h 80 in
  check "Enter in a single-value property editor closes the editor"
    (S.editing () = None);
  check "Enter in a single-value property editor saves without inserting"
    (List.mem "save-block" (op_names ())
     && not (List.mem "insert-blocks" (op_names ()))
     && (match save_ops () with
         | [ op ] -> wire_has edited op
         | _ -> false));
  reset_editor ();
  Js.Promise.resolve ()

(* frontend.handler.editor-async-test insert-above-awaits-async-insert:
   Enter at the start of a non-empty block creates the empty block above it
   and serializes the insertion/move as one asynchronous operation batch. *)
let test_enter_at_block_start_inserts_above (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [ Test_check.block "b1" "first" ];
  install_worker ~repo:h.repo h;
  set_editing ~uuid:"b1" ~buffer:"first" ~caret:0 ~base:"first";
  Editor_keys.apply_input "b1" (EI.Key (EM.key_ev "Enter", false));
  let inserted = editing_now () in
  check "Enter at block start edits the empty block above"
    (inserted.S.uuid <> "b1" && inserted.S.buffer = ""
     && inserted.S.model.EM.caret = 0);
  check "Enter at block start preserves the original text below"
    (current_titles () = [ ""; "first" ]);
  let* () = settle h 40 in
  check "insert-above submits one operation batch"
    (List.filter (( = ) "thread-api/apply-outliner-ops") !calls
     = [ "thread-api/apply-outliner-ops" ]);
  check "insert-above persists save, insert and reorder in order"
    (op_names () = [ "save-block"; "insert-blocks"; "move-blocks" ]);
  (match !ops with
   | [ _save
     ; W.Array
         [ W.Keyword "insert-blocks"
         ; W.Array [ W.List [ block ]; W.Uuid "b1"; W.Map insert_opts ] ]
     ; W.Array
         [ W.Keyword "move-blocks"
         ; W.Array [ W.List [ W.Uuid "b1" ]; W.Uuid move_target; W.Map move_opts ] ] ] ->
       check "insert-above inserts the focused empty block after the source"
         (Wire.map_get_uuid block "block/uuid" = Some inserted.S.uuid
          && Wire.map_get_string block "block/title" = Some ""
          && W.get (W.Map insert_opts) "sibling?" = Some (W.Bool true));
       check "insert-above then moves the source below the new block"
         (move_target = inserted.S.uuid
          && W.get (W.Map move_opts) "sibling?" = Some (W.Bool true))
   | _ -> check "insert-above op shapes" false);
  reset_editor ();
  Js.Promise.resolve ()

let test_fast_enter_backspace_empty_new_block (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "abcd" ];
  set_editing ~uuid:"b1" ~buffer:"abcd" ~caret:4 ~base:"abcd";
  install_worker ~repo:h.repo h;
  Editor_keys.apply_input "b1" (EI.Key (EM.key_ev "Enter", false));
  let inserted = editing_now () in
  check "enter at end creates empty new block"
    (inserted.S.uuid <> "b1" && inserted.S.buffer = "");
  Editor_keys.apply_input inserted.S.uuid (EI.Key (EM.key_ev "Backspace", false));
  let* () = settle h 80 in
  h.sync_page ();
  check "fast backspace removes the empty inserted block"
    (current_titles () = [ "abcd" ]);
  check "fast backspace returns editing to the source block"
    ((editing_now ()).S.uuid = "b1");
  check "fast backspace restores the source caret"
    ((editing_now ()).S.model.EM.caret = 4);
  reset_editor ();
  Js.Promise.resolve ()

let test_delete_merge_next (h : host) =
  let* () = settle h 40 in
  stage_page h
    [ Test_check.block "b1" "ab"; Test_check.block "b2" "cd" ];
  set_editing ~uuid:"b1" ~buffer:"ab" ~caret:2 ~base:"ab";
  install_worker ~repo:h.repo h;
  Editor_keys.apply_input "b1" (EI.Key (EM.key_ev "Delete", false));
  let* () = settle h 40 in
  let e = editing_now () in
  check "delete merges next buffer" (e.S.buffer = "abcd");
  check "delete keeps editing block" (e.S.uuid = "b1");
  check "delete merge caret" (e.S.model.EM.caret = 2);
  let* () = settle h 40 in
  check "delete emitted delete-blocks"
    (List.mem "delete-blocks" (op_names ()));
  check "delete emitted save-block"
    (List.exists (wire_has "abcd") (save_ops ()));
  h.sync_page ();
  reset_editor ();
  Js.Promise.resolve ()

let test_modified_delete_boundary (h : host) =
  let key = EM.key_ev "Delete" in
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | (name, key) :: rest ->
        let* () = settle h 40 in
        stage_page h [ Test_check.block "b1" "ab"; Test_check.block "b2" "cd" ];
        set_editing ~uuid:"b1" ~buffer:"ab" ~caret:2 ~base:"ab";
        install_worker ~repo:h.repo h;
        Editor_keys.apply_input "b1" (EI.Key (key, false));
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check (name ^ "+Delete preserves the next block")
          ((editing_now ()).S.buffer = "ab"
           && (editing_now ()).S.model.EM.caret = 2
           && Option.is_some (S.find "b2")
           && not (List.mem "delete-blocks" (op_names ())));
        reset_editor ();
        run rest
  in
  run [ "Alt", { key with alt = true }; "Ctrl", { key with ctrl = true };
        "Meta", { key with meta = true }; "Shift", { key with shift = true } ]

(* continuous Delete across block boundaries: the merge is deferred
   until the surface is input-quiet, so a second Delete still in
   flight supersedes it — expected ["first","C","D"], and the
   buggy ["firstC","D"] merge is never emitted. *)
let test_continuous_delete_xfail (h : host) =
  let* () = settle h 40 in
  stage_page h
    [ Test_check.block "b1" "first"; Test_check.block "b2" "C"
    ; Test_check.block "b3" "D" ];
  set_editing ~uuid:"b1" ~buffer:"first" ~caret:5 ~base:"first";
  install_worker ~repo:h.repo h;
  Editor_keys.apply_input "b1" (EI.Key (EM.key_ev "Delete", false));
  Editor_keys.apply_input "b1" (EI.Key (EM.key_ev "Delete", false));
  let* () = settle h 40 in
  (* the fake worker never mutates the stored tree, so a merge would
     surface as a delete-blocks op + a merged editing buffer; the
     superseded plan emits neither — the tree stays ["first","C","D"] *)
  check "continuous Delete preserves block boundaries"
    ((not (List.mem "delete-blocks" (op_names ())))
     && (editing_now ()).S.buffer = "first");
  h.sync_page ();
  reset_editor ();
  Js.Promise.resolve ()

let test_backspace_merge_prev (h : host) =
  let* () = settle h 40 in
  stage_page h
    [ Test_check.block "b1" "ab"; Test_check.block "b2" "cd" ];
  set_editing ~uuid:"b2" ~buffer:"cd" ~caret:0 ~base:"cd";
  install_worker ~repo:h.repo h;
  Editor_keys.apply_input "b2" (EI.Key (EM.key_ev "Backspace", false));
  let* () = settle h 40 in
  let e = editing_now () in
  check "merge moves editing to prev" (e.S.uuid = "b1");
  check "merge concatenates" (e.S.buffer = "abcd");
  check "merge caret at joint" (e.S.model.EM.caret = 2);
  check "merge emitted delete-blocks"
    (List.mem "delete-blocks" (op_names ()));
  h.sync_page ();
  reset_editor ();
  Js.Promise.resolve ()

let test_master_boundary_parity (h : host) =
  let stage blocks ~uuid ~buffer ~caret =
    reset_editor ();
    stage_page h blocks;
    set_editing ~uuid ~buffer ~caret ~base:buffer;
    install_worker ~repo:h.repo h in
  let key uuid name = Editor_keys.apply_input uuid (EI.Key (EM.key_ev name, false)) in
  let* () = settle h 40 in
  let backspace_value ?(children=[]) ?(many=false) ?(property=true) ?(text=true) ?order buffer =
    let uuid = "text-value" and scope = "value-outline" in
    let blocks = { (block ~children uuid buffer) with Model.block_order_list = order } ::
      (if many then [block "next-value" "Keep"] else []) in
    (* The same value can have a shallow occurrence outside the active outline. *)
    stage [block "value-owner" "Owner"; block uuid buffer] ~uuid ~buffer ~caret:0;
    let lifetime = Signal.scope scope in
    let focused_root = if many then None else Some uuid in
    Signal.on_dispose lifetime
      (S.register_block_source ~scope ~kind:S.Outliner ?focused_root (fun () -> blocks));
    if property then
      Property_navigation.register_field ~text_outline:text ?many_property:(if many then Some "notes" else None)
        lifetime scope (Property_navigation.owner ~scope:"main" ~container:"value-owner");
    S.set (fun st -> { st with editing = Some { (editing_now ()) with scope } });
    key uuid "Backspace";
    let* () = settle h 40 in
    Signal.dispose_scope lifetime;
    Js.Promise.resolve () in
  let cleared () =
    S.editing () = None &&
    match !ops with
    | [W.Array [W.Keyword "delete-blocks"; W.Array [W.List [W.Uuid "text-value"]; _]]] -> true
    | _ -> false in
  let* () = backspace_value "Keep" in
  check "Backspace at the start of a nonempty value preserves its content"
    (op_names () = [] && S.editing_uuid () = Some "text-value");
  let* () = backspace_value ~children:[block "value-child" "Keep"] "" in
  check "Backspace preserves an empty property root with children" (op_names () = []);
  let* () = backspace_value ~order:"number" "" in
  check "Backspace removes the value's number before deleting the empty value"
    (op_names () = ["save-block"; "remove-block-property"] && S.editing_uuid () = Some "text-value");
  let* () = backspace_value ~many:true ~text:false "" in
  check "Backspace leaves a non-text property outline alone" (op_names () = []);
  let* () = backspace_value ~property:false "" in
  check "Backspace preserves an ordinary focused root" (op_names () = []);
  let* () = backspace_value "" in
  check "Backspace clears an empty text value and exits its editor" (cleared ());
  let* () = backspace_value ~many:true "" in
  check "Backspace removes only the first empty value in a multi-value property" (cleared ());
  let numbered = {(Test_check.block "ordered-last" "") with
    Model.block_order_list = Some "number"} in
  stage [Test_check.block ~children:[numbered] "ordered-parent" "parent"]
    ~uuid:"ordered-last" ~buffer:"" ~caret:0;
  key "ordered-last" "Enter";
  let* () = settle h 40 in
  check "Enter clears the empty numbered item and keeps its editor open"
    (op_names () = ["remove-block-property"]
     && (editing_now ()).S.uuid = "ordered-last");
  let lettered = {(Test_check.block "lettered-root" "") with
    Model.block_order_list = Some "letter"} in
  stage [lettered] ~uuid:"lettered-root" ~buffer:"" ~caret:0;
  check "An empty lettered root does not take the optimistic split path"
    (not (A.can_split_optimistically "lettered-root"));
  key "lettered-root" "Enter";
  let* () = settle h 40 in
  check "Enter clears an empty lettered root and keeps focus in it"
    (op_names () = ["remove-block-property"]
     && (editing_now ()).S.uuid = "lettered-root");
  stage [Test_check.block ~children:[Test_check.block "folded-child" "child"]
           "folded-current" "left"; Test_check.block "folded-next" "right"]
    ~uuid:"folded-current" ~buffer:"left" ~caret:4;
  S.set_collapsed ~scope:"main" "folded-current" true;
  key "folded-current" "Delete";
  let* () = settle h 40 in
  check "Delete at the end of a collapsed block preserves the next block and caret"
    (op_names () = [] && current_titles () = ["left";"right"]
     && (editing_now ()).S.uuid = "folded-current"
     && (editing_now ()).S.model.EM.caret = 4);
  S.set_collapsed ~scope:"main" "folded-current" false;
  let comment = {(Test_check.block "protected-previous" "") with
    Model.block_is_comment = true} in
  stage [comment; Test_check.block "protected-current" "next"]
    ~uuid:"protected-current" ~buffer:"next" ~caret:0;
  key "protected-current" "Backspace";
  let* () = settle h 40 in
  check "Backspace preserves a protected previous block"
    (op_names () = [] && Option.is_some (S.find "protected-previous")
     && (editing_now ()).S.uuid = "protected-current"
     && (editing_now ()).S.model.EM.caret = 0);
  stage [Test_check.block "blank-previous" ""; Test_check.block "blank-current" "next"]
    ~uuid:"blank-current" ~buffer:"next" ~caret:0;
  key "blank-current" "Backspace";
  let* () = settle h 40 in
  check "Backspace removes a blank sibling and keeps the current editor at the start"
    (op_names () = ["delete-blocks"] && current_titles () = ["next"]
     && (editing_now ()).S.uuid = "blank-current"
     && (editing_now ()).S.model.EM.caret = 0);
  let numbered = {(Test_check.block "ordered-current" "item") with
    Model.block_order_list = Some "number"} in
  stage [Test_check.block "ordered-previous" ""; numbered]
    ~uuid:"ordered-current" ~buffer:"item" ~caret:0;
  key "ordered-current" "Backspace";
  let* () = settle h 40 in
  check "Backspace removes the current number and preserves adjacent blocks"
    (op_names () = ["save-block";"remove-block-property"]
     && current_titles () = ["";"item"]
     && (editing_now ()).S.uuid = "ordered-current"
     && (editing_now ()).S.model.EM.caret = 0);
  stage [numbered] ~uuid:"ordered-current" ~buffer:"item" ~caret:0;
  key "ordered-current" "Backspace";
  let* () = settle h 40 in
  check "Backspace at the first nonempty item clears the marker and preserves its content"
    (op_names () = ["save-block"; "remove-block-property"]
     && current_titles () = ["item"] && (editing_now ()).S.uuid = "ordered-current");
  stage [{numbered with Model.block_title = ""}] ~uuid:"ordered-current" ~buffer:"" ~caret:0;
  key "ordered-current" "Backspace";
  let* () = settle h 40 in
  check "Backspace clears numbering at the first empty item on a regular page"
    (op_names () = ["save-block"; "remove-block-property"]
     && (editing_now ()).S.uuid = "ordered-current"
     && (editing_now ()).S.model.EM.caret = 0);
  let asset = {(Test_check.block "asset-previous" "") with
    Model.block_asset_type = Some "image"} in
  stage [asset; Test_check.block "asset-current" "caption"]
    ~uuid:"asset-current" ~buffer:"caption" ~caret:0;
  key "asset-current" "Backspace";
  let* () = settle h 40 in
  check "Backspace into a blank asset keeps the asset and its attributes"
    (Option.is_some (S.find "asset-previous") && S.find "asset-current" = None
     && (editing_now ()).S.uuid = "asset-previous"
     && (editing_now ()).S.buffer = "caption"
     && match save_ops () with
        | [W.Array [W.Keyword "save-block"; W.Array [_;opts]]] ->
            W.get opts "retract-attributes?" = Some (W.Bool false)
        | _ -> false);
  reset_editor ();
  Js.Promise.resolve ()

let test_comments_area_arrow_navigation (h : host) =
  let stage blocks ~uuid ~buffer =
    reset_editor ();
    stage_page h blocks;
    set_editing ~uuid ~buffer ~caret:(String.length buffer) ~base:buffer;
    install_worker ~repo:h.repo h
  in
  let comment = Test_check.block "comment-child" "A comment" in
  let second_comment = {(Test_check.block "second-comment" "Another comment") with
    Model.block_is_comment = true} in
  let area = {(Test_check.block ~children:[comment; second_comment] "comments-area" "Comments") with
    Model.block_is_comments_area = true} in
  let before = Test_check.block ~children:[area] "before-comments" "before" in
  let blocks = [ before; Test_check.block "after-comments" "after" ] in
  let key uuid name = Editor_keys.apply_input uuid (EI.Key (EM.key_ev name, false)) in
  let* () = settle h 40 in
  stage blocks ~uuid:"before-comments" ~buffer:"before";
  key "before-comments" "ArrowDown";
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "ArrowDown skips static comments chrome as an editing destination"
    (S.editing_uuid () = Some "after-comments");
  stage blocks ~uuid:"after-comments" ~buffer:"after";
  key "after-comments" "ArrowUp";
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "ArrowUp skips static comments chrome as an editing destination"
    (S.editing_uuid () = Some "before-comments");
  stage [before] ~uuid:"before-comments" ~buffer:"before";
  key "before-comments" "ArrowDown";
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "ArrowDown onto terminal comments chrome preserves the current editor"
    (S.editing_uuid () = Some "before-comments"
     && (editing_now ()).S.buffer = "before");
  let sidebar_scope = "comments-sidebar" in
  let unregister_sidebar =
    S.register_block_source ~scope:sidebar_scope ~kind:S.Outliner (fun () -> blocks)
  in
  let stage_sidebar uuid buffer =
    stage blocks ~uuid ~buffer;
    S.set (fun st ->
      { st with
        S.editing = Some { (editing_now ()) with scope = sidebar_scope }
      ; selection_scope = sidebar_scope
      ; selected = S.String_set.empty
      ; anchor = None
      ; action_bar = false
      })
  in
  stage_sidebar "before-comments" "before";
  key "before-comments" "ArrowDown";
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "ArrowDown skips sidebar comment replies as persisted editing destinations"
    (S.editing_uuid () = Some "after-comments"
     && (editing_now ()).S.scope = sidebar_scope);
  stage_sidebar "after-comments" "after";
  key "after-comments" "ArrowUp";
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "ArrowUp skips sidebar comment replies as persisted editing destinations"
    (S.editing_uuid () = Some "before-comments"
     && (editing_now ()).S.scope = sidebar_scope);
  reset_editor ();
  let owner = object
    method asset_target = "comments-area"
    method changed _ = ()
    method current = true
    method dismiss = ()
    method submit _ = ()
  end in
  A.enter_draft ~uuid:"comment-child" ~scope:sidebar_scope ~buffer:"A comment" ~owner;
  let* () = settle h 40 in
  check "explicit comment draft editing still activates on a sidebar reply"
    (match S.editing () with
     | Some editing ->
         editing.S.uuid = "comment-child" && editing.S.scope = sidebar_scope
         && (match editing.S.owner with
             | S.Explicit_draft active -> active == owner
             | S.Persisted -> false)
     | None -> false);
  unregister_sidebar ();
  reset_editor ();
  Js.Promise.resolve ()

let embed_projection host_uuid target_uuid target_title =
  let embedded_target = Test_check.block target_uuid target_title in
  let embed = {(Test_check.block host_uuid "") with
    Model.block_link = Some 1; block_embed_children = [embedded_target]} in
  let displayed = S.rendered_block ~scope:"main" embed in
  let embedded_scope = Outliner_projection.embedded_scope ~scope:"main" embed in
  embed, displayed, embedded_scope

let test_title_down_into_embed (h : host) =
  let* () = settle h 40 in
  let link, displayed, scope = embed_projection "placement" "embedded" "linked text" in
  stage_page h [link];
  reset_editor ();
  let unregister = S.register_block_source ~scope ~kind:S.Outliner (fun () -> [displayed]) in
  let owner = Property_navigation.owner ~scope:"main" ~container:"p" in
  check "Down from the title targets the displayed embed occurrence"
    (Editor_actions.title_target ~horizontal:false owner =
      Some (Property_navigation.Field {scope; uuid = "embedded"}));
  check "Right at the title end does not enter a body block"
    (Editor_actions.title_target ~horizontal:true owner = None);
  unregister ();
  Js.Promise.resolve ()

let test_draft_selection_restoration (h : host) =
  let* () = settle h 40 in
  stage_page h
    [ Test_check.block "b1" "first"; Test_check.block "b2" "second"
    ; Test_check.block ~children:[ Test_check.block "child" "child" ] "parent" "parent"
    ; Test_check.block ~children:[ Test_check.block "child2" "child2" ] "parent2" "parent2"
    ; Test_check.block "z" "first"; Test_check.block "a" "second"
    ; Test_check.block "m" "third"; Test_check.block "last" "last" ];
  install_worker ~repo:h.repo h;
  let make_owner () = object
    method asset_target = "comments-area"
    method changed _ = ()
    method current = true
    method dismiss = ()
    method submit _ = ()
  end in
  let select ?(scope = "main") uuids =
    S.set (fun st ->
      { st with
        S.editing = None
      ; selected = S.String_set.of_list uuids
      ; selection_scope = scope
      ; selected_footer = None
      ; anchor = List.nth_opt uuids 0
      ; action_bar = true
      })
  in
  let rec wait_for_draft uuid n : unit Js.Promise.t =
    match S.editing () with
    | Some editing when editing.S.uuid = uuid -> Js.Promise.resolve ()
    | _ when n <= 0 ->
        check (Printf.sprintf "comment draft %s activated" uuid) false;
        Js.Promise.resolve ()
    | _ ->
        let* () = h.wait_ms 1 in
        wait_for_draft uuid (n - 1)
  in
  let activate ?(scope = "main") uuid =
    let owner = make_owner () in
    A.enter_draft ~uuid ~scope ~buffer:"draft" ~owner;
    wait_for_draft uuid 50
  in
  let dismiss_active () =
    match S.editing () with
    | Some editing -> A.dismiss_draft editing
    | None -> check "draft activation produced an editing session" false
  in
  let selected_is uuids =
    S.String_set.equal (S.selected ()) (S.String_set.of_list uuids)
  in

  select [ "b1"; "b2" ];
  let* () = activate "comment-restore-basic" in
  check "comment draft activation temporarily replaces block selection"
    (not (S.selection_active ()));
  dismiss_active ();
  let* () = h.wait_ms 25 in
  check "dismissing a comment draft restores the prior block selection"
    (S.editing () = None && selected_is [ "b1"; "b2" ]
     && (S.selection_state ()).S.anchor = Some "b1"
     && (S.selection_state ()).S.action_bar);

  select [ "b1" ];
  let* () = activate "comment-restore-superseded-selection" in
  S.set (fun st ->
    { st with
      S.selected = S.String_set.singleton "b2"
    ; anchor = Some "b2"
    ; action_bar = true
    });
  dismiss_active ();
  let* () = h.wait_ms 25 in
  check "a replacement block selection supersedes comment draft restoration"
    (selected_is [ "b2" ] && (S.selection_state ()).S.anchor = Some "b2");

  select [ "b1" ];
  let* () = activate "comment-restore-superseded-editing" in
  dismiss_active ();
  S.set (fun st ->
    { st with
      S.editing =
        Some (S.mk_editing ~uuid:"b2" ~buffer:"second" ~scope:"main" ~base:"second" ())
    });
  let* () = h.wait_ms 25 in
  check "a replacement editing session supersedes comment draft restoration"
    ((match S.editing () with Some editing -> editing.S.uuid = "b2" | None -> false)
     && not (S.selection_active ()));

  reset_editor ();
  select [ "b1" ];
  let* () = activate "comment-restore-superseded-structure" in
  dismiss_active ();
  hold_structure_input ();
  let* () = h.wait_ms 25 in
  check "a pending replacement structure supersedes comment draft restoration"
    (not (S.selection_active ()));
  release_structure_input ();

  select [ "child" ];
  let* () = activate "comment-restore-collapsed-child" in
  A.exit_edit ~select:false;
  check "collapse control input dismissed the comment draft" (S.editing () = None);
  A.toggle_collapse ~scope:"main" "parent";
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "a child hidden by collapsing its parent is not reselected"
    (not (S.selection_active ()));
  S.set_collapsed ~scope:"main" "parent" false;

  select [ "child2"; "z"; "a"; "m" ];
  let* () = activate "comment-restore-partially-hidden-selection" in
  A.exit_edit ~select:false;
  check "partial collapse control input dismissed the comment draft" (S.editing () = None);
  A.toggle_collapse ~scope:"main" "parent2";
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "restoring a collapsed selection keeps only visible blocks and repairs the anchor"
    (A.selected_uuids () = ["z"; "a"; "m"] && S.anchor () = Some "z");
  A.extend_selection false;
  check "extending the restored range keeps its visible blocks in document order"
    (A.selected_uuids () = ["z"; "a"; "m"; "last"]);
  S.set_collapsed ~scope:"main" "parent2" false;

  select ["a"];
  S.set (fun st -> {st with S.anchor = Some "z"});
  let* () = activate "comment-toggled-anchor" in
  dismiss_active ();
  let* () = h.wait_ms 25 in
  check "a toggled-off visible row remains the range anchor"
    (selected_is ["a"] && S.anchor () = Some "z");

  select ["last"];
  A.extend_selection false;
  check "the last block extends to the footer" ((S.selection_state ()).selected_footer = Some "p");
  let* () = activate "comment-footer" in
  check "draft activation suspends the footer too" (not (S.selection_active ()));
  dismiss_active ();
  let* () = h.wait_ms 25 in
  check "dismissal restores the whole block and footer range"
    (selected_is ["last"] && (S.selection_state ()).selected_footer = Some "p"
     && S.anchor () = Some "last");

  select ["p"];
  let* () = activate "comment-title-only" in
  dismiss_active ();
  let* () = h.wait_ms 25 in
  check "dismissing a page comment restores the selected title"
    (selected_is ["p"] && S.anchor () = Some "p");

  select ["p"; "b1"];
  let* () = activate "comment-page-title" in
  dismiss_active ();
  let* () = h.wait_ms 25 in
  check "a page title can anchor the restored selection"
    (selected_is ["p"; "b1"] && S.anchor () = Some "p");

  select ["z"; "last"];
  let* () = activate "comment-removed-row" in
  stage_page h [Test_check.block "last" "last"];
  dismiss_active ();
  let* () = h.wait_ms 25 in
  check "a removed row cannot receive the restored selection"
    (selected_is ["last"] && S.anchor () = Some "last");

  let nested = Test_check.block "last-child" "last child" in
  stage_page h [Test_check.block ~children:[nested] "last-parent" "parent"];
  select ["last-child"];
  A.extend_selection false;
  check "the final child extends to the page footer"
    ((S.selection_state ()).selected_footer = Some "p");
  let* () = activate "comment-hidden-footer-range" in
  A.exit_edit ~select:false;
  A.toggle_collapse ~scope:"main" "last-parent";
  let* () = h.wait_ms 25 in
  check "hiding the last selected child does not leave a standalone page footer"
    (not (S.selection_active ()));
  S.set_collapsed ~scope:"main" "last-parent" false;

  let saved = h.snapshot () in
  let journal = {(Test_check.page []) with Model.page_uuid = Some "empty-day";
    page_journal_day = Some 20261005} in
  Runtime.send (Action.Navigate_to Model.Journals);
  Runtime.send (Action.Journals_loaded [journal]);
  A.select_footer ~scope:"main" "empty-day";
  check "the empty journal accepts a standalone footer"
    ((S.selection_state ()).selected_footer = Some "empty-day");
  let* () = activate "comment-empty-journal" in
  dismiss_active ();
  let* () = h.wait_ms 25 in
  check "a standalone empty journal footer remains selectable after dismissal"
    ((S.selection_state ()).selected_footer = Some "empty-day" && selected_is []);
  h.restore saved;

  let page_saved = h.snapshot () in
  let removal_day blocks =
    {(Test_check.page blocks) with Model.page_uuid = Some "removal-day";
      page_journal_day = Some 20261006}
  in
  Runtime.send (Action.Navigate_to Model.Journals);
  Runtime.send (Action.Journals_loaded
    [removal_day [Test_check.block "removed-tail" "removed tail"]]);
  select ["removed-tail"];
  A.extend_selection false;
  check "the final journal block extends to the page footer"
    ((S.selection_state ()).selected_footer = Some "removal-day");
  let* () = activate "comment-removed-footer-range" in
  Runtime.send (Action.Journals_loaded [removal_day []]);
  dismiss_active ();
  let* () = h.wait_ms 25 in
  check "removing the last selected row does not restore a standalone journal footer"
    (not (S.selection_active ()));
  h.restore page_saved;

  let embed, displayed, embed_scope = embed_projection "link" "target" "embedded" in
  stage_page h [embed; Test_check.block "host-row" "host"];
  let unregister_embed = S.register_block_source ~scope:embed_scope ~kind:S.Outliner
      (fun () -> [displayed]) in
  select ~scope:embed_scope ["target"; "host-row"];
  let* () = activate ~scope:embed_scope "comment-embed-range" in
  dismiss_active ();
  let* () = h.wait_ms 25 in
  check "a selection starting inside an embed retains the host row and original scope"
    (selected_is ["target"; "host-row"] && S.anchor () = Some "target"
     && S.selection_scope () = embed_scope);
  unregister_embed ();

  let scope = "sidebar-restore" in
  let child = Test_check.block "child" "sidebar" in
  let unregister = S.register_block_source ~scope ~kind:S.Outliner (fun () -> [child]) in
  let open_sidebar_draft () =
    select ~scope ["child"];
    activate ~scope "sidebar-comment"
  in
  let* () = open_sidebar_draft () in
  dismiss_active ();
  let* () = h.wait_ms 25 in
  check "a live sidebar can receive its own selection"
    (S.selection_scope () = scope && selected_is ["child"]);
  let* () = open_sidebar_draft () in
  dismiss_active ();
  unregister ();
  A.clear_selection ~scope:"main" ();
  let* () = h.wait_ms 25 in
  check "closing the sidebar retires the draft selection"
    (S.selection_scope () = "main" && not (S.selection_active ()));

  select [ "b1" ];
  let* () = activate "comment-restore-navigated" in
  Runtime.send (Action.Navigate_to Model.All_graphs);
  dismiss_active ();
  let* () = h.wait_ms 25 in
  check "navigating away supersedes comment draft selection restoration"
    (not (S.selection_active ()));
  stage_page h [ Test_check.block "b1" "first"; Test_check.block "b2" "second" ];
  reset_editor ();
  A.clear_selection ();
  Js.Promise.resolve ()

(* frontend.handler.editor-async-test/ensure-comments-area-for-selected-blocks:
   comment creation acts on the eligible top-level selection roots, never on
   selected descendants, existing comments areas, or comment blocks. *)
let test_comment_selection_targets (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  let child = Test_check.block "child" "child" in
  let parent = Test_check.block ~children:[ child ] "parent" "parent" in
  let comment =
    { (Test_check.block "comment" "reply") with Model.block_is_comment = true }
  in
  let comments_area =
    { (Test_check.block ~children:[ comment ] "comments-area" "Comments") with
      Model.block_is_comments_area = true }
  in
  stage_page h
    [ Test_check.block "first" "first"; parent; comments_area
    ; Test_check.block "second" "second" ];
  let ensure_args = ref [] in
  let base_handler name args =
    if name = "thread-api/ensure-comments-area-for-blocks" then begin
      ensure_args := args;
      W.Map [ W.kw "block/uuid", W.Uuid "created-comments-area" ]
    end
    else h.base_handler name args
  in
  install_worker ~repo:h.repo { h with base_handler };
  S.set (fun st ->
    { st with
      S.editing = None
    ; selected =
        S.String_set.of_list
          [ "first"; "parent"; "child"; "comments-area"; "comment"; "second" ]
    ; selection_scope = "main"
    ; selected_footer = None
    ; anchor = Some "first"
    ; action_bar = true
    });
  let target_refs () =
    match !ensure_args with
    | [ W.String _repo; W.List refs ] | [ W.String _repo; W.Array refs ] ->
        List.filter_map
          (function W.String u | W.Uuid u -> Some u | _ -> None)
          refs
    | _ -> []
  in
  Comments_ops.ensure_for ~on_ready:(fun _ -> ())
    [ "first"; "parent"; "child"; "comments-area"; "comment"; "second" ];
  let* () = h.wait_ms 5 in
  check "comment creation uses eligible top-level selection roots"
    (target_refs () = [ "first"; "parent"; "second" ]);
  (* An embedded occurrence is a view projection, not real containment:
     selecting the embed host must not hide the separately selected source. *)
  let embedded_source = Test_check.block "embedded-source" "source" in
  let embed_host =
    { (Test_check.block "embed-host" "") with
      Model.block_link = Some 1
    ; block_embed_children = [ embedded_source ] }
  in
  stage_page h [ embed_host; Test_check.block "embedded-source" "source" ];
  ensure_args := [];
  S.set (fun st ->
    { st with
      S.editing = None
    ; selected = S.String_set.of_list [ "embed-host"; "embedded-source" ]
    ; selection_scope = "main"
    ; selected_footer = None
    ; anchor = Some "embed-host"
    ; action_bar = true
    });
  Comments_ops.ensure_for ~on_ready:(fun _ -> ())
    [ "embed-host"; "embedded-source" ];
  let* () = h.wait_ms 5 in
  check "embed projection does not hide a selected source block"
    (target_refs () = [ "embed-host"; "embedded-source" ]);
  let embedded_child = Test_check.block "embedded-child" "child" in
  let embedded_parent =
    Test_check.block ~children:[ embedded_child ] "embedded-parent" "parent"
  in
  let nested_embed_host =
    { (Test_check.block "nested-embed-host" "") with
      Model.block_link = Some 1
    ; block_embed_children = [ embedded_parent ] }
  in
  stage_page h [ nested_embed_host ];
  ensure_args := [];
  S.set (fun st -> { st with S.selection_scope = "main" });
  Comments_ops.ensure_for ~on_ready:(fun _ -> ())
    [ "embedded-parent"; "embedded-child" ];
  let* () = h.wait_ms 5 in
  check "embedded source children remain descendants of their source parent"
    (target_refs () = [ "embedded-parent" ]);
  A.clear_selection ();
  install_worker ~repo:h.repo h;
  Js.Promise.resolve ()

(* frontend.handler.editor-async-test/add-comment-to-non-empty-edit-block and
   add-comment-to-empty-edit-block: the live editor wins over stale selection;
   a blank editor is converted into the comments area itself. *)
let test_comment_current_context (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  let ensure_args = ref [] in
  let events = ref [] in
  let base_handler name args =
    if name = "thread-api/apply-outliner-ops" then events := !events @ [ "save" ]
    else if name = "thread-api/ensure-comments-area-for-blocks" then begin
      events := !events @ [ "ensure" ];
      ensure_args := args
    end;
    h.base_handler name args
  in
  stage_page h
    [ Test_check.block "editing" "editing"; Test_check.block "selected" "selected" ];
  install_worker ~repo:h.repo { h with base_handler };
  set_editing ~uuid:"editing" ~buffer:"typing" ~caret:6 ~base:"";
  S.set (fun st ->
    { st with
      selected = S.String_set.singleton "selected"
    ; selection_scope = "main"
    ; anchor = Some "selected"
    ; action_bar = true
    });
  Comments.add_comment ();
  let* () = h.wait_ms 450 in
  let targets =
    match !ensure_args with
    | [ W.String _repo; W.List refs ] | [ W.String _repo; W.Array refs ] ->
        List.filter_map
          (function W.String u | W.Uuid u -> Some u | _ -> None)
          refs
    | _ -> []
  in
  check "comment creation prefers the editing block over stale selection"
    (targets = [ "editing" ]);
  check "comment creation saves the editing block before opening the thread"
    (!events = [ "save"; "ensure" ]
     && List.exists
          (fun op ->
            match op with
            | W.Array (W.Keyword "save-block" :: _) -> true
            | W.List (W.Keyword "save-block" :: _) -> true
            | _ -> false)
          !ops);
  check "comment creation leaves the original block editor"
    (S.editing () = None);
  reset_editor ();
  stage_page h [ Test_check.block "code" "before" ];
  install_worker ~repo:h.repo { h with base_handler };
  events := [];
  set_editing ~uuid:"code" ~buffer:"before" ~caret:0 ~base:"before";
  let previous = !S.code_buffer_of in
  Fun.protect ~finally:(fun () -> S.code_buffer_of := previous) (fun () ->
      S.code_buffer_of := (function "code" -> Some "after" | _ -> None);
      Comments.add_comment ());
  check "comment waits for the live code edit to commit" (not (List.mem "ensure" !events));
  let* () = h.wait_ms 450 in
  check "comment opens after the live code edit" (!events = [ "save"; "ensure" ]);
  reset_editor ();
  let source = "#+BEGIN_SRC clojure :results\n#+END_SRC" in
  let raw = Test_check.block "source" source in
  let body, save = Editor_actions.code_document raw in
  check "syncing an unfocused source sends only its body and round trips once"
    (body = "" && save body = source);
  let literal, write = Editor_actions.code_document
      { raw with Model.block_display_type = Some "code" } in
  check "a code block containing literal fences keeps them in its document"
    (literal = source && write "new" = "new");
  stage_page h [ raw ];
  set_editing ~uuid:"source" ~buffer:source ~caret:0 ~base:source;
  install_worker ~repo:h.repo { h with base_handler };
  events := [];
  Fun.protect ~finally:(fun () -> S.code_buffer_of := previous) (fun () ->
      S.code_buffer_of := (function "source" -> Some "" | _ -> None);
      check "an empty source body preserves the declaration"
        (Editor_actions.live_buffer "source" = source);
      check "editing the body keeps the source declaration and terminator"
        (Editor_actions.code_source "source" U.Bytes.chinese_grin =
           ("#+BEGIN_SRC clojure :results\n" ^ U.Bytes.chinese_grin ^ "\n#+END_SRC"));
      Comments.add_comment ());
  let* () = h.wait_ms 50 in
  check "comment on an empty source opens its own thread without changing the block"
    (!events = [ "ensure" ] && !ops = []);
  reset_editor ();
  stage_page h [ Test_check.block "pending" "unchanged" ];
  install_worker ~repo:h.repo { h with base_handler };
  events := [];
  set_editing ~uuid:"pending" ~buffer:"unchanged" ~caret:0 ~base:"unchanged";
  Editor_actions.request_focus "pending" 0;
  let focus = Option.get !S.pending_focus in
  focus.S.focus_click <- Some (1., 2., 3.);
  Comments.add_comment ();
  check "comment waits for click focus" (!events = []);
  focus.S.focus_click <- None;
  Editor_actions.drain_pending_focus_actions ();
  let* () = h.wait_ms 40 in
  check "focus replay opens one thread without a redundant save" (!events = [ "ensure" ]);
  reset_editor ();
  stage_page h [ Test_check.block "blank" "" ];
  install_worker ~repo:h.repo h;
  set_editing ~uuid:"blank" ~buffer:"" ~caret:0 ~base:"";
  Comments.add_comment ();
  let* () = h.wait_ms 30 in
  check "blank comment target becomes the comments area"
    (List.mem
       (Ops.set_block_property "blank" "block/tags"
          (W.Keyword "logseq.class/Comments"))
       !ops);
  check "blank comment conversion leaves the original block editor"
    (S.editing () = None);
  install_worker ~repo:h.repo h;
  Js.Promise.resolve ()

(* frontend.handler.editor-async-test/insert-comment-tags-created-comment-block and
   comment-delete-uses-atomic-worker-command. *)
let test_comment_insert_and_delete_contract (h : host) =
  let document = Stub_dom.document () in
  let previous_by_id : string -> Js.Json.t = Stub_dom.get_field document "getElementById" in
  let area_el = Stub_dom.make_element "div" in
  let box_el = Stub_dom.make_element "div" in
  let textarea_el = Stub_dom.make_element "textarea" in
  Stub_dom.set_field area_el "id" "area-area";
  Stub_dom.add_class box_el "ls-comment-add";
  Stub_dom.append_child box_el textarea_el;
  Stub_dom.append_child area_el box_el;
  Stub_dom.set_field textarea_el "value" "  review this  ";
  Stub_dom.set_field document "getElementById"
    (fun id -> if id = "area-area" then area_el else previous_by_id id);
  stage_page h [ Test_check.block "area" "Comments" ];
  install_worker ~repo:h.repo h;
  Comments_ops.submit "area";
  let* () = h.wait_ms 30 in
  Stub_dom.set_field document "getElementById" previous_by_id;
  let insertion =
    List.find_opt (fun op -> op_name op = "insert-blocks") !ops
  in
  let rec has_keyword keyword wire =
    wire = W.Keyword keyword
    ||
    match wire with
    | W.Array xs | W.List xs | W.Set xs -> List.exists (has_keyword keyword) xs
    | W.Map kvs -> List.exists (fun (k, v) -> has_keyword keyword k || has_keyword keyword v) kvs
    | W.Tagged (_, x) -> has_keyword keyword x
    | _ -> false
  in
  let insertion_contract =
    match insertion with
    | Some (W.Array [ W.Keyword "insert-blocks"
                    ; W.Array [ W.List [ block ]; W.Uuid area_uuid; W.Map opts ] ]) ->
        area_uuid = "area"
        && wire_has "review this" block
        && has_keyword "logseq.class/Comment" block
        && List.mem (Wire.Keyword "sibling?", Wire.Bool false) opts
        && List.mem (Wire.Keyword "bottom?", Wire.Bool true) opts
    | _ -> false
  in
  check "comment submission inserts a tagged child at the comments end"
    insertion_contract;
  check "comment submission clears the reply box"
    ((Stub_dom.get_field textarea_el "value" : string) = "");
  let delete_args = ref [] in
  let base_handler name args =
    if name = "thread-api/delete-comment" then delete_args := args;
    h.base_handler name args
  in
  stage_page h [ Test_check.block "comment" "first" ];
  install_worker ~repo:h.repo { h with base_handler };
  Comments_ops.delete "comment";
  let* () = h.wait_ms 5 in
  check "comment deletion uses the atomic worker command"
    (!delete_args = [ W.String h.repo; W.Uuid "comment" ]
     || !delete_args = [ W.String h.repo; W.String "comment" ]);
  install_worker ~repo:h.repo h;
  Js.Promise.resolve ()

let test_backspace_crosses_journal_boundary (h : host) =
  let* () = settle h 40 in
  let saved = h.snapshot () and previous_worker = !Runtime.worker in
  let day uuid date blocks =
    {(Test_check.page blocks) with Model.page_uuid = Some uuid; page_journal_day = Some date} in
  let ordered id title order =
    {(Test_check.block id title) with Model.block_order = Some order} in
  let first = day "backspace-day-one" 20261005
    [ordered "earlier" "Earlier" "a0"; ordered "previous-blank" "" "a1"] in
  let second = day "backspace-day-two" 20261004
    [ordered "current-note" "Plan" "a0"; ordered "later" "Later" "a1"] in
  Runtime.send (Action.Navigate_to Model.Journals);
  Runtime.send (Action.Journals_loaded [first; second]);
  set_editing ~uuid:"current-note" ~buffer:"Plan" ~base:"Plan" ~caret:0;
  install_worker ~repo:h.repo h;
  let row id order = W.Array [W.Uuid id; W.String order] in
  let patch remove upsert =
    W.Map [W.kw "base-rev", W.Int 740_000; W.kw "remove", W.Array remove;
           W.kw "upsert", W.Array upsert] in
  let delta = W.Map
    [ W.kw "rev", W.Int 740_001
    ; W.kw "blocks", W.Map [W.Uuid "current-note", W.Map
        [W.kw "block/uuid", W.Uuid "current-note"; W.kw "block/title", W.String "Plan";
         W.kw "block/order", W.String "a2"]]
    ; W.kw "deleted", W.Map [W.Uuid "previous-blank", W.Bool true]
    ; W.kw "children", W.Map
        [W.Uuid "backspace-day-one", patch [row "previous-blank" "a1"] [row "current-note" "a2"];
         W.Uuid "backspace-day-two", patch [row "current-note" "a0"] []] ] in
  let worker = Option.get !Runtime.worker in
  Runtime.worker := Some {worker with invoke_fn = (fun name args ->
    let* reply = worker.invoke_fn name args in
    if name = "thread-api/apply-outliner-ops" then
      Js.Promise.resolve (W.Map [W.kw "delta", delta])
    else Js.Promise.resolve reply)};
  Editor_keys.apply_input "current-note" (EI.Key (EM.key_ev "Backspace", false));
  let* () = settle h 40 in
  check "Backspace moves the current root into the previous journal before deleting its blank"
    (!ops = [Ops.move_blocks ["current-note"] "previous-blank" ~sibling:true;
             Ops.delete_blocks ["previous-blank"]]);
  check "A cross-journal renderer delta removes the root from the original day"
    (List.map titles_of (h.snapshot ()).Model.journals = [["Earlier"; "Plan"]; ["Later"]]
     && Page_delta.delta_already_applied delta);
  check "Backspace keeps the current editor focused across journals"
    ((editing_now ()).S.uuid = "current-note" && (editing_now ()).S.model.EM.caret = 0);
  reset_editor ();
  Runtime.worker := previous_worker;
  h.restore saved;
  Js.Promise.resolve ()

let test_cross_journal_move_keeps_descendants (h : host) =
  let* () = settle h 40 in
  let saved = h.snapshot () in
  let ordered id title order children =
    {(Test_check.block ~children id title) with Model.block_order = Some order} in
  let day uuid date blocks =
    {(Test_check.page blocks) with Model.page_uuid = Some uuid; page_journal_day = Some date} in
  let train = ordered "train" "Book train" "a0" [ordered "ticket" "Buy ticket" "a0" []] in
  let source = day "trip-source" 20261008
    [ordered "trip" "Trip" "a0" [train]; ordered "agenda" "Agenda" "a1" []] in
  let destination = day "trip-destination" 20261007 [ordered "hotel" "Hotel" "a0" []] in
  Runtime.send (Action.Navigate_to Model.Journals);
  Runtime.send (Action.Journals_loaded [source; destination]);
  let row id order = W.Array [W.Uuid id; W.String order] in
  let patch remove upsert =
    W.Map [W.kw "base-rev", W.Int 740_010; W.kw "remove", W.Array remove;
           W.kw "upsert", W.Array upsert] in
  let canonical id title order =
    W.Uuid id, W.Map
      [ W.kw "block/uuid", W.Uuid id; W.kw "block/title", W.String title
      ; W.kw "block/order", W.String order
      ; W.kw "block/page", W.Map [W.kw "block/uuid", W.Uuid "trip-destination"] ] in
  let delta = W.Map
    [ W.kw "rev", W.Int 740_011
    ; W.kw "blocks", W.Map [canonical "trip" "Trip" "a1"; canonical "train" "Book train" "a0"]
    ; W.kw "deleted", W.Map []
    ; W.kw "children", W.Map
        [W.Uuid "trip-source", patch [row "trip" "a0"] [];
         W.Uuid "trip-destination", patch [] [row "trip" "a1"]] ] in
  let* applied = Ops.splice_journals [delta] in
  let journals = (h.snapshot ()).Model.journals in
  h.restore saved;
  check "A move into an older journal preserves child and grandchild memberships"
    (applied && match journals with
     | [src; {Model.page_blocks = [_; moved]; _}] ->
         titles_of src = ["Agenda"] && moved.Model.block_uuid = Some "trip"
         && (match moved.block_children with
             | [child] ->
                 child.Model.block_uuid = Some "train"
                 && child.block_page_uuid = Some "trip-destination"
                 && List.map (fun b -> b.Model.block_uuid) child.block_children = [Some "ticket"]
             | _ -> false)
     | _ -> false);
  Js.Promise.resolve ()

let test_indent_outdent (h : host) =
  let* () = settle h 40 in
  stage_page h
    [ Test_check.block "b1" "ab"; Test_check.block "b2" "cd" ];
  set_editing ~uuid:"b2" ~buffer:"cd" ~caret:1 ~base:"cd";
  install_worker ~repo:h.repo h;
  Editor_keys.apply_input "b2" (EI.Key (EM.key_ev "Tab", false));
  let* () = settle h 40 in
  check "indent emitted op"
    (List.mem "indent-outdent-blocks" (op_names ()));
  check "indent keeps editing" ((editing_now ()).S.uuid = "b2");
  check "indent keeps caret" ((editing_now ()).S.model.EM.caret = 1);
  h.sync_page ();
  ops := [];
  Editor_keys.apply_input "b2"
    (EI.Key (EM.key_ev ~shift:true "Tab", false));
  let* () = settle h 40 in
  check "outdent emitted op"
    (List.mem "indent-outdent-blocks" (op_names ()));
  check "outdent keeps editing" ((editing_now ()).S.uuid = "b2");
  h.sync_page ();
  reset_editor ();
  Js.Promise.resolve ()

let test_indent_undo_key_dispatch (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [Test_check.block "b1" "Parent"; Test_check.block "b2" "Indent child"];
  set_editing ~uuid:"b2" ~buffer:"Indent child" ~caret:12 ~base:"Indent child";
  S.clear_editor_start_pos ();
  S.history_input_before := None;
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let before = !Runtime.current_page in
  let cursor = ref W.Nil and undos = ref 0 and release = ref (fun () -> ()) in
  let acknowledgement = Js.Promise.make (fun ~resolve ~reject:_ ->
    release := (fun () -> resolve W.Nil [@u])) in
  Runtime.worker := Some {worker with Worker_client.invoke_fn=(fun name args ->
    match name,args with
    | "thread-api/apply-outliner-ops",[_;_;opts] ->
        cursor := Option.value (W.get opts "undo-redo/editor-info") ~default:W.Nil;
        let* result = worker.invoke_fn name args in
        let* _ = acknowledgement in
        Js.Promise.resolve result
    | "thread-api/undo-redo-undo",_ ->
        incr undos;
        if !undos = 2 then Js.Promise.resolve (W.Map [])
        else if !undos = 3 then h.reject_promise "undo fixture rejected"
        else begin
        Runtime.current_page := before; h.sync_page ();
        Js.Promise.resolve (W.Map [W.kw "undo?",W.Bool true;
          W.kw "editor-cursors",W.List [!cursor]])
        end
    | _ -> worker.invoke_fn name args)};
  let previous_cmdk = !Cmdk_state.latest_st in
  Option.iter (fun state -> Cmdk_state.latest_st := Some
    {state with Cmdk_state.svs = {state.Cmdk_state.svs with Cmdk_state.Svs.undo=A.undo}}) previous_cmdk;
  List.iter (fun key -> Editor_keys.apply_input "b2" (EI.Key (EM.key_ev key,false)))
    ["Home";"ArrowRight";"ArrowRight"];
  check "Home and two Right key events place the indent caret at two"
    ((editing_now ()).model.EM.caret=2);
  Editor_keys.apply_input "b2" (EI.Key (EM.key_ev "Tab",false));
  let* () = h.wait_ms 25 in
  check "Indent is pending when the editing undo shortcut arrives" (S.structure_pending ());
  let base = Ui_services.dom_body () in
  let input = {base with Ui_services.editable=(fun () -> true);
    attr=(function "data-block-id" -> Some "b2" | _ -> None)} in
  let target = {input with Ui_services.closest=(function
    | ".ed-input" | ".ed-input, .CodeMirror, .code-editor" | ".editor-wrapper" -> Some input
    | _ -> None)} in
  let prevented = ref false in
  let send_undo () = Editor_keys.on_global_key
    { Ui_services.x=0.;y=0.;shift=false;meta=true;ctrl=false;alt=false;
      composing=false;key=Some "z";key_char=Some "z";buttons=0;button=0;repeat=false;
      movement_x=0.;movement_y=0.;default_prevented=false;target=Some target;touches=[];
      detail=(fun _ -> None);detail_json=(fun _ -> None);clipboard_get=(fun _ -> "");
      clipboard_snapshot=(fun () -> Ui_services.empty_clipboard_snapshot);
      clipboard_set=(fun _ _ -> ());data_transfer_get=(fun _ -> "");files=[];has_files=false;
      prevent_default=(fun () -> prevented:=true);stop_propagation=(fun () -> ());
      stop_immediate=(fun () -> ()) } in
  send_undo ();
  check "Editing Cmd+Z dispatches and waits for the indent acknowledgement"
    (!prevented && !undos=0 && not (Queue.is_empty S.pending_edit_actions));
  !release ();
  let* () = settle h 40 in
  check "Editing Cmd+Z after Tab sends the worker undo call" (!undos=1);
  check "Editing Cmd+Z restores the root parent and the G1 caret"
    (match !Runtime.current_page,S.editing () with
     | Some page,Some e -> List.map (fun b -> b.Model.block_uuid) page.page_blocks
           = [Some "b1";Some "b2"] && e.uuid="b2" && e.model.EM.caret=2
     | _ -> false);
  send_undo ();
  let* () = settle h 40 in
  check "Editing undo with empty history keeps the restored parent and caret"
    (!undos=2 && !Runtime.current_page=before && (editing_now ()).model.EM.caret=2);
  send_undo ();
  let* () = settle h 40 in
  check "Rejected editing undo retains the restored block and caret"
    (!undos=3 && !Runtime.current_page=before && (editing_now ()).model.EM.caret=2);
  Cmdk_state.latest_st := previous_cmdk;
  Runtime.worker := Some worker;
  reset_editor ();
  Js.Promise.resolve ()

let test_indent_type_double_undo_caret (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [Test_check.block "b1" "Parent";Test_check.block "b2" "Level two"];
  set_editing ~uuid:"b2" ~buffer:"Level two" ~caret:0 ~base:"Level two";
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let committed = ref !Runtime.current_page and history = ref [] and undos = ref 0 in
  Runtime.worker := Some {worker with Worker_client.invoke_fn=(fun name args ->
    match name,args with
    | "thread-api/apply-outliner-ops",[_;_;opts] ->
        let before = !committed in
        let* result = worker.invoke_fn name args in
        if before <> !Runtime.current_page then begin
          history := (opts,before) :: !history;
          committed := !Runtime.current_page
        end;
        Js.Promise.resolve result
    | "thread-api/undo-redo-undo",_ ->
        incr undos;
        (match !history with
         | (opts,page) :: rest ->
             history := rest; committed := page;
             Runtime.current_page := page; h.sync_page ();
             let cursors = List.filter_map (W.get opts)
               ["undo-redo/editor-info";"undo-redo/editor-info-after"] in
             Js.Promise.resolve (W.Map [W.kw "undo?",W.Bool true;
               W.kw "editor-cursors",W.List cursors])
         | [] -> Js.Promise.resolve (W.Map []))
    | _ -> worker.invoke_fn name args)};
  Editor_keys.apply_input "b2" (EI.Key (EM.key_ev "Tab",false));
  let* () = settle h 40 in
  Editor_keys.apply_input "b2" (EI.Insert "abc");
  let* () = Ops.flush_pending_save () in
  let* () = settle h 40 in
  check "Indent and subsequent typing record separate before/after cursor pairs"
    (List.length !history=2
     && List.for_all (fun (opts,_) ->
       match W.get opts "undo-redo/editor-info" with
       | Some cursor -> W.get cursor "caret"=Some (W.Int 0)
           && W.get cursor "block-uuid"=Some (W.Uuid "b2")
       | None -> false) !history);
  let rec undo_twice n =
    if n=0 then Js.Promise.resolve () else begin
      A.undo ();
      let* () = h.wait_ms 25 in
      let* () = settle h 40 in
      check "Indent/type undo restores the recorded zero caret rather than the end of the block"
        (S.editing_uuid ()=Some "b2" && (editing_now ()).model.EM.caret=0
         && (editing_now ()).buffer="Level two");
      undo_twice (n-1)
    end in
  let* () = undo_twice 2 in
  check "The double-undo workflow consumes both recorded mutations" (!undos=2 && !history=[]);
  Runtime.worker := Some worker;
  reset_editor ();
  (* G2 undo-typing: master restore-cursor! prefers start-pos on undo. *)
  stage_page h [Test_check.block "b1" "abc"];
  set_editing ~uuid:"b1" ~buffer:"abc" ~caret:3 ~base:"abc";
  S.clear_editor_start_pos ();
  check "A new transaction after autosave starts at the live caret"
    (match S.history_editing (editing_now ()) with
     | W.Map kvs ->
         W.get (W.Map kvs) "start-pos" = Some (W.Int 3)
         && W.get (W.Map kvs) "end-pos" = Some (W.Int 3)
         && W.get (W.Map kvs) "caret" = Some (W.Int 3)
     | _ -> false);
  let cursor =
    W.Map
      [ W.Keyword "block-uuid", W.Uuid "b1"
      ; W.Keyword "scope", W.String "main"
      ; W.Keyword "start-pos", W.Int 0
      ; W.Keyword "end-pos", W.Int 3
      ; W.Keyword "caret", W.Int 3
      ; W.Keyword "anchor", W.Int 1 ]
  in
  set_editing ~uuid:"b1" ~buffer:"abc" ~caret:3 ~base:"abc";
  let* () = A.restore_history
      (W.Map [ W.Keyword "undo?", W.Bool true;
               W.Keyword "editor-cursors", W.List [cursor] ]) in
  check "Undo restores start-pos rather than the live end caret"
    (S.editing_uuid () = Some "b1" && (editing_now ()).model.EM.caret = 0);
  reset_editor ();
  stage_page h [Test_check.block "b1" "abc"];
  set_editing ~uuid:"b1" ~buffer:"abc" ~caret:0 ~base:"abc";
  let* () = A.restore_history
      (W.Map [ W.Keyword "undo?", W.Bool false;
               W.Keyword "editor-cursors", W.List [cursor] ]) in
  check "Redo restores a collapsed caret at end-pos"
    (S.editing_uuid () = Some "b1" && (editing_now ()).model.EM.caret = 3
     && not (EM.has_selection (editing_now ()).model));
  let restore_one undo key =
    let cursor = W.Map [W.Keyword "block-uuid", W.Uuid "b1";
                        W.Keyword "scope", W.String "main"; W.Keyword key, W.Int 2] in
    A.restore_history (W.Map [W.Keyword "undo?", W.Bool undo;
      W.Keyword "editor-cursors", W.List [cursor]]) in
  let* () = restore_one true "end-pos" in
  check "Undo uses end-pos when start-pos is absent" ((editing_now ()).model.EM.caret = 2);
  set_editing ~uuid:"b1" ~buffer:"abc" ~caret:0 ~base:"abc";
  let* () = restore_one false "start-pos" in
  check "Redo uses start-pos when end-pos is absent" ((editing_now ()).model.EM.caret = 2);
  reset_editor ();
  Js.Promise.resolve ()

let test_indent_undo_restores_start_pos (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h
    [ Test_check.block "b1" "alpha"
    ; Test_check.block "b2" "beta"
        ~children:[ Test_check.block "b2a" "beta-1"; Test_check.block "b2b" "beta-2" ]
    ; Test_check.block "b3" "gamma"
    ];
  set_editing ~uuid:"b3" ~buffer:"gamma" ~caret:0 ~base:"gamma";
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let committed = ref !Runtime.current_page
  and history = ref []
  and redo_stack = ref [] in
  Runtime.worker := Some {worker with Worker_client.invoke_fn=(fun name args ->
    match name,args with
    | "thread-api/apply-outliner-ops",[_;_;opts] ->
        let before = !committed in
        let* result = worker.invoke_fn name args in
        if before <> !Runtime.current_page then begin
          history := (opts,before,!Runtime.current_page) :: !history;
          redo_stack := [];
          committed := !Runtime.current_page
        end;
        Js.Promise.resolve result
    | "thread-api/undo-redo-undo",_ ->
        (match !history with
         | (opts,before,after) :: rest ->
             history := rest;
             redo_stack := (opts,before,after) :: !redo_stack;
             committed := before;
             Runtime.current_page := before; h.sync_page ();
             let cursors = List.filter_map (W.get opts)
               ["undo-redo/editor-info";"undo-redo/editor-info-after"] in
             Js.Promise.resolve (W.Map [W.kw "undo?",W.Bool true;
               W.kw "editor-cursors",W.List cursors])
         | [] -> Js.Promise.resolve (W.Map []))
    | "thread-api/undo-redo-redo",_ ->
        (match !redo_stack with
         | (opts,before,after) :: rest ->
             redo_stack := rest;
             history := (opts,before,after) :: !history;
             committed := after;
             Runtime.current_page := after; h.sync_page ();
             let cursors = List.filter_map (W.get opts)
               ["undo-redo/editor-info";"undo-redo/editor-info-after"] in
             Js.Promise.resolve (W.Map [W.kw "undo?",W.Bool false;
               W.kw "editor-cursors",W.List cursors])
         | [] -> Js.Promise.resolve (W.Map []))
    | _ -> worker.invoke_fn name args)};
  (* End moves caret from 0 -> 5 while recording start-pos = 0 like master *)
  Editor_keys.apply_input "b3" (EI.Key (EM.key_ev "End",false));
  check "End moves caret to end of gamma" ((editing_now ()).model.EM.caret = 5);
  Editor_keys.apply_input "b3" (EI.Key (EM.key_ev "Tab",false));
  let* () = settle h 40 in
  A.undo ();
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "Indent undo after End restores start-pos 0 on gamma"
    (S.editing_uuid () = Some "b3" && (editing_now ()).model.EM.caret = 0
     && (editing_now ()).buffer = "gamma");
  A.redo ();
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "Indent redo restores end-pos 5 on gamma"
    (S.editing_uuid () = Some "b3" && (editing_now ()).model.EM.caret = 5);
  (* Undo again, then plain ArrowRight x2 + Tab should keep caret at 2 on undo *)
  A.undo ();
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  Editor_keys.apply_input "b3" (EI.Key (EM.key_ev "ArrowRight",false));
  Editor_keys.apply_input "b3" (EI.Key (EM.key_ev "ArrowRight",false));
  Editor_keys.apply_input "b3" (EI.Key (EM.key_ev "Tab",false));
  let* () = settle h 40 in
  A.undo ();
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "Plain Arrow motion before indent keeps current caret on undo"
    (S.editing_uuid () = Some "b3" && (editing_now ()).model.EM.caret = 2);
  (* After autosave clears start-pos, End from a nonzero caret must
     capture that caret — not default 0 — as indent undo start-pos. *)
  S.clear_editor_start_pos ();
  S.history_input_before := None;
  set_editing ~uuid:"b3" ~buffer:"gamma" ~caret:2 ~base:"gamma";
  Editor_keys.apply_input "b3" (EI.Key (EM.key_ev "End",false));
  check "End from mid-block after autosave moves caret to end"
    ((editing_now ()).model.EM.caret = 5);
  Editor_keys.apply_input "b3" (EI.Key (EM.key_ev "Tab",false));
  let* () = settle h 40 in
  A.undo ();
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "Indent undo after End from mid-block restores pre-End caret 2"
    (S.editing_uuid () = Some "b3" && (editing_now ()).model.EM.caret = 2
     && (editing_now ()).buffer = "gamma");
  Runtime.worker := Some worker;
  reset_editor ();
  Js.Promise.resolve ()

(* ---------- run ---------- *)

let test_exit_waits_for_save (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "old" ];
  set_editing ~uuid:"b1" ~buffer:"saved before exit" ~caret:17 ~base:"old";
  let complete = ref (fun () -> ()) in
  Runtime.worker := Some
    { Worker_client.invoke_fn = (fun name args ->
        if name = "thread-api/apply-outliner-ops" then
          Js.Promise.make (fun ~resolve ~reject:_ ->
              complete := (fun () ->
                  (match args with
                   | [ _; W.Array os; _ ] -> apply_ops h os
                   | _ -> ());
                  resolve (W.Map [ W.Keyword "result", W.Nil ]) [@u]))
        else Js.Promise.resolve (worker_handler h name args))
    ; on_message = (fun _ _ -> ())
    ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  A.exit_edit ~select:true;
  let* () = h.wait_ms 25 in
  check "editing remains mounted until the save succeeds" (S.editing_uuid () = Some "b1");
  !complete ();
  let* () = settle h 40 in
  check "successful save exits editing" (S.editing () = None);
  check "successful escape selects the exited block"
    (S.String_set.equal (S.selected ()) (S.String_set.singleton "b1")
     && S.anchor () = Some "b1" && not (S.value ()).S.action_bar);
  check "saved text survives exit" (current_titles () = [ "saved before exit" ]);
  S.set (fun st ->
      { st with
        S.selected = S.String_set.empty
      ; anchor = None
      ; action_bar = false
      });
  reset_editor ();
  Js.Promise.resolve ()

(* frontend.handler.exit-editing-race-test: a click that opens another
   editor while the exit save is in flight must survive the save's late
   completion. *)
let delay_exit_save (h : host) ~fail exit =
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let release = ref None in
  Runtime.worker := Some
    { worker with
      Worker_client.invoke_fn = (fun name args ->
        match name, args with
        | "thread-api/apply-outliner-ops", [ _; W.Array operations; _ ]
          when List.exists (fun op -> op_name op = "save-block") operations ->
            Js.Promise.make (fun ~resolve ~reject ->
                release := Some (fun () ->
                    if fail then reject (Failure "Invalid title") [@u]
                    else ignore
                      (let* result = worker.Worker_client.invoke_fn name args in
                       resolve result [@u];
                       Js.Promise.resolve ())))
        | _ -> worker.Worker_client.invoke_fn name args)
    };
  exit ();
  let rec wait_for_save remaining =
    if Option.is_some !release || remaining = 0 then Js.Promise.resolve ()
    else
      let* () = h.wait_ms 10 in
      wait_for_save (remaining - 1)
  in
  let* () = wait_for_save 40 in
  Runtime.worker := Some worker;
  Js.Promise.resolve !release

let run_exit_race_click (h : host) ~label ~exit =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "old"; Test_check.block "b2" "second" ];
  S.set (fun st ->
      { st with
        S.selected = S.String_set.empty
      ; anchor = None
      ; action_bar = false
      });
  set_editing ~uuid:"b1" ~buffer:"dirty before exit" ~caret:16 ~base:"old";
  let* release = delay_exit_save h ~fail:false exit in
  check (label ^ ": exit save reached the worker") (Option.is_some release);
  set_editing ~uuid:"b2" ~buffer:"second editor" ~caret:13 ~base:"second";
  Option.iter (fun finish -> finish ()) release;
  let* () = settle h 40 in
  check (label ^ ": late exit save leaves the clicked editor open")
    (S.editing_uuid () = Some "b2");
  check (label ^ ": late exit save does not select the old block")
    (not (S.String_set.mem "b1" (S.selected ())));
  reset_editor ();
  Js.Promise.resolve ()

let test_exit_race_preserves_clicked_editor (h : host) =
  let* () =
    run_exit_race_click h ~label:"escape" ~exit:(fun () -> A.exit_edit ~select:true)
  in
  run_exit_race_click h ~label:"shift selection" ~exit:(fun () -> A.shift_arrow_select true)


(* Shift+Up/Down at a boundary takes the same save-before-exit path; when
   no newer editor appears, completion still selects the exited block. *)
let test_shift_exit_without_click_selects (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "old" ];
  S.set (fun st ->
      { st with
        S.selected = S.String_set.empty
      ; anchor = None
      ; action_bar = false
      });
  set_editing ~uuid:"b1" ~buffer:"dirty shift exit" ~caret:15 ~base:"old";
  let* release = delay_exit_save h ~fail:false (fun () -> A.shift_arrow_select true) in
  check "shift exit save reached the worker" (Option.is_some release);
  check "shift exit waits for the save" (S.editing_uuid () = Some "b1");
  Option.iter (fun finish -> finish ()) release;
  let* () = settle h 40 in
  check "shift exit without a click exits editing" (S.editing () = None);
  check "shift exit without a click selects the exited block"
    (S.String_set.equal (S.selected ()) (S.String_set.singleton "b1")
     && S.anchor () = Some "b1" && not (S.value ()).S.action_bar);
  S.set (fun st ->
      { st with
        S.selected = S.String_set.empty
      ; anchor = None
      ; action_bar = false
      });
  reset_editor ();
  Js.Promise.resolve ()

(* A rejected exit save must not resurrect the older editing session over
   the editor a click opened while the write was in flight. *)
let test_rejected_exit_save_preserves_clicked_editor (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "old"; Test_check.block "b2" "second" ];
  S.set (fun st ->
      { st with
        S.selected = S.String_set.empty
      ; anchor = None
      ; action_bar = false
      });
  set_editing ~uuid:"b1" ~buffer:"rejected before exit" ~caret:19 ~base:"old";
  let* release = delay_exit_save h ~fail:true (fun () -> A.exit_edit ~select:true) in
  check "rejected exit save reached the worker" (Option.is_some release);
  set_editing ~uuid:"b2" ~buffer:"second editor" ~caret:13 ~base:"second";
  Option.iter (fun fail -> fail ()) release;
  let* () = settle h 40 in
  (* Expected failures while rejected-save recovery restores the older
     session unconditionally instead of detecting the replacement editor. *)
  check "rejected exit save leaves the clicked editor open"
    (S.editing_uuid () = Some "b2");
  check "rejected exit save keeps the clicked editor input"
    ((editing_now ()).S.buffer = "second editor");
  reset_editor ();
  Js.Promise.resolve ()

let test_modifier_select_preserves_sidebar_scope (h : host) =
  let module E = Editor_state in
  let prev_last = !A.last_edit_uuid in
  let scope = "sidebar-scope" in
  let unregister =
    E.register_block_source ~scope ~kind:E.Outliner (fun () ->
        [ block "side-only" "side" ])
  in
  let pointer_ev =
    { Ui_services.x = 0.
    ; y = 0.
    ; shift = false
    ; meta = false
    ; ctrl = true
    ; alt = false
    ; composing = false
    ; key = None
    ; key_char = None
    ; buttons = 1
    ; button = 0
    ; repeat = false
    ; movement_x = 0.
    ; movement_y = 0.
    ; default_prevented = false
    ; target = None
    ; touches = []
    ; detail = (fun _ -> None)
    ; detail_json = (fun _ -> None)
    ; clipboard_get = (fun _ -> "")
    ; clipboard_snapshot = (fun () -> Ui_services.empty_clipboard_snapshot)
    ; clipboard_set = (fun _ _ -> ())
    ; data_transfer_get = (fun _ -> "")
    ; files = []
    ; has_files = false
    ; prevent_default = (fun () -> ())
    ; stop_propagation = (fun () -> ())
    ; stop_immediate = (fun () -> ())
    }
  in
  let run ~dirty label =
    let* () = settle h 40 in
    reset_editor ();
    stage_page h [ block "main-a" "main"; block "main-b" "b" ];
    install_worker ~repo:h.repo h;
    set_editing ~uuid:"main-a" ~buffer:(if dirty then "main dirty" else "main")
      ~caret:0 ~base:"main";
    E.set (fun st ->
        { st with
          E.selection_scope = scope
        ; selected = E.String_set.empty
        ; anchor = None
        ; action_bar = false
        });
    A.last_edit_uuid := None;
    check (label ^ " is a modifier gesture")
      (Block_selection.modifier_select pointer_ev "side-only");
    check (label ^ " routes exit_edit")
      (!A.last_edit_uuid = Some "main-a");
    if dirty then
      check (label ^ " keeps sidebar scope and selected UUID while save pending")
        (E.selection_scope () = scope
         && E.String_set.equal (E.selected ())
              (E.String_set.singleton "side-only")
         && E.editing_uuid () = Some "main-a");
    let* () = settle h 40 in
    if dirty then
      check (label ^ " saves the dirty block through the worker")
        (List.exists (wire_has "main dirty") (save_ops ()));
    check (label ^ " keeps sidebar scope and selected UUID")
      (E.selection_scope () = scope
       && E.String_set.equal (E.selected ())
            (E.String_set.singleton "side-only")
       && E.editing () = None);
    check (label ^ " resolves selected UUID in the preserved scope")
      (List.exists
         (fun b -> b.Model.block_uuid = Some "side-only")
         (A.selection_forest ()));
    reset_editor ();
    Js.Promise.resolve ()
  in
  let* () = run ~dirty:false "clean exit" in
  let* () = run ~dirty:true "save exit" in
  unregister ();
  A.last_edit_uuid := prev_last;
  Js.Promise.resolve ()

let test_sidebar_escape_selection (h : host) =
  let scope = "escape-sidebar" in
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | dirty :: rest ->
        let* () = settle h 40 in
        stage_page h [ block "b1" "side" ];
        install_worker ~repo:h.repo h;
        let unregister =
          S.register_block_source ~scope ~kind:S.Outliner (fun () ->
              (Option.get !Runtime.current_page).Model.page_blocks)
        in
        set_editing ~uuid:"b1" ~buffer:(if dirty then "side dirty" else "side")
          ~caret:0 ~base:"side";
        S.set (fun st ->
            { st with
              S.editing = Some { (editing_now ()) with S.scope }
            ; selection_scope = scope
            ; selected = S.String_set.empty
            });
        A.exit_edit ~select:true;
        let* () = settle h 40 in
        check "Escape selects the edited sidebar block in its own scope"
          (S.editing () = None && S.selection_scope () = scope
           && S.String_set.equal (S.selected ()) (S.String_set.singleton "b1"));
        check "Escape retains the sidebar block source"
          (List.exists (fun b -> b.Model.block_uuid = Some "b1")
             (A.selection_forest ()));
        unregister ();
        reset_editor ();
        run rest
  in
  run [ false; true ]

let test_select_all_exit (h : host) =
  let* () = settle h 40 in
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | rejected :: rest ->
        reset_editor ();
        stage_page h [ Test_check.block "b1" "old"; Test_check.block "b2" "second" ];
        A.clear_selection ();
        set_editing ~uuid:"b1" ~buffer:"saved before selection" ~caret:22 ~base:"old";
        install_worker ~repo:h.repo h;
        let worker = Option.get !Runtime.worker in
        let attempted = ref false in
        Runtime.worker := Some { worker with Worker_client.invoke_fn =
          (fun name args ->
            if name = "thread-api/apply-outliner-ops" then begin
              attempted := true;
              if rejected then h.reject_promise "select-all save rejected"
              else worker.Worker_client.invoke_fn name args
            end else worker.Worker_client.invoke_fn name args) };
        Editor_keys.apply_input "b1"
          (EI.Key (EM.key_ev ~meta:true ~shift:true "A", false));
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check "Select-all commits its edited block before retiring the input" !attempted;
        if rejected then
          check "A rejected select-all save retains the dirty editor"
            (S.editing_uuid () = Some "b1"
             && A.live_buffer "b1" = "saved before selection")
        else begin
          check "Select-all exits editing and preserves the outline selection"
            (S.editing () = None
             && S.String_set.equal (S.selected ()) (S.String_set.of_list ["b1"; "b2"])
             && S.selection_scope () = "main" && S.anchor () = Some "b1");
          check "Select-all saves the complete buffer"
            (current_titles () = ["saved before selection"; "second"])
        end;
        Runtime.worker := Some worker;
        run rest
  in
  let* () = run [false; true] in
  reset_editor ();
  stage_page h [];
  A.clear_selection ();
  A.select_all ();
  check "Select-all on an empty outline leaves no editor or selection"
    (S.editing () = None && S.String_set.is_empty (S.selected ()));
  Js.Promise.resolve ()

let test_enter_edit_origin (h : host) =
  let saved = h.snapshot () in
  let generation = !Runtime.load_gen in
  let rec run index = function
    | [] -> Js.Promise.resolve ()
    | (name, change_origin, accept) :: rest ->
        reset_editor ();
        install_worker ~repo:h.repo h;
        let ref_uuid = Printf.sprintf "cf8930ea-8c00-40d0-a000-%012d" index in
        let requested = ref false in
        let release = ref (fun () -> ()) in
        let metadata = Js.Promise.make (fun ~resolve ~reject:_ ->
            release := (fun () -> resolve (W.Map
                [ W.Keyword "block/title", W.String "Converted Target"
                ; W.Keyword "block/name", W.String "converted-target" ]) [@u])) in
        let worker = Option.get !Runtime.worker in
        Runtime.worker := Some { worker with Worker_client.invoke_fn =
          (fun method_name args ->
            match method_name, args with
            | "thread-api/pull",
              [ _; _; W.Array [ W.Keyword "block/uuid"; W.Uuid uuid ] ]
              when uuid = ref_uuid -> requested := true; metadata
            | _ -> worker.Worker_client.invoke_fn method_name args) };
        stage_page h [ Test_check.block "entry-block" ("[[" ^ ref_uuid ^ "]]") ];
        A.enter_edit ~scope:"main" "entry-block" (-1);
        let* () = h.wait_ms 25 in
        check ("edit entry awaits title conversion: " ^ name)
          (!requested && S.editing () = None);
        change_origin ();
        !release ();
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check ("edit entry publishes only to its originating load: " ^ name)
          (if accept then match S.editing () with
            | Some e -> e.S.uuid = "entry-block" && e.S.scope = "main"
                && e.S.model.EM.source = "[[Converted Target]]"
                && e.S.model.EM.caret = String.length "[[Converted Target]]"
            | None -> false
           else S.editing () = None && !S.pending_focus = None);
        reset_editor ();
        Runtime.load_gen := generation;
        h.restore saved;
        run (index + 1) rest
  in
  run 0
    [ "current", (fun () -> ()), true
    ; "route round trip", (fun () ->
          let current = h.snapshot () in
          h.restore { current with Model.route = Model.Page "other-entry-page" };
          h.restore current), false
    ; "same-route reload", (fun () -> incr Runtime.load_gen), false ]

let test_exit_after_navigation (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "saved" ];
  set_editing ~uuid:"b1" ~buffer:"saved" ~caret:5 ~base:"saved";
  install_worker ~repo:h.repo h;
  A.exit_edit ~select:false;
  h.restore { (h.snapshot ()) with Model.route = Model.Page "other-page" };
  let* () = settle h 40 in
  check "navigation does not skip completed edit exit" (S.editing () = None);
  reset_editor ();
  Js.Promise.resolve ()

let test_navigation_retires_dirty_editor (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "old" ];
  set_editing ~uuid:"b1" ~buffer:"saved on navigation" ~caret:19 ~base:"old";
  let hash = Ui_services.nav_hash () in
  let complete = ref (fun () -> ()) in
  let saved = ref W.Nil in
  Runtime.worker := Some
    { Worker_client.invoke_fn = (fun name args ->
        if name = "thread-api/apply-outliner-ops" then
          Js.Promise.make (fun ~resolve ~reject:_ ->
              complete := (fun () ->
                  saved := W.Array args;
                  resolve (W.Map [ W.Keyword "result", W.Nil ]) [@u]))
        else if name = "thread-api/get-latest-journals" then Js.Promise.resolve (W.List [])
        else Js.Promise.resolve
          (if owned_call name then worker_handler h name args else h.base_handler name args))
    ; on_message = (fun _ _ -> ())
    ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  Ui_services.nav_set_hash "#/page/navigation-target";
  Router.resolve ();
  check "navigation retains the source page while destination data is pending"
    ((Runtime.model ()).Model.route <> Model.Page "navigation-target"
     && Option.exists (fun page -> List.exists
          (fun block -> block.Model.block_uuid = Some "b1") page.Model.page_blocks)
          (Runtime.model ()).Model.route_page);
  check "navigation retires the source editor before its save resolves"
    (S.editing () = None);
  h.restore { (h.snapshot ()) with Model.repo = Some "navigation-other-graph";
    route = Model.Page "other-page"; route_page = None };
  let* () = h.wait_ms 25 in
  !complete ();
  let* () = settle h 40 in
  check "navigation persists the captured source buffer in its original graph"
    (match !saved with
     | W.Array [ W.String repo; W.Array [ W.Array [ W.Keyword "save-block"; W.Array (bm :: _) ] ]; _ ] ->
         repo = h.repo && W.get bm "block/title" = Some (W.String "saved on navigation")
     | _ -> false);
  Ui_services.nav_set_hash hash;
  reset_editor ();
  let rec switch = function
    | [] -> Js.Promise.resolve ()
    | reject_save :: rest ->
        stage_page h [ Test_check.block "b1" "hello" ];
        set_editing ~uuid:"b1" ~buffer:"hello" ~caret:5 ~base:"hello";
        let release = ref (fun () -> ()) in
        let structure = Js.Promise.make (fun ~resolve ~reject:_ ->
            release := (fun () -> resolve W.Nil [@u]))
          |> Js.Promise.then_ (fun _ -> Js.Promise.resolve ()) in
        A.run_structure ~restore:(S.editing ()) structure (fun () -> ());
        Editor_keys.apply_input "b1" (EI.Delete EI.Del_backward);
        Editor_keys.apply_input "b1" (EI.Insert "q");
        S.pending_focus_actions := [ S.make_focus_action S.Focus_action_input (fun () -> Editor_keys.apply_input "b1" (EI.Insert "x"); S.Focus_replay_consumed) ];
        let saved = ref W.Nil and complete = ref (fun () -> ()) in
        Runtime.worker := Some
          { Worker_client.invoke_fn = (fun name args ->
              if name = "thread-api/apply-outliner-ops" then begin
                saved := W.Array args;
                Js.Promise.make (fun ~resolve ~reject:_ ->
                    complete := (fun () -> resolve W.Nil [@u]))
                |> Js.Promise.then_ (fun _ ->
                    if reject_save then h.reject_promise "navigation save rejected"
                    else Js.Promise.resolve (W.Map [ W.Keyword "result", W.Nil ]))
              end else if name = "thread-api/get-journal-page-by-day" then
                Js.Promise.resolve (W.Map [])
              else if name = "thread-api/get-latest-journals" then
                Js.Promise.resolve (W.List [])
              else Js.Promise.resolve
                (if owned_call name then worker_handler h name args else h.base_handler name args))
          ; on_message = (fun _ _ -> ())
          ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
        let failed = ref false in
        let navigation = Graphs_ops.navigate_journal "navigation-other-graph"
          |> Js.Promise.catch (fun _ -> failed := true; Js.Promise.resolve ()) in
        let* () = h.wait_ms 25 in
        check "graph switch keeps A while accepted input is queued"
          (Runtime.repo () = h.repo && (editing_now ()).S.buffer = "hello");
        !release ();
        let* () = h.wait_ms 25 in
        check "graph switch saves queued structural then text input in A"
          (match !saved with
           | W.Array [ W.String repo; W.Array [ W.Array [ W.Keyword "save-block"; W.Array (bm :: _) ] ]; _ ] ->
               repo = h.repo && W.get bm "block/title" = Some (W.String "hellqx")
           | _ -> false);
        check "graph switch waits for the accepted text save"
          (Runtime.repo () = h.repo && (editing_now ()).S.buffer = "hellqx");
        !complete ();
        let* () = navigation in
        check "only a successful save permits leaving A"
          (if reject_save then
             !failed && Runtime.repo () = h.repo
             && (editing_now ()).S.buffer = "hellqx" && (editing_now ()).S.base = "hello"
           else not !failed && Runtime.repo () = "navigation-other-graph" && S.editing () = None);
        reset_editor ();
        switch rest
  in
  switch [ false; true ]

let test_property_history (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  let saved = h.snapshot () and worker = !Runtime.worker in
  stage_page h [Test_check.block "b1" "first"; Test_check.block "b2" "second"];
  let writes = ref [] in
  Runtime.worker := Some {(Option.get worker) with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/apply-outliner-ops", [_; W.Array [op]; opts] ->
        writes := (op_name op, W.get opts "gen-undo-ops?") :: !writes;
        Js.Promise.resolve (W.Map [W.kw "result", W.Bool true])
    | _ -> Js.Promise.resolve (worker_handler h name args))};
  let ident = "user.property/status" and value = W.String "ready" in
  let* _ = Properties_data.set_block_property ~block_uuid:"b1" ~ident ~value in
  let* _ = Properties_data.batch_set_property ~block_uuids:["b1";"b2"] ~ident ~value in
  let* () = Ops.apply_maintenance [Ops.set_block_property "b1" ident value] in
  let* _ = Sdk_write.apply_op "set-block-property" [W.Uuid "b1"; W.kw ident; value] in
  check "Only interactive property writes record history, with one entry for a batch"
    (List.rev !writes =
      ["set-block-property", Some (W.Bool true); "batch-set-property", Some (W.Bool true);
       "set-block-property", None; "set-block-property", None]);
  Runtime.worker := worker;
  h.restore saved;
  Js.Promise.resolve ()

let test_page_ref_races (h : host) =
  let worker = Option.get !Runtime.worker in
  let first = "00000000-0000-4000-8000-000000000101"
  and second = "00000000-0000-4000-8000-000000000102" in
  let requests = ref [] and opened = ref [] in
  let open_known uuid info = opened := (uuid, info) :: !opened in
  Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/get-page-route-info", [_; W.Uuid uuid] ->
        Js.Promise.make (fun ~resolve ~reject:_ ->
          requests := (uuid, (fun info -> resolve info [@u])) :: !requests)
    | _ -> worker.invoke_fn name args)};
  let click = Page_navigation.navigate_to_page ~open_known in
  click first;
  click first;
  click second;
  check "Double clicking an unresolved reference sends a single lookup"
    (List.map fst !requests = [second; first]);
  let info = W.Map [W.kw "page-uuid", W.Uuid second; W.kw "page-title", W.String "Second"] in
  List.assoc second !requests info;
  let* () = h.wait_ms 0 in
  List.assoc first !requests (W.Map [W.kw "page-uuid", W.Uuid first]);
  let* () = h.wait_ms 0 in
  check "A stale lookup cannot replace the newer destination or its route info"
    (!opened = [second, Some info]);
  let hash = Ui_services.nav_hash () in
  let pulls = ref 0 and fail_route = ref false in
  let annotation = Edn.parse
    {|{:logseq.property/ls-type :annotation :logseq.property/asset {:db/id 42}
       :logseq.property.pdf/hl-value {:page 7 :position
         {:bounding {:x1 1 :y1 2 :x2 3 :y2 4 :width 100 :height 200}}}}|} in
  let asset = "00000000-0000-4000-8000-000000000103" in
  let url = "https://example.com/" ^ asset ^ ".pdf" in
  let previous = !Pdf_state.current and highlight = !Pdf_state.ref_hl
  and notify = !Pdf_state.open_request in
  Pdf_state.open_request := ignore;
  Pdf_state.set_current None;
  let opened_highlight () =
    Option.bind !Pdf_state.current (fun pdf -> pdf.Model.pdf_block_uuid) = Some asset
    && Option.map (fun hl -> hl.Model.hl_page) !Pdf_state.ref_hl = Some 7
    && Ui_services.nav_hash () = hash in
  Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/get-page-route-info", _ ->
        if !fail_route then h.reject_promise "route unavailable"
        else Js.Promise.resolve (W.Map [W.kw "route/pdf-annotation", annotation])
    | "thread-api/pull", _ -> incr pulls; Js.Promise.resolve annotation
    | "thread-api/entity", [_; W.Int 42] ->
        Js.Promise.resolve (W.Map [W.kw "block/uuid", W.Uuid asset;
                                   W.kw "logseq.property.asset/external-url", W.String url])
    | _ -> worker.invoke_fn name args)};
  Page_navigation.navigate_to_page first;
  let* () = h.wait_ms 10 in
  check "A PDF reference opens its highlight without another block lookup"
    (!pulls = 0 && opened_highlight ());
  Pdf_state.set_current None;
  fail_route := true;
  Page_navigation.navigate_to_page first;
  let* () = h.wait_ms 10 in
  check "A failed route lookup still opens a PDF annotation"
    (!pulls = 1 && opened_highlight ());
  Pdf_state.current := previous;
  Pdf_state.ref_hl := highlight;
  Pdf_state.open_request := notify;
  Runtime.worker := Some worker;
  Js.Promise.resolve ()

let test_alias_tab (h : host) =
  let module L = Layout_model in
  let st = Layout_state.get () in
  let layout = Runtime.signal_get st.layout and hash = Ui_services.nav_hash () in
  let saved = h.snapshot () in
  let uuid = "00000002-1282-1814-5700-000000000000" in
  let alias = W.Map [W.kw "alias-source-uuid", W.Uuid uuid] in
  Runtime.signal_set st.layout (L.open_workspace layout (L.Page "Roadmap"));
  Ui_services.nav_replace_hash (Runtime.nav_hash "#/page/Roadmap");
  let* () = Router.navigate ~route_info:alias (Model.Page "Roadmap") in
  check "Opening an alias redirects to its original page"
    (Router.parse_hash () = Model.Page uuid);
  Runtime.send (Action.Navigate_to (Model.Page uuid));
  let tab = Runtime.signal_get st.layout in
  check "The original page replaces the alias without a phantom Back entry"
    (match L.all_leaves tab with
     | [{ payload = Page page; back = []; fwd = []; _ }] -> page = uuid
     | _ -> false);
  Ui_services.nav_replace_hash hash;
  h.restore saved;
  Runtime.signal_set st.layout layout;
  Js.Promise.resolve ()

let test_page_delete_history (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  let saved = h.snapshot () and hash = Ui_services.nav_hash () and worker = !Runtime.worker in
  (* Stage the same visits in the visible tab as in the hash service.
     The last window-wide visit belongs to a different tab. *)
  Ui_services.nav_replace_hash "#/page/other-tab";
  Ui_services.nav_set_hash "#/page/p";
  Runtime.send (Action.Navigate_to (Model.Page "previous"));
  Runtime.send (Action.Navigate_to (Model.Page "p"));
  let deleted = ref [] and navigations = ref 0 in
  let result = ref (W.Map [W.kw "truncated?", W.Bool true]) in
  Runtime.worker := Some {(Option.get worker) with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/apply-outliner-ops", [_; W.Array [op]; opts] when op_name op = "delete-page" ->
        deleted := W.get opts "gen-undo-ops?" :: !deleted;
        Js.Promise.resolve (W.Map [W.kw "result", !result])
    | "thread-api/undo-redo-record-ui-state", _ ->
        incr navigations; Js.Promise.resolve W.Nil
    | _ -> Js.Promise.resolve (worker_handler h name args))};
  stage_page h [Test_check.block "b1" "journal entry"];
  let* () = Page_ops.delete "p" in
  check "Truncating today's journal preserves its route" (Ui_services.nav_hash () = "#/page/p");
  result := W.Bool true;
  stage_page h [Test_check.block "b2" "page content"];
  let* () = Page_ops.delete "p" in
  let* () = h.wait_ms 25 in
  check "Both kinds of page deletion participate in undo and redo"
    (!deleted = [Some (W.Bool true); Some (W.Bool true)]);
  check "Recycling a page returns to the previous location without another undo step"
    (Ui_services.nav_hash () = "#/page/previous" && !navigations = 0);
  Ui_services.nav_replace_hash hash;
  Runtime.worker := worker;
  h.restore saved;
  Js.Promise.resolve ()

let test_navigation_history (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [Test_check.block "b1" "history source"];
  let source = h.snapshot () in
  let original_hash = Ui_services.nav_hash () in
  let target = Model.Page "History Target" in
  set_editing ~uuid:"b1" ~buffer:"history saved" ~caret:13 ~base:"history source";
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let events = ref [] and payloads = ref [] and fail_record = ref false in
  let release = ref (fun () -> ()) in
  Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
    if name = "thread-api/apply-outliner-ops" then begin
      events := !events @ ["save"];
      let* _ = Js.Promise.make (fun ~resolve ~reject:_ ->
        release := (fun () -> resolve W.Nil [@u])) in
      worker.Worker_client.invoke_fn name args
    end else if name = "thread-api/undo-redo-record-ui-state" then begin
      events := !events @ ["record"];
      match args with
      | [W.String repo; W.String payload] ->
          check "Route history remains bound to its initiating graph" (repo = h.repo);
          if !fail_record then h.reject_promise "history record fixture rejected"
          else (payloads := !payloads @ [payload]; Js.Promise.resolve W.Nil)
      | _ -> invalid_arg "history record fixture protocol"
    end else if name = "thread-api/undo-redo-undo" then begin
      events := !events @ ["undo"];
      Js.Promise.resolve (W.Map [W.kw "undo?", W.Bool true;
        W.kw "ui-state-str", W.String (List.hd !payloads)])
    end else if name = "thread-api/get-page-route-info" then Js.Promise.resolve W.Nil
    else worker.Worker_client.invoke_fn name args) };
  Ui_services.nav_set_hash (Runtime.nav_hash "#/page/History%20Target");
  Router.resolve ();
  let* () = h.wait_ms 25 in
  check "Navigation cannot precede its accepted text save in undo history"
    (!events = ["save"] && !payloads = []);
  h.restore {source with Model.route = target; route_page = None};
  let history = Ops.undo () in
  let* () = h.wait_ms 25 in
  check "Undo waits for a save already detached by route navigation" (!events = ["save"]);
  !release ();
  let* () = history in
  check "Accepted text, navigation state and undo dispatch retain their order"
    (!events = ["save";"record";"undo"]);
  let payload = List.hd !payloads in
  let states = Transit.of_string payload in
  check "Undo of navigation restores its prior page hash"
    (Ui_services.nav_hash () = Runtime.nav_hash
       (Option.get (A.History_ui.href (Option.get (W.get states "old-state")))));
  Router.resolve ();
  h.restore source;
  let* () = h.wait_ms 25 in
  check "Restoring navigation does not create another undo entry" (List.length !payloads = 1);
  let* () = A.restore_history (W.Map [W.kw "undo?", W.Bool false;
    W.kw "ui-state-str", W.String payload]) in
  check "Redo restores the destination rather than the editing source page"
    (Ui_services.nav_hash () = Runtime.nav_hash "#/page/History%20Target");
  Router.resolve ();
  h.restore {source with Model.route = target; route_page = None};
  let* () = h.wait_ms 25 in
  check "Redo also suppresses recording its own navigation" (List.length !payloads = 1);
  A.History_ui.record_navigation ~before:target ~after:target;
  h.restore {source with Model.repo = None};
  A.History_ui.record_navigation ~before:source.Model.route ~after:target;
  check "Unchanged routes and sessions without a graph add no history" (List.length !payloads = 1);
  check "A result without UI history is left to editor-cursor restoration"
    (not (A.History_ui.restore W.Nil));
  check "Invalid internal UI history payloads are rejected"
    (try ignore (A.History_ui.restore (W.Map [W.kw "ui-state-str", W.Int 1])); false
     with Invalid_argument _ -> true);
  h.restore source;
  fail_record := true;
  A.History_ui.record_navigation ~before:source.Model.route ~after:target;
  let* () = h.wait_ms 25 in
  check "A failed history write neither invents an entry nor changes the active route"
    (List.length !payloads = 1 && Runtime.route () = source.Model.route);
  Runtime.worker := Some worker;
  A.History_ui.restoring := None;
  Ui_services.nav_replace_hash original_hash;
  reset_editor ();
  Js.Promise.resolve ()

let test_combined_navigation_data_history (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [ Test_check.block "b1" "moved block"; Test_check.block "b2" "second moved block" ];
  let saved = h.snapshot () in
  let original_hash = Ui_services.nav_hash () in
  let previous_worker = !Runtime.worker in
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  S.set (fun st ->
      { st with
        S.selected = S.String_set.of_list [ "b1"; "b2" ]
      ; anchor = Some "b1"
      ; selection_scope = "main" });
  let cursor = S.history_cursor ~scope:"main" () in
  S.set (fun st ->
      { st with S.selected = S.String_set.empty; anchor = None });
  let payload =
    Transit.to_string
      (A.History_ui.map
         [ "old-state", A.History_ui.snapshot Model.Home
         ; "new-state", A.History_ui.snapshot (Model.Page "MoveTarget") ])
  in
  let refreshes = ref 0 in
  Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/undo-redo-undo", _ ->
        Js.Promise.resolve
          (W.Map
             [ W.kw "undo?", W.Bool true
             ; W.kw "editor-cursors", W.List [ cursor ]
             ; W.kw "ui-state-str", W.String payload ])
    | "thread-api/get-page-blocks-tree", _ ->
        incr refreshes;
        Js.Promise.resolve (worker_handler h name args)
    | _ -> worker.Worker_client.invoke_fn name args)};
  Runtime.send (Action.Navigate_to (Model.Page "MoveTarget"));
  let history = Ops.undo () in
  let rec wait_route_restore remaining =
    if Ui_services.nav_hash () = Runtime.nav_hash "#/" || remaining = 0 then
      Js.Promise.resolve ()
    else
      let* () = h.wait_ms 10 in
      wait_route_restore (remaining - 1)
  in
  let* () = wait_route_restore 40 in
  check "A combined undo finishes navigation input before restoring selection"
    (S.String_set.is_empty (S.selected ()));
  Runtime.send (Action.Navigate_to Model.Home);
  Runtime.notify_nav_load_done ();
  let* () = h.wait_ms 10 in
  let* () = history in
  check "A combined undo refreshes data instead of only restoring the route" (!refreshes > 0);
  check "A combined undo still restores the source route"
    (Ui_services.nav_hash () = Runtime.nav_hash "#/");
  check "A combined undo restores the moved selection after navigation"
    (S.String_set.equal (S.selected ()) (S.String_set.of_list [ "b1"; "b2" ])
     && S.anchor () = Some "b1" && S.selection_scope () = "main");
  Runtime.worker := previous_worker;
  Ui_services.nav_replace_hash original_hash;
  h.restore saved;
  reset_editor ();
  Js.Promise.resolve ()

let test_grouped_redo_skips_unmounted_editor_cursor (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [ Test_check.block "b1" "inbox block" ];
  let saved = h.snapshot () in
  let original_hash = Ui_services.nav_hash () in
  set_editing ~uuid:"b1" ~buffer:"inbox block" ~caret:5 ~base:"inbox block";
  let cursor = S.history_cursor () in
  reset_editor ();
  let projects =
    { (Test_check.page [ Test_check.block "p1" "project block" ]) with
      Model.page_title = "Projects"; page_uuid = Some "projects" }
  in
  let fields =
    [ "old-state", A.History_ui.snapshot (Model.Page "p")
    ; "new-state", A.History_ui.snapshot (Model.Page "Projects") ]
  in
  let workspace =
    Option.map
      (fun (st : Layout_state.t) -> (Runtime.signal_get st.layout).Layout_model.active_ws)
      !Layout_state.st_ref
  in
  let fields =
    match workspace with
    | Some id -> ("workspace-id", W.Int id) :: fields
    | None -> fields
  in
  let payload = Transit.to_string (A.History_ui.map fields) in
  let result =
    W.Map
      [ W.kw "undo?", W.Bool false
      ; W.kw "editor-cursors", W.List [ cursor ]
      ; W.kw "block-content", W.String "inbox block"
      ; W.kw "ui-state-str", W.String payload ]
  in
  let restoration = A.restore_history result in
  check "grouped redo navigates to the target route"
    (Ui_services.nav_hash () = Runtime.nav_hash "#/page/Projects");
  h.restore { saved with Model.route = Model.Page "Projects"; route_page = Some projects };
  Runtime.notify_nav_load_done ();
  let* () = restoration in
  let* () = h.wait_ms 30 in
  check "grouped redo does not edit a block missing from the restored route"
    (S.editing () = None);
  Ui_services.nav_replace_hash original_hash;
  h.restore saved;
  reset_editor ();
  Js.Promise.resolve ()

let test_history_after_navigation (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "first"; Test_check.block "b2" "second" ];
  set_editing ~uuid:"b1" ~buffer:"first" ~caret:2 ~base:"first";
  let cursor = S.history_cursor () in
  let complete = ref (fun () -> ()) in
  Runtime.worker := Some
    { Worker_client.invoke_fn = (fun name args ->
        if name = "thread-api/undo-redo-undo" then
          Js.Promise.make (fun ~resolve ~reject:_ ->
            complete := (fun () -> resolve
              (W.Map [ W.Keyword "undo?", W.Bool true;
                       W.Keyword "editor-cursors", W.List [cursor] ]) [@u]))
        else Js.Promise.resolve (worker_handler h name args))
    ; on_message = (fun _ _ -> ())
    ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  A.undo ();
  let* () = h.wait_ms 25 in
  h.restore { (h.snapshot ()) with Model.route = Model.Page "other-page" };
  set_editing ~uuid:"b2" ~buffer:"second" ~caret:6 ~base:"second";
  !complete ();
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "delayed history leaves the destination editor intact" (S.editing_uuid () = Some "b2");
  reset_editor ();
  Js.Promise.resolve ()

let test_queued_history_origin (h : host) =
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | (label, operation, changed) :: rest ->
        let* () = settle h 40 in
        stage_page h [ Test_check.block "b1" "latest" ];
        set_editing ~uuid:"b1" ~buffer:"latest" ~caret:6 ~base:"latest";
        let page = Option.get !Runtime.current_page in
        let source = ref [ "previous"; "earlier" ] in
        let source_title = ref "latest" and destination_title = ref "destination" in
        let first = ref true and complete = ref (fun () -> ()) in
        let signal = ref (fun () -> ()) in
        let started = Js.Promise.make (fun ~resolve ~reject:_ ->
            signal := (fun () -> resolve true [@u])) in
        let page_for repo =
          { page with Model.page_blocks =
              [ Test_check.block "b1"
                  (if repo = h.repo then !source_title else !destination_title) ] }
        in
        Runtime.worker := Some
          { Worker_client.invoke_fn = (fun name args ->
              match name, args with
              | ("thread-api/undo-redo-undo" | "thread-api/undo-redo-redo"), W.String repo :: _ ->
                  if repo = h.repo then begin
                    match !source with
                    | title :: remaining -> source_title := title; source := remaining
                    | [] -> ()
                  end else destination_title := "destination history moved";
                  if !first then begin
                    first := false;
                    Js.Promise.make (fun ~resolve ~reject:_ ->
                        complete := (fun () -> resolve W.Nil [@u]);
                        !signal ())
                  end else Js.Promise.resolve W.Nil
              | "thread-api/get-page-blocks-tree", W.String repo :: _ ->
                  Js.Promise.resolve (page_w (page_for repo))
              | _ -> Js.Promise.resolve (worker_handler h name args))
          ; on_message = (fun _ _ -> ())
          ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
        operation ();
        let* _ = started in
        operation ();
        if changed then begin
          let destination = page_for "other-graph" in
          h.restore { (h.snapshot ()) with Model.repo = Some "other-graph";
            route = Model.Page "destination"; route_page = Some destination };
          set_editing ~uuid:"b1" ~buffer:"destination" ~caret:11 ~base:"destination"
        end;
        !complete ();
        let* () = settle h 40 in
        let expected = if changed then "destination" else "earlier" in
        check label
          (current_titles () = [ expected ]
           && (editing_now ()).S.buffer = expected
           && (editing_now ()).S.base = expected
           && !destination_title = "destination");
        reset_editor ();
        run rest
  in
  run [ "queued undo follows its own refresh", A.undo, false;
        "queued undo never acquires the destination graph", A.undo, true;
        "queued redo follows its own refresh", A.redo, false;
        "queued redo never acquires the destination graph", A.redo, true ]

let test_delete_selection_history (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b0" "previous";
                 Test_check.block "b1" "first"; Test_check.block "b2" "second" ];
  S.set (fun st -> { st with S.editing = None;
      selected = S.String_set.of_list ["b1"; "b2"]; anchor = Some "b2" });
  let expected = S.history_cursor () in
  check "selection history records the range anchor"
    (W.map_get_uuid expected "selection-anchor" = Some "b2");
  let options = ref W.Nil in
  Runtime.worker := Some
    { Worker_client.invoke_fn = (fun name args ->
        if name = "thread-api/apply-outliner-ops" then
          (match args with [_; _; opts] -> options := opts | _ -> ());
        Js.Promise.resolve (worker_handler h name args))
    ; on_message = (fun _ _ -> ())
    ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  A.delete_selection ();
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "delete history keeps the selection before entering the previous block"
    (W.map_get !options "undo-redo/editor-info" = Some expected);
  let* () = A.restore_history
      (W.Map [ W.Keyword "undo?", W.Bool true;
               W.Keyword "editor-cursors", W.List [expected] ]) in
  check "undo restores the selected range anchor" ((S.read ()).anchor = Some "b2");
  reset_editor ();
  let source = block "source" "Source" in
  let embed = { (block "host" "") with Model.block_link = Some 9;
    block_embed_children = [source] } in
  stage_page h [source; embed];
  S.set (fun st -> {st with S.selection_scope = "main"; anchor = Some "source";
    selected = S.String_set.singleton "source";
    selected_hosts = S.Hosts.singleton "source" ("host", "main")});
  A.delete_selection ();
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  let before = Option.get (W.map_get !options "undo-redo/editor-info") in
  reset_editor ();
  stage_page h [source; embed];
  let* () = A.restore_history
      (W.Map [W.Keyword "undo?", W.Bool true;
              W.Keyword "editor-cursors", W.List [before]]) in
  let check_delete ?(action=A.delete_selection) label ids =
    ops := [];
    action ();
    let* () = h.wait_ms 25 in
    let* () = settle h 40 in
    check label (List.exists (function
      | W.Array [W.Keyword "delete-blocks"; W.Array [W.List sent; _]] ->
          sent = List.map (fun uuid -> W.Uuid uuid) ids
      | _ -> false) !ops);
    reset_editor ();
    Runtime.send Action.Title_edit_done;
    Js.Promise.resolve ()
  in
  let* () = check_delete "undo keeps the selected embed as the next deletion target" ["host"] in
  let parent = { (block ~children:[embed] "parent" "Parent") with
                 Model.block_default_collapsed = true } in
  let stage () = stage_page h [parent; block "middle" "Middle"; source] in
  stage ();
  A.select_single_in ~scope:"main" "middle";
  A.extend_selection false;
  let* () = check_delete "Shift+Down deletes the visible source, leaving its hidden embed"
      ["middle"; "source"] in
  stage ();
  S.set (fun st -> {st with S.selection_scope = "main"; anchor = Some "source";
    selected = S.String_set.of_list ["parent"; "source"];
    selected_hosts = S.Hosts.of_list ["parent", ("parent", "main"); "source", ("source", "main")]});
  let* () = check_delete "a selected parent does not hide a separately selected source"
      ["parent"; "source"] in
  let worker = Option.get !Runtime.worker in
  Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/get-blocks", [_; W.Array [request]] ->
        let id = Option.get (W.map_get_uuid request "id") in
        Js.Promise.resolve (W.List [W.Map [W.kw "block", W.Map [W.kw "block/uuid", W.Uuid id]]])
    | "thread-api/export-blocks-as-format", _ -> Js.Promise.resolve (W.String "Selected")
    | _ -> worker.invoke_fn name args)};
  stage_page h [source; embed];
  S.set (fun st -> {st with S.selection_scope = "main"; anchor = Some "source";
    selected = S.String_set.singleton "source";
    selected_hosts = S.Hosts.singleton "source" ("host", "main")});
  let* () = check_delete ~action:A.cut_selection_text
      "Cut removes the selected embed without deleting its source" ["host"] in
  let second = {embed with Model.block_uuid = Some "second";
    block_embed_children = [block "source" "Source"]} in
  stage_page h [source; embed; second];
  S.set (fun st -> {st with S.selection_scope = "main"; anchor = Some "source";
    selected = S.String_set.singleton "source";
    selected_hosts = S.Hosts.singleton "source" ("second", "main")});
  let* () = check_delete ~action:A.cut_selection_text
      "Cut removes only the second embed when the source is rendered first" ["second"] in
  stage_page h [block ~children:[embed] "parent" "Parent"; source];
  S.set (fun st -> {st with S.selection_scope = "main"; anchor = Some "parent";
    selected = S.String_set.of_list ["parent"; "source"];
    selected_hosts = S.Hosts.singleton "source" ("host", "main")});
  let* () = check_delete ~action:A.cut_selection_text
      "Cutting a parent through an embed leaves the source intact" ["parent"] in
  Runtime.worker := Some worker;
  let rec first_block = function
    | [] -> Js.Promise.resolve ()
    | (name, selected, reject, title_focus) :: rest ->
        stage_page h [Test_check.block "b1" "first"];
        Runtime.send Action.Title_edit_done;
        S.set (fun st -> {st with S.selection_scope = "main";
          selected = S.String_set.of_list selected; anchor = List.nth_opt selected 0});
        options := W.Nil;
        if reject then install_rejecting_worker h
        else Runtime.worker := Some
          { Worker_client.invoke_fn = (fun name args ->
              if name = "thread-api/apply-outliner-ops" then
                (match args with [_; _; opts] -> options := opts | _ -> ());
              Js.Promise.resolve (worker_handler h name args))
          ; on_message = (fun _ _ -> ())
          ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
        A.delete_selection ();
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check ("first-block deletion retains the correct focus: " ^ name)
          ((h.snapshot ()).Model.editing_title = title_focus
           && S.editing () = None
           && (not reject || S.String_set.mem "b1" (S.selected ())));
        let* () = if title_focus then begin
          let after = Option.get (W.map_get !options "undo-redo/editor-info-after") in
          Runtime.send Action.Title_edit_done;
          A.restore_history (W.Map [ W.Keyword "undo?", W.Bool false;
            W.Keyword "editor-cursors", W.List [after] ])
        end else Js.Promise.resolve () in
        check ("first-block redo retains the correct focus: " ^ name)
          ((h.snapshot ()).Model.editing_title = title_focus);
        Runtime.send Action.Title_edit_done;
        reset_editor ();
        first_block rest
  in
  let* () = first_block
      ["selected", ["b1"], false, true;
       "empty selection", [], false, false;
       "rejected deletion", ["b1"], true, false] in
  Js.Promise.resolve ()

(* Explicit property commands must publish worker truth while the editor
   remains open, without waiting for a later autosave or broadcast. *)
let test_task_cycle (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [Test_check.block "b1" "task fixture"];
  set_editing ~uuid:"b1" ~buffer:"task fixture" ~caret:4 ~base:"task fixture";
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let status = ref None and available = ref true and reads = ref 0 and writes = ref [] in
  let rows = List.mapi (fun index name ->
    W.Map [W.kw "db/id", W.Int (index + 31);
           W.kw "db/ident", W.Keyword ("logseq.property/status." ^ name)])
    ["todo"; "doing"; "done"] in
  Runtime.worker := Some { worker with Worker_client.invoke_fn = (fun name args ->
    let task_lookup =
      match name, args with
      | "thread-api/get-blocks", [_; W.Array [lookup]] ->
          Option.bind (W.get lookup "opts") (fun opts -> W.get opts "children?")
            = Some (W.Bool false)
      | _ -> false
    in
    if task_lookup then begin
      incr reads;
      Js.Promise.resolve (W.List [W.Map [W.kw "block",
        W.Map (match !status with None -> [] | Some id ->
          [W.kw "logseq.property/status", W.Map [W.kw "db/id", W.Int id]])]])
    end else if name = "thread-api/get-property-closed-values" then
      Js.Promise.resolve (if !available then W.List rows
        else W.Map [W.kw "error", W.String "status fixture unavailable"])
    else begin
      if name = "thread-api/apply-outliner-ops" then
        (match args with
         | [_; W.Array mutations; _] -> List.iter (function
             | W.Array [W.Keyword "batch-set-property";
                        W.Array [_; W.Keyword "logseq.property/status"; W.Int id; _]] ->
                 status := Some id; writes := !writes @ [!status]
             | W.Array [W.Keyword "batch-remove-property";
                        W.Array [W.List [W.Uuid "b1"]; W.Keyword "logseq.property/status"]] ->
                 status := None; writes := !writes @ [None]
             | _ -> ()) mutations
         | _ -> ());
      worker.Worker_client.invoke_fn name args
    end) };
  let mac = Ui_services.env_is_mac () in
  let primary_enter = EM.key_ev ~meta:mac ~ctrl:(not mac) "Enter" in
  let rec cycle = function
    | [] -> Js.Promise.resolve ()
    | expected :: rest ->
        Editor_keys.apply_input "b1" (EI.Key (primary_enter, false));
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check "Modified Enter cycles the latest task status without splitting or exiting"
          (!status = expected && S.editing_uuid () = Some "b1"
           && current_titles () = ["task fixture"]
           && (editing_now ()).S.model.EM.caret = 4);
        cycle rest in
  let* () = cycle [Some 31; Some 32; Some 33; None] in
  check "Task cycling reads authoritative properties for every step"
    (!reads = 4 && !writes = [Some 31;Some 32;Some 33;None]);
  available := false;
  Editor_keys.apply_input "b1" (EI.Key (EM.key_ev ~meta:true "Enter", false));
  let* () = h.wait_ms 25 in
  check "Unavailable task values never dispatch a guessed property mutation"
    (!writes = [Some 31;Some 32;Some 33;None] && S.editing_uuid () = Some "b1");
  reset_editor ();
  stage_page h [];
  let before = !reads in
  Editor_keys.apply_input "b1" (EI.Key (EM.key_ev ~meta:true "Enter", false));
  let* () = h.wait_ms 25 in
  check "An empty editor does not create a task or a content block"
    (!reads = before && current_titles () = []);
  let services = Cmdk_host.services () in
  let shortcut_cycle uuids =
    check "The shortcut host uses an implemented task dispatch"
      (try services.Cmdk_services.cycle_todo uuids; true
       with Invalid_argument _ -> false)
  in
  shortcut_cycle [];
  check "The shortcut host does not invent a task target" (!reads = before);
  stage_page h [Test_check.block "b1" "task fixture"];
  set_editing ~uuid:"b1" ~buffer:"task fixture" ~caret:4 ~base:"task fixture";
  available := true;
  shortcut_cycle ["b1"];
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "The capture-phase shortcut host cycles the editing target without splitting"
    (!status = Some 31 && S.editing_uuid () = Some "b1"
     && current_titles () = ["task fixture"]
     && !writes = [Some 31;Some 32;Some 33;None;Some 31]);
  available := false;
  shortcut_cycle ["b1"];
  let* () = h.wait_ms 25 in
  check "The shortcut host rejects unavailable task values without writing"
    (!writes = [Some 31;Some 32;Some 33;None;Some 31]);
  Runtime.worker := Some worker;
  Js.Promise.resolve ()

let test_number_list_shortcut (h : host) =
  reset_editor ();
  stage_page h [Test_check.block "b1" "first"; Test_check.block "b2" "second"];
  let toggle = (Cmdk_host.services ()).Cmdk_services.toggle_own_list in
  let prop = W.kw "logseq.property/order-list-type" and number = W.String "number" in
  let ids = W.List [W.Uuid "b1"; W.Uuid "b2"] in
  let block numbered =
    W.Map [W.kw "block", W.Map (if numbered then [prop, number] else [])] in
  let run label states expected =
    install_worker ~repo:h.repo { h with base_handler = (fun name args ->
      if name = "thread-api/get-blocks" then W.List (List.map block states)
      else h.base_handler name args) };
    toggle ["b1"; "b2"];
    let* () = h.wait_ms 0 in
    let* () = settle h 40 in
    check ("t n applies one selection-wide transaction: " ^ label)
      (List.filter ((=) "thread-api/apply-outliner-ops") !calls = ["thread-api/apply-outliner-ops"]
       && !ops = [expected]);
    Js.Promise.resolve () in
  let set = W.Array [W.kw "batch-set-property"; W.Array [ids; prop; number; W.Map []]] in
  let* () = run "plain" [false; false] set in
  let* () = run "mixed" [true; false] set in
  let* () = run "numbered" [true; true]
      (W.Array [W.kw "batch-remove-property"; W.Array [ids; prop]]) in
  install_worker ~repo:h.repo h;
  Js.Promise.resolve ()

(* frontend.handler.editor-test keyup-handler-converts-backticks-to-code-block:
   typing a complete backtick fence opens a code block rather than leaving
   literal fence characters in the outliner row. *)
let test_backtick_fence_conversion (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [ Test_check.block "b1" "" ];
  install_worker ~repo:h.repo h;
  set_editing ~uuid:"b1" ~buffer:"" ~caret:0 ~base:"";
  for _ = 1 to 3 do
    Editor_keys.apply_input "b1" (EI.Insert "`")
  done;
  let* () = settle h 40 in
  let converts_to_code =
    List.exists
      (function
        | W.Array
            [ W.Keyword "set-block-property"
            ; W.Array
                [ W.Uuid "b1"
                ; W.Keyword "logseq.property.node/display-type"
                ; W.Keyword "code" ] ] -> true
        | _ -> false)
      !ops
  in
  check "typing a backtick fence converts the block to code" converts_to_code;
  reset_editor ();
  install_worker ~repo:h.repo h;
  let owner = object
    method asset_target = "comments-area"
    method changed _ = ()
    method current = true
    method dismiss = ()
    method submit _ = ()
  end in
  A.enter_draft ~uuid:"comment-child" ~scope:"main" ~buffer:"" ~owner;
  let* () = settle h 40 in
  for _ = 1 to 3 do
    Editor_keys.apply_input "comment-child" (EI.Insert "`")
  done;
  let* () = settle h 40 in
  check "a comment draft retains its backticks without writing a block"
    (match S.editing () with
     | Some e -> S.is_draft e && e.S.buffer <> "" && !ops = []
     | None -> false);
  reset_editor ();
  Js.Promise.resolve ()


let test_quote_prefix_conversion (h : host) =
  let* () = settle h 40 in
  let quote_ops () =
    List.filter
      (function
        | W.Array
            [ W.Keyword "set-block-property"
            ; W.Array
                [ W.Uuid "b1"
                ; W.Keyword "logseq.property.node/display-type"
                ; W.Keyword "quote" ] ] -> true
        | _ -> false)
      !ops
  in
  let remove_quote_ops () =
    List.filter
      (function
        | W.Array
            [ W.Keyword "remove-block-property"
            ; W.Array
                [ W.Uuid "b1"
                ; W.Keyword "logseq.property.node/display-type" ] ] -> true
        | _ -> false)
      !ops
  in
  reset_editor ();
  stage_page h [ Test_check.block "b1" "" ];
  install_worker ~repo:h.repo h;
  set_editing ~uuid:"b1" ~buffer:"" ~caret:0 ~base:"";
  Editor_keys.apply_input "b1" (EI.Insert ">");
  let* () = settle h 40 in
  check "typing a leading greater-than converts to a quote immediately"
    (quote_ops () <> [] && (editing_now ()).S.buffer = "");
  Editor_keys.apply_input "b1" (EI.Insert " ");
  let* () = settle h 40 in
  check "the space after an instant quote marker is part of the shortcut"
    ((editing_now ()).S.buffer = "");
  Editor_keys.apply_input "b1" (EI.Insert "x");
  check "quote text starts without a stray leading space"
    ((editing_now ()).S.buffer = "x");
  reset_editor ();
  stage_page h [ Test_check.block "b1" "" ];
  install_worker ~repo:h.repo h;
  set_editing ~uuid:"b1" ~buffer:"" ~caret:0 ~base:"";
  Editor_keys.apply_input "b1" (EI.Insert ">");
  let* () = settle h 40 in
  Editor_keys.apply_input "b1"
    (EI.Key (EM.key_ev "Backspace", false));
  let* () = settle h 40 in
  check "backspace immediately after conversion restores literal greater-than"
    ((editing_now ()).S.buffer = ">"
     && (editing_now ()).S.model.EM.caret = 1
     && remove_quote_ops () <> []);
  Editor_keys.apply_input "b1" (EI.Insert "x");
  check "literal greater-than remains editable after conversion rollback"
    ((editing_now ()).S.buffer = ">x");
  reset_editor ();
  stage_page h [ Test_check.block "b1" "a" ];
  install_worker ~repo:h.repo h;
  set_editing ~uuid:"b1" ~buffer:"a" ~caret:1 ~base:"a";
  ops := [];
  Editor_keys.apply_input "b1" (EI.Insert ">");
  check "a non-leading greater-than remains literal"
    ((editing_now ()).S.buffer = "a>" && quote_ops () = []);
  reset_editor ();
  stage_page h [ Test_check.block "b1" "existing" ];
  install_worker ~repo:h.repo h;
  set_editing ~uuid:"b1" ~buffer:"existing" ~caret:0 ~base:"existing";
  ops := [];
  Editor_keys.apply_input "b1" (EI.Insert ">");
  let* () = settle h 40 in
  check "a leading marker converts existing text without consuming it"
    (quote_ops () <> [] && (editing_now ()).S.buffer = "existing");
  reset_editor ();
  Js.Promise.resolve ()

let test_code_conversion_focus (h : host) =
  let previous_focus = !S.code_focus in
  let mounted = ref false and focused = ref [] in
  S.code_focus := (fun ~caret uuid ->
    if !mounted then (focused := (uuid,caret) :: !focused; true) else false);
  let convert () =
    stage_page h [Test_check.block "b1" ""];
    set_editing ~uuid:"b1" ~buffer:"/Code block" ~caret:11 ~base:"";
    Editor_commands.run_editor_cmd "b1" "code-block" 0 11
  in
  let* () = settle h 40 in
  install_worker ~repo:h.repo h;
  convert ();
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "Code conversion waits for its widget without reopening the text editor"
    (S.editing () = None && !S.pending_focus <> None && !focused = []);
  mounted := true;
  A.focus_pending ();
  check "A mounted code widget receives conversion focus after text editing exits"
    (!focused = ["b1",0] && !S.pending_focus = None && S.editing () = None);
  reset_editor ();
  mounted := false;
  focused := [];
  let handler = worker_handler h in
  Runtime.worker := Some { Worker_client.invoke_fn = (fun name args ->
    if name = "thread-api/apply-outliner-ops" then h.reject_promise "code conversion failed"
    else Js.Promise.resolve (handler name args));
    on_message = (fun _ _ -> ()); dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  convert ();
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "A failed code conversion restores editing without focusing a nonexistent widget"
    (S.editing_uuid () = Some "b1" && !focused = []);
  S.code_focus := previous_focus;
  reset_editor ();
  install_worker ~repo:h.repo h;
  let rec math = function
    | [] -> Js.Promise.resolve ()
    | (title,rejected)::rest ->
        stage_page h [Test_check.block "b1" title];
        set_editing ~uuid:"b1" ~buffer:(title ^ "/Math")
          ~caret:(String.length title+5) ~base:title;
        install_worker ~repo:h.repo h;
        if rejected then install_rejecting_worker h;
        Editor_commands.run_editor_cmd "b1" "math-block"
          (String.length title) (String.length title+5);
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check "Math converts the current block without inserting a sibling"
          (not (List.mem "insert-blocks" (op_names ()))
           && List.map String.trim (current_titles ())=[String.trim title]);
        if not rejected then
          check "Math writes the display type on the original block"
            (List.exists (function
              | W.Array [W.Keyword "set-block-property";
                  W.Array [W.Uuid "b1";W.Keyword "logseq.property.node/display-type";W.Keyword "math"]] -> true
              | _ -> false) !ops);
        reset_editor ();
        math rest
  in
  let* () = math ["",false;"Existing content ",false;"Existing content ",true] in
  let services = Ui_services.get () and previous_popup = !Popups_state.active in
  let off_insert = services.dom.subscribe_document_event ~capture:true
    "ls:editor-insert" Editor_keys.on_editor_insert in
  let off_command = services.dom.subscribe_document_event ~capture:true
    "ls:editor-command" Editor_commands.on_command in
  let rec slash = function
    | [] ->
        off_insert (); off_command (); Popups_state.active:=previous_popup;
        reset_editor (); install_worker ~repo:h.repo h; Js.Promise.resolve ()
    | (command,title,query,typed,sibling)::rest ->
        reset_editor ();
        (* Clear heading is gated like master — only listed when the block
           already has a heading. normal-text is not a slash label (master
           exposes Clear heading); keep query empty so filter does not close. *)
        let block =
          let b = {(Test_check.block "b1" title) with Model.block_display_type=typed} in
          if command = "clear-heading" then { b with Model.block_heading = Some (`Level 2) }
          else b in
        stage_page h [block];
        let source = title ^ "/" ^ query in
        set_editing ~uuid:"b1" ~buffer:source ~caret:(String.length source) ~base:title;
        install_worker ~repo:h.repo h;
        let popup = Option.get previous_popup in
        Popups_state.open_ac ~tpos:(String.length title) ~autopair:false popup Popups_state.Slash;
        let ac = Option.get (Popups_state.get popup).ac in
        Popups_state.ac_update popup ac query;
        let ac = Option.get (Popups_state.get popup).ac in
        Ops.schedule_save "b1" source;
        A.update_model "b1" (fun model -> EM.select model ~anchor:0 ~focus:0);
        Popups_state.apply_item popup ac ~meta:false
          (Popups_state.mk_item ~key:"conversion" ~label:"Conversion" (Popups_state.Editor_cmd command));
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check ("Slash " ^ command ^ " removes its recorded trigger even after the caret moves")
          (List.map String.trim (current_titles ())=
            (if sibling then [String.trim title;""] else [String.trim title]));
        check ("Slash " ^ command ^ " follows Master's in-place versus sibling rule")
          (List.mem "insert-blocks" (op_names ())=sibling);
        if command="code-block" || command="math-block" || command="quote" then
          check ("Slash " ^ command ^ " writes display type to its intended block")
            (List.exists (function
              | W.Array [W.Keyword "set-block-property";
                  W.Array [W.Uuid target;W.Keyword "logseq.property.node/display-type";_]] ->
                    if sibling then target<>"b1" else target="b1"
              | _ -> false) !ops);
        slash rest
  in
  slash ["code-block","","",None,false;"code-block","","Code",None,false;
    "code-block","Existing ","Code",None,true;"code-block","","Code",Some "math",true;
    "calculator","","Calc",None,false;"quote","Existing ","Quote",None,false;
    "quote","Existing ","Quote",Some "math",false;"math-block","Existing ","Math",None,false;
    "heading:2","Existing ","Heading",None,false;"clear-heading","Existing ","Clear",None,false;
    "normal-text","Existing ","",None,false;"number-list","Existing ","Number",None,false]

let test_calculator_exit_structure (h : host) =
  let previous_buffer = !S.code_buffer_of in
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | (source, fail_save) :: rest ->
        let* () = settle h 40 in
        reset_editor ();
        stage_page h [{(Test_check.block "b1" "1+2") with Model.block_display_type=Some "code"}];
        set_editing ~uuid:"b1" ~buffer:"1+2" ~caret:3 ~base:"1+2";
        S.code_buffer_of := (fun uuid -> if uuid="b1" then Some source else previous_buffer uuid);
        install_worker ~repo:h.repo h;
        if fail_save then Runtime.worker := Some
          {Worker_client.invoke_fn=(fun name args ->
             if name="thread-api/apply-outliner-ops" then h.reject_promise "calculator save failed"
             else Js.Promise.resolve (worker_handler h name args));
           on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
        A.sync_buffer "b1" source;
        Ops.schedule_save "b1" source;
        if h.native then Code_mirror.on_native_event "b1"
          ~name:"key" ~value:(Some source) ~key:(Some "Escape")
        else A.exit_edit ~select:true;
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check "Calculator newline/empty input and Escape never append an outline root, including save failure"
          (List.length (current_titles ())=1
           && not (List.exists (fun op -> op_name op="insert-blocks") !ops)
           && (if fail_save then S.editing_uuid ()=Some "b1" && A.live_buffer "b1"=source
               else S.editing ()=None && current_titles ()=[source]));
        run rest in
  let* () = run ["1+2\n1+3",false; "",false; "1+2\nbad",true] in
  reset_editor ();
  stage_page h [{(Test_check.block "b1" "1+2") with Model.block_display_type=Some "code"}];
  set_editing ~uuid:"b1" ~buffer:"1+2" ~caret:3 ~base:"1+2";
  S.code_buffer_of := (fun uuid -> if uuid="b1" then Some "1+2" else previous_buffer uuid);
  install_worker ~repo:h.repo h;
  A.insert_sibling_after ~force_sibling:true ~source:"1+2" "b1";
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "The calculator Shift-Enter action explicitly appends exactly one empty sibling"
    (current_titles ()=["1+2";""] && List.exists (fun op -> op_name op="insert-blocks") !ops);
  reset_editor ();
  let child = Test_check.block "child" "child" in
  stage_page h [{(Test_check.block "b1" "1+2") with Model.block_display_type=Some "code"; Model.block_children=[child]}];
  install_worker ~repo:h.repo h;
  A.insert_sibling_after ~force_sibling:true ~source:"1+2\n2+3" "b1";
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "Calculator Shift-Enter does not require prior edit state and forces a true sibling"
    (current_titles ()=["1+2\n2+3";""]
     && List.exists (function
       | W.Array [W.Keyword "insert-blocks"; W.Array [_; _; opts]] ->
           W.map_get opts "sibling?" = Some (W.Bool true)
       | _ -> false) !ops
     && (match S.editing () with Some e -> e.S.uuid <> "b1" | None -> false));
  S.code_buffer_of := previous_buffer;
  reset_editor ();
  install_worker ~repo:h.repo h;
  Js.Promise.resolve ()

let test_query_selection_conversion (h : host) =
  let previous_popup = !Popups_state.active in
  let popup = Option.get previous_popup in
  let rec run ?selection ?(filter_query=true) = function
    | [] -> Popups_state.active := previous_popup;
        reset_editor (); install_worker ~repo:h.repo h; Js.Promise.resolve ()
    | (title, edited, advanced, rejected, replace) :: rest ->
        let* () = settle h 40 in
        reset_editor ();
        Popups_state.close_ac popup;
        stage_page h [Test_check.block "b1" title];
        (* Append and selection-replacement slash input share the saved block. *)
        let expected_query = String.trim edited in
        let expected_cleared = String.trim (match selection with
          | Some (first,last) -> String.sub edited 0 first
              ^ String.sub edited last (String.length edited-last)
          | None -> edited) in
        if replace || Option.is_some selection then begin
          set_editing ~uuid:"b1" ~buffer:edited ~caret:(String.length edited) ~base:title;
          (match selection with
           | None -> A.update_model "b1" Edit_model.select_all
           | Some (first,last) ->
               Editor_keys.apply_input "b1" (EI.Key (EM.key_ev "Home",false));
               for _ = 1 to first do
                 Editor_keys.apply_input "b1" (EI.Key (EM.key_ev "ArrowRight",false))
               done;
               for _ = first+1 to last do
                 Editor_keys.apply_input "b1" (EI.Key (EM.key_ev ~shift:true "ArrowRight",false))
               done;
               check "Query source is visibly selected through navigation keys"
                 (EM.selection_range (editing_now ()).model =
                    (if first=last then None else Some (first,last))));
          Editor_keys.apply_input "b1" (EI.Key (EM.key_ev "/",false));
          Editor_keys.apply_input "b1" (EI.Insert "/");
          if filter_query then String.iter (fun c ->
            let text = String.make 1 c in
            Editor_keys.apply_input "b1" (EI.Key (EM.key_ev text,false));
            Editor_keys.apply_input "b1" (EI.Insert text)) "Query"
        end else begin
          let source = edited ^ "/Query" in
          set_editing ~uuid:"b1" ~buffer:source ~caret:(String.length source) ~base:title;
          Popups_state.open_ac ~tpos:(String.length edited) ~autopair:false popup Popups_state.Slash
        end;
        let source = (editing_now ()).buffer in
        install_worker ~repo:h.repo h;
        let* () =
          if replace && title <> "" && rejected = 0 then begin
            Outliner_ops.schedule_save "b1" source;
            Outliner_ops.flush_pending_save ()
          end else Js.Promise.resolve () in
        let attempts = ref [] and committed = ref [] in
        let graph = Hashtbl.create 2 in
        let entity uuid = match Hashtbl.find_opt graph uuid with
          | Some attrs -> attrs
          | None -> let attrs = Hashtbl.create 8 in
              Hashtbl.add attrs "block/uuid" (W.Uuid uuid);
              Hashtbl.add graph uuid attrs; attrs in
        let initial_title = (Option.get (S.find "b1")).Model.block_title in
        Hashtbl.add (entity "b1") "block/title" (W.String initial_title);
        let graph_value uuid attr = Option.bind (Hashtbl.find_opt graph uuid)
          (fun attrs -> Hashtbl.find_opt attrs attr) in
        let apply_graph batch = List.iter (function
          | W.Array [W.Keyword "save-block";W.Array (W.Map fields :: _)] ->
              let uuid = Option.get (W.map_get_uuid (W.Map fields) "block/uuid") in
              List.iter (fun (key,value) -> match key with
                | W.Keyword attr | W.String attr -> Hashtbl.replace (entity uuid) attr value
                | _ -> failwith "Invalid query fixture attribute") fields
          | W.Array [W.Keyword "set-block-property";
              W.Array [W.Uuid uuid;W.Keyword attr;value]] ->
              Hashtbl.replace (entity uuid) attr value
          | W.Array [W.Keyword "create-property-text-block";
              W.Array (W.Uuid uuid :: W.Keyword attr :: W.String text :: _)] ->
              Hashtbl.replace (entity uuid) attr (W.Uuid "query-source");
              Hashtbl.replace (entity "query-source") "block/title" (W.String text)
          | _ -> failwith "Unsupported query fixture operation") batch in
        Runtime.worker := Some {Worker_client.invoke_fn = (fun name args ->
          if name="thread-api/apply-outliner-ops" then begin
            (match args with [_;W.Array batch;_] -> attempts := batch :: !attempts | _ -> ());
            if rejected > 0 && List.length !attempts = rejected then
              h.reject_promise "query conversion rejected"
            else begin
              committed := List.hd !attempts :: !committed;
              apply_graph (List.hd !attempts);
              Js.Promise.resolve (worker_handler h name args)
            end
          end else if name="thread-api/get-blocks"
            && (match args with [_;W.Array [request]] ->
                  W.get request "id"=Some (W.Uuid "b1") | _ -> false) then
            Js.Promise.resolve (W.Array [W.Map [W.Keyword "block", W.Map
              (Hashtbl.fold (fun attr value attrs -> (W.kw attr,value)::attrs) (entity "b1") [])]])
          else Js.Promise.resolve
            (if owned_call name then worker_handler h name args else h.base_handler name args));
          on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
        (match selection with
         | None -> Popups_state.run_query popup
             (Option.get (Popups_state.get popup).Popups_state.ac) ~advanced
         | Some _ ->
             let ac = Option.get (Popups_state.get popup).Popups_state.ac in
             let index = List.find_index (fun item ->
               item.Popups_state.ai_act=Popups_state.Run_query false) ac.items |> Option.get in
             for _ = 1 to index do ignore (Popups_state.ac_keydown popup (popup_key "ArrowDown")) done;
             Editor_keys.apply_input "b1" (EI.Key (EM.key_ev "Enter",false));
             check "Query conversion is chosen through the live popup Enter handler"
               (Popups_state.ac_keydown popup (popup_key "Enter")));
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        let batch = List.concat !committed in
        let saves uuid source = List.exists (function
          | W.Array [W.Keyword "save-block";W.Array [block;_]] ->
              W.get block "block/uuid"=Some (W.Uuid uuid)
              && W.get block "block/title"=Some (W.String source)
          | _ -> false) batch in
        check "Query conversion matches master Query vs Advanced Query steps"
          (if rejected > 0 then not (saves "query-source" expected_query)
           else if advanced then
             (* advanced-query-steps: keep host title, empty code query child *)
             saves "b1" expected_query && saves "query-source" ""
             && List.mem (Ops.set_block_property "b1" "block/tags"
                  (W.Keyword "logseq.class/Query")) batch
             && List.mem (Ops.set_block_property "query-source"
                  "logseq.property.node/display-type" (W.Keyword "code")) batch
             && List.mem (Ops.set_block_property "query-source"
                  "logseq.property.code/lang" (W.String "clojure")) batch
           else
             saves "query-source" expected_query && saves "b1" ""
             && List.mem (Ops.set_block_property "b1" "block/tags"
                  (W.Keyword "logseq.class/Query")) batch);
        check "Query conversion does not leave a slash-trigger autosave pending"
          (rejected > 0 || !Ops.pending_save=None);
        check "Rejected query conversion never publishes a query title"
          (rejected = 0 || not (saves "query-source" expected_query));
        check "Rejected query conversion retains the live buffer and autosave"
          (rejected = 0 || (
            Option.fold ~none:false ~some:(fun e -> e.S.uuid="b1" && e.buffer=source)
                 (S.editing ()) && Option.is_some !Ops.pending_save));
        check "Successful query conversion exits only after its writes complete"
          (rejected > 0 || S.editing ()=None);
        let clean_host = if replace then "" else expected_cleared in
        let query_tag = match graph_value "b1" "block/tags" with
          | Some (W.Keyword "logseq.class/Query") -> true
          | Some (W.Set tags) -> List.mem (W.Keyword "logseq.class/Query") tags
          | _ -> false in
        check "Query graph retains only Master's successfully committed conversion stages"
          (graph_value "b1" "block/title"=Some (W.String
              (if rejected=1 then initial_title else if rejected=2 || advanced then clean_host else ""))
           && graph_value "b1" "logseq.property/query"=
              (if rejected=1 then None else Some (W.Uuid "query-source"))
           && graph_value "query-source" "block/title"=
              (if rejected=1 then None else Some (W.String
                (if rejected=2 || advanced then "" else expected_query)))
           && query_tag=(rejected=0 || advanced && rejected=2));
        check "Rejected final Query writes leave code metadata uncommitted in the graph"
          (graph_value "query-source" "logseq.property.node/display-type"=
              (if advanced && rejected=0 then Some (W.Keyword "code") else None)
           && graph_value "query-source" "logseq.property.code/lang"=
              (if advanced && rejected=0 then Some (W.String "clojure") else None));
        run ?selection ~filter_query rest in
  let* () = run ["Search seed parity","Search seed parity",false,0,false;
       "G5RegressionToken","G5RegressionToken ",false,0,false;
       "Saved seed","Saved seed with unsaved edits ",false,0,false;
       "", "",false,0,false;
       "", " \t ",false,0,false;
       "Advanced seed","Advanced seed",true,0,false;
       "Advanced seed","Advanced seed ",true,0,false;
       "Retain on rejection","Retain on rejection",false,1,false;
       "Saved seed","Unsaved edit on rejection ",false,1,false;
       "Saved seed","Unsaved edit on final rejection ",false,2,false;
       "Advanced seed","Unsaved advanced on rejection ",true,2,false;
       "G5RegressionToken","G5RegressionToken",false,0,true;
       "Saved seed","Unsaved replaced seed",false,0,true;
       "", "",false,0,true;
       "Retain replaced query on rejection","Retain replaced query on rejection",false,1,true] in
  let* () = run ~selection:(7,13)
    ["before chosen after","before chosen after",false,0,false;
     "before chosen after","before chosen after",false,2,false;
     "before       after","before       after",false,0,false] in
  let* () = run ~selection:(7,7) ["before  /literal","before  /literal",false,0,false] in
  run ~selection:(7,13) ~filter_query:false
    ["before chosen after","before chosen after",false,0,false]

let test_query_navigation_conversion (h : host) =
  let popup = Option.get !Popups_state.active in
  let rec run = function
    | [] -> reset_editor (); install_worker ~repo:h.repo h; Js.Promise.resolve ()
    | (title, rejected) :: rest ->
        let* () = settle h 40 in
        reset_editor ();
        Popups_state.close_ac popup;
        stage_page h [Test_check.block "b1" title; Test_check.block "b2" "Other block"];
        let source = title ^ "/Advanced Query" in
        set_editing ~uuid:"b1" ~buffer:source ~caret:(String.length source) ~base:title;
        Popups_state.open_ac ~tpos:(String.length title) ~autopair:false popup Popups_state.Slash;
        install_worker ~repo:h.repo h;
        let release = ref (fun () -> ()) and fetched = ref (fun () -> ()) and writes = ref 0 in
        let host_saved = Js.Promise.make (fun ~resolve ~reject:_ ->
          fetched := (fun () -> let value = () in resolve value [@u])) in
        let gate = Js.Promise.make (fun ~resolve ~reject:_ ->
          release := (fun () -> resolve (W.Array [W.Map [W.kw "block", W.Map
            [W.kw "block/uuid",W.Uuid "b1";
             W.kw "logseq.property/query",W.Uuid "query-source"]]]) [@u])) in
        Runtime.worker := Some {Worker_client.invoke_fn=(fun name args ->
          if name="thread-api/get-blocks" && (match args with
            | [_;W.Array [request]] -> W.get request "id"=Some (W.Uuid "b1")
            | _ -> false) then begin !fetched (); gate end
          else if name="thread-api/apply-outliner-ops" then begin
            incr writes;
            if rejected && !writes=2 then h.reject_promise "conversion final write rejected"
            else Js.Promise.resolve (worker_handler h name args)
          end else Js.Promise.resolve
            (if owned_call name then worker_handler h name args else h.base_handler name args));
          on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
        Popups_state.run_query popup (Option.get (Popups_state.get popup).Popups_state.ac) ~advanced:true;
        let* () = host_saved in
        check "Advanced Query waits with a slash-cleared editor after saving its host"
          (!writes=1 && (editing_now ()).buffer=title && current_titles ()=[title;"Other block"]);
        A.enter_edit "b2" 0;
        let* () = settle h 40 in
        check "Entering another block cannot recommit the pending Advanced Query trigger"
          ((editing_now ()).uuid="b2" && current_titles ()=[title;"Other block"]);
        !release ();
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check "Advanced Query completion or rejection preserves the newer editor and clean host"
          (!writes=2 && (editing_now ()).uuid="b2" && current_titles ()=[title;"Other block"]);
        run rest in
  run ["Advanced seed",false;"",false;"Retain cleaned host",true]

let test_property_command_refresh (h : host) =
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | (command, title) :: rest ->
        let* () = settle h 40 in
        stage_page h [ Test_check.block "b1" title ];
        set_editing ~uuid:"b1" ~buffer:title ~caret:(String.length title)
          ~base:title;
        calls := [];
        ops := [];
        Runtime.worker := Some
          { Worker_client.invoke_fn = (fun name args ->
              Js.Promise.resolve
                (if name = "thread-api/get-property-closed-values" then
                   W.List [ W.Map [ W.Keyword "db/id", W.Int 17;
                                    W.Keyword "block/title", W.String "Todo" ] ]
                 else worker_handler h name args))
          ; on_message = (fun _ _ -> ())
          ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
        Editor_commands.run_editor_cmd "b1" command 0 5;
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check (command ^ " publishes before any broadcast or autosave")
          (List.mem "thread-api/get-page-blocks-tree" !calls);
        check (command ^ " keeps the live buffer and caret")
          ((editing_now ()).S.model.EM.source = String.sub title 5 (String.length title - 5)
           && (editing_now ()).S.model.EM.caret = 0);
        check (command ^ " commits the property with the buffer")
          (List.mem (if command = "status:Todo" then "batch-set-property"
                     else "set-block-property") (op_names ()));
        reset_editor ();
        run rest
  in
  run [ "status:Todo", "/todo keep typing";
        "heading:2", "/head keep typing" ]

let test_youtube_timestamp_selection (h : host) =
  let previous = !Runtime.video_timestamp in
  let popup = Option.get !Popups_state.active in
  let rec run = function
    | [] -> Runtime.video_timestamp := previous; reset_editor (); Js.Promise.resolve ()
    | (prefix, playback, expected) :: rest ->
        let* () = settle h 40 in
        reset_editor ();
        stage_page h [Test_check.block "b1" (String.trim prefix)];
        install_worker ~repo:h.repo h;
        let source = prefix ^ "/Timestamp" in
        set_editing ~uuid:"b1" ~buffer:source ~caret:(String.length source) ~base:prefix;
        Ops.schedule_save "b1" source;
        Popups_state.open_ac ~tpos:(String.length prefix) ~autopair:false popup Popups_state.Slash;
        Runtime.video_timestamp := (fun () -> playback);
        let ac = Option.get (Popups_state.get popup).Popups_state.ac in
        Popups_state.apply_item popup ac ~meta:false
          (Popups_state.mk_item ~key:"timestamp" ~label:"" (Editor_cmd "youtube-timestamp"));
        let expected_caret =
          match playback with
          | Runtime.Playback_time seconds ->
              String.length prefix
              + String.length (Printf.sprintf "{{youtube-timestamp %d}}" seconds)
          | Runtime.Player_pending | Runtime.No_video -> String.length source
        in
        check "YouTube timestamp selection matches the available player state"
          (A.live_buffer "b1" = expected
           && (editing_now ()).S.model.EM.caret = expected_caret);
        let* () = Ops.flush_pending_save () in
        let* () = settle h 40 in
        check "YouTube timestamp selection persists the resulting host text"
          (current_titles () = [String.trim expected]);
        run rest in
  run ["Host ", Runtime.No_video, "Host /Timestamp";
       "", Runtime.No_video, "/Timestamp";
       "Host ", Runtime.Playback_time 12, "Host {{youtube-timestamp 12}}";
       "Host ", Runtime.Player_pending, "Host /Timestamp"]
  |> Js.Promise.catch (fun _ -> Runtime.video_timestamp := previous;
    failwith "YouTube timestamp selection test failed")

let wait_for_quick_add (h : host) uuid =
  let rec wait remaining =
    if Dialogs_state.is_open "quick-add" && S.editing_uuid () = Some uuid then Js.Promise.resolve true
    else if remaining = 0 then Js.Promise.resolve false
    else let* () = h.wait_ms 10 in wait (remaining - 1) in
  wait 100

let test_quick_add_opening (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [Test_check.block "b1" "Host"];
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/get-case-page", [_;W.String "Quick add"] ->
        Js.Promise.resolve (W.Map [W.kw "block/uuid", W.Uuid "quick-page";
          W.kw "block/title", W.String "Quick add"])
    | "thread-api/get-page-blocks-tree", [_;W.Uuid "quick-page";_] ->
        Js.Promise.resolve (W.List [W.Map [W.kw "block/uuid", W.Uuid "quick-note";
          W.kw "block/title", W.String "Note"]])
    | _ -> worker.Worker_client.invoke_fn name args)};
  let acquired = ref 0 and released = ref 0 in
  Quick_add_state.try_lock_editor := Some (fun () -> None);
  A.open_quick_add ();
  let* () = settle h 40 in
  check "A busy standalone editor prevents a competing Quick Add dialog"
    (not (Dialogs_state.is_open "quick-add"));
  Quick_add_state.try_lock_editor := Some (fun () ->
    incr acquired; Some (fun () -> incr released));
  A.open_quick_add ();
  A.open_quick_add ();
  let* focused = wait_for_quick_add h "quick-note" in
  check "Quick Add opens its dialog and edits its last existing note" focused;
  let support = !Keymap_data.quick_capture_support in
  let mac = Ui_services.env_is_mac () in
  let chord = EM.key_ev ~shift:true ~meta:mac ~ctrl:(not mac) "l" in
  Keymap_data.quick_capture_support := Some (fun _ -> true);
  check "The Quick Add editor accepts the global capture chord"
    (Editor_keys.quick_add_key_event chord);
  let scope = S.selection_scope () in
  reset_editor ();
  A.select_single_in ~scope:"quick-add" "quick-note";
  check "The capture chord still submits with a block selected"
    (S.editing () = None && S.selection_active () && Editor_keys.quick_add_key_event chord);
  Dialogs_state.open_ "help";
  check "A dialog above Quick Add blocks the capture chord"
    (not (Editor_keys.quick_add_key_event chord));
  Dialogs_state.close_named "help";
  A.clear_selection ~scope ();
  check "The capture chord also works without a selection"
    (Editor_keys.quick_add_key_event chord);
  check "Opening twice claims the draft once and closing help retains it"
    (!acquired = 1 && !released = 0);
  let lookup = ref false and finish = ref (fun () -> ()) in
  let journal = Js.Promise.make (fun ~resolve ~reject:_ ->
    finish := (fun () -> resolve W.Nil [@u])) in
  let quick_worker = Option.get !Runtime.worker in
  Runtime.worker := Some {quick_worker with Worker_client.invoke_fn = (fun name args ->
    if name = "thread-api/get-journal-page-by-day" then (lookup := true; journal)
    else quick_worker.invoke_fn name args)};
  A.quick_add_blocks_to_today ();
  let* () = h.wait_ms 20 in
  Dialogs_state.close_named "quick-add";
  A.open_quick_add ();
  check "Dismissal during journal lookup keeps the draft locked"
    (!lookup && !released = 0 && !acquired = 1);
  !finish ();
  let* () = h.wait_ms 0 in
  check "Completing the dismissed submission releases the draft"
    (!released = 1 && not (Dialogs_state.is_open "quick-add"));
  Quick_add_state.try_lock_editor := None;
  Runtime.worker := Some worker;
  check "The capture chord does not submit outside Quick Add"
    (not (Editor_keys.quick_add_key_event chord));
  Keymap_data.quick_capture_support := support;
  Js.Promise.resolve ()

(* frontend.handler.editor-async-test quick-add-creates-block-for-current-user:
   existing Quick Add blocks owned by another user must not suppress a new
   draft block for the current user. *)
let test_quick_add_current_user_block (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [];
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let other_user = "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee" in
  Runtime.worker := Some
    { worker with
      Worker_client.invoke_fn = (fun name args ->
        match name, args with
        | "thread-api/get-case-page", [ _; W.String "Quick add" ] ->
            Js.Promise.resolve
              (W.Map
                 [ W.kw "block/uuid", W.Uuid "quick-page"
                 ; W.kw "block/title", W.String "Quick add" ])
        | "thread-api/get-page-blocks-tree", [ _; W.Uuid "quick-page"; _ ] ->
            Js.Promise.resolve
              (W.List
                 [ W.Map
                     [ W.kw "block/uuid", W.Uuid "quick-note"
                     ; W.kw "block/title", W.String "Someone else's note"
                     ; W.kw "logseq.property/created-by-ref",
                       W.Map
                         [ W.kw "block/uuid", W.Uuid other_user
                         ; W.kw "block/title", W.String "Other user" ] ] ])
        | _ -> worker.Worker_client.invoke_fn name args)
    };
  let previous_token = Ui_services.storage_get "id-token" in
  Ui_services.storage_set "id-token"
    "x.eyJzdWIiOiJkZGRkZGRkZC1kZGRkLWRkZGQtZGRkZC1kZGRkZGRkZGRkZGQifQ.y";
  let* loaded = A.load_quick_add h.repo in
  check "Quick Add loads for a signed-in user" loaded;
  check "Quick Add creates a draft when existing notes belong to another user"
    (List.mem "insert-blocks" (op_names ()));
  Dialogs_state.close_named "quick-add";
  (match previous_token with
   | Some token -> Ui_services.storage_set "id-token" token
   | None -> Ui_services.storage_remove "id-token");
  reset_editor ();
  Js.Promise.resolve ()

let test_quick_add_reuses_current_user_block (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [];
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let current_user = "dddddddd-dddd-dddd-dddd-dddddddddddd" in
  let note id title user children =
    let author = Option.to_list (Option.map (fun uuid ->
      W.kw "logseq.property/created-by-ref",
      W.Map [ W.kw "block/uuid", W.Uuid uuid; W.kw "block/title", W.String "Author" ]) user) in
    W.Map ([ W.kw "block/uuid", W.Uuid id; W.kw "block/title", W.String title
           ; W.kw "block/children", W.List children ] @ author)
  in
  let moved = ref false in
  let drafts () =
    let nested = note "nested" "Child" (Some current_user) [] in
    let child = note "second" "Second" (Some current_user) [nested] in
    W.List
      ([ note "offline" "Offline" None []
       ; note "quick-note" "My note" (Some current_user) (if !moved then [child] else [])
       ; note "other-note" "Other" (Some "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee") [] ]
       @ if !moved then [] else [child])
  in
  Runtime.worker := Some
    { worker with
      Worker_client.invoke_fn = (fun name args ->
        match name, args with
        | "thread-api/get-case-page", [ _; W.String "Quick add" ] ->
            Js.Promise.resolve
              (W.Map [ W.kw "block/uuid", W.Uuid "quick-page"; W.kw "block/title", W.String "Quick add" ])
        | "thread-api/get-page-blocks-tree", [ _; W.Uuid "quick-page"; _ ] ->
            Js.Promise.resolve (drafts ())
        | "thread-api/get-journal-page-by-day", _ ->
            Js.Promise.resolve
              (W.Map [ W.kw "block/uuid", W.Uuid "today"; W.kw "block/title", W.String "Today" ])
        | "thread-api/get-page-blocks-tree", [ _; W.Uuid "today"; _ ] -> Js.Promise.resolve (W.List [])
        | "thread-api/apply-outliner-ops", [_; W.Array [op]; _]
          when op = Ops.move_blocks_bottom ["second"] "quick-note" ->
            moved := true;
            worker.Worker_client.invoke_fn name args
        | _ -> worker.Worker_client.invoke_fn name args)
    };
  let previous_token = Ui_services.storage_get "id-token" in
  Ui_services.storage_set "id-token"
    "x.eyJzdWIiOiJkZGRkZGRkZC1kZGRkLWRkZGQtZGRkZC1kZGRkZGRkZGRkZGQifQ.y";
  let inserts_before = List.length (List.filter (fun name -> name = "insert-blocks") (op_names ())) in
  let* loaded = A.load_quick_add h.repo in
  let inserts_after = List.length (List.filter (fun name -> name = "insert-blocks") (op_names ())) in
  check "Quick Add loads for a signed-in user with an existing draft" loaded;
  check "Quick Add reuses an existing block created by the current user"
    (inserts_after = inserts_before);
  let draft_ids () =
    List.filter_map (fun b -> b.Model.block_uuid) (Quick_add_state.value ()).blocks
  in
  check "signed-in Quick Add retains unowned drafts and skips other authors"
    (draft_ids () = [ "offline"; "quick-note"; "second" ]);
  let* () = Quick_add_state.refresh () in
  check "refresh keeps other authors' notes out of Quick Add"
    (draft_ids () = [ "offline"; "quick-note"; "second" ]);
  let* focused = wait_for_quick_add h "second" in
  check "Quick Add focuses the last draft before selecting it" focused;
  reset_editor ();
  A.select_single_in ~scope:"quick-add" "second";
  S.set (fun st -> { st with S.selected = S.String_set.add "nested" st.S.selected });
  A.indent_or_outdent ~indent:true;
  let* () = settle h 40 in
  check "Tab moves a selected subtree under the previous visible draft"
    (!moved && draft_ids () = [ "offline"; "quick-note" ]);
  A.quick_add_blocks_to_today ();
  let rec wait_for_submission remaining =
    if not (Dialogs_state.is_open "quick-add") || remaining = 0 then Js.Promise.resolve ()
    else let* () = h.wait_ms 10 in wait_for_submission (remaining - 1)
  in
  let* () = wait_for_submission 40 in
  check "submission moves the unowned draft and the visible parent with its child"
    (not (Dialogs_state.is_open "quick-add")
     && List.mem (Ops.move_blocks ["offline"; "quick-note"] "today" ~sibling:false) !ops);
  (match previous_token with
   | Some token -> Ui_services.storage_set "id-token" token
   | None -> Ui_services.storage_remove "id-token");
  reset_editor ();
  Js.Promise.resolve ()

let test_quick_add_pending_indent (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [];
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker and previous = Quick_add_state.value () in
  let parent = Test_check.block "qa-parent" "Parent" in
  let note = "qa-note" in
  let nested = ref false and saved = ref "Note" in
  let tree () =
    let child = Test_check.block note !saved in
    if !nested then [{ parent with Model.block_children = [child] }]
    else [parent; child] in
  let displayed_nested () =
    match (Quick_add_state.value ()).blocks with
    | [{ Model.block_children = [child]; _ }] -> child.block_uuid = Some note
    | _ -> false in
  Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/get-page-blocks-tree", [_; W.Uuid "qa-page"; _] ->
        Js.Promise.resolve (W.List (List.map block_w (tree ())))
    | "thread-api/apply-outliner-ops", [_; W.Array [op]; _] ->
        (match op with
         | W.Array [W.Keyword "save-block"; W.Array (block :: _)] ->
             saved := Option.get (W.map_get_string block "block/title")
         | W.Array [W.Keyword ("indent-outdent-blocks" | "move-blocks"); _] ->
             let indent = op = Ops.move_blocks_bottom [note] "qa-parent" in
             (* The text save has settled but the worker has not moved the
                row yet. The visible draft must already show its new parent. *)
             nested := indent;
             check "Quick Add keeps the optimistic hierarchy through the text save"
               (displayed_nested () = !nested)
         | _ -> ());
        worker.Worker_client.invoke_fn name args
    | _ -> worker.Worker_client.invoke_fn name args)};
  A.quick_add_open_dialog "qa-page" (tree ());
  let* focused = wait_for_quick_add h note in
  check "Quick Add focuses the note before indenting it" focused;
  let move ~shift text =
    Editor_keys.apply_input note (EI.Insert text);
    Editor_keys.apply_input note (EI.Key (EM.key_ev ~shift "Tab", false));
    let* () = settle h 40 in
    check "Quick Add reconciles the moved row and retains the editor"
      (displayed_nested () = not shift && !nested = not shift &&
       S.editing_uuid () = Some note && (editing_now ()).S.buffer = !saved);
    Js.Promise.resolve () in
  let* () = move ~shift:false "a" in
  let* () = move ~shift:true "b" in
  check "Quick Add persists pending input before both moves"
    (op_names () = ["save-block"; "move-blocks"; "save-block"; "indent-outdent-blocks"]);
  Editor_keys.apply_input note (EI.Insert "c");
  let* () = Ops.flush_pending_save () in
  check "An ordinary text save still refreshes the Quick Add draft"
    (match (Quick_add_state.value ()).blocks with
     | [_; child] -> child.Model.block_title = "Noteabc"
     | _ -> false);
  Dialogs_state.close_named "quick-add";
  let* () = settle h 40 in
  check "closing Quick Add retires its overlay-owned editor" (S.editing () = None);
  reset_editor ();
  Quick_add_state.set (fun _ -> previous);
  Runtime.worker := Some worker;
  Js.Promise.resolve ()

let test_page_icon_refresh (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [];
  let previous_worker = !Runtime.worker in
  let response = ref (Ok (Some (W.Map
    [W.String "type", W.String "emoji"; W.String "id", W.String "100"]))) in
  Runtime.worker := Some
    { Worker_client.invoke_fn = (fun name args ->
        if name="thread-api/get-case-page" then
          match !response with
          | Error () -> h.reject_promise "page icon read failed"
          | Ok icon -> Js.Promise.resolve (W.Map
              ([W.kw "block/uuid",W.Uuid "p"; W.kw "block/title",W.String "p"]
               @ Option.to_list (Option.map (fun icon -> W.kw "logseq.property/icon",icon) icon)))
        else Js.Promise.resolve (if owned_call name then worker_handler h name args
                                 else h.base_handler name args))
    ; on_message=(fun _ _ -> ())
    ; dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  let rec run = function
    | [] -> Runtime.worker := previous_worker; Js.Promise.resolve ()
    | (value, expected) :: rest ->
        response := value;
        let* () = Ops.refresh_page () in
        check "Page refresh publishes authoritative own icons and preserves them on failed reads"
          (Option.bind (h.snapshot ()).Model.route_page (fun p -> p.Model.page_icon)=expected);
        run rest in
  run [!response, Some (Node_icon.emoji "100");
       Error (), Some (Node_icon.emoji "100"); Ok None, None]

let test_journal_property_refresh (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  let saved = h.snapshot () in
  let note = "journal-task" in
  let day =
    { (Test_check.page [Test_check.block note "Plan"]) with
      Model.page_uuid = Some "journal-day"; page_journal_day = Some 20261004 } in
  Runtime.send (Action.Navigate_to Model.Journals);
  Runtime.send (Action.Journals_loaded [day]);
  set_editing ~uuid:note ~buffer:"Plan" ~base:"Plan" ~caret:2;
  let refresh = Runtime.hooks.refresh_property_areas_affected in
  let side = Runtime.hooks.refresh_journal_side in
  let properties = ref [] and refs = ref 0 in
  Runtime.hooks.refresh_property_areas_affected <- (fun keys ->
    properties := keys :: !properties;
    Ui_task.resolve ());
  Runtime.hooks.refresh_journal_side <- (fun _ -> incr refs);
  let keys prop = [W.Array [W.kw "attr"; W.kw prop];
                   W.Array [W.kw "display-properties"; W.Uuid note]] in
  let publish rev prop =
    let block = W.Map [W.kw "block/uuid", W.Uuid note; W.kw "block/title", W.String "Plan";
                       W.kw prop, W.Map [W.kw "db/id", W.Int rev]] in
    let delta = W.Map [W.kw "rev", W.Int rev; W.kw "blocks", W.Map [W.Uuid note, block];
                       W.kw "deleted", W.Map []; W.kw "children", W.Map [];
                       W.kw "affected-keys", W.Array (keys prop)] in
    Ops.refresh_route_via_delta (Some (W.Map [W.kw "delta", delta])) in
  let status = "logseq.property/status" and priority = "logseq.property/priority" in
  let* () = publish 1 status in
  check "Journal TODO status refresh starts when the edit is published"
    (!properties = [keys status]);
  let* () = publish 2 priority in
  check "Journal priority refresh does not wait behind a previous edit"
    (!properties = [keys priority; keys status]);
  eqi "Journal references stay off the edit path" 0 !refs;
  Runtime.hooks.refresh_property_areas_affected <- refresh;
  Runtime.hooks.refresh_journal_side <- side;
  reset_editor ();
  h.restore saved;
  Js.Promise.resolve ()

let test_journal_batch_page_fields (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  let saved = h.snapshot () and previous_worker = !Runtime.worker in
  let uuid = "journal-batch-page" in
  let note = "journal-batch-note" in
  let day =
    { (Test_check.page [Test_check.block note "Initial"]) with
      Model.page_uuid = Some uuid; page_journal_day = Some 20261004 } in
  Runtime.send (Action.Navigate_to Model.Journals);
  Runtime.send (Action.Journals_loaded [day]);
  let field_reads = ref 0 in
  let icon = W.Map [W.String "type", W.String "emoji"; W.String "id", W.String "100"] in
  Runtime.worker := Some
    { Worker_client.invoke_fn = (fun name args ->
        match name, args with
        | "thread-api/get-case-page", [_; W.Uuid page] when page = uuid ->
            incr field_reads;
            Js.Promise.resolve (W.Map [W.kw "logseq.property/icon", icon])
        | "thread-api/get-page-route-info", [_; W.Uuid page] when page = uuid ->
            Js.Promise.resolve (W.Map [W.kw "recycled?", W.Bool false])
        | _ -> Js.Promise.resolve (h.base_handler name args))
    ; on_message = (fun _ _ -> ())
    ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  let canon id title =
    W.Uuid id, W.Map [W.kw "block/uuid", W.Uuid id; W.kw "block/title", W.String title] in
  let delta rev title =
    W.Map [W.kw "rev", W.Int rev; W.kw "blocks", W.Map [canon uuid "Journal"; canon note title];
      W.kw "deleted", W.Map []; W.kw "children", W.Map []] in
  let* applied = Ops.splice_journals [delta 1 "First"; delta 2 "Second"] in
  let journals = (h.snapshot ()).Model.journals in
  Runtime.worker := previous_worker;
  h.restore saved;
  eqi "A journal delta batch reads its page fields once" 1 !field_reads;
  check "A journal delta batch publishes the final block content and page fields"
    (applied && match List.find_opt (fun page -> page.Model.page_uuid = Some uuid) journals with
     | Some page -> Test_check.titles page = ["Second"] && page.page_icon = Some (Node_icon.emoji "100")
     | None -> false);
  Js.Promise.resolve ()

let test_selection_direction (h : host) =
  stage_page h
    [ Test_check.block "b1" "first"; Test_check.block "b2" "anchor";
      Test_check.block "b3" "third" ];
  reset_editor ();
  A.select_single_in ~scope:"main" "b2";
  List.iter
    (fun (up, expected) ->
      A.extend_selection up;
      check "reversing selection contracts toward its anchor"
        (S.String_set.equal (S.selected ()) (S.String_set.of_list expected)
         && S.anchor () = Some "b2"))
    [ false, [ "b2"; "b3" ]; true, [ "b2" ];
      true, [ "b1"; "b2" ]; false, [ "b2" ] ];
  reset_editor ()

let test_selected_open (h : host) =
  let scope = "selected-open-sidebar" in
  let blocks = [ Test_check.block "b1" "first"; Test_check.block "b2" "last" ] in
  let release = S.register_block_source ~scope ~kind:S.Outliner (fun () -> blocks) in
  let enter =
    { Ui_services.x = 0.; y = 0.; shift = false; meta = false; ctrl = false;
      alt = false; composing = false; key = Some "Enter"; key_char = None;
      buttons = 0; button = 0; repeat = false; movement_x = 0.; movement_y = 0.;
      default_prevented = false; target = None; touches = [];
      detail = (fun _ -> None); detail_json = (fun _ -> None);
      clipboard_get = (fun _ -> "");
      clipboard_snapshot = (fun () -> Ui_services.empty_clipboard_snapshot);
      clipboard_set = (fun _ _ -> ()); data_transfer_get = (fun _ -> "");
      files = []; has_files = false; prevent_default = (fun () -> ());
      stop_propagation = (fun () -> ()); stop_immediate = (fun () -> ()) }
  in
  let rec run = function
    | [] -> release (); Js.Promise.resolve ()
    | (name, open_selection, uuid, caret) :: rest ->
        let* () = settle h 40 in
        stage_page h blocks;
        install_worker ~repo:h.repo h;
        reset_editor ();
        S.set (fun st -> { st with S.selection_scope = scope;
          selected = S.String_set.of_list [ "b1"; "b2" ]; anchor = Some "b1" });
        open_selection ();
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check (name ^ " opens the selected endpoint in its scope")
          (match S.editing () with
           | Some e -> e.S.uuid = uuid && e.scope = scope && e.model.EM.caret = caret
           | None -> false);
        reset_editor ();
        run rest
  in
  let* () = run [ "Enter", (fun () -> Editor_keys.on_normal_key enter), "b2", 4;
        "Left", (fun () -> Editor_keys.dispatch_command "editor/left"), "b1", 0;
        "Right", (fun () -> Editor_keys.dispatch_command "editor/right"), "b2", 4 ] in
  stage_page h [];
  reset_editor ();
  Runtime.send Action.Title_edit_done;
  let page = Option.get (h.snapshot ()).Model.route_page in
  let uuid = Option.get page.Model.page_uuid in
  A.select_single_in ~scope:"main" uuid;
  Editor_keys.on_normal_key enter;
  check "Enter on a selected page title resumes title editing, not block editing"
    ((h.snapshot ()).Model.editing_title && S.editing () = None);
  Runtime.send Action.Title_edit_done;
  reset_editor ();
  Editor_keys.on_normal_key enter;
  check "Enter without selection does not start title editing"
    (not (h.snapshot ()).Model.editing_title);
  let journal = {page with Model.page_journal_day = Some 20260101} in
  h.stage (Some journal);
  Runtime.send (Action.Page_loaded journal);
  A.select_single_in ~scope:"main" uuid;
  Editor_keys.on_normal_key enter;
  check "Protected journal titles do not enter title editing"
    (not (h.snapshot ()).Model.editing_title);
  reset_editor ();
  Js.Promise.resolve ()

let test_toggle_open_blocks (h : host) =
  let parent = Test_check.block ~children:[Test_check.block "child" "child"] "parent" "parent" in
  stage_page h [parent];
  reset_editor ();
  install_worker ~repo:h.repo h;
  S.set_collapsed "parent" true;
  A.toggle_open_blocks ();
  let* () = settle h 40 in
  check "Toggle open blocks expands a manually collapsed parent"
    (not (S.effective_collapsed parent));
  A.toggle_open_blocks ();
  let* () = settle h 40 in
  check "Toggle open blocks collapses the expanded parent again"
    (S.effective_collapsed parent);
  reset_editor ();
  Js.Promise.resolve ()

let test_scoped_collapse_commands (h : host) =
  let scope = "collapse-sidebar" in
  let uuid = "collapse-target" in
  let other = "collapse-other" in
  let projected = List.map (fun id ->
      let block = Test_check.block
          ~children:[ Test_check.block (id ^ "-child") "child" ] id id in
      { block with Model.block_default_collapsed = true })
      [ uuid; other ] in
  let unregister = S.register_block_source ~scope ~kind:S.Outliner (fun () -> projected) in
  let rec run = function
    | [] ->
        unregister ();
        reset_editor ();
        Js.Promise.resolve ()
    | (name, command, editing, before, want, db_before) :: rest ->
        let* () = settle h 40 in
        stage_page h [ Test_check.block uuid uuid; Test_check.block other other ];
        reset_editor ();
        install_worker ~repo:h.repo h;
        let complete_read = ref (fun () -> ()) in
        Option.iter (fun collapsed ->
          S.set (fun st -> { st with S.collapsed =
            (if collapsed = Some true then S.String_set.empty else S.String_set.singleton uuid) });
          let worker = Option.get !Runtime.worker in
          let selector = ref "" in
          let pending = Js.Promise.make (fun ~resolve ~reject:_ ->
            complete_read := (fun () -> resolve
              (match collapsed with
               | Some collapsed -> W.Map [W.Keyword "block/collapsed?", W.Bool collapsed]
               | None when !selector = "[:block/collapsed?]" -> W.Nil
               | None -> W.Map [W.Keyword "db/id", W.Int 1]) [@u])) in
          Runtime.worker := Some { worker with Worker_client.invoke_fn =
            (fun name args ->
              match name, args with
              | "thread-api/pull",
                [W.String repo; W.String selected; W.Array [W.Keyword "block/uuid"; W.Uuid id]]
                when repo = h.repo && id = uuid -> selector := selected; pending
              | _ -> worker.Worker_client.invoke_fn name args) }) db_before;
        List.iter (fun id ->
          S.set_collapsed ~scope:"main" id (not before);
          S.set_collapsed ~scope id (if id = uuid then before else want)) [ uuid; other ];
        A.select_single_in ~scope uuid;
        if editing then
          S.set (fun st -> { st with S.editing = Some
            (S.mk_editing ~uuid ~buffer:uuid ~base:uuid ~scope ()) })
        else
          S.set (fun st -> { st with S.selected = S.String_set.of_list [ uuid; other ] });
        (if command = "Meta+;" then
           Editor_keys.apply_input uuid
             (EI.Key ({ (EM.key_ev ";") with meta = true }, false))
         else Editor_keys.dispatch_command command);
        let* () = match db_before with
          | None -> Js.Promise.resolve ()
          | Some _ ->
              let* () = h.wait_ms 25 in
              check (name ^ " waits for persisted state before writing") (!ops = []);
              !complete_read ();
              Js.Promise.resolve ()
        in
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check (name ^ " applies to its projection without changing the main override")
          (S.is_collapsed_in ~scope uuid = want
           && S.is_collapsed_in ~scope other = want
           && S.is_collapsed_in ~scope:"main" uuid = not before
           && S.is_collapsed_in ~scope:"main" other = not before);
        check (name ^ " preserves the entity collapse persistence intent")
          (List.for_all (fun id -> List.mem (Ops.collapse_expand [ id, want ]) !ops)
             (if editing then [uuid] else [uuid; other]));
        reset_editor ();
        run rest
  in
  run [ "selected toggle", "editor/toggle-block-children", false, false, false, Some (Some true);
        "editing toggle", "editor/toggle-block-children", true, true, true, Some (Some false);
        "editing Meta+;", "Meta+;", true, false, true, Some (Some false);
        "editing absent collapse flag", "Meta+;", true, false, true, Some None;
        "selected collapse", "editor/collapse-block-children", false, false, true, None;
        "selected expand", "editor/expand-block-children", false, true, false, None ]

let test_indent_selected_descendant (h : host) =
  let* () = settle h 40 in
  let first = Test_check.block "first" "First" in
  let last = Test_check.block "last" "Last" in
  let parent = Test_check.block ~children:[first; last] "parent" "Parent" in
  stage_page h [Test_check.block "target" "Target"; parent];
  install_worker ~repo:h.repo h;
  reset_editor ();
  A.select_single_in ~scope:"main" "parent";
  S.set (fun st -> {st with S.selected = S.String_set.add "last" st.S.selected});
  A.indent_or_outdent ~indent:true;
  check "Indenting a parent and its selected descendant leaves ancestry to the worker"
    (match (Option.get !Runtime.current_page).Model.page_blocks with
     | [_; current] -> current = parent
     | _ -> false);
  let* () = settle h 40 in
  check "The worker receives the entire selection in document order"
    (List.mem (Ops.indent_outdent ~logical:false ["parent"; "last"] true) !ops);
  A.clear_selection ();
  reset_editor ();
  Js.Promise.resolve ()

let test_scoped_indent_target (h : host) =
  let* () = settle h 40 in
  let main = Test_check.block "main-parent" "main" in
  let target = Test_check.block "local-parent" "local" in
  let current = Test_check.block "local-child" "current" in
  stage_page h [ main; Test_check.block "main-other" "other" ];
  install_worker ~repo:h.repo h;
  reset_editor ();
  let release =
    S.register_block_source ~scope:"indent-test" ~kind:S.Outliner (fun () -> [ target; current; Test_check.block "next" "next" ])
  in
  S.set_collapsed ~scope:"indent-test" "main-parent" true;
  S.set_collapsed ~scope:"indent-test" "local-parent" true;
  S.set_collapsed ~scope:"indent-test" "local-child" true;
  A.select_single_in ~scope:"indent-test" "local-child";
  S.set (fun st -> { st with S.selected = S.String_set.add "next" st.S.selected });
  A.indent_or_outdent ~indent:true;
  check "indent preserves the fold of a sibling moving with the selection"
    (S.is_collapsed_in ~scope:"indent-test" "local-child");
  check "indent reveals its scoped target and preserves unrelated collapse"
    (not (S.is_collapsed_in ~scope:"indent-test" "local-parent")
     && S.is_collapsed_in ~scope:"indent-test" "main-parent");
  let* () = settle h 40 in
  release ();
  S.set_collapsed ~scope:"indent-test" "main-parent" false;
  S.set_collapsed ~scope:"indent-test" "local-child" false;
  S.set_collapsed ~scope:"indent-test" "local-parent" false;
  reset_editor ();
  Js.Promise.resolve ()

let test_move_block_chord (h : host) =
  let mac = Ui_services.env_is_mac () in
  let cases = List.concat_map (fun (meta, alt, moves) ->
      List.concat_map (fun editing -> List.map (fun up ->
          meta, alt, moves, editing, up) [ true; false ]) [ true; false ])
      [ true, false, mac; false, true, not mac;
        true, true, false; false, false, false ] in
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | (meta, alt, moves, editing, up) :: rest ->
        let* () = settle h 40 in
        stage_page h [ Test_check.block "b1" "first";
                      Test_check.block "b2" "middle"; Test_check.block "b3" "last" ];
        reset_editor ();
        install_worker ~repo:h.repo h;
        let before_move = !S.before_row_move and retained = ref None in
        S.before_row_move := (fun ~scope uuid ->
          retained := Some (scope, uuid, Option.map snd (S.find_parent_in_scope ~scope uuid)));
        let key = if up then "ArrowUp" else "ArrowDown" in
        if editing then (
          set_editing ~uuid:"b2" ~buffer:"middle" ~caret:3 ~base:"middle";
          Editor_keys.apply_input "b2" (EI.Key
            ({ (EM.key_ev key) with shift = true; meta; alt }, false)))
        else (
          A.select_single_in ~scope:"main" "b2";
          Editor_keys.on_normal_key
            { Ui_services.x = 0.; y = 0.; shift = true; meta; ctrl = false; alt;
              composing = false; key = Some key; key_char = None;
              buttons = 0; button = 0; repeat = false; movement_x = 0.; movement_y = 0.;
              default_prevented = false; target = None; touches = [];
              detail = (fun _ -> None); detail_json = (fun _ -> None);
              clipboard_get = (fun _ -> "");
              clipboard_snapshot = (fun () -> Ui_services.empty_clipboard_snapshot);
              clipboard_set = (fun _ _ -> ()); data_transfer_get = (fun _ -> "");
              files = []; has_files = false; prevent_default = (fun () -> ());
              stop_propagation = (fun () -> ()); stop_immediate = (fun () -> ()) });
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        S.before_row_move := before_move;
        check "a move retains the original row before its position changes"
          (!retained = if moves then Some ("main", "b2", Some 1) else None);
        let expected_move = moves in
        check (Printf.sprintf "move chord mac=%b meta=%b alt=%b editing=%b up=%b"
            mac meta alt editing up)
          (List.mem (Ops.move_up_down [ "b2" ] up) !ops = expected_move);
        reset_editor ();
        run rest
  in
  let* () = run cases in
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "first";
                Test_check.block "b2" "middle"; Test_check.block "b3" "last" ];
  reset_editor ();
  install_worker ~repo:h.repo h;
  set_editing ~uuid:"b2" ~buffer:"middle" ~caret:3 ~base:"middle";
  let prevented = ref false and stopped = ref false in
  Editor_keys.on_global_key
    { Ui_services.x = 0.; y = 0.; shift = true; meta = mac; ctrl = false;
      alt = not mac; composing = false; key = Some "ArrowUp"; key_char = None;
      buttons = 0; button = 0; repeat = false; movement_x = 0.; movement_y = 0.;
      default_prevented = false; target = None; touches = [];
      detail = (fun _ -> None); detail_json = (fun _ -> None);
      clipboard_get = (fun _ -> "");
      clipboard_snapshot = (fun () -> Ui_services.empty_clipboard_snapshot);
      clipboard_set = (fun _ _ -> ()); data_transfer_get = (fun _ -> "");
      files = []; has_files = false;
      prevent_default = (fun () -> prevented := true);
      stop_propagation = (fun () -> ());
      stop_immediate = (fun () -> stopped := true) };
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "capture-phase move chord dispatches while editing"
    (!prevented && !stopped && List.mem (Ops.move_up_down [ "b2" ] true) !ops);
  reset_editor ();
  Js.Promise.resolve ()

let test_platform_delete (h : host) =
  let mac = Ui_services.env_is_mac () in
  let primary = EM.key_ev ~meta:mac ~ctrl:(not mac) "Backspace" in
  let source = "one two" in
  let cases =
    [ "primary", primary, 7, None, false,
        (if mac then "" else "one "), (if mac then 0 else 4);
      "visual line", primary, 7, None, true, "one ", 4;
      "selection", primary, 6, Some 1, false, "oo", 1;
      "primary at start", primary, 0, None, false, source, 0;
      "shift at start", EM.key_ev ~shift:true "Backspace", 0, None, false, source, 0;
      "alternate at start", EM.key_ev ~ctrl:mac ~meta:(not mac) "Backspace",
        0, None, false, source, 0 ]
    @ (if mac then [] else
        [ "forward word", EM.key_ev ~ctrl:true "Delete", 0, None, false, " two", 0 ])
  in
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | (name, key, caret, anchor, wrapped, expected, expected_caret) :: rest ->
        let* () = settle h 40 in
        stage_page h [ Test_check.block "b1" "previous";
          Test_check.block "b2" source; Test_check.block "b3" "next" ];
        set_editing ~uuid:"b2" ~buffer:source ~caret ~base:source;
        S.set (fun st -> { st with S.editing = Option.map (fun e ->
          let model = match anchor with None -> e.S.model
            | Some anchor -> EM.select e.S.model ~anchor ~focus:caret in
          let model = if wrapped then EM.set_lines model [ 0, 4; 4, 7 ] else model in
          { e with S.model }) st.S.editing });
        install_worker ~repo:h.repo h;
        Editor_keys.apply_input "b2" (EI.Key (key, false));
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check ("platform deletion: " ^ name)
          ((match S.editing () with
            | Some e -> e.S.uuid = "b2" && e.S.buffer = expected
                && e.S.model.EM.caret = expected_caret
                && not (EM.has_selection e.S.model)
            | None -> false)
           && Option.is_some (S.find "b1") && Option.is_some (S.find "b3")
           && not (List.mem "delete-blocks" (op_names ())));
        reset_editor ();
        run rest
  in run cases

let test_ctrl_shift_vertical_arrows (_h : host) =
  List.iter (fun key ->
      let original = EM.key_ev ~shift:true ~ctrl:true key in
      let normalized = Editor_keys.normalize_nonmac_key original in
      check ("ctrl+shift " ^ key ^ " uses text vertical movement on Linux")
        (normalized.EM.shift && not normalized.EM.ctrl
         && not normalized.EM.alt && not normalized.EM.meta
         && normalized.EM.key = key))
    [ "ArrowUp"; "ArrowDown" ];
  Js.Promise.resolve ()

let test_text_selection_arrows (h : host) =
  let cases = List.concat_map (fun source ->
    List.concat_map (fun up -> List.map (fun reverse -> source, up, reverse)
        [ false; true ]) [ true; false ]) [ "abcd"; "ab\ncd\nef" ] in
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | (source, up, reverse) :: rest ->
        let* () = settle h 40 in
        stage_page h [ Test_check.block "b1" "previous";
          Test_check.block "b2" source; Test_check.block "b3" "next" ];
        let lo, hi = if source = "abcd" then 1, 3 else 3, 4 in
        let anchor, caret = if reverse then hi, lo else lo, hi in
        set_editing ~uuid:"b2" ~buffer:source ~caret ~base:source;
        S.set (fun st -> { st with S.editing = Option.map (fun e ->
          { e with S.model = EM.select e.S.model ~anchor ~focus:caret }) st.S.editing });
        install_worker ~repo:h.repo h;
        Editor_keys.apply_input "b2"
          (EI.Key (EM.key_ev (if up then "ArrowUp" else "ArrowDown"), false));
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check (Printf.sprintf "text selection collapses before navigation up=%b reverse=%b" up reverse)
          (match S.editing () with
           | Some e -> e.S.uuid = "b2" && e.S.scope = "main" && e.S.buffer = source
               && e.S.model.EM.caret = (if up then lo else hi)
               && not (EM.has_selection e.S.model)
           | None -> false);
        reset_editor ();
        run rest
  in
  let* () = run cases in
  let source = "Selected café — 東京 reference text." in
  let uuid = "a0b9c507-0ce3-406f-9631-624eb81c3e56" in
  let reference_body = "[[" ^ uuid in
  let expected = reference_body ^ "]]" in
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" source ];
  set_editing ~uuid:"b1" ~buffer:source ~caret:(String.length source) ~base:source;
  S.set (fun st ->
      { st with S.editing = Option.map (fun e ->
          { e with S.model = EM.select e.S.model ~anchor:0
              ~focus:(String.length source) }) st.S.editing });
  install_worker ~repo:h.repo h;
  String.iter
    (fun c -> Editor_keys.apply_input "b1" (EI.Insert (String.make 1 c)))
    reference_body;
  let active = (editing_now ()).S.model in
  check "typing canonical block ref replaces selected text"
    ((editing_now ()).S.buffer = expected);
  check "a completed block ref immediately moves the caret past both closers"
    (active.EM.caret = String.length expected);
  check "typing after completion preserves the block identity"
    ((EM.insert_text active "x").EM.source = expected ^ "x");
  check "the completed block ref stays collapsed"
    (not (List.exists (EM.atomic_expanded active) active.EM.runs));
  check "navigation from the block-ref edge remains atomic"
    ((EM.move active EM.Left ~extend:false).EM.caret = 0);
  check "deletion from the block-ref edge remains atomic"
    ((EM.delete_backward active).EM.source = "");
  let loaded = EM.create expected in
  check "loaded block ref remains collapsed"
    (not (List.exists (EM.atomic_expanded loaded) loaded.EM.runs));
  check "loaded block ref navigation remains atomic"
    ((EM.move loaded EM.Right ~extend:false).EM.caret = String.length expected);
  check "loaded block ref deletion remains atomic"
    ((EM.delete_forward loaded).EM.source = "");
  for _ = 1 to 2 do
    Editor_keys.apply_input "b1" (EI.Insert "]");
    check "typed closers overtake the automatic pair without entering the reference"
      ((editing_now ()).S.buffer = expected
       && (editing_now ()).S.model.EM.caret = String.length expected)
  done;
  Editor_keys.apply_input "b1" (EI.Insert "]");
  check "later closing bracket remains literal"
    ((editing_now ()).S.buffer = expected ^ "]");
  reset_editor ();
  Js.Promise.resolve ()

let test_multi_selection_arrows (h : host) =
  let scope = "multi-selection-sidebar" in
  let blocks = List.map (fun u -> Test_check.block u u)
      [ "before"; "z-first"; "a-last"; "after" ] in
  stage_page h (List.rev blocks);
  reset_editor ();
  let release = S.register_block_source ~scope ~kind:S.Outliner (fun () -> blocks) in
  List.iter (fun (up, anchor) ->
    S.set (fun st -> { st with S.selection_scope = scope;
      selected = S.String_set.of_list [ "z-first"; "a-last" ]; anchor = Some anchor });
    A.move_selection_focus up;
    let expected = if up then "before" else "after" in
    check (Printf.sprintf "multi-selection navigation uses scoped endpoint up=%b anchor=%s" up anchor)
      (S.selected () = S.String_set.singleton expected
       && S.anchor () = Some expected && S.selection_scope () = scope))
    [ true, "z-first"; true, "a-last"; false, "z-first"; false, "a-last" ];
  A.clear_selection ();
  release ()

let test_zoom_structure_boundary (h : host) =
  let saved = h.snapshot () in
  let stage uuid =
    let child = Test_check.block "zoom-child" "" in
    let root = Test_check.block ~children:[ child ] "zoom-root" "root" in
    stage_page h [ root ];
    h.restore { (h.snapshot ()) with Model.route = Model.Block_zoom "zoom-root" };
    reset_editor ();
    install_worker ~repo:h.repo h;
    let buffer = if uuid = "zoom-root" then "root" else "" in
    S.set (fun st -> { st with S.editing = Some
      (S.mk_editing ~uuid ~buffer ~scope:"zoom-zoom-root" ~base:buffer ()) })
  in
  let rec blocked = function
    | [] -> Js.Promise.resolve ()
    | (name, uuid, action) :: rest ->
        stage uuid;
        action ();
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check ("zoom boundary blocks " ^ name) (!ops = []);
        reset_editor ();
        blocked rest
  in
  let* () = blocked
    [ "root indent", "zoom-root", (fun () -> A.indent_or_outdent ~indent:true);
      "root outdent", "zoom-root", (fun () -> A.indent_or_outdent ~indent:false);
      "child outdent", "zoom-child", (fun () -> A.indent_or_outdent ~indent:false);
      "root move", "zoom-root", (fun () -> A.move_blocks_up_down ~uuid:"zoom-root" true) ]
  in
  stage "zoom-child";
  A.split_at_cursor "zoom-child";
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "Enter on an empty zoom child inserts inside the focused root"
    (List.mem "insert-blocks" (op_names ())
     && not (List.mem "indent-outdent-blocks" (op_names ())));
  reset_editor ();
  h.restore saved;
  Js.Promise.resolve ()

(* Native closest returns a shallow row. Only the original hit retains
   the outer container, so asking that row for data-cid loses its scope. *)
let native_drag_event ~scope ~uuid ~content_left ~pending ~buttons ~x ~y =
  let base = Ui_services.dom_body () in
  let container = { base with Ui_services.attr =
      (fun name -> if name = "data-cid" then Some scope else None) } in
  let content = { base with Ui_services.attr =
      (function "data-blockid" -> Some uuid | _ -> None);
    rect = (fun () -> content_left, 0., 200., 24.);
    rect_pending = (fun () -> !pending) } in
  let nested_content = { base with Ui_services.attr =
      (function "data-blockid" -> Some "nested-child" | _ -> None);
    rect = (fun () -> 0., 0., 200., 24.);
    rect_pending = (fun () -> !pending) } in
  let row = { base with Ui_services.closest = (fun _ -> None);
    attr = (function "data-blockid" -> Some uuid | "data-editable" -> Some "true" | _ -> None);
    rect = (fun () -> if !pending then 0., 0., 0., 0. else 0., 0., 200., 24.);
    rect_pending = (fun () -> !pending);
    query = (function ".block-content" -> Some nested_content | _ -> None);
    query_all = (function ".block-content" -> [ nested_content; content ] | _ -> []) } in
  let hit = { base with Ui_services.closest = (function
      | ".ls-block" | ".bullet-container" -> Some row
      | "[data-cid]" -> Some container
      | _ -> None) } in
  { Ui_services.x; y; shift = false; meta = false; ctrl = false;
    alt = false; composing = false; key = None; key_char = None;
    buttons; button = 0; repeat = false; movement_x = 0.; movement_y = 0.;
    default_prevented = false; target = Some hit; touches = [];
    detail = (fun _ -> None); detail_json = (fun _ -> None);
    clipboard_get = (fun _ -> "");
    clipboard_snapshot = (fun () -> Ui_services.empty_clipboard_snapshot);
    clipboard_set = (fun _ _ -> ()); data_transfer_get = (fun _ -> "");
    files = []; has_files = false; prevent_default = (fun () -> ());
    stop_propagation = (fun () -> ()); stop_immediate = (fun () -> ()) }

let test_native_drag_rect_reply (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "rect-target" "target";
                 Test_check.block "rect-source" "source" ];
  reset_editor ();
  Editor_keys.drag_reset ();
  A.select_single_in ~scope:"main" "rect-source";
  Editor_keys.arm_drag (native_drag_event ~scope:"main" ~uuid:"rect-source"
    ~content_left:0. ~pending:(ref false) ~buttons:1 ~x:0. ~y:0.);
  let pending = ref true in
  Editor_keys.on_native_pointermove (native_drag_event ~scope:"main" ~uuid:"rect-target"
    ~content_left:0. ~pending ~buttons:1 ~x:20. ~y:6.);
  check "active drag has no target while row measurement is pending"
    (match S.drag () with Some drag -> drag.S.target = None | None -> false);
  pending := false;
  Editor_keys.on_native_node_rect ();
  check "node-rect reply completes the active preview without another move"
    (match S.drag () with
     | Some { S.target = Some (target, Block_drag.Top); _ } ->
         target.S.scope = "main" && target.S.uuid = "rect-target"
     | _ -> false);
  let top = S.drag () in
  pending := true;
  let move scope x =
    Editor_keys.on_native_pointermove (native_drag_event ~scope ~uuid:"rect-target"
      ~content_left:0. ~pending ~buttons:1 ~x ~y:20.) in
  move "main" 20.;
  move "main" 50.;
  check "remeasuring the same row keeps its indicator visible" (S.drag () = top);
  pending := false;
  Editor_keys.on_native_node_rect ();
  check "a fresh measurement updates the indicator at the latest pointer position"
    (match S.drag () with
     | Some { S.target = Some (_, Block_drag.Nested); _ } -> true
     | _ -> false);
  pending := true;
  move "sidebar" 50.;
  check "another view of the same block cannot reuse the old drop target"
    (match S.drag () with Some drag -> drag.S.target = None | None -> false);
  Editor_keys.drag_cancel ();
  pending := false;
  Editor_keys.on_native_node_rect ();
  check "node-rect reply cannot revive a cancelled drag" (S.drag () = None);
  Editor_keys.drag_reset ();
  Js.Promise.resolve ()

let test_native_drag_release_uses_last_preview (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "release-target" "target";
                 Test_check.block "release-source" "source" ];
  reset_editor ();
  Editor_keys.drag_reset ();
  install_worker ~repo:h.repo h;
  ops := [];
  A.select_single_in ~scope:"main" "release-source";
  Editor_keys.arm_drag (native_drag_event ~scope:"main" ~uuid:"release-source"
    ~content_left:0. ~pending:(ref false) ~buttons:1 ~x:0. ~y:0.);
  let measured = ref false in
  Editor_keys.on_native_pointermove (native_drag_event ~scope:"main" ~uuid:"release-target"
    ~content_left:0. ~pending:measured ~buttons:1 ~x:20. ~y:20.);
  check "sibling drag preview is active before release"
    (match S.drag () with
     | Some { S.target = Some (target, Block_drag.Sibling); _ } ->
         target.S.uuid = "release-target"
     | _ -> false);
  measured := true;
  Editor_keys.on_native_pointerup (native_drag_event ~scope:"main" ~uuid:"release-target"
    ~content_left:0. ~pending:measured ~buttons:0 ~x:20. ~y:20.);
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "release with stale row geometry still drops the last visible preview"
    (!ops = [ Ops.move_blocks [ "release-source" ] "release-target" ~sibling:true ]);
  Editor_keys.drag_reset ();
  reset_editor ();
  Js.Promise.resolve ()

let test_native_drag_zone_uses_content_left (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "content-target" "target";
                 Test_check.block "content-source" "source" ];
  reset_editor ();
  Editor_keys.drag_reset ();
  A.select_single_in ~scope:"main" "content-source";
  Editor_keys.arm_drag (native_drag_event ~scope:"main" ~uuid:"content-source"
    ~content_left:0. ~pending:(ref false) ~buttons:1 ~x:0. ~y:0.);
  let measured = ref true in
  Editor_keys.on_native_pointermove (native_drag_event ~scope:"main" ~uuid:"content-target"
    ~content_left:44. ~pending:measured ~buttons:1 ~x:56. ~y:20.);
  measured := false;
  Editor_keys.on_native_node_rect ();
  check "native drop nesting is measured from block content left"
    (match S.drag () with
     | Some { S.target = Some (target, Block_drag.Sibling); _ } ->
         target.S.uuid = "content-target"
     | _ -> false);
  Editor_keys.drag_reset ();
  reset_editor ();
  Js.Promise.resolve ()

let test_native_drag_scoped_drop (h : host) =
  let* () = settle h 40 in
  let target = Test_check.block "scoped-target" "target" in
  let source = Test_check.block ~children:[Test_check.block "scoped-child" "child"]
      "scoped-source" "source" in
  stage_page h [ Test_check.block "scoped-first" "first"; target;
                 Test_check.block "scoped-next" "next"; source ];
  reset_editor ();
  Editor_keys.drag_reset ();
  let unregister = S.register_block_source ~scope:"sidebar" ~kind:S.Outliner
      (fun () -> [ target; source ]) in
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  Runtime.worker := Some { worker with Worker_client.invoke_fn =
      (fun name args -> if name = "thread-api/get-block-parent" then
          Js.Promise.resolve (W.Map [W.Keyword "block/uuid", W.Uuid "target-page"])
        else worker.Worker_client.invoke_fn name args) };
  A.select_single_in ~scope:"main" "scoped-source";
  Editor_keys.arm_drag (native_drag_event ~scope:"main" ~uuid:"scoped-source"
    ~content_left:0. ~pending:(ref false) ~buttons:1 ~x:0. ~y:0.);
  let move = native_drag_event ~scope:"sidebar" ~uuid:"scoped-target"
      ~content_left:0. ~pending:(ref false) ~buttons:1 ~x:20. ~y:6. in
  Editor_keys.on_native_pointermove move;
  check "duplicate UUID target keeps the sidebar owner and its first-row Top zone"
    (match S.drag () with
     | Some { S.target = Some (owner, Block_drag.Top); _ } ->
         owner.S.scope = "sidebar" && owner.S.uuid = "scoped-target"
     | _ -> false);
  Editor_keys.on_native_pointerup { move with Ui_services.buttons = 0 };
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "scoped release emits the existing Top mutation for the target's parent"
    (!ops = [ Ops.move_blocks_top [ "scoped-source" ] "target-page" ]);
  unregister ();
  Editor_keys.drag_reset ();
  reset_editor ();
  Js.Promise.resolve ()

let drag_target_is scope uuid zone =
  match S.drag () with
  | Some { S.target = Some (owner, actual); _ } ->
      actual = zone && owner.S.scope = scope && owner.S.uuid = uuid
  | _ -> false

let arm_main_drag source =
  A.select_single_in ~scope:"main" source;
  Editor_keys.arm_drag (native_drag_event ~scope:"main" ~uuid:source
    ~content_left:0. ~pending:(ref false) ~buttons:1 ~x:0. ~y:0.)

let finish_native_drop ?(alt = false) h move =
  Editor_keys.on_native_pointerup { move with Ui_services.buttons = 0; alt };
  let* () = h.wait_ms 25 in
  settle h 40

let test_native_drag_inside_embed (h : host) =
  let* () = settle h 40 in
  let inner, _, _ = embed_projection "inner-host" "inner-target" "inner" in
  let parent = Test_check.block ~children:[Test_check.block "first" "first"; inner]
      "outer-target" "outer" in
  let outer = {(Test_check.block "outer-host" "") with
    Model.block_link = Some 2; block_embed_children = [parent]} in
  stage_page h [outer; Test_check.block "source" "source"];
  reset_editor ();
  Editor_keys.drag_reset ();
  let outer_scope = Outliner_projection.embedded_scope ~scope:"main" outer in
  let inner_scope = Outliner_projection.embedded_scope ~scope:outer_scope inner in
  let register scope parent_scope host =
    let displayed = S.rendered_block ~scope:parent_scope host in
    S.register_block_source ~scope ~kind:S.Outliner (fun () -> [displayed]) in
  let unregister_outer = register outer_scope "main" outer in
  let unregister_inner = register inner_scope outer_scope inner in
  install_worker ~repo:h.repo h;
  arm_main_drag "source";
  let move x = native_drag_event ~scope:inner_scope ~uuid:"inner-target"
      ~content_left:42. ~pending:(ref false) ~buttons:1 ~x ~y:6. in
  let preview x zone =
    Editor_keys.on_native_pointermove (move x);
    drag_target_is inner_scope "inner-target" zone in
  check "inside an embed, 50px previews a sibling after the inner host"
    (preview 50. Block_drag.Sibling);
  check "inside an embed, 51px previews a child of the linked block"
    (preview 51. Block_drag.Nested);
  let* () = finish_native_drop h (move 50.) in
  check "release moves the block after the inner host"
    (!ops = [ Ops.move_blocks ["source"] "inner-host" ~sibling:true ]);
  unregister_inner ();
  unregister_outer ();
  Editor_keys.drag_reset ();
  reset_editor ();
  Js.Promise.resolve ()

let test_native_drag_embed_top_pending_release_uses_preview (h : host) =
  let* () = settle h 40 in
  let embed, displayed, embedded_scope =
    embed_projection "pending-embed-host" "pending-embed-target" "embedded target" in
  stage_page h (embed.Model.block_embed_children @
    [Test_check.block "pending-embed-source" "source";
     Test_check.block "pending-embed-previous" "previous"; embed]);
  reset_editor ();
  Editor_keys.drag_reset ();
  let unregister = S.register_block_source ~scope:embedded_scope ~kind:S.Outliner
      (fun () -> [displayed]) in
  install_worker ~repo:h.repo h;
  arm_main_drag "pending-embed-source";
  let measured = ref false in
  let move = native_drag_event ~scope:embedded_scope ~uuid:"pending-embed-target"
      ~content_left:0. ~pending:measured ~buttons:1 ~x:20. ~y:6. in
  Editor_keys.on_native_pointermove move;
  check "embedded top-edge preview stays on the visible row"
    (drag_target_is embedded_scope "pending-embed-target" Block_drag.Sibling);
  measured := true;
  Editor_keys.on_native_pointermove move;
  check "pending measurement keeps the visible embedded preview"
    (drag_target_is embedded_scope "pending-embed-target" Block_drag.Sibling);
  let* () = finish_native_drop h move in
  check "pending release drops after the embed host"
    (!ops = [ Ops.move_blocks [ "pending-embed-source" ] "pending-embed-host" ~sibling:true ]);
  unregister ();
  Editor_keys.drag_reset ();
  reset_editor ();
  Js.Promise.resolve ()

let test_native_drag_embed_top_pending_ignores_other_row_preview (h : host) =
  let* () = settle h 40 in
  let embed, displayed, embedded_scope =
    embed_projection "other-row-embed-host" "other-row-embed-target" "embedded target" in
  stage_page h [ Test_check.block "other-row-first" "first";
                 Test_check.block "other-row-previous" "previous"; embed;
                 Test_check.block "other-row-source" "source" ];
  reset_editor ();
  Editor_keys.drag_reset ();
  let unregister = S.register_block_source ~scope:embedded_scope ~kind:S.Outliner
      (fun () -> [displayed]) in
  install_worker ~repo:h.repo h;
  arm_main_drag "other-row-source";
  Editor_keys.on_native_pointermove (native_drag_event ~scope:"main" ~uuid:"other-row-previous"
    ~content_left:0. ~pending:(ref false) ~buttons:1 ~x:20. ~y:20.);
  check "ordinary row owns the initial preview"
    (drag_target_is "main" "other-row-previous" Block_drag.Sibling);
  Editor_keys.on_native_pointermove (native_drag_event ~scope:embedded_scope ~uuid:"other-row-embed-target"
    ~content_left:0. ~pending:(ref true) ~buttons:1 ~x:20. ~y:6.);
  check "pending measurement cannot reuse another row's preview"
    (match S.drag () with
     | Some drag -> drag.S.target = None
     | None -> false);
  unregister ();
  Editor_keys.drag_reset ();
  reset_editor ();
  Js.Promise.resolve ()

let drag_journal uuid date blocks =
  {(Test_check.page blocks) with Model.page_uuid = Some uuid; page_journal_day = Some date}

let test_native_drag_embed_top_journal_day_boundary (h : host) =
  let* () = settle h 40 in
  let saved = h.snapshot () and previous_worker = !Runtime.worker in
  let embed, displayed, embedded_scope =
    embed_projection "journal-embed-host" "journal-embed-target" "embedded target" in
  let first = drag_journal "journal-day-one" 20261005
      [ Test_check.block "journal-previous-day-tail" "previous day" ] in
  let second = drag_journal "journal-day-two" 20261004
      [ embed; Test_check.block "journal-embed-source" "source" ] in
  Runtime.send (Action.Navigate_to Model.Journals);
  Runtime.send (Action.Journals_loaded [first; second]);
  reset_editor ();
  Editor_keys.drag_reset ();
  let unregister = S.register_block_source ~scope:embedded_scope ~kind:S.Outliner
      (fun () -> [displayed]) in
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  Runtime.worker := Some { worker with Worker_client.invoke_fn =
    (fun name args ->
      if name = "thread-api/get-block-parent" && args = [W.String h.repo; W.Uuid "journal-embed-host"] then
        Js.Promise.resolve (W.Map [W.Keyword "block/uuid", W.Uuid "journal-day-two"])
      else worker.Worker_client.invoke_fn name args) };
  arm_main_drag "journal-embed-source";
  let move = native_drag_event ~scope:embedded_scope ~uuid:"journal-embed-target"
      ~content_left:0. ~pending:(ref false) ~buttons:1 ~x:20. ~y:6. in
  Editor_keys.on_native_pointermove move;
  check "first embedded root of a journal day targets the host top, not the prior day"
    (drag_target_is embedded_scope "journal-embed-target" Block_drag.Top);
  let* () = finish_native_drop h move in
  check "journal boundary release inserts at the top of the embed host's day"
    (!ops = [ Ops.move_blocks_top [ "journal-embed-source" ] "journal-day-two" ]);
  unregister ();
  Editor_keys.drag_reset ();
  reset_editor ();
  Runtime.worker := previous_worker;
  h.restore saved;
  Js.Promise.resolve ()

let test_native_drag_embed_top_journal_copy_does_not_shadow_host (h : host) ~nested =
  let* () = settle h 40 in
  let saved = h.snapshot () in
  let embedded_target = Test_check.block "journal-copy-target" "embedded target" in
  let real_host = {(Test_check.block "journal-copy-host" "") with
    Model.block_link = Some 1; block_embed_children = [embedded_target]} in
  let shadow_copy = {real_host with
    Model.block_original = Some ("journal-shadow-embed", "main")} in
  let shadow_embed = {(Test_check.block "journal-shadow-embed" "") with
    Model.block_link = Some 2; block_embed_children = [shadow_copy]} in
  let displayed = S.rendered_block ~scope:"main" real_host in
  let embedded_scope = Outliner_projection.embedded_scope ~scope:"main" real_host in
  let first = drag_journal "journal-copy-day-one" 20261005 [shadow_embed] in
  let siblings = [Test_check.block "journal-copy-previous" "previous"; real_host] in
  let roots = if nested then [Test_check.block ~children:siblings "parent" "parent"]
    else siblings in
  let second = drag_journal "journal-copy-day-two" 20261004
      (roots @ [Test_check.block "journal-copy-source" "source"]) in
  Runtime.send (Action.Navigate_to Model.Journals);
  Runtime.send (Action.Journals_loaded [first; second]);
  reset_editor ();
  Editor_keys.drag_reset ();
  let unregister = S.register_block_source ~scope:embedded_scope ~kind:S.Outliner
      (fun () -> [displayed]) in
  install_worker ~repo:h.repo h;
  arm_main_drag "journal-copy-source";
  let move = native_drag_event ~scope:embedded_scope ~uuid:"journal-copy-target"
      ~content_left:0. ~pending:(ref false) ~buttons:1 ~x:20. ~y:6. in
  Editor_keys.on_native_pointermove move;
  check "an embedded copy in an earlier journal does not shadow the real host"
    (drag_target_is embedded_scope "journal-copy-target" Block_drag.Sibling);
  let* () = finish_native_drop h move in
  check "journal drop inserts after the real host"
    (!ops = [ Ops.move_blocks [ "journal-copy-source" ] "journal-copy-host" ~sibling:true ]);
  unregister ();
  Editor_keys.drag_reset ();
  reset_editor ();
  h.restore saved;
  Js.Promise.resolve ()

let test_native_drag_embed_top_alt_targets_structural_host (h : host) =
  let* () = settle h 40 in
  let first_embed, _, _ =
    embed_projection "alt-first-embed-host" "alt-first-embedded" "first embedded" in
  let second_embed, second_displayed, second_scope =
    embed_projection "alt-second-embed-host" "alt-second-embedded" "second embedded" in
  stage_page h [ first_embed; second_embed;
                 Test_check.block "alt-embed-source" "source" ];
  reset_editor ();
  Editor_keys.drag_reset ();
  let unregister = S.register_block_source ~scope:second_scope ~kind:S.Outliner
      (fun () -> [second_displayed]) in
  install_worker ~repo:h.repo h;
  arm_main_drag "alt-embed-source";
  let move = native_drag_event ~scope:second_scope ~uuid:"alt-second-embedded"
      ~content_left:0. ~pending:(ref false) ~buttons:1 ~x:20. ~y:6. in
  Editor_keys.on_native_pointermove move;
  check "Alt-drop highlights the second displayed embed"
    (drag_target_is second_scope "alt-second-embedded" Block_drag.Sibling);
  let* () = finish_native_drop ~alt:true h move in
  check "Alt-drop inserts the reference after the second embed host"
    (match !ops with
     | [ W.Array [ W.Keyword "insert-blocks";
                   W.Array [ _; W.Uuid target; opts ] ] ] ->
         target = "alt-second-embed-host"
         && W.map_get opts "sibling?" = Some (W.Bool true)
     | _ -> false);
  unregister ();
  Editor_keys.drag_reset ();
  reset_editor ();
  Js.Promise.resolve ()

let test_alt_drag_appends_after_last_child (h : host) =
  let* () = settle h 40 in
  let last = Test_check.block "alt-last" "existing child" in
  let parent = Test_check.block ~children:[last] "alt-parent" "parent" in
  stage_page h [parent; Test_check.block "alt-source" "source"];
  reset_editor ();
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  Runtime.worker := Some { worker with Worker_client.invoke_fn =
    (fun name args ->
      match name, args with
      | "thread-api/get-block-sibling",
        [_; W.Array [W.Keyword "block/uuid"; W.Uuid "alt-parent"]; W.Keyword "last-child"] ->
          Js.Promise.resolve (W.Map [W.Keyword "block/uuid", W.Uuid "alt-last"])
      | _ -> worker.Worker_client.invoke_fn name args) };
  A.begin_block_drag ~scope:"main" "alt-source";
  A.drop_dragged_block ~alt:true ~scope:"main" "alt-source" "alt-parent" "nested";
  A.end_block_drag ();
  let* () = h.wait_ms 25 in
  let* () = settle h 40 in
  check "nested Alt-drop appends the reference after the last direct child"
    (match !ops with
     | [ W.Array [ W.Keyword "insert-blocks";
                   W.Array [ _; W.Uuid "alt-last"; opts ] ] ] ->
         W.map_get opts "sibling?" = Some (W.Bool true)
     | _ -> false);
  Runtime.worker := Some worker;
  reset_editor ();
  Js.Promise.resolve ()

let test_drag_selection_state (h : host) =
  let saved = h.snapshot () in
  reset_editor ();
  let blocks =
    [Test_check.block ~children:[Test_check.block "drag-child" "child"] "drag-parent" "parent";
     Test_check.block "drag-other" "other"; Test_check.block "drag-target" "target"] in
  stage_page h blocks;
  A.select_single_in ~scope:"main" "drag-parent";
  S.set (fun st -> {st with S.selected = S.String_set.of_list
    ["drag-parent";"drag-child";"drag-other"]});
  A.begin_block_drag ~scope:"main" "drag-parent";
  check "Dragging captures selected roots without keeping a selection toolbar"
    (A.dragged_block_uuids "drag-parent" = ["drag-parent";"drag-other"]
     && S.String_set.is_empty (S.selected ()));
  check "Captured drag selection still rejects members and their descendants"
    (not (A.can_drop_dragged_block "drag-parent" "drag-other")
     && not (A.can_drop_dragged_block "drag-parent" "drag-child")
     && A.can_drop_dragged_block "drag-parent" "drag-target");
  let revision = (Runtime.model ()).Model.context_revision in
  stage_page h blocks;
  check "Republishing the current outline keeps an active drag valid"
    ((Runtime.model ()).Model.context_revision <> revision
     && A.can_drop_dragged_block "drag-parent" "drag-target");
  stage_page h [Test_check.block "drag-target" "target"];
  check "A refresh that removes the drag source invalidates its drop"
    (not (A.can_drop_dragged_block "drag-parent" "drag-target"));
  A.end_block_drag ();
  A.begin_block_drag ~scope:"main" "missing-drag-source";
  check "A missing drag source cannot fabricate a move or selection"
    (A.dragged_block_uuids "missing-drag-source" = []
     && not (A.can_drop_dragged_block "missing-drag-source" "drag-target")
     && S.String_set.is_empty (S.selected ()));
  A.end_block_drag ();
  reset_editor ();
  h.restore saved;
  Js.Promise.resolve ()

let test_drop_top_owner (h : host) =
  let saved = h.snapshot () in
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | (name, change_origin, accept) :: rest ->
        reset_editor ();
        stage_page h [ Test_check.block "main-only" "unrelated" ];
        let scope = "drop-owner-test" in
        let blocks =
            [ Test_check.block "drop-source" "source";
              Test_check.block "drop-target" "target" ] in
        let unregister = S.register_block_source ~scope ~kind:S.Outliner (fun () -> blocks) in
        A.begin_block_drag ~scope "drop-source";
        check ("Drag ownership does not create a block selection: " ^ name)
          (S.String_set.is_empty (S.selected ())
           && A.dragged_block_uuids "drop-source" = ["drop-source"]);
        install_worker ~repo:h.repo h;
        let release = ref (fun () -> ()) in
        let parent = Js.Promise.make (fun ~resolve ~reject:_ ->
            release := (fun () -> resolve
                (W.Map [ W.Keyword "block/uuid", W.Uuid "sidebar-owner" ]) [@u])) in
        let worker = Option.get !Runtime.worker in
        Runtime.worker := Some { worker with Worker_client.invoke_fn =
          (fun method_name args ->
            if method_name = "thread-api/get-block-parent" then parent
            else worker.Worker_client.invoke_fn method_name args) };
        A.drop_dragged_block ~alt:false ~scope "drop-source" "drop-target" "top";
        let* () = h.wait_ms 25 in
        check ("top drop awaits its target parent: " ^ name) (!ops = []);
        change_origin ();
        !release ();
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check ("top drop preserves target owner and origin: " ^ name)
          (!ops = (if accept then
              [ Ops.move_blocks_top [ "drop-source" ] "sidebar-owner" ] else []));
        A.end_block_drag ();
        check ("Completed or canceled drops leave no source selection: " ^ name)
          (S.String_set.is_empty (S.selected ()));
        unregister ();
        reset_editor ();
        h.restore saved;
        run rest
  in
  run
    [ "current", (fun () -> ()), true;
      "route changed", (fun () ->
          h.restore { (h.snapshot ()) with Model.route = Model.Block_zoom "elsewhere" }), false;
      "graph changed", (fun () ->
          h.restore { (h.snapshot ()) with Model.repo = Some "different-graph" }), false ]

let set_shortcut_test_platform : string -> unit =
  [%mel.raw "platform => { globalThis.navigator.platform = platform }"]

let test_settings_shortcuts (h : host) =
  let saved = h.snapshot () in
  let worker = !Runtime.worker in
  let read_storage = !Keymap_data.read_storage in
  let bindings = ref Keymap_data.Command_map.empty in
  let configure configured =
    bindings := Keymap_data.Command_map.of_list configured;
    Keymap_data.reload_shortcuts ()
  in
  let send ?(ctrl = false) ?(meta = false) ?(alt = false) ?(shift = false)
      ?target key =
    let stopped = ref false in
    let ev = { (popup_key key) with ctrl; meta; alt; shift; target;
      stop_immediate = (fun () -> stopped := true) } in
    Editor_keys.on_global_key ev;
    if not !stopped then Editor_keys.on_keydown ev;
    if not !stopped then
      Option.iter (fun _ ->
        Editor_keys.apply_input "zoom-child"
          (EI.Key (EM.key_ev ~ctrl ~meta ~alt ~shift key, false))) target
  in
  let base = { (Ui_services.dom_body ()) with
    Ui_services.editable = (fun () -> true);
    attr = (function "data-block-id" -> Some "zoom-child" | _ -> None) } in
  let target = { base with Ui_services.closest = (function
    | ".ed-input" | ".ed-input, .CodeMirror, .code-editor" -> Some base
    | _ -> None) } in
  let begin_edit () =
    set_editing ~uuid:"zoom-child" ~buffer:"child" ~caret:5 ~base:"child"
  in
  let zooms = ref 0 in
  let disabled : (string * Keymap_data.shortcut) list =
    [ "ui/toggle-settings", Disabled; "editor/zoom-out", Disabled ] in
  reset_editor ();
  stage_page h
    [ Test_check.block ~children:[ Test_check.block "zoom-child" "child" ] "zoom-root" "root" ];
  h.restore { (h.snapshot ()) with Model.route = Model.Block_zoom "zoom-root" };
  ignore (Fake_worker.install (fun name args ->
    if name = "thread-api/get-block-parent" then (incr zooms; W.Nil)
    else h.base_handler name args));
  Keymap_data.read_storage := (fun () -> !bindings, false, None);
  Fun.protect ~finally:(fun () ->
    reset_editor ();
    Dialogs_state.close_named "settings";
    Editor_keys.cancel_pending_chord ();
    set_shortcut_test_platform "MacIntel";
    Keymap_data.read_storage := read_storage;
    Keymap_data.reload_shortcuts ();
    Runtime.worker := worker;
    h.restore saved)
    (fun () ->
      set_shortcut_test_platform "Linux";
      configure disabled;
      configure [];
      send ~ctrl:true ",";
      check "Ctrl+comma opens Settings outside editing" (Dialogs_state.is_open "settings");
      Dialogs_state.close_named "settings";
      send "t";
      send "s";
      check "The t s binding still opens Settings" (Dialogs_state.is_open "settings");
      Dialogs_state.close_named "settings";
      begin_edit ();
      send ~target ~ctrl:true ",";
      check "Ctrl+comma does not open Settings while editing"
        (not (Dialogs_state.is_open "settings"));
      eqi "Ctrl+comma zooms out while editing" 1 !zooms;
      Dialogs_state.close_named "settings";
      begin_edit ();
      send ~target ~alt:true "ArrowLeft";
      eqi "Alt+Left still zooms out while editing" 2 !zooms;
      configure disabled;
      send ~target ~ctrl:true ",";
      check "Disabled Ctrl+comma does not open Settings while editing"
        (not (Dialogs_state.is_open "settings"));
      eqi "Disabled Ctrl+comma does not zoom out while editing" 2 !zooms;
      reset_editor ();
      send ~ctrl:true ",";
      check "Disabled Ctrl+comma does not open Settings outside editing"
        (not (Dialogs_state.is_open "settings"));
      set_shortcut_test_platform "MacIntel";
      configure disabled;
      send ~meta:true ",";
      check "Disabled Cmd+comma does not open Settings" (not (Dialogs_state.is_open "settings"));
      begin_edit ();
      send ~target ~meta:true ",";
      eqi "Disabled Cmd+comma does not zoom out while editing" 2 !zooms;
      reset_editor ();
      configure [];
      send ~meta:true ~shift:true ",";
      check "Cmd+Shift+comma does not open Settings" (not (Dialogs_state.is_open "settings"));
      send ~meta:true ",";
      check "The Cmd+comma binding still opens Settings" (Dialogs_state.is_open "settings");
      Dialogs_state.close_named "settings";
      begin_edit ();
      send ~target ~meta:true ",";
      eqi "The Cmd+comma binding still zooms out while editing" 3 !zooms)

let test_zoom_out_origin (h : host) =
  let saved = h.snapshot () in
  let saved_hash = Ui_services.nav_hash () in
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | (name, change_origin, accept) :: rest ->
        reset_editor ();
        ignore (A.consume_pending_zoom ());
        let child = Test_check.block "zoom-child" "child" in
        stage_page h [ Test_check.block ~children:[ child ] "zoom-root" "root" ];
        h.restore { (h.snapshot ()) with Model.route = Model.Block_zoom "zoom-root" };
        S.set (fun st -> { st with S.editing = Some
          (S.mk_editing ~uuid:"zoom-child" ~buffer:"child" ~scope:"zoom-zoom-root"
             ~base:"child" ()) });
        Ui_services.nav_replace_hash (Runtime.nav_hash "#/page/zoom-root");
        let initial_hash = Ui_services.nav_hash () in
        let parent_hash = Runtime.nav_hash "#/page/zoom-parent" in
        install_worker ~repo:h.repo h;
        let release = ref (fun () -> ()) in
        let parent = Js.Promise.make (fun ~resolve ~reject:_ ->
            release := (fun () -> resolve
                (W.Map [ W.Keyword "block/uuid", W.Uuid "zoom-parent" ]) [@u])) in
        let worker = Option.get !Runtime.worker in
        Runtime.worker := Some { worker with Worker_client.invoke_fn =
          (fun method_name args ->
            if method_name = "thread-api/get-block-parent" then parent
            else worker.Worker_client.invoke_fn method_name args) };
        A.zoom_out ();
        let* () = h.wait_ms 25 in
        check ("zoom-out waits for its parent: " ^ name)
          (Ui_services.nav_hash () = initial_hash);
        change_origin ();
        let retained_hash = Ui_services.nav_hash () in
        !release ();
        let* () = h.wait_ms 25 in
        check ("zoom-out reply belongs to its origin: " ^ name)
          (if accept then Ui_services.nav_hash () = parent_hash
           else Ui_services.nav_hash () = retained_hash
                && A.consume_pending_zoom () = None);
        ignore (A.consume_pending_zoom ());
        reset_editor ();
        Ui_services.nav_replace_hash saved_hash;
        h.restore saved;
        run rest
  in
  run
    [ "current", (fun () -> ()), true;
      "route changed", (fun () ->
          h.restore { (h.snapshot ()) with Model.route = Model.Page "elsewhere" };
          Ui_services.nav_replace_hash (Runtime.nav_hash "#/page/elsewhere")), false;
      "graph changed", (fun () ->
          h.restore { (h.snapshot ()) with Model.repo = Some "different-graph" };
          Ui_services.nav_replace_hash "#/page/different-graph-destination"), false ]

(* frontend.handler.db-based.recent-test: new navigations prepend without
   reordering an existing entry, the list is capped at 15, and storage is
   partitioned per graph. *)
let test_recent_pages_storage_order (h : host) =
  let repo = h.repo and other_repo = h.repo ^ "-other" in
  let previous = Ui_services.storage_get "recent-pages" in
  let restore () =
    match previous with
    | Some value -> Ui_services.storage_set "recent-pages" value
    | None -> Ui_services.storage_remove "recent-pages"
  in
  Ui_services.storage_remove "recent-pages";
  for id = 1 to 15 do
    Sidebar_state.push_recent repo id
  done;
  let initial = Sidebar_state.recent_ids_of_storage repo in
  check "recent pages prepend new navigations in reverse visit order"
    (initial = List.init 15 (fun i -> 15 - i));
  Sidebar_state.push_recent repo 10;
  check "reopening an existing recent page keeps its position"
    (Sidebar_state.recent_ids_of_storage repo = initial);
  Sidebar_state.push_recent repo 16;
  let capped = Sidebar_state.recent_ids_of_storage repo in
  check "recent pages retain only the newest fifteen entries"
    (List.length capped = 15 && List.hd capped = 16
     && not (List.mem 1 capped) && List.mem 2 capped);
  Sidebar_state.push_recent other_repo 99;
  check "recent page storage is independent per graph"
    (Sidebar_state.recent_ids_of_storage repo = capped
     && Sidebar_state.recent_ids_of_storage other_repo = [ 99 ]);
  restore ();
  Js.Promise.resolve ()

(* frontend.handler.worker-test: ui-request resolution/rejection forwards
   the request id and exact result/error payload back to the worker. *)
let test_ui_request_resolution (h : host) =
  let* () = settle h 40 in
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let seen = ref [] in
  Runtime.worker := Some
    { worker with
      Worker_client.invoke_fn = (fun name args ->
        seen := !seen @ [ name, args ];
        Js.Promise.resolve W.Nil)
    };
  let request ?(payload=[]) id action =
    W.Map
      ([ W.kw "request-id", W.String id
       ; W.kw "action", W.Keyword action ] @ payload)
  in
  let drain () =
    let result = !seen in
    seen := [];
    result
  in
  Ui_requests.handle
    (request "req-keychain" "native-get-e2ee-password"
       ~payload:[ W.kw "payload", W.Map [ W.kw "key", W.String "test-account" ] ]);
  let* () = h.wait_ms 10 in
  check "web keychain resolution forwards id and unsupported result"
    (drain ()
     = [ "thread-api/resolve-ui-request",
         [ W.String "req-keychain"
         ; W.Map [ W.kw "supported?", W.Bool false ] ] ]);
  Ui_requests.handle (request "req-unknown" "unknown-action");
  let* () = h.wait_ms 10 in
  (match drain () with
   | [ "thread-api/reject-ui-request", [ W.String "req-unknown"; payload ] ] ->
       let code = W.get payload "code" in
       check "unsupported action returns a rejection code"
         (match code with
          | Some (W.Keyword ("ui-request-rejected" | "unsupported-ui-action")) -> true
          | _ -> false);
       check "unsupported ui request rejects with the master error code"
         (code = Some (W.Keyword "unsupported-ui-action"))
   | _ -> check "unsupported action rejects the original request exactly once" false);
  Ui_requests.handle
    (request "req-missing-import" "read-import-file"
       ~payload:[ W.kw "payload", W.Map [ W.kw "path", W.String "missing.md" ] ]);
  let* () = h.wait_ms 10 in
  (match drain () with
   | [ (("thread-api/reject-ui-request" as method_), [ W.String "req-missing-import"; _ ]) ]
   | [ (("thread-api/resolve-ui-request" as method_), [ W.String "req-missing-import"; W.Nil ]) ] ->
       check "missing import session rejects instead of resolving nil"
         (method_ = "thread-api/reject-ui-request")
   | _ -> check "missing import answers the original request exactly once" false);
  Runtime.worker := Some worker;
  install_worker ~repo:h.repo h;
  Js.Promise.resolve ()

(* frontend.handler.route-test: loading a page route updates both the
   body page label and the document title from worker route data. *)
let test_route_document_title (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [ Test_check.block "b1" "Route body" ];
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let route_info =
    W.Map
      [ W.kw "page-title", W.String "p"
      ; W.kw "page-uuid", W.Uuid "p"
      ; W.kw "page-id", W.Int 42
      ; W.kw "recycled?", W.Bool false ]
  in
  Runtime.worker := Some { worker with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/get-page-route-info", [ _; W.String "p" ] ->
        Js.Promise.resolve route_info
    | _ -> worker.Worker_client.invoke_fn name args) };
  let document = Stub_dom.document () in
  Stub_dom.set_field document "title" "";
  let* () = Router.load_page_ref (Model.Page "p") (W.String "p") in
  check "page route updates the body page label"
    ((Ui_services.dom_body ()).Ui_services.attr "data-page" = Some "p");
  check "page route updates the document title"
    (Stub_dom.get_field document "title" = "p");
  (* frontend.handler.route-test/route-title: block routes strip the
     markdown bullet marker and truncate long block titles, while heading
     markers remain part of the block content. *)
  let long_title = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz" in
  let zoom_page = { (Test_check.page []) with Model.page_title = long_title } in
  Runtime.send (Action.Navigate_to (Model.Block_zoom "z"));
  Runtime.send (Action.Page_loaded zoom_page);
  let long_document_title : string = Stub_dom.get_field document "title" in
  let check_zoom_title label count suffix expected =
    let prefix = String.make count 'a' in
    Runtime.send (Action.Page_loaded
      { zoom_page with Model.page_title = prefix ^ suffix });
    check label (Stub_dom.get_field document "title" = prefix ^ expected)
  in
  check_zoom_title "zoom repairs an unpaired surrogate without adding an ellipsis" 0
    ("---" ^ Js.String.fromCharCode 0xd800 ^ "x") ("---" ^ Js.String.fromCharCode 0xfffd ^ "x");
  check_zoom_title "zoom keeps a fitting flag" 44 (U.un_flag ^ "x") (U.un_flag ^ "...");
  check_zoom_title "zoom keeps a fitting joined emoji" 41 (U.woman_technologist_medium ^ "x") (U.woman_technologist_medium ^ "...");
  check_zoom_title "zoom keeps a fitting emoji" 46 {js|😀x|js} {js|😀...|js};
  check_zoom_title "zoom never splits a surrogate pair" 47 {js|😀x|js} "...";
  check_zoom_title "zoom never splits a combining sequence" 47 (U.e_nfd ^ "x") "...";
  check_zoom_title "zoom never splits a joined emoji" 46 (U.woman_technologist ^ "x") "...";
  Runtime.send (Action.Page_loaded
    { zoom_page with Model.page_title = "- Short" });
  let short_document_title : string = Stub_dom.get_field document "title" in
  Runtime.send (Action.Page_loaded
    { zoom_page with Model.page_title = "## Heading" });
  let heading_document_title : string = Stub_dom.get_field document "title" in
  check "block route formats the document title"
    (long_document_title = String.sub long_title 0 48 ^ "..."
     && short_document_title = "Short"
     && heading_document_title = "## Heading");
  install_worker ~repo:h.repo h;
  stage_page h [ Test_check.block "b1" "Route body" ];
  reset_editor ();
  Js.Promise.resolve ()

(* frontend.routes /page/:name/block/:block-route-name: resolve the
   display-route-name through the worker, keep the deep link in the hash,
   and load the matching block zoom. *)
let test_page_block_deep_link (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [ Test_check.block "b1" "Route body" ];
  install_worker ~repo:h.repo h;
  let saved = h.snapshot () and hash = Ui_services.nav_hash () in
  let uuid = "00000000-0000-4000-8000-000000000301" in
  let lookups = ref [] and history_payloads = ref [] in
  let target =
    W.Map
      [ W.kw "block/uuid", W.Uuid uuid
      ; W.kw "block/title", W.String "Header 2"
      ; W.kw "block/order", W.String "a0" ]
  in
  let worker = Option.get !Runtime.worker in
  Runtime.worker := Some { worker with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/get-block-by-page-name-and-block-route-name",
      [ _; W.String page; W.String route_name ] ->
        lookups := (page, route_name) :: !lookups;
        Js.Promise.resolve (W.Map [ W.kw "block/uuid", W.Uuid uuid ])
    | "thread-api/get-blocks", [ _; W.Array [ W.Map query ] ]
      when W.get (W.Map query) "id" = Some (W.Uuid uuid) ->
        Js.Promise.resolve
          (W.List [ W.Map [ W.kw "block", target; W.kw "children", W.Array [
            W.Map [ W.kw "block/uuid", W.Uuid "00000000-0000-4000-8000-000000000302";
              W.kw "block/parent-uuid", W.Uuid uuid;
              W.kw "block/title", W.String "Nested heading";
              W.kw "logseq.property/heading", W.Bool true ] ] ] ])
    | "thread-api/undo-redo-record-ui-state", [ _; W.String payload ] ->
        history_payloads := !history_payloads @ [ payload ];
        Js.Promise.resolve W.Nil
    | _ -> worker.Worker_client.invoke_fn name args) };
  Ui_services.nav_replace_hash "#/page/foo/block/header%202";
  let* () = Router.navigate (Model.Page_block ("foo", "header 2")) in
  check "page-block deep link resolves through the worker"
    (!lookups = [ "foo", "header 2" ]);
  check "page-block deep link loads the resolved block zoom"
    ((Runtime.model ()).Model.route = Model.Block_zoom uuid
     && (match (Runtime.model ()).Model.route_page with
        | Some page -> page.Model.page_title = "Header 2"
        | None -> false));
  check "A zoomed child has its structural heading level before the first edit"
    (match (Runtime.model ()).Model.route_page with
     | Some {page_blocks=[{block_children=[child]; _}]; _} -> Model.heading_level child = Some 3
     | _ -> false);
  check "page-block deep link keeps its original hash"
    (Router.parse_hash () = Model.Page_block ("foo", "header 2"));
  let history_state =
    Editor_actions.History_ui.snapshot (Model.Page_block ("foo", "header 2"))
  in
  check "page-block history state restores the deep link"
    (Editor_actions.History_ui.href history_state
     = Some "#/page/foo/block/header%202");
  check "page-block current history keeps the deep link"
    (Editor_actions.History_ui.href (Editor_actions.History_ui.current_snapshot ())
     = Some "#/page/foo/block/header%202");
  let module L = Layout_model in
  let layout_state = Layout_state.get () in
  let previous_layout = Runtime.signal_get layout_state.Layout_state.layout in
  Runtime.signal_set layout_state.Layout_state.layout
    (L.open_workspace previous_layout (L.Page "foo"));
  check "page-block link from its parent is a new history visit"
    (not (Layout_state.shows layout_state (Model.Page_block ("foo", "header 2"))));
  let block_id = "11111111-1111-4111-8111-111111111111" in
  let zoomed = L.open_workspace previous_layout (L.Block block_id) in
  Runtime.signal_set layout_state.Layout_state.layout zoomed;
  check "a block pane recognizes its own page hash"
    (Layout_state.shows layout_state (Model.Page block_id));
  check "a different page still creates a visit"
    (not (Layout_state.shows layout_state (Model.Page "foo")));
  check "a zoomed block keeps its document when the router echoes its UUID"
    (Layout_state.shows layout_state (Model.Block_zoom block_id));
  Runtime.signal_set layout_state.Layout_state.layout previous_layout;
  Ui_services.nav_replace_hash "#/page/next";
  Router.resolve ();
  let rec wait_navigation remaining =
    if not (Router.navigation_pending ()) || remaining = 0 then Js.Promise.resolve ()
    else
      let* () = h.wait_ms 10 in
      wait_navigation (remaining - 1)
  in
  let* () = wait_navigation 40 in
  let* () = h.wait_ms 10 in
  check "leaving a page-block zoom records the deep link"
    (match !history_payloads with
     | payload :: _ ->
         let states = Transit.of_string payload in
         Option.bind (W.get states "old-state") Editor_actions.History_ui.href
         = Some "#/page/foo/block/header%202"
     | [] -> false);
  Ui_services.nav_replace_hash hash;
  install_worker ~repo:h.repo h;
  h.restore saved;
  reset_editor ();
  Js.Promise.resolve ()

(* frontend.handler.page-test favorite-page-actions: the toggle reads the
   target's persisted favorite state immediately before writing, so a stale
   menu or another view cannot flip it in the wrong direction. *)
let test_favorite_toggle_uses_persisted_state (h : host) =
  let sidebar_state () =
    let state v = Signal.state (Signal.scheduler ()) v in
    ({ favorites = state []; home_page = state None
     ; favorite_drop = state None; recents = state []
     ; nav_checked = state []; nav_tag_uuids = state []
     ; open_menu = state ""; groups_collapsed = state []
     ; left_width = state 246.
     ; viewport_w = state 1280. } : Sidebar_state.t)
  in
  let run initial =
    let* () = settle h 40 in
    reset_editor ();
    stage_page h [ Test_check.block "b1" "Host" ];
    install_worker ~repo:h.repo h;
    let worker = Option.get !Runtime.worker in
    let writes = ref [] in
    Runtime.worker := Some
      { worker with
        Worker_client.invoke_fn = (fun name args ->
          match name, args with
          | "thread-api/favorited-page?", [ W.String _; W.Uuid "fav-page" ] ->
              Js.Promise.resolve (W.Bool initial)
          | "thread-api/set-page-favorite",
            [ W.String _; W.Uuid "fav-page"; W.Bool value ] ->
              writes := value :: !writes;
              Js.Promise.resolve W.Nil
          | "thread-api/get-favorite-pages", [ W.String _ ] ->
              Js.Promise.resolve (W.List [])
          | _ -> worker.Worker_client.invoke_fn name args)
      };
    Sidebar_state.toggle_favorite_uuid (sidebar_state ()) "fav-page";
    let* () = settle h 40 in
    Js.Promise.resolve (List.rev !writes)
  in
  let* favorited_writes = run true in
  check "favorite toggle removes a currently favorited page"
    (favorited_writes = [ false ]);
  let* unfavorited_writes = run false in
  check "favorite toggle adds a currently unfavorited page"
    (unfavorited_writes = [ true ]);
  install_worker ~repo:h.repo h;
  Js.Promise.resolve ()

let install_asset_picker_fs : unit -> unit = [%mel.raw {|function () {
  const store = new Map();
  window.pfs = {
    stat(path) {
      const kind = store.get(path);
      return kind ? Promise.resolve({type: kind}) : Promise.reject(new Error('ENOENT: ' + path));
    },
    mkdir(path) { store.set(path, 'dir'); return Promise.resolve(); },
    writeFile(path, _data) { store.set(path, 'file'); return Promise.resolve(); },
    flush() { return Promise.resolve(); }
  };
  if (!globalThis.navigator.locks) {
    Object.defineProperty(globalThis.navigator, 'locks', {configurable: true, value: {
      request(_name, callback) { return callback({}); }
    }});
  }
}|}]

let clear_asset_picker_fs : unit -> unit = [%mel.raw {|function () {
  delete window.pfs;
}|}]

let picker_file : unit -> Js.Json.t = [%mel.raw {|function () {
  const payload = new TextEncoder().encode('asset picker regression');
  return {name: 'upload-fixture.png', size: payload.length, type: 'image/png',
    arrayBuffer() {
      return Promise.resolve(payload.buffer.slice(payload.byteOffset,
        payload.byteOffset + payload.byteLength));
    }};
}|}]

let test_asset_insert_placement (h : host) =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [ block "asset-target" "Existing"; block "asset-empty" "" ];
  let asset = W.Map [W.kw "block/uuid", W.Uuid "inserted-asset";
    W.kw "block/title", W.String "![asset](assets/image.png)"] in
  let run drop_target sibling bottom replace_empty =
    install_worker ~repo:h.repo h;
    let upload = Option.get (A.capture_asset_upload ?drop_target ()) in
    let* () = A.commit_uploaded_assets upload [asset] in
    check "Asset insertion distinguishes siblings, empty replacements and page children"
      (List.exists (function
         | W.Array [W.Keyword "insert-blocks"; W.Array [_; _; opts]] ->
             W.map_get opts "sibling?" = Some (W.Bool sibling)
             && W.map_get opts "bottom?" = Some (W.Bool bottom)
             && W.map_get opts "replace-empty-target?" = Some (W.Bool replace_empty)
         | _ -> false) !ops);
    Js.Promise.resolve ()
  in
  let* () = run (Some "asset-target") true false false in
  let* () = run (Some "asset-empty") true false true in
  let* () = run None false true false in
  stage_page h [block "asset-before" "Before"; block "asset-target" "Existing";
                block "asset-after" "After"];
  set_editing ~uuid:"asset-target" ~buffer:"Existing" ~caret:8 ~base:"Existing";
  let upload = Option.get (A.capture_asset_upload ()) in
  check "Slash upload captures the editing middle block, not its following sibling"
    (upload.A.upload_target = "asset-target");
  let* () = run None true false false in
  (* master editor-async db-based asset saves preserve the active editor by
     serializing its dirty text before inserting the asset. *)
  reset_editor ();
  stage_page h [ block "asset-target" "Before" ];
  install_worker ~repo:h.repo h;
  set_editing ~uuid:"asset-target" ~buffer:"Draft" ~caret:5 ~base:"Before";
  let upload = Option.get (A.capture_asset_upload ()) in
  let* () = A.commit_uploaded_assets upload [asset] in
  check "Asset insertion saves dirty editor text before inserting"
    (op_names () = [ "save-block"; "insert-blocks" ]);
  (match !ops with
   | W.Array [ W.Keyword "save-block"; W.Array (saved :: _) ]
     :: W.Array [ W.Keyword "insert-blocks"; W.Array [ _; W.Uuid "asset-target"; W.Map insert_opts ] ]
        :: _ ->
       check "Asset insertion saves the active target and inserts as its sibling"
         (Wire.map_get_string saved "block/title" = Some "Draft"
          && W.get (W.Map insert_opts) "sibling?" = Some (W.Bool true))
   | _ -> check "asset save/insert op shapes" false);
  reset_editor ();
  install_worker ~repo:h.repo h;
  let upload = Option.get (A.capture_asset_upload ~drop_target:"asset-target" ()) in
  let* () = A.commit_uploaded_assets upload [] in
  check "An empty asset upload does not insert blocks" (!ops = []);
  let before = h.snapshot () in
  h.restore {before with Model.route = Model.Settings};
  let* () = A.commit_uploaded_assets upload [asset] in
  check "A stale asset upload does not mutate the newly navigated context" (!ops = []);
  h.restore before;
  (* Drive the upload command through the real command boundary. Its exact
     trigger range is the only slash text that may be removed; ordinary '/'
     characters earlier in the block are user content. *)
  let previous_host = !Editor_cmds.installed in
  Editor_cmds.install_host (Editor_cmds_host.host ());
  reset_editor ();
  stage_page h [ block "asset-slash-text" "path/to/file" ];
  install_worker ~repo:h.repo h;
  set_editing ~uuid:"asset-slash-text" ~buffer:"path/to/file /upload" ~caret:20 ~base:"path/to/file";
  Editor_commands.run_editor_cmd "asset-slash-text" "upload" 13 20;
  check "Slash upload removes only its exact command range"
    (A.live_buffer "asset-slash-text" = "path/to/file ");
  let body : Js.Json.t = Stub_dom.get_field (Stub_dom.document ()) "body" in
  (match Stub_dom.find_el body "input[type=file]" with
   | Some input -> Stub_dom.fire_on input "cancel"
   | None -> check "Slash upload opens the asset picker" false);
  (* The native file picker steals window focus on Linux, which legitimately
     ends the captured editing session before the change event arrives. *)
  reset_editor ();
  stage_page h [ block "asset-picker-target" "" ];
  install_worker ~repo:h.repo h;
  install_asset_picker_fs ();
  set_editing ~uuid:"asset-picker-target" ~buffer:"/upload" ~caret:7 ~base:"";
  Editor_commands.run_editor_cmd "asset-picker-target" "upload" 0 7;
  check "Slash upload clears an empty target's exact command range"
    (A.live_buffer "asset-picker-target" = "");
  let input = Stub_dom.find_el body "input[type=file]" in
  A.blur_commit ();
  (match input with
   | Some input ->
       Stub_dom.set_field input "files" [| picker_file () |];
       Stub_dom.fire_on input "change"
   | None -> check "Asset picker input exists" false);
  let* () = h.wait_ms 150 in
  clear_asset_picker_fs ();
  Editor_cmds.installed := previous_host;
  check "A picker-confirmed asset upload survives file-dialog focus loss"
    (List.exists (function
       | W.Array [ W.Keyword "insert-blocks"; W.Array [ _; W.Uuid "asset-picker-target"; opts ] ] ->
           W.map_get opts "replace-empty-target?" = Some (W.Bool true)
       | _ -> false) !ops);
  let rec target_save_after_insert seen_insert = function
    | [] -> false
    | op :: rest ->
        let is_insert =
          match op with
          | W.Array [ W.Keyword "insert-blocks"; W.Array [ _; W.Uuid "asset-picker-target"; _ ] ] -> true
          | _ -> false
        in
        let is_target_save =
          match op with
          | W.Array [ W.Keyword "save-block"; W.Array (W.Map saved :: _) ] ->
              Wire.map_get_uuid (W.Map saved) "block/uuid" = Some "asset-picker-target"
          | _ -> false
        in
        (seen_insert && is_target_save)
        || target_save_after_insert (seen_insert || is_insert) rest
  in
  check "No slash-consumed empty save is submitted after asset insertion"
    (not (target_save_after_insert false !ops));
  Js.Promise.resolve ()

let test_breadcrumb_parent_loading (h : host) =
  let previous = !Runtime.worker in
  let worker = Option.get previous in
  let mode = ref `Parents in
  let titles = ["P14088 Editor"; "Alpha first"; "Long parent"; "Nearest parent"] in
  Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
    if name <> "thread-api/get-block-parents" then worker.Worker_client.invoke_fn name args
    else match !mode with
      | `Reject -> h.reject_promise "parent load rejected"
      | `Empty -> Js.Promise.resolve (W.List [])
      | `Parents ->
          let depth = match args with [_;_;W.Int depth] -> depth | _ -> 3 in
          let visible = List.filteri (fun i _ -> i >= List.length titles - depth) titles in
          Js.Promise.resolve (W.List (List.mapi (fun i title -> W.Map
            [W.kw "block/title", W.String title;
             W.kw "block/uuid", W.Uuid ("parent-" ^ string_of_int i)]) visible)))};
  let task =
    let* parents = Ops.fetch_page_parents h.repo "zoomed-leaf" in
    check "Zoom breadcrumb loading includes the containing page above three block ancestors"
      (List.map (fun b -> b.Model.block_title) parents = titles);
    mode := `Empty;
    let* parents = Ops.fetch_page_parents h.repo "root-page" in
    check "Root pages have no placeholder breadcrumb parents" (parents = []);
    mode := `Reject;
    let* rejected = Ops.fetch_page_parents h.repo "zoomed-leaf"
      |> Js.Promise.then_ (fun _ -> Js.Promise.resolve false)
      |> Js.Promise.catch (fun _ -> Js.Promise.resolve true) in
    check "Breadcrumb parent failures propagate to the route loader" rejected;
    Runtime.worker := previous;
    Js.Promise.resolve () in
  task |> Js.Promise.catch (fun _ -> Runtime.worker := previous;
    failwith "Breadcrumb parent test failed")

let test_append_owner (h : host) =
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | (scope, owner) :: rest ->
        let* () = settle h 40 in
        stage_page h [ Test_check.block "b1" "main page block" ];
        install_worker ~repo:h.repo h;
        S.set (fun st ->
            { st with S.selection_scope = "main";
              selected = S.String_set.singleton "b1";
              anchor = Some "b1"; action_bar = true });
        A.append_block ~for_page:owner ~scope ();
        let* () = h.wait_ms 25 in
        let* () = settle h 40 in
        check (scope ^ " append belongs to its owner, not the main route")
          (List.exists (function
             | W.Array [ W.Keyword "insert-blocks";
                         W.Array [ _; W.Uuid target; opts ] ] ->
                 target = owner
                 && W.map_get opts "sibling?" = Some (W.Bool false)
                 && W.map_get opts "bottom?" = Some (W.Bool true)
             | _ -> false) !ops);
        check (scope ^ " append transfers exclusive editing to its container")
          (match S.editing () with
           | Some e -> e.S.scope = scope && e.S.model.EM.source = ""
               && S.String_set.is_empty (S.selected ())
               && S.anchor () = None && not (S.value ()).S.action_bar
               && S.selection_scope () = scope
           | None -> false);
        reset_editor ();
        run rest
  in
  run [ "sidebar", "sidebar-owner"; "quick-add", "quick-add-owner";
        "zoom-root", "zoom-owner"; "preview", "preview-owner" ]

(* synchronous stage: pure-model checks that need no app drain *)
let test_authoritative_route_miss (h : host) =
  let old_read = !Runtime.read_model and old_send = !Runtime.app_send
  and old_worker = !Runtime.worker and old_loaded = !Router.loaded_route
  and old_gen = !Runtime.load_gen in
  let route = Model.Page "renamed-route" in
  let model = ref { (h.snapshot ()) with Model.route; page_missing = false } in
  let replies = ref [] in
  Runtime.read_model := (fun () -> !model);
  Runtime.app_send := (fun action -> model := Update.update !model action; true);
  Router.loaded_route := Some route;
  Runtime.worker := Some
    { Worker_client.invoke_fn = (fun name _ ->
        if name = "thread-api/get-page-route-info" then
          Js.Promise.make (fun ~resolve ~reject:_ ->
            replies := !replies @ [(fun () -> resolve W.Nil [@u])])
        else Js.Promise.resolve W.Nil)
    ; on_message = (fun _ _ -> ())
    ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  let restore () =
    Runtime.read_model := old_read; Runtime.app_send := old_send;
    Runtime.worker := old_worker; Router.loaded_route := old_loaded;
    Runtime.load_gen := old_gen in
  let task =
    let forced = Router.load_page_ref ~accept_missing:true route (W.String "renamed-route") in
    let ordinary = Router.load_page_ref route (W.String "renamed-route") in
    List.iter (fun reply -> reply ()) !replies;
    let* () = forced in
    let* () = ordinary in
    check "An authoritative route miss survives an overlapping sync refresh"
      (!model).Model.page_missing;
    restore ();
    Js.Promise.resolve ()
  in
  task |> Js.Promise.catch (fun error ->
    restore ();
    Ui_services.log_error ("Authoritative route miss test failed", error);
    failwith "Authoritative route miss test failed")

let paste_history_cursors_case (h : host) ~title ~caret ~history_caret =
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [Test_check.block "paste-origin" title];
  set_editing ~uuid:"paste-origin" ~buffer:title ~caret:history_caret ~base:title;
  S.note_editor_start_pos_from_arrow history_caret;
  S.record_history_start ~force:true (editing_now ());
  A.update_model "paste-origin" (fun m -> EM.select m ~anchor:caret ~focus:caret);
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker and options = ref W.Nil in
  let inserted = W.Map [W.kw "block/uuid", W.Uuid "paste-result";
    W.kw "block/title", W.String "Clipboard parent"] in
  Runtime.worker := Some {worker with Worker_client.invoke_fn=(fun name args ->
    if name <> "thread-api/apply-outliner-ops" then worker.Worker_client.invoke_fn name args
    else begin
      (match args with [_;_;opts] -> options:=opts | _ -> ());
      Runtime.current_page := Option.map (fun page -> {page with Model.page_blocks =
        [Test_check.block "paste-origin" title;
         Test_check.block "paste-result" "Clipboard parent"]}) !Runtime.current_page;
      h.sync_page ();
      Js.Promise.resolve (W.Map [W.kw "result",W.Map [W.kw "blocks",W.Array [inserted]]])
    end)};
  let* _ = A.paste_copied_blocks (false,[inserted]) "paste-origin"
      ~sibling:true ~replace_empty:false in
  let before = Option.get (W.get !options "undo-redo/editor-info")
  and after = Option.get (W.get !options "undo-redo/editor-info-after") in
  check "Structured paste captures the pre-paste caret rather than stale navigation history"
    (W.map_get_uuid before "block-uuid"=Some "paste-origin"
     && W.map_get_string before "scope"=Some "main"
     && W.get before "caret"=Some (W.Int caret)
     && W.get before "start-pos"=Some (W.Int caret));
  check "Structured single-block paste after a nonempty destination records the inserted block end"
    (W.get after "block-uuid"=Some (W.Keyword "last-inserted-block")
     && W.map_get_string after "scope"=Some "main"
     && W.get after "caret"=Some (W.Keyword "end"));
  let after = match after with
    | W.Map kvs -> W.Map (List.map (fun (key,value) ->
        key,(if key=W.kw "block-uuid" then W.Uuid "paste-result" else value)) kvs)
    | _ -> failwith "Paste after-cursor must be a map" in
  let restore undo = A.restore_history (W.Map [W.kw "undo?",W.Bool undo;
    W.kw "editor-cursors",W.List [before;after]]) in
  let* () = restore true in
  let* () = settle h 40 in
  check "Structured paste undo restores the captured origin caret"
    (Option.map (fun e -> e.S.uuid,e.S.model.EM.caret) (S.editing ())
     =Some ("paste-origin",caret));
  let* () = restore false in
  let* () = settle h 40 in
  check "Structured single-block paste after a nonempty destination redoes at the inserted block end"
    (Option.map (fun e -> e.S.uuid,e.S.model.EM.caret) (S.editing ())
     =Some ("paste-result",String.length "Clipboard parent"));
  reset_editor ();
  Js.Promise.resolve ()

let test_paste_history_cursors (h : host) =
  let* () = paste_history_cursors_case h ~title:"Original" ~caret:2 ~history_caret:2 in
  paste_history_cursors_case h ~title:"Nonempty destination" ~caret:4 ~history_caret:20

let test_single_block_paste_redo_caret (h : host) =
  let rec run = function
  | [] -> Js.Promise.resolve ()
  | (structured,redo_caret) :: rest ->
  let* () = settle h 40 in
  reset_editor ();
  stage_page h [Test_check.block "paste-single" ""];
  set_editing ~uuid:"paste-single" ~buffer:"" ~caret:0 ~base:"";
  S.clear_editor_start_pos ();
  S.history_input_before := None;
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker and options = ref W.Nil and redos = ref 0 in
  let inserted = W.Map [W.kw "block/uuid",W.Uuid "paste-single";
    W.kw "block/title",W.String "Gamma single"] in
  let restore title undo =
    Runtime.current_page := Option.map (fun page -> {page with Model.page_blocks =
      [Test_check.block "paste-single" title]}) !Runtime.current_page;
    h.sync_page ();
    let cursors = List.filter_map (W.get !options)
      ["undo-redo/editor-info";"undo-redo/editor-info-after"]
      |> List.map (function W.Map fields -> W.Map (List.map (fun (key,value) ->
        key,(if key=W.kw "block-uuid" && value=W.Keyword "last-inserted-block"
          then W.Uuid "paste-single" else value)) fields) | cursor -> cursor) in
    Js.Promise.resolve (W.Map [W.kw "undo?",W.Bool undo;
      W.kw "editor-cursors",W.List cursors]) in
  Runtime.worker := Some {worker with Worker_client.invoke_fn=(fun name args ->
    match name,args with
    | "thread-api/apply-outliner-ops",[_;_;opts] ->
        options := opts;
        if structured then begin
          Runtime.current_page := Option.map (fun page -> {page with Model.page_blocks =
            [Test_check.block "paste-single" "Gamma single"]}) !Runtime.current_page;
          h.sync_page ();
          Js.Promise.resolve (W.Map [W.kw "result",W.Map [W.kw "blocks",W.Array [inserted]]])
        end else worker.invoke_fn name args
    | "thread-api/undo-redo-undo",_ -> restore "" true
    | "thread-api/undo-redo-redo",_ ->
        incr redos;
        if !redos=2 then Js.Promise.resolve (W.Map [])
        else if !redos=3 then h.reject_promise "single-block redo rejected"
        else restore "Gamma single" false
    | _ -> worker.invoke_fn name args)};
  let* () = if structured then
    let* _ = A.paste_copied_blocks (false,[inserted]) "paste-single"
      ~sibling:true ~replace_empty:true in Js.Promise.resolve ()
    else begin A.splice_clipboard_text "paste-single" "Gamma single"; Js.Promise.resolve () end in
  let* () = settle h 40 in
  check "Single-block paste initially places the caret after the pasted text"
    ((editing_now ()).buffer="Gamma single" && (editing_now ()).model.EM.caret=12);
  let* () = Ops.flush_pending_save () in
  A.undo ();
  let* () = settle h 40 in
  check "Single-block paste Undo restores the empty block at caret zero"
    ((editing_now ()).buffer="" && (editing_now ()).model.EM.caret=0);
  let rec redo = function
    | [] -> Js.Promise.resolve ()
    | name :: rest ->
        A.redo ();
        let* () = settle h 40 in
        check ((if structured then "Structured" else "Plaintext") ^ " single-block Redo: " ^ name)
          ((editing_now ()).buffer="Gamma single" && (editing_now ()).model.EM.caret=redo_caret);
        redo rest in
  let* () = redo ["restored text";"empty history";"rejected history"] in
  Runtime.worker := Some worker;
  reset_editor ();
  run rest in
  run [false,12;true,0]

let test_structured_paste_completion (h : host) =
  let* () = test_paste_history_cursors h in
  let* () = test_single_block_paste_redo_caret h in
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | outcome :: rest ->
        let* () = settle h 40 in
        reset_editor ();
        stage_page h [Test_check.block "paste-target" ""; Test_check.block "other" "other"];
        set_editing ~uuid:"paste-target" ~buffer:"" ~caret:0 ~base:"";
        install_worker ~repo:h.repo h;
        let worker = Option.get !Runtime.worker in
        let release = ref (fun () -> ()) and after = ref None in
        let gate = Js.Promise.make (fun ~resolve ~reject:_ ->
            release := (fun () -> resolve true [@u])) in
        let inserted = W.Map [W.kw "block/uuid", W.Uuid "paste-target";
          W.kw "block/title", W.String "Clipboard parent"] in
        Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
          if name <> "thread-api/apply-outliner-ops" then worker.Worker_client.invoke_fn name args
          else begin
            (match args with [_;_;opts] -> after := W.get opts "undo-redo/editor-info-after" | _ -> ());
            let* _ = gate in
            if outcome = "rejected" then h.reject_promise "paste rejected"
            else if outcome = "empty" then Js.Promise.resolve (W.Map [W.kw "result", W.Nil])
            else begin
              Runtime.current_page := Option.map (fun page -> {page with Model.page_blocks =
                [Test_check.block "paste-target" "Clipboard parent"; Test_check.block "other" "other"]}) !Runtime.current_page;
              h.sync_page ();
              Js.Promise.resolve (W.Map [W.kw "result", W.Map [W.kw "blocks", W.Array [inserted]]])
            end
          end)};
        let failed = ref false in
        let operation = A.paste_copied_blocks (false, [inserted]) "paste-target"
            ~sibling:true ~replace_empty:true
          |> Js.Promise.catch (fun _ -> failed := true; Js.Promise.resolve None) in
        let* () = h.wait_ms 10 in
        if outcome = "newer editor" then set_editing ~uuid:"other" ~buffer:"other" ~caret:5 ~base:"other";
        !release ();
        let* _ = operation in
        let* () = h.wait_ms 10 in
        check ("Structured paste keeps editing the last insert: " ^ outcome)
          (Option.map (fun e -> e.S.uuid) (S.editing ()) =
             Some (if outcome = "newer editor" then "other" else "paste-target"));
        check ("Structured paste retains failure state: " ^ outcome) (!failed = (outcome = "rejected"));
        if outcome = "saved" then
          check "Structured paste redo restores the last inserted editor"
            (match !after with
             | Some (W.Map kvs) ->
                 List.assoc_opt (W.Keyword "block-uuid") kvs
                   = Some (W.Keyword "last-inserted-block")
                 && List.assoc_opt (W.Keyword "caret") kvs = Some (W.Int 0)
             | _ -> false);
        reset_editor ();
        run rest
  in
  run ["saved"; "empty"; "rejected"; "newer editor"]

let test_numbering_preserves_unedited_title (h : host) =
  let* () = settle h 40 in
  stage_page h [Test_check.block "b1" "Plain second block"];
  reset_editor ();
  install_worker ~repo:h.repo h;
  A.select_single_in ~scope:"main" "b1";
  Editor_commands.toggle_own_list "b1" 0;
  let* () = settle h 40 in
  check "Numbering an unedited block preserves its stored title"
    (Option.bind !Runtime.current_page (fun page ->
       Option.map (fun (b : Model.block) -> b.Model.block_title)
         (S.find_in page.Model.page_blocks "b1")) = Some "Plain second block");
  Js.Promise.resolve ()

let test_template_does_not_save_search_title (h : host) =
  let* () = settle h 40 in
  stage_page h [Test_check.block "b1" ""];
  reset_editor ();
  install_worker ~repo:h.repo h;
  set_editing ~uuid:"b1" ~buffer:"Audit Template" ~caret:14 ~base:"";
  let ac : Popups_state.ac =
    { kind = Template_search; anchor = None; previous_results = None
    ; flip = None; flipx = None; query = "Audit Template"; tpos = 0; tlen = 14
    ; items = []; chosen = 0; auuid = "b1"; editor = None; title_editor = None; replaced_source = None } in
  let popup = Option.get !Popups_state.active in
  let worker = Option.get !Runtime.worker in
  let row i title = W.Map [W.Keyword "block/uuid", W.Uuid (string_of_int i);
                           W.Keyword "block/title", W.String title] in
  Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/pull", [_; _; W.Keyword "logseq.class/Template"] ->
        Js.Promise.resolve (W.Map [W.Keyword "db/id", W.Int 42])
    | "thread-api/get-class-objects", [_; W.Int 42] ->
        Js.Promise.resolve (W.Array (List.init 100 (fun i -> row i "A daily audit template")
                                     @ [row 100 "Audit Template"]))
    | _ -> worker.invoke_fn name args)};
  popup.templates := ["old", "Audit Template"];
  Popups_state.open_ac ~auuid:"b1" ~tpos:0 ~query:ac.query popup Template_search;
  let* () = h.wait_ms 20 in
  check "Template picker replaces stale choices and ranks matches before limiting"
    (match (Popups_state.get popup).ac with
     | Some {items = {ai_act = Template_apply "100"; _} :: rest; _} -> List.length rest = 99
     | _ -> false);
  Runtime.worker := Some worker;
  Popups_state.apply_template (Option.get !Popups_state.active) ac "template";
  let* () = h.wait_ms 20 in
  check "Template search text is not persisted as a content block"
    (Option.bind !Runtime.current_page (fun page ->
       Option.map (fun (b : Model.block) -> b.Model.block_title)
         (S.find_in page.Model.page_blocks "b1")) = Some "");
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | (base, outcome) :: rest ->
        let* () = settle h 40 in
        stage_page h [Test_check.block "b1" base];
        reset_editor ();
        install_worker ~repo:h.repo h;
        set_editing ~uuid:"b1" ~buffer:"/" ~caret:1 ~base;
        let worker = Option.get !Runtime.worker in
        Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
          let template_op = name="thread-api/apply-outliner-ops" &&
            match args with _ :: W.Array os :: _ ->
              List.exists (fun op -> op_name op="apply-template") os | _ -> false in
          if template_op && outcome="rejected" then h.reject_promise "template rejected"
          else
            let* response = worker.invoke_fn name args in
            if template_op && (outcome="empty" || outcome="stale") then begin
              if outcome="stale" then A.sync_buffer "b1" "new input";
              Js.Promise.resolve (W.Map [W.Keyword "result", W.Nil])
            end else if template_op && (outcome="inserted" || outcome="typed") then begin
              Runtime.current_page := Option.map (fun p -> {p with Model.page_blocks =
                [Test_check.block "b1" "T83 Template inserted child"]}) !Runtime.current_page;
              h.sync_page ();
              if outcome="typed" then A.sync_buffer "b1" "new input";
              Js.Promise.resolve (W.Map [W.Keyword "result", W.Map
                [W.Keyword "blocks", W.Array [W.Map [W.Keyword "block/uuid",W.Uuid "b1"]]]])
            end else Js.Promise.resolve response) };
        let hint_ids () =
          List.filter_map (fun toast ->
            if toast.Model.toast_text = I18n.t "editor/template-empty-hint"
            then Some toast.Model.toast_id else None) (h.snapshot ()).Model.toasts in
        let before = hint_ids () in
        let ac = {ac with tlen=1; query=""} in
        Popups_state.apply_template (Option.get !Popups_state.active) ac "template";
        let* () = h.wait_ms 30 in
        let hints = List.filter (fun id -> not (List.mem id before)) (hint_ids ()) in
        check ("Template hint only for a current empty result: " ^ outcome)
          (List.length hints = (if outcome="empty" then 1 else 0));
        List.iter Toast.dismiss hints;
        if outcome="inserted" then begin
          check "Template replacement refreshes the reused target editor"
            (A.live_buffer "b1"="T83 Template inserted child"
             && (editing_now ()).S.base="T83 Template inserted child");
          A.save_if_dirty "b1"
        end else if outcome="typed" || outcome="stale" then
          check "Template completion preserves newer editor input"
            (A.live_buffer "b1"="new input")
        else
          check "Empty and rejected templates do not replace the live editor"
            (A.live_buffer "b1"="");
        let* () = h.wait_ms 430 in
        if outcome="inserted" then
          check "Template content survives a later editor commit"
            (Option.bind !Runtime.current_page (fun page ->
              Option.map (fun (b : Model.block) -> b.Model.block_title)
                (S.find_in page.Model.page_blocks "b1"))=Some "T83 Template inserted child");
        Runtime.worker := Some worker;
        run rest
  in
  run ["","inserted"; "/","inserted"; "/","typed"; "/","empty"; "/","stale"; "/","rejected"]

let test_slash_cancellation_titles (h : host) =
  let rec next = function
    | [] -> Js.Promise.resolve ()
    | (image, prefix) :: rest ->
        let* () = settle h 40 in
        stage_page h [Test_check.block "b1" prefix];
        reset_editor ();
        install_worker ~repo:h.repo h;
        let query = if image then "Image link" else "Template" in
        let typed = prefix ^ "/" ^ query in
        set_editing ~uuid:"b1" ~buffer:typed ~caret:(String.length typed) ~base:prefix;
        let popup = Option.get !Popups_state.active in
        let ac : Popups_state.ac =
          { kind = Slash; anchor = None; previous_results = None;
            flip = None; flipx = None; query; tpos = String.length prefix;
            tlen = 1; items = []; chosen = 0; auuid = "b1"; editor = None; title_editor = None; replaced_source = None } in
        Popups_state.set_ac popup (Some ac);
        let off_command = (Ui_services.get ()).dom.subscribe_document_event
          ~capture:true "ls:editor-command" Editor_commands.on_command in
        Fun.protect ~finally:off_command (fun () ->
          Popups_state.apply_item popup ac ~meta:false
            (Popups_state.mk_item ~key:"cancel-command" ~label:""
              (if image then Editor_cmd "image-link" else Switch Template_search)));
        let expected = prefix ^ (if image then "/link" else "/") in
        check "Slash secondary commands retain Master's cancellation text"
          (A.live_buffer "b1" = expected);
        let handled =
          if image then
            Editor_commands.popup_key ~key:"Escape"
              ~inside:(fun () -> true) ~prevent_default:(fun () -> ())
          else begin
            Popups_state.close_ac popup;
            A.exit_edit ~select:false;
            true
          end
        in
        let* () = h.wait_ms 450 in
        if image then check "Escape closes the slash link form"
          (handled && Option.is_none !Editor_commands.active);
        check "Cancelled slash command text survives its save"
          (Option.bind !Runtime.current_page (fun page ->
             Option.map (fun (b : Model.block) -> b.block_title)
               (S.find_in page.page_blocks "b1")) = Some expected);
        next rest
  in
  next [true,""; false,""; true,"prefix "; false,"prefix "]

let test_page_title_reuse (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "" ];
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let popup = Option.get !Popups_state.active in
  let reads = ref 0 and release = ref None in
  let title = ref "Notes" and delay = ref false in
  Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
    match name with
    | "thread-api/q" ->
        incr reads;
        let result = W.List [W.Array [W.String !title]] in
        if !delay then
          Js.Promise.make (fun ~resolve ~reject:_ ->
            release := Some (fun () -> resolve result [@u]))
        else Js.Promise.resolve result
    | "thread-api/search-blocks" -> Js.Promise.resolve (W.List [])
    | _ -> worker.invoke_fn name args)};
  set_editing ~uuid:"b1" ~buffer:"[[]]" ~caret:2 ~base:"";
  Popups_state.open_ac ~tpos:0 ~autopair:false popup Popups_state.Page_ref;
  check "Empty page completion skips the full title query" (!reads = 0);
  Popups_state.close_ac popup;
  let search () =
    set_editing ~uuid:"b1" ~buffer:"[[notes]]" ~caret:7 ~base:"";
    Popups_state.open_ac ~tpos:0 ~autopair:false ~query:"notes" popup Popups_state.Page_ref;
    h.wait_ms 25 in
  let current () = Option.get (Popups_state.get popup).ac in
  let offers_creation () =
    List.exists (fun (it : Popups_state.ac_item) -> it.ai_key = "new:notes") (current ()).items in
  let* () = search () in
  check "Exact page titles suppress duplicate creation" (not (offers_creation ()));
  Popups_state.close_ac popup;
  let* () = search () in
  check "Reopening page completion reuses exact titles" (not (offers_creation ()) && !reads = 1);
  Popups_state.close_ac popup;
  delay := true;
  Render_inline.invalidate_pull_uuids ["changed-page"];
  let* () = search () in
  check "Expired names do not suppress creation while titles load" (offers_creation ());
  Popups_state.ac_update popup (current ()) "note";
  check "Continued typing shares a pending title lookup" (!reads = 2);
  delay := false;
  title := "Renamed";
  Render_inline.invalidate_pull_uuids ["renamed-page"];
  Popups_state.ac_update popup (current ()) "notes";
  let* () = h.wait_ms 25 in
  (Option.get !release) ();
  let* () = h.wait_ms 25 in
  check "The late response before a rename cannot hide creation" (offers_creation () && !reads = 3);
  Popups_state.ac_update popup (current ()) "note";
  title := "Notes";
  Render_inline.invalidate_pull_uuids ["restored-page"];
  Popups_state.ac_update popup (current ()) "notes";
  let* () = h.wait_ms 25 in
  check "A restored page suppresses creation while completion stays open"
    (not (offers_creation ()));
  Popups_state.close_ac popup;
  delay := true;
  Render_inline.invalidate_pull_uuids ["changed-page"];
  let* () = search () in
  let pending_reads = !reads in
  check "Creation is available until the pending lookup finishes" (offers_creation ());
  Render_inline.invalidate_pull_uuids ["unrelated-block"];
  delay := false;
  (Option.get !release) ();
  let* () = h.wait_ms 25 in
  check "An invalidated lookup refreshes the open query without further typing"
    (not (offers_creation ()) && !reads = pending_reads + 1);
  Popups_state.close_ac popup;
  Runtime.worker := Some worker;
  reset_editor ();
  Js.Promise.resolve ()

let test_slash_choice_retry (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "" ];
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let popup = Option.get !Popups_state.active in
  let reads = ref 0 in
  Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/get-property-closed-values", [_; W.Keyword "logseq.property/priority"] ->
        incr reads;
        if !reads = 1 then Js.Promise.reject (Failure "priority read rejected")
        else Js.Promise.resolve (W.Array [W.Map [W.kw "block/title", W.String "High"]])
    | _ -> worker.invoke_fn name args)};
  set_editing ~uuid:"b1" ~buffer:"/" ~caret:1 ~base:"";
  Popups_state.open_ac ~tpos:0 ~autopair:false popup Popups_state.Slash;
  let current () = Option.get (Popups_state.get popup).ac in
  let* () = h.wait_ms 25 in
  Popups_state.ac_update popup (current ()) "p";
  let* () = h.wait_ms 25 in
  Popups_state.ac_update popup (current ()) "pr";
  let* () = h.wait_ms 25 in
  check "The next slash input retries a failed read and reuses recovered choices"
    (!reads = 2 && List.exists (fun (item : Popups_state.ac_item) ->
       item.ai_key = "priority:High") (current ()).items);
  Popups_state.close_ac popup;
  Runtime.worker := Some worker;
  reset_editor ();
  Js.Promise.resolve ()

let test_tag_alias_completion (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "" ];
  install_worker ~repo:h.repo h;
  let previous_popup = !Popups_state.active in
  let popup = Popups_state.make (Signal.scheduler ()) in
  let converted = ref false in
  let alias =
    W.Map [ W.kw "db/id", W.Int 99; W.kw "block/title", W.String "Milestone" ]
  in
  let class_row =
    W.Map
      [ W.kw "db/id", W.Int 42; W.kw "db/ident", W.kw "user.class/Project"
      ; W.kw "block/title", W.String "Project"
      ; W.kw "block/alias", W.List [ alias ] ]
  in
  let class_reads = ref 0 in
  let private_row = W.Map [W.kw "db/id", W.Int 100; W.kw "db/ident", W.kw "logseq.class/Journal";
    W.kw "block/title", W.String "Journal"] in
  ignore (Fake_worker.install (fun name args ->
    match name with
    | "thread-api/get-all-classes" -> incr class_reads; W.List [class_row; private_row]
    | "thread-api/get-case-page" -> alias
    | "thread-api/convert-page-to-tag" -> converted := true; W.Nil
    | _ -> worker_handler h name args));
  set_editing ~uuid:"b1" ~buffer:"Notes #Mile " ~caret:12 ~base:"";
  Popups_state.open_ac ~tpos:6 ~autopair:false popup Popups_state.Tag_search;
  let* () = h.wait_ms 25 in
  check "Tag completion reads classes once and keeps private names out of suggestions"
    (!class_reads = 1 && List.mem "Journal" !(popup.tag_exact_titles)
     && List.length !(popup.tag_titles) = 2);
  (match (Popups_state.get popup).Popups_state.ac with
   | Some ac ->
       Popups_state.ac_update popup ac "Mile ";
       let ac = Option.get (Popups_state.get popup).Popups_state.ac in
       (match List.find_opt (fun item -> item.Popups_state.ai_label = "Project -> alias: Milestone") ac.items with
        | Some item -> Popups_state.apply_item popup ac ~meta:false item
        | None -> check "hashtag suggestions match an alias title" false)
   | None -> check "hashtag suggestions open for the editing block" false);
  check "an existing alias previews its canonical tag before the worker responds"
    (Editor_state.pending_tags_for "b1" = [42, "Project"]
     && Editor_state.pending_tags_for "b2" = []);
  let* () = h.wait_ms 25 in
  check "the committed tag replaces its preview" (Editor_state.pending_tags_for "b1" = []);
  check "choosing a tag alias attaches its source class"
    (List.mem (Ops.set_block_property "b1" "block/tags" (W.Int 42)) !ops);
  check "choosing a tag alias keeps the alias page intact" (not !converted);
  check "tag attachment saves clean prose while retaining the separator for typing"
    ((editing_now ()).base = "Notes" && Editor_actions.live_buffer "b1" = "Notes "
     && not (A.buffer_needs_save "b1" "Notes"));
  Popups_state.close_ac popup;
  Popups_state.active := previous_popup;
  stage_page h [ Test_check.block "b1" "Notes" ];
  let* () = Ops.resync_open_editor () in
  eqs "a matching refresh keeps the tag separator" "Notes " (editing_now ()).buffer;
  stage_page h [ Test_check.block "b1" "Remote" ];
  let* () = Ops.resync_open_editor () in
  eqs "a saved separator does not block remote edits" "Remote" (editing_now ()).buffer;
  reset_editor ();
  Js.Promise.resolve ()

let test_tag_creation_failure (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "" ];
  install_worker ~repo:h.repo h;
  let previous_popup = !Popups_state.active in
  let popup = Popups_state.make (Signal.scheduler ()) in
  let attempts = ref 0 in
  ignore (Fake_worker.install (fun name args ->
    match name with
    | "thread-api/apply-outliner-ops" -> incr attempts; W.Nil
    | "thread-api/get-all-classes" -> W.List []
    | _ -> worker_handler h name args));
  let choose () =
    set_editing ~uuid:"b1" ~buffer:"Notes #Atlas" ~caret:12 ~base:"";
    Popups_state.open_ac ~tpos:6 popup Popups_state.Tag_search;
    let ac = Option.get (Popups_state.get popup).ac in
    Popups_state.apply_tag popup ac ~existing:None ~inline:false "Atlas"
  in
  choose ();
  check "tag completion consumes the trigger and keeps the preceding space"
    (Editor_actions.live_buffer "b1" = "Notes " && Editor_actions.caret_of "b1" = 6);
  let* () = h.wait_ms 25 in
  check "missing class identity restores the draft"
    (!attempts = 1 && Editor_actions.live_buffer "b1" = "Notes #Atlas");
  ignore (Ops.take_pending_save ());
  choose ();
  Editor_actions.update_model "b1" (fun m -> Edit_model.splice m m.caret m.caret "pending");
  let* () = h.wait_ms 25 in
  check "failed tag creation cannot overwrite later typing"
    (!attempts = 2 && Editor_actions.live_buffer "b1" = "Notes pending");
  ignore (Ops.take_pending_save ());
  Popups_state.active := previous_popup;
  reset_editor ();
  install_worker ~repo:h.repo h;
  Js.Promise.resolve ()

let test_adjacent_tag_completion (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "" ];
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let popup = Option.get !Popups_state.active in
  let page = "11111111-1111-4111-8111-111111111111" in
  let day = "Dec 18th, 2024" in
  let journal = "22222222-2222-4222-8222-222222222222" in
  let entity uuid title = W.Map [W.kw "block/uuid", W.Uuid uuid;
                                W.kw "block/name", W.String (Ops.page_name_sanity_lc title);
                                W.kw "block/title", W.String title] in
  let block_id = "33333333-3333-4333-8333-333333333333" in
  let refs = ref [] and type_during_lookup = ref false in
  let saved = ref None and ops = ref [] in
  Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/get-case-page", [_; W.String "Fresh"] ->
        if A.live_buffer "b1" = "[[Fresh]]" then begin
          Editor_actions.update_model "b1" (fun m -> Edit_model.splice m m.caret m.caret " more");
          Ops.schedule_save "b1" "[[Fresh]] more"
        end;
        Js.Promise.resolve W.Nil
    | "thread-api/get-case-page", _ -> Js.Promise.resolve (entity page day)
    | "thread-api/pull", [_; _; W.Array [W.Keyword "block/uuid"; W.Uuid "b1"]] ->
        Js.Promise.resolve (W.Map [W.kw "block/refs", W.List !refs])
    | "thread-api/get-blocks", [_; W.Array [request]]
      when W.map_get_string request "id" = Some "Missing" ->
        Js.Promise.reject (Failure "reference lookup failed")
    | "thread-api/get-blocks", [_; W.Array [request]] ->
        if !type_during_lookup && W.map_get_uuid request "id" = Some journal then begin
          type_during_lookup := false;
          Editor_actions.update_model "b1" (fun m -> Edit_model.splice m m.caret m.caret " more");
          Ops.schedule_save "b1" (A.live_buffer "b1")
        end;
        let target = match W.map_get_uuid request "id" with
          | Some id when id = day || id = journal -> entity journal day
          | Some id when id = page -> entity page day
          | Some id when id = block_id -> entity block_id day
          | Some "Fresh" when Option.is_some !saved -> entity page "Fresh"
          | _ -> W.Nil in
        Js.Promise.resolve (W.List [W.Map [W.kw "block", target]])
    | "thread-api/apply-outliner-ops", [_; W.Array [op]; _] ->
        (match op with
         | W.Array [W.Keyword "save-block"; W.Array (block :: _)] ->
             saved := W.map_get_string block "block/title"
         | _ -> ());
        ops := op :: !ops;
        Js.Promise.resolve (W.Map [])
    | _ -> worker.invoke_fn name args) };
  let choose name =
    let ref_text = "[[" ^ name ^ "]]" in
    let buffer = ref_text ^ "#Atlas" in
    set_editing ~uuid:"b1" ~buffer ~caret:(String.length buffer) ~base:"";
    Popups_state.open_ac ~tpos:(String.length ref_text) popup Popups_state.Tag_search;
    let ac = Option.get (Popups_state.get popup).ac in
    let choice = Popups_state.{label="Atlas"; title="Atlas"; alias=None; class_id=42;
                               flashcard_class=false; icon=None; show_chip=true} in
    Popups_state.apply_tag popup ac ~existing:(Some choice) ~inline:false choice.title
  in
  let tagged id = List.mem (Ops.set_block_property id "block/tags" (W.Int 42)) !ops in
  choose "Fresh";
  check "an adjacent tag never previews on the source" (S.pending_tags_for "b1" = []);
  let* () = h.wait_ms 25 in
  let* () = Ops.flush_pending_save () in
  let* () = h.wait_ms 25 in
  check "typing through the initial save still tags the new page"
    (Option.exists (String.ends_with ~suffix:"]] more") !saved && tagged page && not (tagged "b1"));
  eqs "adjacent tags preserve later typing" "[[Fresh]] more" (A.live_buffer "b1");
  let collision name title expected message =
    reset_editor ();
    stage_page h [ Test_check.block "b1" title ];
    saved := None;
    ops := [];
    choose name;
    let* () = h.wait_ms 25 in
    check message (!saved = Some ("[[" ^ expected ^ "]]") && tagged expected);
    Js.Promise.resolve ()
  in
  let* () = collision day "" journal "a new journal link saves and tags the same day" in
  refs := [entity journal day];
  let text = "[[" ^ day ^ "]] more" in
  Editor_actions.update_model "b1" (fun m -> Edit_model.splice m m.caret m.caret " more");
  Ops.schedule_save "b1" text;
  let* () = Ops.flush_pending_save () in
  check "continued typing keeps the tagged journal UUID"
    (!saved = Some ("[[" ^ journal ^ "]] more"));
  let iso = "2024-12-18" in
  refs := [entity journal iso];
  let* () = collision iso ("[[" ^ journal ^ "]]") journal
      "an existing journal keeps its UUID with a custom date format" in
  Ops.schedule_save "b1" ("[[" ^ iso ^ "]] more");
  let* () = Ops.flush_pending_save () in
  check "continued typing preserves custom journal references"
    (!saved = Some ("[[" ^ journal ^ "]] more"));
  reset_editor ();
  stage_page h [ Test_check.block "b1" "" ];
  refs := [];
  ops := [];
  saved := None;
  type_during_lookup := true;
  choose day;
  let* () = h.wait_ms 25 in
  let* () = Ops.flush_pending_save () in
  check "superseding the first save keeps the selected reference"
    (tagged journal && !saved = Some ("[[" ^ journal ^ "]] more"));
  refs := [W.Map [W.kw "block/uuid", W.Uuid block_id; W.kw "block/title", W.String day]];
  let* () = collision day ("[[" ^ block_id ^ "]]") journal
      "a saved UUID block with the same title cannot take a named page tag" in
  refs := [entity page day];
  let* () = collision day ("[[" ^ page ^ "]]") page
      "a saved ordinary page reference wins over a same-title journal" in
  refs := [entity page "movie"; entity journal "Movie"];
  let* () = collision "Movie" ("[[" ^ page ^ "]] [[" ^ journal ^ "]]") journal
      "case-distinct page titles keep separate tag targets" in
  Ops.schedule_save "b1" "[[movie]] [[Movie]] more";
  let* () = Ops.flush_pending_save () in
  check "saving case-distinct page names preserves both identities"
    (!saved = Some ("[[" ^ page ^ "]] [[" ^ journal ^ "]] more"));
  refs := [];
  let* () = collision (" " ^ day ^ " ") "" journal
      "the saved reference and lookup both trim whitespace inside brackets" in
  refs := [entity "44444444-4444-4444-8444-444444444444" day];
  let* rejected =
    (let* _ = Ops.block_map_parsed "b1" ("[[" ^ day ^ "]]") in Js.Promise.resolve false)
    |> Js.Promise.catch (fun _ -> Js.Promise.resolve true) in
  check "a disappeared stored target is never minted as a new page" rejected;
  refs := [];
  ops := [];
  choose "Missing";
  let* () = h.wait_ms 25 in
  check "failed reference lookup restores the query without tagging the source"
    (A.live_buffer "b1" = "[[Missing]]#Atlas" && not (tagged "b1"));
  ignore (Ops.take_pending_save ());
  reset_editor ();
  install_worker ~repo:h.repo h;
  Js.Promise.resolve ()

let test_tag_attachment_failure (h : host) =
  let* () = settle h 40 in
  stage_page h [ Test_check.block "b1" "Notes" ];
  install_worker ~repo:h.repo h;
  let worker = Option.get !Runtime.worker in
  let previous_popup = !Popups_state.active in
  let popup = Popups_state.make (Signal.scheduler ()) in
  let previous_quick_add = Quick_add_state.value () in
  let attempts = ref 0 and refreshes = ref 0 in
  let attach = Ops.set_block_property "b1" "block/tags" (W.Int 42) in
  Runtime.worker := Some {worker with Worker_client.invoke_fn = (fun name args ->
    match name, args with
    | "thread-api/apply-outliner-ops", [_; W.Array [op]; _] when op = attach ->
        incr attempts;
        if !attempts <= 2 then Js.Promise.reject (Failure "attachment rejected")
        else Js.Promise.resolve (W.Map [])
    | "thread-api/get-page-blocks-tree", [_; W.Uuid "quick-page"; _] ->
        incr refreshes;
        Js.Promise.reject (Failure "refresh rejected")
    | _ -> worker.invoke_fn name args) };
  let choose () =
    set_editing ~uuid:"b1" ~buffer:"Notes #Atlas" ~caret:12 ~base:"Notes";
    Popups_state.open_ac ~tpos:6 popup Popups_state.Tag_search;
    let ac = Option.get (Popups_state.get popup).ac in
    let choice = Popups_state.{label="Atlas"; title="Atlas"; alias=None; class_id=42;
                               flashcard_class=false; icon=None; show_chip=true} in
    Popups_state.apply_tag popup ac ~existing:(Some choice) ~inline:false choice.title
  in
  choose ();
  let* () = h.wait_ms 25 in
  check "a rejected attachment removes its preview" (Editor_state.pending_tags_for "b1" = []);
  check "a rejected tag attachment restores the editor and pending save"
    (!attempts = 1 && Editor_actions.live_buffer "b1" = "Notes #Atlas"
     && Option.is_some (Ops.pending_save_for "b1"));
  ignore (Ops.take_pending_save ());
  choose ();
  set_editing ~uuid:"b1" ~buffer:"Replacement" ~caret:11 ~base:"Notes";
  let* () = h.wait_ms 25 in
  check "a rejected attachment leaves a replacement editor alone"
    (!attempts = 2 && Editor_actions.live_buffer "b1" = "Replacement");
  Dialogs_state.open_ "quick-add";
  Quick_add_state.set (fun _ ->
    {page_uuid = Some "quick-page"; blocks = [Test_check.block "b1" "Notes"]});
  choose ();
  let* () = h.wait_ms 25 in
  check "a failed refresh retires the pending preview" (Editor_state.pending_tags_for "b1" = []);
  check "a failed refresh after successful attachment cannot restore the query"
    (!attempts = 3 && !refreshes > 0 && Editor_actions.live_buffer "b1" = "Notes"
     && Option.is_none (Ops.pending_save_for "b1"));
  ignore (Ops.take_pending_save ());
  (* The close is incidental cleanup here; clear the synthetic overlay editor
     first so its now-real retirement cannot outlive this fixture's worker. *)
  reset_editor ();
  Dialogs_state.close_named "quick-add";
  Quick_add_state.set (fun _ -> previous_quick_add);
  Popups_state.active := previous_popup;
  Runtime.worker := Some worker;
  Js.Promise.resolve ()

let test_journal_refresh_identity () =
  let row i = block (string_of_int i) "Journal row" in
  let previous = List.init 600 row in
  let inserted = block "new" "Inserted" in
  let child = block "child" "Child" in
  let refresh = List.init 600 (fun i ->
    if i = 592 then block ~children:[child] "592" "Updated" else row i) in
  let merged = Model.merge_blocks previous (inserted :: List.rev refresh) in
  check "journal refresh preserves new order and reuses only unchanged rows"
    (List.hd merged == inserted &&
     List.for_all2 (fun old fresh ->
       if old.Model.block_uuid = Some "592" then
         fresh.Model.block_title = "Updated" && fresh.block_children = [child]
       else old == fresh)
       previous (List.rev (List.tl merged)))

let run (_h : host) =
  test_journal_refresh_identity ();
  test_measure_deferred ();
  test_stale_line_ranges ();
  test_external_paste_text_transforms ()

(* async stage: chained into the drive runner's promise drain *)
let async_stage (h : host) : unit Js.Promise.t =
  let saved = h.snapshot () in
  let* () = test_structured_paste_completion h in
  let* () = test_numbering_preserves_unedited_title h in
  let* () = test_code_conversion_focus h in
  let* () = test_calculator_exit_structure h in
  let* () = test_template_does_not_save_search_title h in
  let* () = test_slash_cancellation_titles h in
  let* () = test_authoritative_route_miss h in
  let* () = test_composition h ~preview:"zh" ~commit:"中" in
  let* () = test_composition h ~preview:U.jamo ~commit:(U.ga ^ U.e_nfd ^ U.woman_technologist_medium) in
  let* () = test_save_debounce h "x" "y" in
  let* () = test_save_debounce h (U.yosh ^ U.woman_technologist_medium) (U.hebrew ^ U.e_nfd) in
  let* () = test_leading_blank_line h in
  let* () = test_acknowledged_save_before_broadcast h in
  let* () = test_embed_persists_erased_buffer h in
  let* () = test_pending_save_order h in
  let* () = test_fast_switch_waits_for_submitted_text h in
  let* () = test_suggestion_selection_commits_pending_save h in
  let* () = test_pending_embed_selection h in
  let* () = test_node_reference_suggestions h in
  let* () = test_page_title_reuse h in
  let* () = test_slash_choice_retry h in
  let* () = test_tag_alias_completion h in
  let* () = test_tag_creation_failure h in
  let* () = test_adjacent_tag_completion h in
  let* () = test_tag_attachment_failure h in
  let* () = test_query_selection_conversion h in
  let* () = test_query_navigation_conversion h in
  let* () = test_youtube_timestamp_selection h in
  let* () = test_quick_add_opening h in
  let* () = test_quick_add_current_user_block h in
  let* () = test_quick_add_reuses_current_user_block h in
  let* () = test_quick_add_pending_indent h in
  let* () = test_reference_preview h in
  let* () = test_autocomplete_dismiss_resumes_pending_save h in
  let* () = test_autocomplete_explicit_flush h in
  let* () = test_page_selection_preserves_immediate_typing h in
  let* () = test_autocomplete_save_gate_is_block_scoped h in
  let* () = test_queued_input h in
  let* () = test_failed_apply_keeps_base h in
  let* () = test_resync_clean_dirty h in
  let* () = test_quick_add_resync_preserves_saved_draft h in
  let* () = test_quick_add_markup_conversion h in
  let* () = test_undo_redo_resync h in
  let* () = test_keyboard_context_menu h in
  let* () = test_keyboard_favorite_context_menu h in
  let* () = test_enter_split h in
  let* () = test_enter_at_block_start_inserts_above h in
  let* () = test_new_block_command_ignores_quick_add_binding h in
  let* () = test_exit_during_input h in
  let* () = test_fast_numbered_enter h in
  let* () = test_fast_enter_backspace_empty_new_block h in
  let* () = test_library_empty_entry_discard_ops h in
  let* () = test_library_enter_sibling_placement h in
  let* () = test_submit_on_enter_exits_without_insert h in
  let* () = test_delete_merge_next h in
  let* () = test_modified_delete_boundary h in
  let* () = test_continuous_delete_xfail h in
  let* () = test_backspace_merge_prev h in
  let* () = test_master_boundary_parity h in
  let* () = test_comments_area_arrow_navigation h in
  let* () = test_title_down_into_embed h in
  let* () = test_draft_selection_restoration h in
  let* () = test_comment_selection_targets h in
  let* () = test_comment_current_context h in
  let* () = test_comment_insert_and_delete_contract h in
  let* () = test_backspace_crosses_journal_boundary h in
  let* () = test_cross_journal_move_keeps_descendants h in
  let* () = test_indent_outdent h in
  let* () = test_indent_undo_key_dispatch h in
  let* () = test_indent_type_double_undo_caret h in
  let* () = test_indent_undo_restores_start_pos h in
  let* () = test_clipboard_text_paste_editor_lifetime h in
  let* () = test_memory_clipboard_block_paste h in
  let* () = test_markdown_paste_extract_lifetime h in
  let* () = test_collapsed_parent_structured_clipboard h in
  let* () = test_cut_selection_waits_for_clipboard_write h in
  let* () = test_select_parent_block_targets h in
  let* () = test_exit_waits_for_save h in
  let* () = test_exit_race_preserves_clicked_editor h in
  let* () = test_shift_exit_without_click_selects h in
  let* () = test_rejected_exit_save_preserves_clicked_editor h in
  let* () = test_modifier_select_preserves_sidebar_scope h in
  let* () = test_sidebar_escape_selection h in
  let* () = test_select_all_exit h in
  let* () = test_task_cycle h in
  let* () = test_number_list_shortcut h in
  let* () = test_backtick_fence_conversion h in
  let* () = test_quote_prefix_conversion h in
  let* () = test_enter_edit_origin h in
  let* () = test_exit_after_navigation h in
  let* () = test_navigation_retires_dirty_editor h in
  let* () = test_grouped_redo_skips_unmounted_editor_cursor h in
  let* () = test_history_after_navigation h in
  let* () = test_navigation_history h in
  let* () = test_property_history h in
  let* () = test_page_ref_races h in
  let* () = test_alias_tab h in
  let* () = test_page_delete_history h in
  let* () = test_queued_history_origin h in
  let* () = test_delete_selection_history h in
  let* () = test_property_command_refresh h in
  let* () = test_page_icon_refresh h in
  let* () = test_journal_property_refresh h in
  let* () = test_journal_batch_page_fields h in
  test_selection_direction h;
  let* () = test_selected_open h in
  let* () = test_toggle_open_blocks h in
  let* () = test_scoped_collapse_commands h in
  let* () = test_indent_selected_descendant h in
  let* () = test_scoped_indent_target h in
  let* () = test_move_block_chord h in
  let* () = test_platform_delete h in
  let* () = test_ctrl_shift_vertical_arrows h in
  let* () = test_text_selection_arrows h in
  test_multi_selection_arrows h;
  let* () = test_zoom_structure_boundary h in
  let* () = test_native_drag_rect_reply h in
  let* () = test_native_drag_release_uses_last_preview h in
  let* () = test_native_drag_zone_uses_content_left h in
  let* () = test_native_drag_scoped_drop h in
  let* () = test_native_drag_inside_embed h in
  let* () = test_native_drag_embed_top_pending_release_uses_preview h in
  let* () = test_native_drag_embed_top_pending_ignores_other_row_preview h in
  let* () = test_native_drag_embed_top_journal_day_boundary h in
  let* () = test_native_drag_embed_top_journal_copy_does_not_shadow_host h ~nested:false in
  let* () = test_native_drag_embed_top_journal_copy_does_not_shadow_host h ~nested:true in
  let* () = test_native_drag_embed_top_alt_targets_structural_host h in
  let* () = test_alt_drag_appends_after_last_child h in
  let* () = test_drag_selection_state h in
  let* () = test_drop_top_owner h in
  test_settings_shortcuts h;
  let* () = test_zoom_out_origin h in
  let* () = test_append_owner h in
  let* () = test_recent_pages_storage_order h in
  let* () = test_ui_request_resolution h in
  let* () = test_route_document_title h in
  let* () = test_page_block_deep_link h in
  let* () = test_favorite_toggle_uses_persisted_state h in
  let* () = test_asset_insert_placement h in
  let* () = test_breadcrumb_parent_loading h in
  h.restore saved;
  Js.Promise.resolve ()
