(* Flashcards modal state — deck list (logseq.class/Cards blocks), the
   selected deck, and the due card blocks for it.

   Entry point: `ls:open-cards` CustomEvent (optionally {eid} — the
   Cards block's db/id, like cljs [:modal/show-cards cards-id]) —
   dispatched by the left sidebar's .flashcards-nav link and the
   Practice button on a Cards block. Escape closes the modal; the
   global Dismiss_all path also listens for Escape but this state is
   area-local, so we handle it here. *)

open Promise_ext

type deck =
  { deck_eid : int
  ; deck_uuid : string
  ; deck_label : string
  }

type status = Closed | Opening | Loading | Ready | Failed

type t =
  { status : status Signal.state
  ; decks : deck list Signal.state
  ; sel : int Signal.state (* -1 = All cards *)
  ; selected_deck_eid : int option ref
  ; opts_open : bool Signal.state
  ; cards : int array Signal.state (* due block eids *)
  ; has_cards : bool Signal.state
  ; pos : int Signal.state
  ; phase : string Signal.state
      (* cljs fsrs.cljs *phase: "init" | "show-cloze" | "show-answer" *)
  ; cur : Model.block option Signal.state (* current card's block tree *)
  ; crumbs : (string * string) list Signal.state (* ancestor UUIDs and titles *)
  ; due_labels : string list Signal.state (* per-rating "in <time>" hints *)
  ; info_open : bool Signal.state
  ; grading : bool Signal.state
  ; session : int ref
  }

module Pane = Workspace_sdk.Pane
let provider = lazy (Pane.describe "logseq.flashcards")
let descriptor () = Lazy.force provider
type review = { next: string; children: bool; reveal: bool;
                prompt: string option; actions: string list }

let review_view cloze phase =
  let open Workspace_sdk in
  let data = Pane.view (descriptor ()) ["phase", String phase; "cloze", Bool cloze] in
  { next = string (member "next" data); children = boolean (member "children" data);
    prompt = Json.as_string (member "prompt" data);
    reveal = boolean (member "reveal" data); actions = list string (member "actions" data) }

let next_phase cloze phase = (review_view cloze phase).next
let ratings () = (descriptor ()).actions

let st_ref : t option ref = ref None

let repo = Runtime.repo

let enabled () = Model.flashcards_enabled (Runtime.model ())

let active st graph session =
  enabled () && Runtime.signal_get st.status <> Closed
  && repo () = graph && !(st.session) = session

(* Mounted panes and the modal share in-flight ratings. Only due queues
   drop a card when another session schedules it. *)
type queue = { graph : string; review : t; practice : bool }
let queues : queue list ref = ref []
let pending_grades = Hashtbl.create 4

let restart st =
  queues := List.filter (fun q -> q.review != st) !queues;
  incr st.session;
  Runtime.signal_set st.grading false

let accept_load st graph session =
  if not (enabled ()) || !(st.session) <> session then false
  else if repo () <> graph then (restart st; Runtime.signal_set st.status Closed; false)
  else Runtime.signal_get st.status <> Closed

let begin_load st =
  if Runtime.signal_get st.status <> Opening then Runtime.signal_set st.status Loading

let q repo query =
  Runtime.invoke2 "thread-api/q" (Wire.String repo)
    (Wire.Array [ Wire.String query ])

let cards_class_eid repo =
  let* w = q repo "[:find ?e . :where [?e :db/ident :logseq.class/Cards]]" in
  Js.Promise.resolve (Wire.as_int w)

let cards_class_uuid repo =
  let* w =
    q repo
      "[:find ?u . :where [?e :db/ident :logseq.class/Cards] \
       [?e :block/uuid ?u]]"
  in
  Js.Promise.resolve (Wire.as_uuid w)

(* cljs db-content/recur-replace-uuid-in-block-title (single pass — no
   recursive ref-of-ref resolution): [[u]] -> [[title]], #[[u]] -> #title
   or #[[title]] when the title contains spaces *)
let refs_to_names title pairs =
  let title =
    List.fold_left
      (fun t (u, rt) ->
        let rep =
          if String.contains rt ' ' then "#[[" ^ rt ^ "]]" else "#" ^ rt
        in
        Title_refs.replace_all t ~pat:("#[[" ^ u ^ "]]") ~rep)
      title pairs
  in
  List.fold_left
    (fun t (u, rt) ->
      Title_refs.replace_all t
        ~pat:("[[" ^ u ^ "]]")
        ~rep:("[[" ^ rt ^ "]]"))
    title pairs

(* label = block title; blank title -> query property block's title with
   uuid refs rendered as page names *)
let deck_label repo eid title =
  if String.trim title <> "" then Js.Promise.resolve title
  else
    let* w =
      q repo
        (Printf.sprintf
           "[:find ?t . :where [%d :logseq.property/query ?qb] \
            [?qb :block/title ?t]]"
           eid)
    in
    let qt = Option.value (Wire.as_string w) ~default:"" in
    if qt = "" then Js.Promise.resolve ""
    else
      let* w =
        q repo
          (Printf.sprintf
             "[:find ?u ?rt :where [%d :logseq.property/query ?qb] \
              [?qb :block/refs ?r] [?r :block/uuid ?u] \
              [?r :block/title ?rt]]"
             eid)
      in
      let pairs =
        List.filter_map
          (fun row ->
            match Wire.elems row with
            | [ u; Wire.String rt ] -> (
                match Wire.as_uuid u with
                | Some u -> Some (u, rt)
                | None -> (
                    match Wire.as_string u with
                    | Some u -> Some (u, rt)
                    | None -> None))
            | _ -> None)
          (Wire.elems w)
      in
      Js.Promise.resolve (refs_to_names qt pairs)

let decks_of_wire repo w =
  let items =
    match w with
    | Wire.Array xs | Wire.List xs -> xs
    | _ -> []
  in
  let* a =
    items
    |> List.filter_map (fun e ->
           match Wire.map_get_int e "db/id", Wire.map_get_uuid e "block/uuid" with
           | Some eid, Some uuid ->
               Some (eid, uuid, Wire.map_get_string e "block/title")
           | _ -> None)
    |> List.map (fun (eid, uuid, title) ->
           let* label = deck_label repo eid (Option.value title ~default:"") in
           Js.Promise.resolve { deck_eid = eid; deck_uuid = uuid; deck_label = label })
    |> Array.of_list |> Js.Promise.all
  in
  Js.Promise.resolve (Array.to_list a)

let load_decks st repo =
  let session = !(st.session) in
  let* v = cards_class_eid repo in
   let* w =
     match v with None -> Js.Promise.resolve (Wire.Array [])
   | Some cid ->
       Runtime.invoke2 "thread-api/get-class-objects"
         (Wire.String repo) (Wire.Int cid)
   in
   let* decks = decks_of_wire repo w in
   if accept_load st repo session then Runtime.signal_set st.decks decks;
   Js.Promise.resolve ()

let card_at cards pos =
  if pos >= 0 && pos < Array.length cards then Some cards.(pos) else None

let ids_of_wire w =
  match w with
  | Wire.Array xs | Wire.List xs -> Array.of_list (List.filter_map Wire.as_int xs)
  | _ -> [||]

let count_cards ~due_only repo selection =
  Runtime.invoke3
    (if due_only then "thread-api/get-fsrs-due-card-block-ids"
     else "thread-api/get-fsrs-card-block-ids")
    (Wire.String repo) selection (Wire.Keyword "count")

let sel_arg st =
  let sel = Runtime.signal_get st.sel in
  if sel < 0 then Wire.String "global"
  else
    match List.nth_opt (Runtime.signal_get st.decks) sel with
    | Some d -> Wire.Int d.deck_eid
    | None -> Wire.String "global"

let set_phase st v =
  (* cljs {:show-cloze?} only past :init — Render_inline reads the flag
     when each cloze mounts *)
  Render_inline.cloze_reveal_all := (review_view false v).reveal;
  Runtime.signal_set st.phase v

(* fetch the current card's block subtree + breadcrumb + due labels *)
let load_current st repo =
  Runtime.signal_set st.cur None;
  Runtime.signal_set st.crumbs [];
  Runtime.signal_set st.due_labels [];
  let pos = Runtime.signal_get st.pos in
  let session = !(st.session) in
  let current () = accept_load st repo session && Runtime.signal_get st.pos = pos in
  match card_at (Runtime.signal_get st.cards) pos with
  | None -> Runtime.signal_set st.status Ready
  | Some eid ->
      Runtime.signal_set st.grading (Hashtbl.mem pending_grades (repo, eid));
      begin_load st;
      (let blocks =
         Runtime.invoke2 "thread-api/get-blocks" (Wire.String repo)
           (Wire.Array
              [ Wire.Map
                  [ (Wire.String "id", Wire.Int eid)
                  ; ( Wire.String "opts"
                    , Wire.Map
                        [ (Wire.String "children?", Wire.Bool true) ] )
                  ]
              ])
       in
       let parents =
         Runtime.invoke3 "thread-api/get-block-parents"
           (Wire.String repo) (Wire.Int eid) (Wire.Int 8) in
       let* w, parents = Js.Promise.all2 (blocks, parents) in
       let blk : Model.block option =
         match Wire.elems w with
         | [ pair ] -> (
             match Decode.nest_get_blocks pair with
             | Some w -> Some (Decode.block_of_wire w)
             | None -> (
                 match Wire.block_of_pair pair with
                 | Some (Wire.Map _ as b) -> Some (Decode.block_of_wire b)
                 | _ -> None))
         | _ -> None
       in
       let crumbs =
         List.filter_map
           (fun p ->
             let title = match Wire.map_get_string p "block/title" with
               | Some title -> Some title
               | None -> Wire.map_get_string p "block/name" in
             Option.bind (Wire.map_get_uuid p "block/uuid") (fun uuid ->
               Option.map (fun title -> uuid, title) title))
           (Wire.elems parents)
       in
       let blk = match blk with
         | Some block -> block
         | None -> failwith "Flashcard could not be loaded" in
       if current () then Runtime.publish_together (fun () ->
         Signal.set st.crumbs crumbs;
         Signal.set st.cur (Some blk);
         Signal.set st.status Ready);
       (* due hints on the rating buttons — cljs btn-with-shortcut shows
          util/human-time of each rating's next :due *)
       let* w = Pane.pull (descriptor ()) ~repo eid in
       if current () then (
         let now = Int64.of_float (Ui_services.time_now ()) in
         Runtime.signal_set st.due_labels (Pane.preview (descriptor ()) ~now w));
       Js.Promise.resolve ())
      |> Js.Promise.catch (fun error ->
           Ui_services.log_error ("flashcard card load failed", error);
           if current () then Runtime.signal_set st.status Failed;
           Js.Promise.resolve ())
      |> ignore

let load_cards ?(practice = false) st repo =
  restart st;
  queues := { graph = repo; review = st; practice } :: !queues;
  let session = !(st.session) in
  begin_load st;
  Runtime.signal_set st.cur None;
  Runtime.signal_set st.cards [||];
  Runtime.signal_set st.has_cards false;
  (* Fetch a single queue. Only an empty due queue needs a second
     request to distinguish an empty deck from a completed deck. *)
  (let selection = sel_arg st in
   let* result = Runtime.invoke2
     (if practice then "thread-api/get-fsrs-card-block-ids"
      else "thread-api/get-fsrs-due-card-block-ids")
     (Wire.String repo) selection in
   let cards = ids_of_wire result in
   let* has_cards =
     if Array.length cards > 0 then Js.Promise.resolve true
     else if practice || not (accept_load st repo session) then Js.Promise.resolve false
     else
       let* count = count_cards ~due_only:false repo selection in
       Js.Promise.resolve (Option.get (Wire.as_int count) > 0) in
   if accept_load st repo session then (
     Runtime.signal_set st.has_cards has_cards;
     Runtime.signal_set st.cards cards;
     Runtime.signal_set st.pos 0;
     set_phase st "init";
     load_current st repo);
   Js.Promise.resolve ())
  |> Js.Promise.catch (fun error ->
       Ui_services.log_error ("flashcard session load failed", error);
       if accept_load st repo session then Runtime.signal_set st.status Failed;
       Js.Promise.resolve ())
  |> ignore

(* Reload the deck list and the selected scope after a failed fetch.
   The deck selection survives — only the data is refetched. *)
let reload st =
  if enabled () then begin
    restart st;
    Runtime.publish_together (fun () ->
      begin_load st;
      Signal.set st.decks [];
      Signal.set st.sel (-1);
      Signal.set st.opts_open false);
    let r = repo () in
    if r = "" then Runtime.signal_set st.status Ready
    else begin
      let session = !(st.session) in
      ignore
        ((let* () = load_decks st r in
          if accept_load st r session then begin
            let index =
              match !(st.selected_deck_eid) with
              | None -> -1
              | Some eid -> List.find_index (fun d -> d.deck_eid = eid)
                  (Runtime.signal_get st.decks) |> Option.value ~default:(-1) in
            Runtime.signal_set st.sel index;
            load_cards st r
          end;
          Js.Promise.resolve ())
         |> Js.Promise.catch (fun error ->
              Ui_services.log_error ("flashcard deck load failed", error);
              if accept_load st r session then Runtime.signal_set st.status Failed;
              Js.Promise.resolve ()))
    end
  end

let refresh_due_count = ref (fun () -> ())

let advance st graph =
  Runtime.signal_set st.grading false;
  set_phase st "init";
  Runtime.signal_set st.pos (Runtime.signal_get st.pos + 1);
  load_current st graph

let set_pending graph eid pending =
  if pending then Hashtbl.add pending_grades (graph, eid) ()
  else Hashtbl.remove pending_grades (graph, eid);
  List.iter (fun { graph = r; review; _ } ->
    if r = graph && card_at (Runtime.signal_get review.cards)
        (Runtime.signal_get review.pos) = Some eid then
      Runtime.signal_set review.grading pending) !queues

let complete_grade source session graph eid =
  List.iter (fun { graph = r; review = st; practice } ->
    let original = st == source && !(st.session) = session in
    if r = graph && (original || not practice) then begin
      let cards = Runtime.signal_get st.cards and pos = Runtime.signal_get st.pos in
      if card_at cards pos = Some eid then advance st graph
      else if Array.length cards = 0 && List.mem (Runtime.signal_get st.status) [Opening; Loading]
      then load_cards st graph
      else match Array.find_index ((=) eid) cards with
        | Some i when i > pos ->
            (* Keep the current question and all progress before it. *)
            Runtime.signal_set st.cards
              (Array.init (Array.length cards - 1) (fun j -> cards.(if j < i then j else j + 1)))
        | _ -> ()
    end) !queues

(* cljs rate-card! -> repeat-card! -> set-block-properties! *)
let rate st rating =
  let graph = repo () and session = !(st.session) in
  let pos = Runtime.signal_get st.pos in
  if graph <> "" && active st graph session && not (Runtime.signal_get st.grading) then
    let view = review_view false (Runtime.signal_get st.phase) in
    match card_at (Runtime.signal_get st.cards) pos with
    | Some eid when List.mem rating view.actions ->
        set_pending graph eid true;
        (let* block = Pane.pull (descriptor ()) ~repo:graph eid in
         let* () =
           if not (enabled ()) || repo () <> graph then Js.Promise.resolve ()
           else
             let now = Int64.of_float (Ui_services.time_now ()) in
             let* () = Pane.apply (descriptor ()) ~now ~action:rating block in
             if repo () = graph then (
               complete_grade st session graph eid;
               !refresh_due_count ());
             Js.Promise.resolve () in
         set_pending graph eid false;
         Js.Promise.resolve ())
        |> Js.Promise.catch (fun error ->
          set_pending graph eid false;
          Ui_services.log_error ("Card grading failed", error);
          if repo () = graph then
            Toast.error (I18n.t1 "ui/error-boundary-error" "cards-grade:failed");
          Js.Promise.resolve ())
        |> ignore
    | _ -> ()

let toggle_opts st =
  if enabled () then
    Runtime.signal_set st.opts_open (not (Runtime.signal_get st.opts_open))

let close_opts st = Runtime.signal_set st.opts_open false

let toggle_info st =
  if enabled () then
    Runtime.signal_set st.info_open (not (Runtime.signal_get st.info_open))

let close_info st = Runtime.signal_set st.info_open false

let select_deck st i =
  if enabled () then begin
    st.selected_deck_eid :=
    (if i < 0 then None
     else Option.map (fun d -> d.deck_eid)
            (List.nth_opt (Runtime.signal_get st.decks) i));
    Runtime.signal_set st.sel i;
    Runtime.signal_set st.opts_open false;
    let r = repo () in
    if r = "" then () else load_cards st r
  end

(* cljs practice-again! — review the whole scope, due or not *)
let practice_again st =
  let graph = repo () in
  if enabled () && graph <> "" then load_cards ~practice:true st graph

let card_keys = Keymap_data.chord ()

let close st =
  Keymap_data.reset_chord card_keys;
  restart st;
  Runtime.signal_set st.status Closed;
  Render_inline.cloze_reveal_all := false;
  Runtime.signal_set st.info_open false;
  !refresh_due_count ()

(* Append a Cards block to today's journal, then open the new block. *)
let add_cards_block st =
  let r = repo () in
  let session = !(st.session) in
  if enabled () && r <> "" then
    ignore
      (let* _ = Graph.create_today_journal r in
       let title = Dates.today () in
       let* page =
         Runtime.invoke2 "thread-api/get-case-page" (Wire.String r)
           (Wire.String title)
       in
       match Wire.map_get_uuid page "block/uuid" with
       | None -> Js.Promise.resolve ()
       | Some _ when not (active st r session) -> Js.Promise.resolve ()
       | Some puuid ->
           let uuid = Ui_services.env_random_uuid () in
           let* _ =
             Outliner_ops.apply
               ~opts:(Outliner_ops.op_opts "insert-blocks")
               [ Outliner_ops.insert_blocks ~bottom:true
                   [ Wire.Map
                       [ (Wire.String "block/uuid", Wire.Uuid uuid)
                       ; (Wire.String "block/title", Wire.String "")
                       ; ( Wire.Keyword "block/tags"
                         , Wire.Set [ Wire.Keyword "logseq.class/Cards" ] )
                       ]
                   ]
                   puuid ~sibling:false
               ]
           in
           if active st r session then (
             close st;
             Sidebar_state.navigate_to_page uuid);
           Js.Promise.resolve ())

let reset_review st =
  Runtime.signal_set st.status Opening;
  Runtime.signal_set st.info_open false;
  Runtime.signal_set st.cards [||];
  Runtime.signal_set st.has_cards false;
  Runtime.signal_set st.pos 0;
  Runtime.signal_set st.cur None;
  Runtime.signal_set st.crumbs [];
  set_phase st "init";
  !refresh_due_count ()

let start_review st eid_opt =
  if enabled () then begin
    reset_review st;
    st.selected_deck_eid := eid_opt;
    reload st
  end

let start_all_cards st =
  if enabled () then begin
    restart st;
    reset_review st;
    st.selected_deck_eid := None;
    Runtime.signal_set st.sel (-1);
    let r = repo () in
    if r = "" then Runtime.signal_set st.status Ready
    else load_cards st r
  end

(* due-count badge for the sidebar nav — cljs :srs/cards-due-count *)
module Due_count = State_cell.Make (struct
    type t = int
    let name = "cards-due-count"
  end)

let () =
  refresh_due_count :=
    fun () ->
      let r = repo () in
      if enabled () && r <> "" && Due_count.ready () then
        (let* w = count_cards ~due_only:true r (Wire.String "global") in
         if r = repo () && enabled () then
           Option.iter (fun count -> Due_count.set (fun _ -> count)) (Wire.as_int w);
         Js.Promise.resolve ())
        |> ignore

let update_due_count () = !refresh_due_count ()

let open_modal st eid_opt = start_review st eid_opt

let toggle_modal st eid_opt =
  if Runtime.signal_get st.status <> Closed then close st
  else open_modal st eid_opt

let open_cards eid_opt =
  match !st_ref with
  | Some st -> open_modal st eid_opt
  | None -> ()

(* fsrs.cljs has-cloze? *)
let has_cloze (s : string) =
  let needle = "{{cloze " in
  let ls = String.length s and ln = String.length needle in
  let rec go i =
    i + ln <= ls && (String.sub s i ln = needle || go (i + 1))
  in
  go 0

let cur_has_cloze st =
  match Runtime.signal_get st.cur with
  | Some b -> has_cloze b.Model.block_title
  | None -> false

let advance_phase st =
  if enabled () then
    set_phase st
      (next_phase (cur_has_cloze st) (Runtime.signal_get st.phase))

(* cljs shortcut.handler/cards: s toggles answers, 1-4 click the
   rating buttons (visible when next-phase = :init). The deck
   combobox (.ls-cards-select) often holds focus after open — do not
   treat it as a text field or s/1-4 never fire (master still grades). *)
let on_keydown ?(escape_close = true) ev st =
  if not (enabled ()) then Keymap_data.reset_chord card_keys
  else
    let editing =
      Editor_state.editing () <> None
      || Option.fold ~none:false
           ~some:(fun target ->
             target.Ui_services.closest
               "input, textarea, [contenteditable]" <> None
             || (target.Ui_services.closest "select" <> None
                 && target.Ui_services.closest
                      ".ls-cards-select, .ls-dialog-flashcards, .ls-flashcards-pane" = None))
           ev.Ui_services.target
    in
    let status = Runtime.signal_get st.status in
    if escape_close && not ev.Ui_services.composing && status = Opening
       && ev.Ui_services.key = Some "Escape"
    then close st
    else if editing || ev.Ui_services.composing || status = Closed
    then Keymap_data.reset_chord card_keys
    else
      let commands = List.map (fun (id, _, _, _) -> "cards/" ^ id, id) (ratings ()) in
      let matched = Keymap_data.match_event card_keys
        ~ids:("cards/toggle-answers" :: List.map fst commands) ev in
      let consume () = ev.Ui_services.prevent_default (); ev.Ui_services.stop_immediate () in
      match matched with
      | Keymap_data.No_match when escape_close && ev.Ui_services.key = Some "Escape" ->
          consume (); close st
      | _ when status <> Ready -> Keymap_data.reset_chord card_keys
      | Keymap_data.Command "cards/toggle-answers" -> consume (); advance_phase st
      | Keymap_data.Command command ->
          consume ();
          Option.iter (rate st) (List.assoc_opt command commands)
      | Keymap_data.Prefix -> consume ()
      | Keymap_data.No_match -> ()

let create owner : t =
  { status = Signal.state owner Closed
  ; decks = Signal.state owner []
  ; sel = Signal.state owner (-1)
  ; selected_deck_eid = ref None
  ; opts_open = Signal.state owner false
  ; cards = Signal.state owner [||]
  ; has_cards = Signal.state owner false
  ; pos = Signal.state owner 0
  ; phase = Signal.state owner "init"
  ; cur = Signal.state owner None
  ; crumbs = Signal.state owner []
  ; due_labels = Signal.state owner []
  ; info_open = Signal.state owner false
  ; grading = Signal.state owner false
  ; session = ref 0
  }

let install_modal_listeners ~scope st =
  let eid_opt ev =
    match ev.Ui_services.detail "eid" with
    | Some s -> int_of_string_opt s
    | None -> None
  in
  Ui_services.dom_subscribe_document_event ~scope "ls:open-cards" (fun ev ->
      open_modal st (eid_opt ev));
  Ui_services.dom_subscribe_document_event ~scope "ls:toggle-cards" (fun ev ->
      toggle_modal st (eid_opt ev));
  Ui_services.dom_subscribe_document_event ~scope ~capture:true "keydown" (fun ev ->
      on_keydown ev st)

let init (ms : Model.t Signal.signal) : t =
  match !st_ref with
  | Some st -> st
  | None ->
      let st = create (Signal.signal_owner ms) in
      st_ref := Some st;
      st

let ensure ms = ignore (init ms)
