(* Parity regression tests: pin LUI (deps/ui) behavior to the
   Electron/cljs app on origin/master. Coverage is organized by module
   aligned with master's feature areas; each group cites the cljs source
   it encodes.

   The suite mounts one full `View.view` app session on the Drive
   recording backend (overlays, toasts, dialogs and popups all render
   into its tree), then drives:

   - autocomplete popups through the real Popups_view.handle_keydown
     document-capture handler plus Popups_state.open/ac_update/apply
   - editor keys through Stub_dom.keydown -> Editor_keys.on_keydown ->
     apply_input, the same funnel the web host uses
   - block context menus through Popups_state.open_cm + handle_keydown
     (a stub #block-context-menu DOM fixture carries the target)
   - page menus through Page_menu.view mounted over a route_page model
   - the settings dialog through Settings_page.modal_body + set_tab
   - property cells through Properties_value.commit_or_cancel
   - the sidebar nav through Left_sidebar_view.nav_group

   Worker writes are asserted on the apply-outliner-ops payloads the
   recording fake worker handler logs. *)

open Test_check
module M = Drive.Model
module S = Drive.Session
module Wv = Lui_protocol
module W = Wire
module P = Popups_state

(* ---------- small tree helpers ---------- *)

let nodes s = M.all_nodes s.S.tree

let cls_of (n : M.node) =
  Option.value (M.string_prop n "style-class") ~default:""

let has_tok n tok =
  List.mem tok
    (List.filter (fun s -> s <> "") (String.split_on_char ' ' (cls_of n)))

let find_where s pred = List.filter pred (nodes s)

let find_text s text =
  List.exists (fun n -> M.string_prop n "text" = Some text) (nodes s)

let rec subtree_contains s n pred =
  pred n
  || List.exists (fun c -> subtree_contains s c pred)
       (M.children s.S.tree n.M.id)

let data_attr (n : M.node) k =
  match M.string_prop n "data-attrs" with
  | Some payload -> List.assoc_opt k (Wv.data_attrs_decode payload)
  | None -> None

let rec after n f =
  ignore
    (Js.Promise.(resolve () |> then_ (fun () ->
         if n <= 0 then (f (); Js.Promise.resolve ())
         else (after (n - 1) f; Js.Promise.resolve ()))))

(* ---------- fabricated document events ---------- *)

(* same shape shared_ui_regression_test feeds Popups_view.handle_keydown *)
let key_event ?(meta = false) ?(ctrl = false) ?(shift = false)
    ?(alt = false) ?(composing = false) ?(code = None) key : Ui_services.ev =
  { Ui_services.x = 0.; y = 0.; shift; meta; ctrl
  ; alt; composing; key = Some key; key_char = None
  ; buttons = 0; button = 0; repeat = false
  ; movement_x = 0.; movement_y = 0.; default_prevented = false
  ; target = None; touches = []
  ; detail = (fun name -> if name = "code" then code else None)
  ; detail_json = (fun _ -> None)
  ; clipboard_get = (fun _ -> "")
  ; clipboard_snapshot = (fun () -> Ui_services.empty_clipboard_snapshot)
  ; clipboard_set = (fun _ _ -> ())
  ; data_transfer_get = (fun _ -> "")
  ; files = []; has_files = false
  ; prevent_default = (fun () -> ())
  ; stop_propagation = (fun () -> ())
  ; stop_immediate = (fun () -> ()) }

let keydown ?(meta = false) ?(ctrl = false) ?(shift = false) st key =
  let consumed = ref false in
  Popups_view.handle_keydown st
    { (key_event ~meta ~ctrl ~shift key) with
      Ui_services.prevent_default = (fun () -> consumed := true)
    ; stop_immediate = (fun () -> consumed := true) };
  !consumed

(* ---------- app session ---------- *)

let registry () =
  let r = Lui_extension.registry () in
  Logseq_emoji.register r;
  Logseq_katex.register r;
  Logseq_el.register r;
  Logseq_editor.register r;
  Logseq_codemirror.register r;
  Logseq_virt.register r;
  r

let staged_model = ref Model.initial

(* Editor_state readers consult Runtime.read_model; structural ops
   republish through Runtime.app_send (bound to our session in run) *)
let stage_main_session blocks =
  let p = page blocks in
  staged_model :=
    { Model.initial with
      Model.repo = Some "logseq_db_test"
    ; route = Model.Page p.Model.page_title
    ; route_page = Some p };
  Runtime.read_model := (fun () -> !staged_model);
  Runtime.current_page := Some p

(* mounts only the popups overlay layer — a full View.view would pull
   every first-mount singleton onto this session's scheduler. The app
   model still absorbs Runtime.send (toasts, menu actions), and
   Editor_state.ensure seeds the cell the editing tests need *)
let mount_app () =
  let session =
    S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
      ~initial:Model.initial ~reducer:Update.apply
      ~view:(fun ctx ms _send ->
        Editor_state.ensure ctx;
        Lui_elements.column [ Popups_view.render ms ])
      ()
  in
  (session, Option.get !P.active)

let ac_of st = (P.get st).P.ac
let cm_of st = (P.get st).P.cm

(* editing session on a block; the buffer/caret start where the caller
   puts them *)
let set_editing ?(caret = 0) ?(submit_on_enter = false) uuid buffer =
  let editing =
    Editor_state.mk_editing ~caret ~submit_on_enter ~uuid ~buffer
      ~scope:"main" ~base:buffer ()
  in
  (* a stale pending_focus (an exit/re-entry within the 300ms window)
     makes the document listener re-arm focus instead of routing the
     key; structure/pending queues would hold input hostage too *)
  Editor_state.pending_focus := None;
  Editor_state.pending_focus_actions := [];
  Editor_state.structure_owner := None;
  Editor_state.optimistic_input_replay := [];
  Editor_state.pending_edit_real := 0;
  Editor_state.set (fun st -> { st with Editor_state.editing = Some editing })

let clear_editing () =
  Editor_state.set (fun st -> { st with Editor_state.editing = None })

(* type one character through the real input funnel
   (insert_autopair + Popups_state.on_model_input) *)
let type_char uuid ch = Editor_keys.apply_input uuid (Edit_input.Insert ch)

(* ---------- recorded worker ops ---------- *)

let ops_log : W.t list ref = ref []

(* mirrors apply-outliner-ops payloads into ops_log, then delegates to
   test_drive's canned worker replies so refresh actions keep working *)
let worker_handler name args =
  (match name, args with
   | "thread-api/apply-outliner-ops", _ -> (
       match List.nth_opt args 1 with
       | Some (W.Array ops) -> ops_log := !ops_log @ ops
       | _ -> ())
   | _ -> ());
  Test_drive.worker_handler name args

let op_name_args (op : W.t) =
  match W.elems op with
  | [ W.Keyword n; W.Array args ] -> Some (n, args)
  | _ -> None

let ops_named name =
  List.filter_map
    (fun op ->
      match op_name_args op with
      | Some (n, args) when n = name -> Some args
      | _ -> None)
    !ops_log

(* ================================================================
   A. Autocomplete popups — cljs components/editor.cljs (commands,
   page/block search), ui.cljs `auto-complete` (#ui__ac, .chosen wrap,
   ac-<idx>), handler/ui.cljs auto-complete-{prev,next,complete}
   ================================================================ *)

(* cljs: "/" opens the slash popup; group banners render only while the
   popup is unfiltered; arrows wrap; ctrl+p/n alias up/down; Escape
   dismisses the popup only — the block stays in edit mode *)
let test_ac_slash st (s : ('m, 'a) S.t) =
  stage_main_session [ block "b1" "" ];
  set_editing "b1" "";
  type_char "b1" "/";
  S.flush s;
  (match ac_of st with
   | Some ac ->
       check "slash keystroke opens the commands popup" (ac.P.kind = P.Slash);
       check "slash query starts empty" (ac.P.query = "");
       check "unfiltered slash lists commands" (List.length ac.P.items > 10);
       (* cljs get-group-name banners render on group starts only while
          the popup is unfiltered *)
       check "unfiltered slash carries group headers"
         (List.exists (fun it -> it.P.ai_hdr <> None) ac.P.items);
       (match find_where s (fun n -> has_tok n "cp__commands-slash") with
        | n :: _ ->
            check "slash popup-ref is commands"
              (data_attr n "data-editor-popup-ref" = Some "commands"
               || subtree_contains s n (fun c ->
                      data_attr c "data-editor-popup-ref" = Some "commands"))
        | [] -> check "slash commands popover mounts" false);
       check "slash items render menu-link rows"
         (find_where s (fun n -> has_tok n "menu-link-wrap") <> [])
   | None -> check "slash popup opens" false);
  (* cljs auto-complete-next wraps at the last item; prev wraps at 0.
     up/ctrl+p and down/ctrl+n are the bound aliases *)
  let ac = Option.get (ac_of st) in
  let n = List.length ac.P.items in
  ignore (keydown st "ArrowDown");
  check "down moves to the next command" ((Option.get (ac_of st)).P.chosen = 1);
  ignore (keydown st "ArrowUp");
  check "up moves back" ((Option.get (ac_of st)).P.chosen = 0);
  ignore (keydown st "ArrowUp");
  check "up at the first item wraps to the last"
    ((Option.get (ac_of st)).P.chosen = n - 1);
  ignore (keydown st "ArrowDown");
  check "down at the last item wraps to the first"
    ((Option.get (ac_of st)).P.chosen = 0);
  ignore (keydown ~ctrl:true st "n");
  check "ctrl+n moves like down" ((Option.get (ac_of st)).P.chosen = 1);
  ignore (keydown ~ctrl:true st "p");
  check "ctrl+p moves like up" ((Option.get (ac_of st)).P.chosen = 0);
  (* cljs: the popup consumes arrows/enter/escape before the editor sees
     them — a consumed key sets prevent_default *)
  check "popup keys are consumed" (keydown st "ArrowDown");
  ignore (keydown st "ArrowUp");
  (* cljs: short no-match shows "No matched commands"; >2 chars past
     the last match closes the popup. Group headers stay while filtering.
     LUI serves the same EN via editor.slash/no-matched-commands. *)
  P.ac_update st ac "zz";
  (match ac_of st with
   | Some ac ->
       check "unmatched slash query falls back to 'No matched commands'"
         (List.length ac.P.items = 1
          && (List.hd ac.P.items).P.ai_act = P.Noop
          && (List.hd ac.P.items).P.ai_label
             = I18n.t "editor.slash/no-matched-commands");
       ignore (keydown st "Enter");
       check "the no-match row closes the popup" (ac_of st = None)
   | None -> check "slash popup still open" false);
  P.open_ac st P.Slash;
  S.flush s;
  (match ac_of st with
   | Some ac ->
       P.ac_update st ac "zzzzzz";
       check "long unmatched slash query closes the popup" (ac_of st = None)
   | None -> check "slash popup reopens" false);
  P.open_ac st P.Slash;
  S.flush s;
  (match ac_of st with
   | Some ac ->
       P.ac_update st ac "heading 1";
       (match ac_of st with
        | Some ac ->
            check "slash fuzzy match keeps Heading 1"
              (List.exists
                 (fun it -> it.P.ai_act = P.Editor_cmd "heading:1")
                 ac.P.items);
            check "filtered slash keeps group headers"
              (List.exists (fun it -> it.P.ai_hdr <> None) ac.P.items)
        | None -> check "slash popup still open" false)
   | None -> check "slash popup reopens" false);
  ignore (keydown st "Escape");
  check "Escape closes the slash popup" (ac_of st = None);
  check "Escape leaves the block editing"
    (Editor_state.editing_uuid () = Some "b1");
  clear_editing ()

(* cljs on-chosen for the [[ ]] command swaps editor-action to
   page-search without inserting text; cljs "Node embed" switches to
   page-embed search *)
let test_ac_slash_switch st (s : ('m, 'a) S.t) =
  stage_main_session [ block "b1" "" ];
  set_editing "b1" "";
  P.open_ac st P.Slash;
  S.flush s;
  (match ac_of st with
   | Some ac -> (
       match
         List.find_opt
           (fun it -> it.P.ai_act = P.Switch P.Page_ref)
           ac.P.items
       with
       | Some it ->
           P.apply_item st ac ~meta:false it;
           S.flush s;
           (match ac_of st with
            | Some ac' ->
                check "node-reference switches to page search"
                  (ac'.P.kind = P.Page_ref);
                (* cljs page-search-aux: blank [[ takes the first 10
                   nlp date pages *)
                check "empty page query lists nlp dates"
                  (List.length ac'.P.items = 10
                   && List.exists
                        (fun it -> it.P.ai_key = "nlp:Today")
                        ac'.P.items
                   && not
                        (List.exists
                           (fun it -> it.P.ai_key = "nlp:Last year")
                           ac'.P.items))
            | None -> check "popup stays open after switch" false)
       | None -> check "slash lists a node-reference item" false)
   | None -> check "slash popup opens" false);
  P.close_ac st;
  clear_editing ()

(* cljs: "/" + "Node embed" clears the slash trigger (input ""), opens
   block-search; Escape closes the picker and leaves the host text *)
let test_ac_slash_embed st (s : ('m, 'a) S.t) =
  stage_main_session [ block "b1" "host" ];
  let host = "host" in
  let buf = host ^ "/Node embed" in
  set_editing "b1" buf ~caret:(String.length buf);
  P.open_ac st P.Slash ~tpos:(String.length host);
  S.flush s;
  (match ac_of st with
   | Some ac -> (
       match
         List.find_opt
           (fun it -> it.P.ai_act = P.Switch P.Embed_ref)
           ac.P.items
       with
       | Some it ->
           P.apply_item st ac ~meta:false it;
           S.flush s;
           check "node-embed clears slash trigger text"
             (Editor_actions.live_buffer "b1" = host);
           (match ac_of st with
            | Some ac' ->
                check "node-embed switches to embed search"
                  (ac'.P.kind = P.Embed_ref);
                ignore (keydown st "Enter");
                check "Enter with no embed result closes without moving the caret"
                  (ac_of st = None && Editor_actions.live_buffer "b1" = host
                   && fst (Editor_actions.sel_span "b1") = String.length host);
                P.open_ac st P.Embed_ref ~tpos:(String.length host);
                S.flush s;
                ignore (keydown st "Escape");
                check "Escape closes embed search and keeps host"
                  (ac_of st = None
                   && Editor_actions.live_buffer "b1" = host
                   && Editor_state.editing_uuid () = Some "b1")
            | None -> check "popup stays open after embed switch" false)
       | None -> check "slash lists a node-embed item" false)
   | None -> check "slash popup opens" false);
  clear_editing ()

(* cljs: [[ autopairs ]] and opens the page-search popup; a fresh name
   gains a "New page" row; Enter inserts the ref and closes *)
let test_ac_page_ref st (s : ('m, 'a) S.t) =
  stage_main_session [ block "b1" "" ];
  set_editing "b1" "";
  type_char "b1" "[";
  check "first [ autopairs brackets"
    (Editor_actions.live_buffer "b1" = "[]");
  type_char "b1" "[";
  S.flush s;
  check "[[ produces [[]] with the caret inside"
    (Editor_actions.live_buffer "b1" = "[[]]");
  (match ac_of st with
   | Some ac ->
       check "[[ opens page search" (ac.P.kind = P.Page_ref);
       check "page popup uses the black card"
         (P.ac_class_of_kind ac.P.kind = "black")
   | None -> check "page-ref popup opens" false);
  ignore (type_char "b1" "F"; type_char "b1" "oo");
  S.flush s;
  (match ac_of st with
   | Some ac ->
       check "typed text becomes the page query" (ac.P.query = "Foo");
       (* cljs matched-pages-with-new-page: no exact match -> the
          "New page <q>" row leads the menu *)
       (match ac.P.items with
        | first :: _ ->
            check "new page row leads unmatched query"
              (first.P.ai_key = "new:Foo"
               && first.P.ai_act = P.Emit ("[[Foo]]", 0))
        | [] -> check "page query yields a new-page row" false)
   | None -> check "page-ref popup stays open" false);
  ignore (keydown st "Enter");
  check "choosing a page inserts the ref"
    (Editor_actions.live_buffer "b1" = "[[Foo]]");
  check "choosing closes the popup" (ac_of st = None);
  set_editing "b1" "";
  P.open_ac st P.Page_ref;
  ignore (keydown st "Escape");
  check "Escape closes page search, keeps editing"
    (ac_of st = None && Editor_state.editing_uuid () = Some "b1");
  clear_editing ()

let test_fullwidth_refs st =
  stage_main_session [ block "b1" "" ];
  let input = Editor_keys.apply_input "b1" in
  let compose phase text = input (Edit_input.Composition (phase, text)) in
  let commit text = compose Comp_start ""; compose Comp_end text in
  let buffer () = Editor_actions.live_buffer "b1" in
  let search kind query =
    Option.exists (fun ac -> ac.P.kind = kind && ac.query = query) (ac_of st) in
  let prefix = {js|前😀|js} and suffix = {js|後|js} in
  let start () =
    P.close_ac st;
    set_editing "b1" (prefix ^ suffix) ~caret:(String.length prefix) in
  List.iter (fun (text, inside) ->
    let source = prefix ^ text ^ suffix in
    let pos = String.length (prefix ^ inside) in
    let model = Edit_model.select (Edit_model.create ~units:Edit_model.U16 source)
      ~anchor:pos ~focus:pos in
    let result = Edit_model.normalize_fullwidth_ref ~insert_end:(String.length (prefix ^ text)) model in
    check ("normalize " ^ text ^ " at " ^ string_of_int pos)
      (result.source = prefix ^ "[[]]" ^ suffix && result.caret = String.length prefix + 2))
    [ {js|【【|js}, {js|【【|js}; {js|【【】|js}, {js|【【】|js}
    ; {js|【【】】|js}, {js|【【|js}; {js|【【】】|js}, {js|【|js}
    ; {js|【】【|js}, {js|【】【|js}; {js|【】【】|js}, {js|【】【】|js} ];
  set_editing "b1" {js|【项目】|js};
  type_char "b1" {js|【|js};
  check "a single opener cannot consume punctuation from the next phrase"
    (buffer () = {js|【【项目】|js} && ac_of st = None);
  P.close_ac st;
  set_editing "b1" {js|】tail|js};
  commit {js|【【】|js};
  check "IME completion consumes only the committed closers"
    (buffer () = {js|[[]]】tail|js} && search P.Page_ref "");
  start ();
  compose Comp_start "";
  compose Comp_update {js|【【】】|js};
  check "preedit keeps the source and menu untouched"
    (buffer () = prefix ^ suffix && ac_of st = None);
  compose Comp_cancel "";
  type_char "b1" {js|【|js};
  check "a single fullwidth bracket is literal"
    (buffer () = prefix ^ {js|【|js} ^ suffix && ac_of st = None);
  type_char "b1" {js|【|js};
  check "two typed fullwidth openers start a page search"
    (search P.Page_ref "" && buffer () = prefix ^ "[[]]" ^ suffix);
  commit {js|中文|js};
  check "committed text is the page query" (search P.Page_ref {js|中文|js});
  ignore (keydown st "Enter");
  check "page completion consumes exactly one closing pair"
    (buffer () = prefix ^ {js|[[中文]]|js} ^ suffix && ac_of st = None);
  List.iter (fun trigger ->
    start ();
    type_char "b1" " ";
    type_char "b1" "#";
    trigger ();
    check "bracketed tags keep tag search" (search P.Tag_search "");
    commit {js|研究|js};
    check "tag search excludes the brackets" (search P.Tag_search {js|研究|js});
    P.insert_text (Option.get (ac_of st)) "#Study" 0;
    check "tag completion consumes the entire trigger and closers"
      (buffer () = prefix ^ " #Study" ^ suffix))
    [ (fun () -> type_char "b1" "["; type_char "b1" "[")
    ; (fun () -> commit {js|【】【】|js}) ];
  let wrap_name name =
    P.close_ac st;
    set_editing "b1" name;
    Editor_actions.update_model "b1" Edit_model.select_all;
    type_char "b1" "[";
    type_char "b1" "[" in
  wrap_name "A[B]";
  ignore (keydown st "Enter");
  check "confirming a wrapped name consumes both closers after a literal bracket"
    (buffer () = "[[A[B]]]" && ac_of st = None);
  wrap_name "Today";
  ignore (keydown st "Enter");
  check "confirming a wrapped date name keeps the literal page name"
    (buffer () = "[[Today]]" && ac_of st = None);
  wrap_name "Today";
  ignore (keydown st "ArrowDown");
  ignore (keydown st "Enter");
  check "an explicitly chosen journal still replaces the selection"
    (buffer () = "[[" ^ Dates.journal_title_of (Dates.date_now ()) ^ "]]");
  start ();
  Editor_actions.update_model "b1" Edit_model.select_all;
  commit {js|【|js};
  check "a fullwidth opener wraps the selection"
    (buffer () = "[" ^ prefix ^ suffix ^ "]");
  type_char "b1" {js|【|js};
  check "a second fullwidth opener wraps the same selection"
    (buffer () = "[[" ^ prefix ^ suffix ^ "]]" && search P.Page_ref (prefix ^ suffix));
  ignore (keydown st "Enter");
  check "Enter confirms the selected text as the reference"
    (buffer () = "[[" ^ prefix ^ suffix ^ "]]" && ac_of st = None);
  start ();
  Editor_actions.update_model "b1" Edit_model.select_all;
  type_char "b1" {js|（|js};
  check "fullwidth parens wrap the selection" (buffer () = "(" ^ prefix ^ suffix ^ ")");
  clear_editing ()

let test_ac_navigate_page_ref st =
  let source = "[[Nov 7th, 2026]] is nice" in
  stage_main_session [ block "b1" source ];
  set_editing "b1" source ~caret:10;
  let arrow key =
    Editor_keys.apply_input "b1" (Edit_input.Key (Edit_model.key_ev key, false)) in
  let generation = !(st.P.gen) in
  arrow "ArrowLeft";
  check "Moving left in a node reference does not start a search"
    (Editor_actions.caret_of "b1" = 9 && ac_of st = None && !(st.P.gen) = generation);
  arrow "ArrowRight";
  check "Moving right in a node reference does not start a search"
    (Editor_actions.caret_of "b1" = 10 && ac_of st = None && !(st.P.gen) = generation);
  type_char "b1" "x";
  check "Typing in a reference searches its prefix and preserves the suffix"
    (Option.exists (fun ac -> ac.P.kind = P.Page_ref && ac.query = "Nov 7th,x") (ac_of st)
     && Editor_actions.live_buffer "b1" = "[[Nov 7th,x 2026]] is nice");
  arrow "ArrowLeft";
  check "Moving away from the typed prefix dismisses its results" (ac_of st = None);
  clear_editing ()

let test_ac_delete_in_page_ref st =
  let source = "[[AuditTarget]] z" in
  stage_main_session [ block "b1" source ];
  List.iter (fun (key, caret) ->
    set_editing "b1" source ~caret;
    Editor_keys.apply_input "b1" (Edit_input.Key (Edit_model.key_ev key, false));
    check (key ^ " deletes one reference character without pairing brackets")
      (Editor_actions.live_buffer "b1" = "[[uditTarget]] z" && ac_of st = None);
    P.close_ac st;
    clear_editing ())
    [ "Delete", 2; "Backspace", 3 ]

(* cljs template-search: mounted from the "/template" switch; with no
   worker-fed templates the menu renders empty and Enter just closes *)
let test_ac_template st (s : ('m, 'a) S.t) =
  stage_main_session [ block "b1" "" ];
  set_editing "b1" "";
  P.open_ac st P.Slash;
  S.flush s;
  (match ac_of st with
   | Some ac -> (
       match
         List.find_opt
           (fun it -> it.P.ai_act = P.Switch P.Template_search)
           ac.P.items
       with
       | Some it ->
           P.apply_item st ac ~meta:false it;
           S.flush s;
           (match ac_of st with
            | Some ac' ->
                check "template command switches to template search"
                  (ac'.P.kind = P.Template_search);
                check "template search lists worker-fed templates only"
                  (ac'.P.items = [])
            | None -> check "popup stays open for template search" false)
       | None -> check "slash lists a template item" false)
   | None -> check "slash popup opens" false);
  ignore (keydown st "Enter");
  check "Enter on empty template search closes" (ac_of st = None);
  clear_editing ()

let test_ac_template_display_title st (s : ('m, 'a) S.t) ~finish =
  stage_main_session [ block "b1" "" ];
  set_editing "b1" "";
  let template_uuid = "00000000-0000-0000-0000-0000000000a1"
  and tag_uuid = "00000000-0000-0000-0000-0000000000a2"
  and page_uuid = "00000000-0000-0000-0000-0000000000a3"
  and missing_uuid = "00000000-0000-0000-0000-0000000000a4"
  and other_uuid = "00000000-0000-0000-0000-0000000000a5"
  and plain_uuid = "00000000-0000-0000-0000-0000000000a6" in
  let prefix = {js|中😀 |js} in
  let title refs literal =
    prefix ^ refs ^ " [[" ^ missing_uuid ^ "]]\n```md\nliteral [[" ^ literal ^ "]]\n```"
  in
  let raw = title ("#[[" ^ tag_uuid ^ "]] [[" ^ page_uuid ^ "]]") page_uuid in
  let resolved = title "#AlphaTag [[AlphaPage]]" in
  let row uuid raw display =
    W.Map [ W.kw "block/uuid", W.Uuid uuid
          ; W.kw "block/raw-title", W.String raw
          ; W.kw "block/title", W.String display ]
  in
  let mixed uuid = row uuid raw (resolved "AlphaPage") in
  let plain = row plain_uuid ("[[" ^ page_uuid ^ "]]") "[[AlphaPage]]"
  in
  let worker = Option.get !Runtime.worker in
  Runtime.worker := Some { worker with Worker_client.invoke_fn =
    (fun name args ->
      match name, args with
      | "thread-api/pull", [_; _; W.Keyword "logseq.class/Template"] ->
          Js.Promise.resolve (W.Map [W.kw "db/id", W.Int 42])
      | "thread-api/get-class-objects", [_; W.Int 42] ->
          Js.Promise.resolve (W.Array [mixed template_uuid; mixed other_uuid; plain])
      | "thread-api/pull",
        [_; _; W.Array [W.Keyword "block/uuid"; W.Uuid uuid]]
        when uuid = tag_uuid || uuid = page_uuid ->
          let title = if uuid = tag_uuid then "AlphaTag" else "AlphaPage" in
          Js.Promise.resolve
            (W.Map
               [ W.kw "block/title", W.String title
               ; W.kw "block/name", W.String (String.lowercase_ascii title)
               ; W.kw "block/uuid", W.Uuid uuid ])
      | _ -> worker.invoke_fn name args) };
  P.open_ac ~query:"Alpha" st P.Template_search;
  S.flush s;
  after 30 (fun () ->
    (match ac_of st with
     | Some ac ->
         let identities items =
           List.map (fun item -> item.P.ai_key, item.P.ai_act) items |> List.sort compare
         in
         let expected =
           List.map (fun id -> "tpl:" ^ id, P.Template_apply id) [template_uuid; other_uuid]
         in
         check "matching duplicate template labels retain both UUIDs"
           (identities ac.P.items = expected @ ["tpl:" ^ plain_uuid, P.Template_apply plain_uuid]);
         List.iter (fun item ->
           let label = if item.P.ai_act = P.Template_apply plain_uuid then "[[AlphaPage]]"
             else resolved page_uuid in
           eqs "template picker resolves only references outside code fences"
             label item.P.ai_label) ac.P.items;
         P.ac_update st ac page_uuid;
         check "literal UUID text remains searchable in templates"
           (Option.map (fun ac -> identities ac.P.items) (ac_of st) = Some expected)
     | None -> check "template picker remains open while templates load" false);
    Runtime.worker := Some worker;
    P.close_ac st;
    clear_editing ();
    finish ())

(* cljs: "#" at a word boundary opens the tag search; "# " closes it *)
let test_ac_tag st (s : ('m, 'a) S.t) =
  stage_main_session [ block "b1" "" ];
  set_editing "b1" "";
  type_char "b1" "#";
  S.flush s;
  (match ac_of st with
   | Some ac ->
       check "# opens tag search at a word boundary"
         (ac.P.kind = P.Tag_search)
   | None -> check "tag popup opens" false);
  ignore (type_char "b1" "z");
  (match ac_of st with
   | Some ac ->
       check "tag query tracked" (ac.P.query = "z");
       (match ac.P.items with
        | first :: _ ->
            check "unmatched tag offers 'New tag'"
              (first.P.ai_key = "new:z"
               && first.P.ai_act = P.Tag_create "z")
        | [] -> check "tag query yields a new-tag row" false)
   | None -> check "tag popup stays open" false);
  (* cljs keydown-not-matched-handler: "#" right after "#" clears the
     editor action — same parity as ## closing the tag popup *)
  ignore (keydown st "Escape");
  set_editing "b1" "";
  type_char "b1" "#";
  type_char "b1" "#";
  check "## clears the tag popup" (ac_of st = None);
  (* frontend.handler.editor-test/org-directive cases: typing #+ closes a
     hashtag search, and inserting # before an existing + must not open one. *)
  set_editing "b1" "";
  type_char "b1" "#";
  type_char "b1" "+";
  check "#+ closes the tag popup" (ac_of st = None);
  set_editing "b1" "+BEGIN_NOTE" ~caret:0;
  type_char "b1" "#";
  check "inserting # before + keeps the org directive text"
    (Editor_actions.live_buffer "b1" = "#+BEGIN_NOTE");
  check "inserting # before + does not open tag search" (ac_of st = None);
  clear_editing ()

let test_ac_parens (s : ('m, 'a) S.t) =
  stage_main_session [ block "b1" "" ];
  let toasts () = (Lui_app.model s.S.app).Model.toasts in
  let before = List.length (toasts ()) in
  set_editing "b1" "";
  type_char "b1" "(";
  check "( autopairs parens" (Editor_actions.live_buffer "b1" = "()");
  type_char "b1" "(";
  check "(( stays an autopaired pair, no popup"
    (Editor_actions.live_buffer "b1" = "(())"
     && not (P.ac_open ()));
  check "nested parentheses do not warn" (List.length (toasts ()) = before);
  clear_editing ()

(* ================================================================
   B. Editor keys — cljs modules/shortcut/config.cljs:
   :editor/indent "tab", :editor/outdent "shift+tab",
   :editor/new-block "enter", :editor/new-line "shift+enter",
   :editor/insert-link "mod+l",
   :editor/forward-word "ctrl+shift+f" (mac),
   :editor/backward-word "ctrl+shift+b" (mac),
   :editor/bold "mod+b", :editor/italics "mod+i",
   :shortcut.category/navigating ctrl+p/ctrl+n
   ================================================================ *)

let test_editor_tab ~finish =
  let after_structure f =
    match !Editor_actions.structure_owner with
    | Some operation when Editor_state.structure_pending () ->
        ignore (Js.Promise.then_ (fun () -> f (); Js.Promise.resolve ())
          operation.Editor_state.structure_completion)
    | _ -> f () in
  after_structure (fun () ->
  stage_main_session [ block "b1" "first"; block "b2" "second" ];
  set_editing "b2" "second" ~caret:6;
  Editor_keys.on_keydown (key_event "Tab");
  after_structure (fun () ->
  clear_editing ();
  stage_main_session
    [ block "b1" "first" ~children:[ block "b2" "second" ] ];
  set_editing "b2" "second" ~caret:0;
  Editor_keys.on_keydown (key_event ~shift:true "Tab");
  after_structure finish))

let test_editor_enter_split () =
  stage_main_session [ block "b1" "Hello"; block "b2" "second" ];
  set_editing "b1" "Hello" ~caret:3;
  Editor_keys.on_keydown (key_event "Enter")

let test_editor_shift_enter () =
  stage_main_session [ block "b1" "Hello" ];
  set_editing "b1" "Hello" ~caret:3;
  Editor_keys.on_keydown (key_event ~shift:true "Enter");
  check "shift+enter inserts a newline, no split"
    (Editor_actions.live_buffer "b1" = "Hel\nlo"
     && Editor_state.editing_uuid () = Some "b1");
  clear_editing ()

let test_editor_escape ~finish =
  stage_main_session [ block "b1" "Hello" ];
  set_editing "b1" "Hello" ~caret:0;
  Editor_keys.apply_input "b1"
    (Edit_input.Key (Edit_model.key_ev "Escape", false));
  (* exit_edit commits on a promise — the select lands a hop later.
     finish_exit marks the block selected; the editing record itself is
     the commit/restore race the fake worker's canned replies cannot
     fully emulate *)
  (* the commit's finish_exit (clear editing + select) needs the save
     result back from the worker — canned Fake_worker replies keep the
     commit pending, so only the routing half is observable here *)
  after 8 (fun () ->
      check "Escape routes to exit_edit"
        (!Editor_actions.last_edit_uuid = Some "b1");
      finish ())

(* cljs: mod+b/mod+i insert markers or remove a matching wrapper. *)
let test_editor_format_wraps () =
  stage_main_session [ block "b1" "hello world" ];
  set_editing "b1" "hello world" ~caret:6;
  Editor_keys.on_keydown (key_event ~meta:true "b");
  check "mod+b wraps the caret with **"
    (Editor_actions.live_buffer "b1" = "hello ****world");
  (match Editor_state.editing () with
   | Some e ->
       check "bold wrap selects inside the markers"
         (e.Editor_state.model.Edit_model.caret = 8)
   | None -> check "editing survives bold wrap" false);
  clear_editing ();
  set_editing "b1" "hello world" ~caret:0;
  Editor_actions.update_model "b1"
    (fun m -> Edit_model.select m ~anchor:0 ~focus:5);
  Editor_keys.on_keydown (key_event ~meta:true "i");
  check "Enter after formatting splits beyond the closing marker"
    (match Editor_state.editing () with
     | Some e -> e.Editor_state.model.Edit_model.caret = 7
     | None -> false);
  check "mod+i wraps the selection with *"
    (Editor_actions.live_buffer "b1" = "*hello* world");
  clear_editing ();
  set_editing "b1" "hello *world*" ~caret:12;
  Editor_actions.update_model "b1"
    (fun m -> Edit_model.select m ~anchor:7 ~focus:12);
  Editor_keys.on_keydown (key_event ~meta:true "i");
  check "mod+i removes matching markers around the selection"
    (Editor_actions.live_buffer "b1" = "hello world");
  (match Editor_state.editing () with
   | Some e ->
       check "removing markers preserves the inner selection"
         (Edit_model.selection_range e.Editor_state.model = Some (6, 11))
   | None -> check "editing survives removing markers" false);
  clear_editing ()

(* macOS Cocoa owns ctrl+shift+b/f inside editable text: they extend the
   selection by one character, replacing the old app word-movement chords. *)
let test_editor_word_nav () =
  stage_main_session [ block "b1" "hello world" ];
  set_editing "b1" "hello world" ~caret:11;
  Editor_keys.on_keydown (key_event ~ctrl:true ~shift:true "b");
  (match Editor_state.editing () with
   | Some e ->
       check "ctrl+shift+b extends one character left"
         (e.Editor_state.model.Edit_model.caret = 10
          && Edit_model.selection_range e.model = Some (10, 11))
   | None -> check "editing survives cocoa backward selection" false);
  clear_editing ();
  stage_main_session [ block "b1" "hello world" ];
  set_editing "b1" "hello world" ~caret:0;
  Editor_keys.on_keydown (key_event ~ctrl:true ~shift:true "f");
  (match Editor_state.editing () with
   | Some e ->
       check "ctrl+shift+f extends one character right"
         (e.Editor_state.model.Edit_model.caret = 1
          && Edit_model.selection_range e.model = Some (0, 1))
   | None -> check "editing survives cocoa forward selection" false);
  set_editing "b1" "hello world" ~caret:11;
  Editor_keys.on_keydown (key_event ~ctrl:true "w");
  check "ctrl+w at the block end has no forward word to delete"
    (Editor_actions.live_buffer "b1" = "hello world");
  clear_editing ();
  stage_main_session [ block "b1" "Plain second block" ];
  set_editing "b1" "Plain second block" ~caret:6;
  Editor_keys.dispatch_command "editor/forward-kill-word";
  check "Forward word deletion consumes its following separator"
    (Editor_actions.live_buffer "b1" = "Plain block");
  Editor_keys.dispatch_command "editor/backward-word";
  check "Backward word movement stops at the separator before the caret"
    (match Editor_state.editing () with
     | Some e -> e.Editor_state.model.Edit_model.caret = 5
     | None -> false);
  clear_editing ();
  (* G4 backward-kill-word: alt+w at "one two| three" removes the word
     and its trailing space — not a double space. *)
  stage_main_session [ block "b1" "one two three" ];
  set_editing "b1" "one two three" ~caret:7;
  Editor_keys.dispatch_command "editor/backward-kill-word";
  check "Backward kill-word eats the trailing separator with the word"
    (Editor_actions.live_buffer "b1" = "one three");
  clear_editing ()

let test_editor_link () =
  List.iter (fun (source, anchor, caret, expected, expected_caret) ->
    stage_main_session [ block "b1" source ];
    set_editing "b1" source ~caret;
    Editor_actions.update_model "b1" (fun m ->
      Edit_model.select m ~anchor ~focus:caret);
    Editor_keys.on_keydown (key_event ~meta:true "l");
    check "mod+l formats the selected label or destination"
      (Editor_actions.live_buffer "b1" = expected);
    check "mod+l places the caret at the next input position"
      (match Editor_state.editing () with
       | Some e -> e.Editor_state.model.Edit_model.caret = expected_caret
           && not (Edit_model.has_selection e.model)
       | None -> false);
    check "mod+l does not open a form" (!Editor_commands.active = None);
    ignore (Editor_commands.click_guard ());
    clear_editing ())
    ["Plain first block", 0, 5, "[Plain]() first block", 8;
     "hello", 3, 3, "hel[]()lo", 4;
     "https://example.com", 0, 19, "[](https://example.com)", 1];
  Editor_keys.dispatch_command "editor/insert-link";
  check "Insert link without an editing target is inert"
    (Editor_state.editing () = None && !Editor_commands.active = None)

(* G3/G4 follow-link-sidebar: cljs open-link-in-sidebar! resolves
   [[title]] via get-page-route-info into the right sidebar. *)
let test_follow_link_sidebar () =
  let previous_worker = !Runtime.worker in
  let previous_sidebar = !Sidebar_state.st_ref in
  let targets = ref [] in
  let state v = Signal.state (Signal.scheduler ()) v in
  let sidebar : Sidebar_state.t =
    { favorites = state []; home_page = state None
    ; favorite_drop = state None; recents = state []
    ; nav_checked = state []; nav_tag_uuids = state []
    ; block_sources = Hashtbl.create 4; items = state []
    ; open_menu = state ""; groups_collapsed = state []
    ; left_width = state 246.; right_fraction = state 0.3
    ; viewport_w = state 1280.
    ; restored_repo = ref None; restoring = ref true
    ; history_repo = ref None; history_state = ref None }
  in
  Sidebar_state.st_ref := Some sidebar;
  Runtime.worker := Some { (Option.get previous_worker) with Worker_client.invoke_fn =
    (fun name args ->
      (match name, args with
       | "thread-api/get-page-route-info", [_; target] ->
           targets := target :: !targets
       | _ -> ());
      match name with
      | "thread-api/get-page-route-info" ->
          Js.Promise.resolve
            (W.Map
               [ W.kw "block/title", W.String "Target"
               ; W.kw "block/uuid",
                 W.Uuid "00000000-0000-0000-0000-000000000099" ])
      | "thread-api/get-page-blocks-tree"
      | "thread-api/get-block-refs" | "thread-api/get-blocks" ->
          Js.Promise.resolve (W.Array [])
      | _ -> (Option.get previous_worker).Worker_client.invoke_fn name args) };
  stage_main_session [ block "b1" "see [[Target]] here" ];
  set_editing "b1" "see [[Target]] here" ~caret:8;
  Editor_keys.on_keydown (key_event ~meta:true ~shift:true "o");
  check "Mod+Shift+O looks up the page title for the right sidebar"
    (List.mem (W.String "Target") !targets);
  clear_editing ();
  Sidebar_state.st_ref := previous_sidebar;
  Runtime.worker := previous_worker

let test_editor_ac_tab st s =
  stage_main_session [ block "b1" "[[Tar]]" ];
  set_editing "b1" "[[Tar]]" ~caret:5;
  P.open_ac st P.Page_ref;
  S.flush s;
  let prevented = ref false in
  let ev = { (key_event "Tab") with
    Ui_services.prevent_default = (fun () -> prevented := true) } in
  Editor_keys.on_global_key ev;
  Editor_keys.on_keydown ev;
  check "Page-reference autocomplete leaves Tab available for focus traversal"
    (not !prevented && Editor_actions.live_buffer "b1" = "[[Tar]]");
  let document = Stub_dom.get_field Stub_dom.global "document" in
  let sink = Logseq_editor.create 0 document (fun name fields ->
    Option.iter (Editor_keys.apply_input "b1") (Edit_input.decode name fields)) in
  Stub_dom.set_field (Logseq_editor.el_json sink) "ownerDocument" document;
  Logseq_editor.set_property sink "block-id" (Wv.StringValue "b1");
  Fun.protect ~finally:(fun () ->
    Logseq_editor.cleanup sink;
    P.close_ac st;
    S.flush s;
    clear_editing ()) (fun () ->
      let tab ?(shift = false) () =
        let event = Stub_dom.make_event ~target:(Logseq_editor.el_json sink)
          ~fields:["key", Js.Json.string "Tab"; "shiftKey", Js.Json.boolean shift]
          "keydown" in
        Logseq_editor.on_keydown sink event;
        Stub_dom.ev_flag event "defaultPrevented" in
      check "The live editor conduit preserves autocomplete Tab focus traversal"
        (not (tab ()) && Editor_actions.live_buffer "b1" = "[[Tar]]");
      check "The live editor conduit preserves reverse autocomplete focus traversal"
        (not (tab ~shift:true ()));
      clear_editing ();
      check "A retired autocomplete does not release the conduit's Tab default"
        (tab ());
      P.close_ac st;
      S.flush s;
      stage_main_session [ block "b1" "Plain" ];
      set_editing "b1" "Plain";
      check "Ordinary editor Tab stays owned by the conduit" (tab ()))

let test_editor_quick_add_clipboard_override () =
  stage_main_session [ block "b1" "Plain" ];
  set_editing "b1" "Plain" ~caret:5;
  let document = Stub_dom.get_field Stub_dom.global "document" in
  let sink = Logseq_editor.create 0 document (fun name fields ->
    Option.iter (Editor_keys.apply_input "b1") (Edit_input.decode name fields)) in
  Stub_dom.set_field (Logseq_editor.el_json sink) "ownerDocument" document;
  Logseq_editor.set_property sink "block-id" (Wv.StringValue "b1");
  let previous_shortcuts = Ui_services.storage_get "ls-shortcuts" in
  let restore_shortcuts () =
    (match previous_shortcuts with
     | Some value -> Ui_services.storage_set "ls-shortcuts" value
     | None -> Ui_services.storage_remove "ls-shortcuts");
    Keymap_data.reload_shortcuts ()
  in
  let press_v () =
    let event = Stub_dom.make_event ~target:(Logseq_editor.el_json sink)
      ~fields:["key", Js.Json.string "v";
               "ctrlKey", Js.Json.boolean true;
               "shiftKey", Js.Json.boolean true]
      "keydown" in
    Logseq_editor.on_keydown sink event;
    Stub_dom.ev_flag event "defaultPrevented" in
  check "Clipboard paste keys keep their paste default by default"
    (not (press_v ()));
  Ui_services.storage_set "ls-shortcuts"
    "{:editor/quick-add [\"ctrl+shift+v\"]}";
  Keymap_data.reload_shortcuts ();
  check "A clipboard chord consumed by Quick Add cancels the paste default"
    (press_v ());
  restore_shortcuts ();
  Logseq_editor.cleanup sink;
  if Dialogs_state.ready () then Dialogs_state.close_named "quick-add";
  clear_editing ()

let test_editor_unbound_enter () =
  stage_main_session [ block "b1" "Plain second block" ];
  set_editing "b1" "Plain second block" ~caret:6;
  Editor_keys.on_keydown (key_event ~meta:true ~shift:true "Enter");
  check "Unbound mod+shift+Enter preserves the block and caret"
    (Editor_actions.live_buffer "b1" = "Plain second block"
     && match Editor_state.editing () with
        | Some e -> e.Editor_state.model.Edit_model.caret = 6
        | None -> false);
  clear_editing ()

let test_code_editor_enter () =
  stage_main_session [ block "b1" "1+2" ];
  set_editing "b1" "1+2" ~caret:3;
  let base = Ui_services.dom_body () in
  let target = { base with Ui_services.editable = (fun () -> true);
    closest = (fun selector ->
      if Str_util.contains selector ".CodeMirror" then Some base else None) } in
  let prevented = ref false in
  Editor_keys.on_global_key
    { (key_event "Enter") with Ui_services.target = Some target;
      prevent_default = (fun () -> prevented := true) };
  check "CodeMirror retains plain Enter instead of the outliner command"
    (not !prevented);
  check "CodeMirror Enter never creates an outline sibling through the global dispatcher"
    (match !Runtime.current_page with
     | Some page -> List.map (fun (b : Model.block) -> b.block_title) page.page_blocks=["1+2"]
     | None -> false);
  clear_editing ()

let test_outline_serialization_text () =
  check "Tab-indented outline text restores markdown bullets before extraction"
    (Editor_actions.outline_serialization_text "Parent\n\tChild\n\t\tGrand"
     = Some "- Parent\n\t- Child\n\t\t- Grand");
  check "Plain multiline text without tab structure remains a text splice"
    (Editor_actions.outline_serialization_text "first\nsecond" = None);
  check "Already-bulleted tab-indented serialization keeps its single bullets"
    (Editor_actions.outline_serialization_text "- a\n\t- b" = Some "- a\n\t- b")

let test_editor_paste_link () =
  List.iter (fun (source, anchor, caret, pasted, expected) ->
    stage_main_session [ block "b1" source ];
    set_editing "b1" source ~caret;
    Editor_actions.update_model "b1" (fun m ->
      Edit_model.select m ~anchor ~focus:caret);
    let ev = key_event "" in
    Editor_actions.paste_into_editor ~clipboard:None
      { ev with Ui_services.clipboard_get =
          (function "text/plain" -> pasted | _ -> "") };
    check "Pasted links preserve labels and replace existing link ranges"
      (Editor_actions.live_buffer "b1" = expected);
    clear_editing ())
    ["Plain first block", 0, 5, "https://example.com", "[Plain](https://example.com) first block";
     "hello", 0, 0, "https://example.com", "https://example.comhello";
     "hello", 0, 5, "  ", "  ";
     "Plain first block", 0, 5, "words", "words first block";
     "https://old.example", 0, 19, "https://example.com", "https://example.com";
     "[label](url)", 0, 7, "https://example.com", "https://example.com(url)"]

let test_editor_paste_source_block () =
  stage_main_session
    [ { (block "b1" "$x$") with Model.block_display_type = Some "math" } ];
  set_editing ~caret:3 "b1" "$x$";
  let ev = key_event "" in
  Editor_actions.paste_into_editor ~clipboard:None
    { ev with Ui_services.clipboard_get =
        (function "text/plain" -> "root\n\tchild" | _ -> "") };
  check "Paste inside a source block keeps the copied source text"
    (Editor_actions.live_buffer "b1" = "$x$root\n\tchild");
  clear_editing ()

let test_editor_paste_newline_normalization () =
  let model = Edit_model.create "" in
  List.iter (fun (text, expected) ->
    check ("Clipboard newline normalization: " ^ String.escaped text)
      (Editor_actions.paste_editor_text model ~text ~html:"" = expected))
    [ "a\r\nb", "a\nb"
    ; "a\rb", "a\nb"
    ; "a\r\rb", "a\n\nb"
    ; "a\r\n\r\nb", "a\n\nb"
    ; "a\n\nb", "a\n\nb" ]

(* G2 paste-ext-url-over-selection: Shift+Home materializes a DOM Range
   on .ed-r runs, so the paste event targets .block-editor — not .ed-input. *)
let test_editor_paste_url_over_visual_selection () =
  stage_main_session [ block "b1" "label text" ];
  set_editing "b1" "label text" ~caret:10;
  Editor_actions.update_model "b1" (fun m ->
    Edit_model.select m ~anchor:0 ~focus:10);
  let base = Ui_services.dom_body () in
  let target =
    { base with
      Ui_services.closest =
        (fun selector ->
          if Str_util.contains selector ".block-editor" then Some base
          else if Str_util.contains selector ".ed-input" then None
          else base.Ui_services.closest selector) }
  in
  let prevented = ref false in
  Editor_keys.on_paste
    { (key_event "") with
      Ui_services.target = Some target
    ; clipboard_get = (function "text/plain" -> "https://example.com" | _ -> "")
    ; prevent_default = (fun () -> prevented := true)
    ; stop_immediate = (fun () -> prevented := true) };
  check "URL paste over a visual .ed-r selection becomes a markdown link"
    (!prevented
     && Editor_actions.live_buffer "b1" = "[label text](https://example.com)");
  clear_editing ()

(* Clipboard routing mirrors copy/cut: selected outliner rows and the
   document body belong to block paste; editable controls keep native paste. *)
let test_selected_clipboard_target () =
  let previous = Editor_state.read () in
  stage_main_session
    [ block "b1" "Plain second block" ];
  clear_editing ();
  Editor_actions.select_single "b1";
  let paste target =
    let prevented = ref false in
    Editor_keys.on_paste
      { (key_event "") with Ui_services.target
      ; clipboard_get = (function "text/plain" -> "external text" | _ -> "")
      ; prevent_default = (fun () -> prevented := true) };
    !prevented
  in
  check "Selection mode routes document paste to the outliner" (paste None);
  let editable =
    { (Ui_services.dom_body ()) with Ui_services.editable = (fun () -> true) }
  in
  check "Selection mode does not steal paste inside editable controls"
    (not (paste (Some editable)));
  Editor_state.set (fun _ -> previous)

let empty_journal_owner = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"

(* Starts the footer-selection paste; async_checks asserts the worker op
   after the fake worker's promise chain settles. *)
let test_empty_journal_footer_paste () =
  let journal = { (page []) with Model.page_uuid = Some empty_journal_owner } in
  staged_model :=
    { Model.initial with
      Model.repo = Some "logseq_db_test"
    ; route = Model.Journals
    ; journals = [ journal ] };
  Runtime.current_page := None;
  Editor_state.set (fun st ->
      { st with
        Editor_state.editing = None
      ; selected = Editor_state.String_set.empty
      ; selected_footer = Some empty_journal_owner
      ; selection_scope = "main"
      ; anchor = None });
  let current = Editor_actions.paste_session_current () in
  Editor_state.set (fun st -> { st with selected_footer = Some "other-journal" });
  check "Changing the selected journal cancels a pending paste" (not (current ()));
  Editor_state.set (fun st -> { st with selected_footer = Some empty_journal_owner });
  let copied_uuid = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb" in
  let copied =
    [ W.Map
        [ W.kw "block/uuid", W.Uuid copied_uuid
        ; W.kw "block/title", W.String "copied parent" ] ]
  in
  let data =
    Editor_actions.encode_block_clipboard ~repo:"logseq_db_test" ~cut:false copied
  in
  Editor_keys.on_paste
    { (key_event "") with
      Ui_services.clipboard_get =
        (function
          | "application/logseq" -> data
          | "text/plain" -> "copied parent"
          | _ -> "") }

(* Cocoa control keys that are not plain editor operations must not fall
   through to destructive block editing or document shortcuts. *)
let test_editor_cocoa_key_guards () =
  stage_main_session [ block "b1" "first"; block "b2" "second" ];
  set_editing "b1" "first" ~caret:5;
  Editor_state.merge_plan_seq := None;
  Editor_keys.on_keydown (key_event ~ctrl:true "Delete");
  check "ctrl+delete does not arm a block merge"
    (!Editor_state.merge_plan_seq = None
     && Editor_actions.live_buffer "b1" = "first");
  clear_editing ();
  stage_main_session [ block "b1" "alpha" ];
  set_editing "b1" "alpha" ~caret:0;
  Editor_actions.update_model "b1"
    (fun m -> Edit_model.select m ~anchor:0 ~focus:5);
  Editor_keys.on_keydown (key_event ~ctrl:true "y");
  check "empty ctrl+y preserves the selection"
    (Editor_actions.live_buffer "b1" = "alpha"
     && (match Editor_state.editing () with
        | Some e -> Edit_model.selection_range e.Editor_state.model = Some (0, 5)
        | None -> false));
  let prevented = ref false in
  Editor_keys.on_global_key
    { (key_event ~ctrl:true "l") with
      Ui_services.prevent_default = (fun () -> prevented := true) };
  check "ctrl+l does not dispatch clear-block"
    (not !prevented && Editor_actions.live_buffer "b1" = "alpha");
  clear_editing ()

(* macOS Cocoa owns ctrl+p/ctrl+n inside editable text. With no measured
   multi-line geometry in this harness they must not fall through to the
   old block-navigation chords. *)
let test_editor_ctrl_np () =
  stage_main_session
    [ block "b1" "first"; block "b2" "second"; block "b3" "third" ];
  set_editing "b2" "second" ~caret:0;
  let prevented key =
    let hit = ref false in
    Editor_keys.on_global_key
      { (key_event ~ctrl:true key) with
        Ui_services.prevent_default = (fun () -> hit := true) };
    !hit
  in
  check "ctrl+p is not consumed by block navigation"
    (not (prevented "p") && Editor_state.editing_uuid () = Some "b2");
  check "ctrl+n is not consumed by block navigation"
    (not (prevented "n") && Editor_state.editing_uuid () = Some "b2");
  clear_editing ()

(* cljs move-to-block-when-cross-boundary :left — the page title is an
   .ls-block neighbour of the first content row. Finish_exit needs a
   worker save reply the fake harness cannot fully emulate, so assert
   the exit_edit route like Escape (last_edit_uuid). *)
let test_arrow_left_first_block ~finish =
  stage_main_session [ block "b1" "first"; block "b2" "second" ];
  set_editing "b1" "first" ~caret:0;
  let prev_last = !Editor_actions.last_edit_uuid in
  Editor_actions.last_edit_uuid := None;
  let document = Stub_dom.document () in
  let title = Stub_dom.make_element "div" in
  Stub_dom.set_field title "className" "ls-page-title";
  ignore (Stub_dom.append_child (Stub_dom.get_field document "body") title);
  check "first content block has no previous visible neighbour"
    (Editor_state.prev_visible "b1" = None);
  check "ordinary page title is focusable"
    (Editor_actions.page_title_focusable ());
  Editor_actions.arrow_edge "b1" true;
  after 8 (fun () ->
      check "ArrowLeft at the first block start routes to exit_edit"
        (!Editor_actions.last_edit_uuid = Some "b1");
      (* Journal/Home: title is not editable — Left must not exit. *)
      staged_model :=
        { !staged_model with
          Model.route = Model.Home
        ; route_page =
            Some
              { (Option.get !staged_model.Model.route_page) with
                Model.page_journal_day = Some 20261122
              }
        };
      set_editing "b1" "first" ~caret:0;
      Editor_actions.last_edit_uuid := None;
      check "journal page title is not focusable"
        (not (Editor_actions.page_title_focusable ()));
      Editor_actions.arrow_edge "b1" true;
      after 8 (fun () ->
          check "ArrowLeft on journal first block keeps editing"
            (!Editor_actions.last_edit_uuid = None
             && Editor_state.editing_uuid () = Some "b1");
          Stub_dom.detach title;
          Editor_actions.last_edit_uuid := prev_last;
          clear_editing ();
          finish ()))

(* Enter_edit clears the press anchor; Shift-click another block must
   still range-select from the editing block. *)
let test_shift_click_from_edit ~finish =
  let module E = Editor_state in
  let prev_last = !Editor_actions.last_edit_uuid in
  stage_main_session [ block "a" "A"; block "b" "B"; block "c" "C" ];
  set_editing "a" "A" ~caret:0;
  E.set (fun st ->
      { st with
        E.anchor = None
      ; selected = E.String_set.empty
      ; selection_scope = "main"
      ; action_bar = false
      ; selected_footer = None });
  let ev =
    { Ui_services.x = 0.
    ; y = 0.
    ; shift = true
    ; meta = false
    ; ctrl = false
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
  check "Shift-click while editing is a modifier gesture"
    (Block_selection.modifier_select ev "c");
  after 8 (fun () ->
      check "Shift-click from editing A selects A through C"
        (E.String_set.equal (E.selected ()) (E.String_set.of_list [ "a"; "b"; "c" ])
         && E.anchor () = Some "a"
         && E.editing () = None
         && (E.read ()).E.action_bar);
      clear_editing ();
      Editor_actions.last_edit_uuid := prev_last;
      finish ())

(* ================================================================
   C. Block context menu — cljs components/content.cljs
   block-context-menu-content + ui.cljs dropdown menu
   ================================================================ *)

let test_cm_dismissal st =
  stage_main_session [block "b1" "First";block "b2" "Second"];
  let select uuid = Editor_state.set (fun state ->
    {state with selection_scope="main"; selected=Editor_state.String_set.singleton uuid;
      anchor=Some uuid;action_bar=true}) in
  let open_menu () = P.open_cm ~scope:"main" st
    ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:false in
  select "b1";
  open_menu ();
  check "Opening the context menu hides the selection action bar"
    (not (Editor_state.read ()).Editor_state.action_bar && cm_of st <> None);
  Popups_view.close_cm st;
  check "Dismissing a live context menu clears its block selection and action bar"
    (cm_of st=None && Editor_state.String_set.is_empty (Editor_state.selected ())
     && not (Editor_state.read ()).Editor_state.action_bar);
  open_menu ();
  Popups_view.close_cm st;
  check "Dismissing a menu with no selected blocks remains safe"
    (cm_of st=None && Editor_state.String_set.is_empty (Editor_state.selected ()));
  select "b1";
  open_menu ();
  let action_owner = Editor_state.value () in
  P.close_cm st;
  Popups_view.close_cm st;
  check "A delayed dismissal after command close does not invalidate asynchronous action ownership"
    (Editor_state.value () == action_owner);
  select "b2";
  Popups_view.close_cm st;
  check "An already-closed menu never clears a newer selection"
    (Editor_state.selected ()=Editor_state.String_set.singleton "b2");
  Editor_actions.clear_selection ()

let test_cm_entries st =
  P.open_cm ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:false;
  (match cm_of st with
   | Some cm ->
       let cmds =
         List.filter_map
           (function P.Ci_item (_, _, c) -> Some c | _ -> None)
           cm.P.entries
       in
       (* master parity on item presence; order of the leading rows is
          fixed (colors, headings, separator) *)
       check "single-block menu leads with colors + headings"
         (match cm.P.entries with
          | P.Ci_colors :: P.Ci_headings :: P.Ci_sep :: _ -> true
          | _ -> false);
       List.iter
         (fun c ->
           check ("single-block menu lists " ^ c) (List.mem c cmds))
         [ "open-in-sidebar"; "add-comment"; "copy-ref"; "copy-export-as"
         ; "cut"; "delete"; "make-flashcard"; "toggle-numbered-list"
         ; "expand-children"; "collapse-children" ];
       check "single-block menu has picker submenus"
         (List.exists
            (function P.Ci_sub (_, P.Sub_picker _) -> true | _ -> false)
            cm.P.entries)
   | None -> check "context menu opens" false);
  P.close_cm st;
  (* cljs custom-context-menu-content: no open-in-sidebar, adds copy
     and cycle-todo for the multi selection *)
  stage_main_session [ block "b1" "first"; block "b2" "second" ];
  Editor_state.set (fun state ->
    { state with selection_scope = "main"
    ; selected = Editor_state.String_set.of_list [ "b1"; "b2" ] });
  P.open_cm ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:true;
  (match cm_of st with
   | Some cm ->
       let cmds =
         List.filter_map
           (function P.Ci_item (_, _, c) -> Some c | _ -> None)
           cm.P.entries
       in
       check "multi menu drops open-in-sidebar"
         (not (List.mem "open-in-sidebar" cmds));
       List.iter
         (fun c ->
           check ("multi menu lists " ^ c) (List.mem c cmds))
         [ "copy"; "cut"; "delete"; "cycle-todo"; "add-comment"
         ; "make-flashcard"; "toggle-numbered-list" ]
   | None -> check "multi context menu opens" false);
  P.close_cm st;
  (* text-edit menu inside the block editor *)
  P.open_cm_edit ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1";
  (match cm_of st with
   | Some cm ->
       let cmds =
         List.filter_map
           (function P.Ci_item (_, _, c) -> Some c | _ -> None)
           cm.P.entries
       in
       check "edit menu lists cut/copy/paste/select-all"
         (cmds = [ "edit-cut"; "edit-copy"; "edit-paste"; "edit-select-all" ]
          && List.mem P.Ci_sep cm.P.entries)
   | None -> check "edit context menu opens" false);
  P.close_cm st;
  (* block-tag popup: private classes drop Remove tag *)
  P.open_cm_tag ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1"
    ~tag_uuid:"tu" ~tag_id:9 ~tag_title:"T" ~priv:false;
  (match cm_of st with
   | Some cm ->
       check "tag menu carries the tag context"
         (cm.P.tag = Some ("tu", 9, false));
       eqi "public tag menu rows" 4 (List.length cm.P.entries)
   | None -> check "tag menu opens" false);
  P.close_cm st;
  P.open_cm_tag ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1"
    ~tag_uuid:"tu" ~tag_id:9 ~tag_title:"T" ~priv:true;
  check "private tag menu drops remove-tag"
    (match cm_of st with
     | Some cm -> List.length cm.P.entries = 3 && cm.P.link_target = Some "tu"
     | None -> false);
  P.close_cm st

(* activation closes the menu and fires the cljs
   ls:editor-command document event *)
let test_cm_activation st =
  let document = Stub_dom.get_field Stub_dom.global "document" in
  let prev_dispatch : Js.Json.t -> bool =
    Stub_dom.get_field document "dispatchEvent" in
  let fired = ref [] in
  Stub_dom.set_field document "dispatchEvent"
    (fun ev ->
      let name : string = Stub_dom.get_field ev "type" in
      if name = "ls:editor-command" then (
        let detail = Stub_dom.get_field ev "detail" in
        let cmd =
          match Js.Json.decodeObject detail with
          | Some o -> (
              match Js.Dict.get o "command" with
              | Some c -> Js.Json.decodeString c
              | None -> None)
          | None -> None
        in
        fired := Option.value cmd ~default:"?" :: !fired;
        true)
      else prev_dispatch ev);
  Fun.protect
    ~finally:(fun () ->
      Stub_dom.set_field document "dispatchEvent" prev_dispatch)
    (fun () ->
      P.open_cm ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:false;
      P.run_cm_item st "copy-ref";
      check "item activation closes the menu" (cm_of st = None);
      check "activation emits the editor command"
        (!fired = [ "copy-ref" ]);
      P.open_cm ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:false;
      P.run_cm_color st "red";
      check "color swatch activation closes the menu" (cm_of st = None);
      P.open_cm ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:false;
      P.run_cm_heading st "3";
      check "heading activation closes the menu" (cm_of st = None);
      check "color/heading commands emitted"
        (List.rev !fired = [ "copy-ref"; "set-color"; "set-heading" ]))

let test_cm_scope st =
  let module E = Editor_state in
  let module A = Editor_actions in
  let uuid = "menu-target" and scope = "menu-sidebar" in
  let parent = block ~children:[ block "menu-child" "child" ] uuid uuid in
  stage_main_session [ parent; block "menu-other" "other" ];
  clear_editing ();
  let unregister = E.register_block_source ~scope ~kind:E.Outliner (fun () -> [ parent ]) in
  A.select_single_in ~scope:"main" uuid;
  E.set (fun state -> { state with
    E.selected = E.String_set.of_list [ uuid; "menu-other" ];
    editing = Some (E.mk_editing ~uuid ~buffer:uuid ~base:uuid ~scope:"main" ()) });
  E.set_collapsed ~scope:"main" uuid false;
  E.set_collapsed ~scope uuid false;
  let ev = Edit_flow_test.native_drag_event ~scope ~uuid ~content_left:0.
      ~pending:(ref false) ~buttons:0 ~x:10. ~y:10. in
  let hit = Option.get ev.Ui_services.target in
  let row = Option.get (hit.Ui_services.closest ".ls-block") in
  let ev = { ev with Ui_services.target = Some { hit with Ui_services.closest = (function
      | ".bullet-container[data-blockid], .ls-block[data-originalblockid]"
      | ".ls-block[data-blockid]" -> Some row
      | selector -> hit.Ui_services.closest selector) } } in
  let document = Stub_dom.get_field Stub_dom.global "document" in
  let previous : Js.Json.t -> bool = Stub_dom.get_field document "dispatchEvent" in
  let previous_host = !Editor_cmds.installed in
  Editor_cmds.install_host (Editor_cmds_host.host ());
  Fun.protect ~finally:(fun () ->
    Editor_cmds.installed := previous_host;
    Stub_dom.set_field document "dispatchEvent" previous;
    E.set_collapsed ~scope uuid false;
    E.set_collapsed ~scope:"main" uuid false;
    P.close_cm st;
    unregister ();
    A.clear_selection ~scope:"main" ();
    clear_editing ())
    (fun () ->
      Popups_view.handle_contextmenu st ev;
      check "context menu replaces another container's same-UUID selection"
        (E.selection_scope () = scope
         && E.String_set.equal (E.selected ()) (E.String_set.singleton uuid));
      Stub_dom.set_field document "dispatchEvent" (fun event ->
        let name : string = Stub_dom.get_field event "type" in
        if name = "ls:editor-command" then (
          let detail = Stub_dom.get_field event "detail" in
          let fields = Option.get (Js.Json.decodeObject detail) in
          Editor_commands.on_command { ev with Ui_services.detail = (fun key ->
            Option.bind (Js.Dict.get fields key) Js.Json.decodeString) };
          true)
        else previous event);
      P.run_cm_item st "collapse-children";
      check "menu activation keeps the captured scope despite ambient editing"
        (E.is_collapsed_in ~scope uuid && not (E.is_collapsed_in ~scope:"main" uuid));
      check "Completing a context-menu action releases its block selection"
        (E.String_set.is_empty (E.selected ()) && (E.read ()).anchor = None
         && not (E.read ()).action_bar);
      let nested = Option.get ev.Ui_services.target in
      let property_hit = { nested with closest = (function
        | ".ls-page-title-context" -> Some row
        | selector -> nested.closest selector) } in
      Popups_view.handle_contextmenu st {ev with target=Some property_hit};
      check "A property bullet inside a page header targets its value block"
        (match (P.get st).P.cm with
         | Some cm -> cm.block_id = uuid && cm.scope = scope
         | None -> false);
      P.close_cm st;
      A.select_single_in ~scope uuid;
      P.close_cm st;
      check "Closing an absent context menu preserves unrelated block selection"
        (E.String_set.equal (E.selected ()) (E.String_set.singleton uuid)))

(* submenu state: opening marks the trigger highlighted; closing the
   sub returns highlight to the trigger (base-ui parity) *)
let test_cm_submenu st =
  P.open_cm ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:false;
  let sub_idx =
    match cm_of st with
    | Some cm ->
        List.find_mapi
          (fun i -> function P.Ci_sub _ -> Some i | _ -> None)
          cm.P.entries
    | None -> None
  in
  (match sub_idx with
   | Some idx ->
       P.open_cm_sub st ~index:idx ~x:0. ~y:0.;
       (match cm_of st with
        | Some cm ->
            check "submenu opens under its trigger"
              (cm.P.sub_open = idx
               && cm.P.highlighted = Some (P.Main_item idx));
            check "picker subs expose a Sub_picker"
              (P.cm_sub_at st idx <> None)
        | None -> check "menu stays open" false);
       P.close_cm_sub st;
       (match cm_of st with
        | Some cm ->
            check "closing the sub highlights its trigger"
              (cm.P.sub_open = -1
               && cm.P.highlighted = Some (P.Main_item idx))
        | None -> check "menu stays open" false)
   | None -> check "context menu has a submenu trigger" false);
  (* Escape with no sub open closes the whole menu *)
  ignore (keydown st "Escape");
  check "Escape closes the context menu" (cm_of st = None);
  (* Escape with a sub open closes the sub first *)
  P.open_cm ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:false;
  Option.iter
    (fun idx ->
      P.open_cm_sub st ~index:idx ~x:0. ~y:0.;
      ignore (keydown st "Escape");
      match cm_of st with
      | Some cm ->
          check "Escape closes the submenu before the menu"
            (cm.P.sub_open = -1)
      | None -> check "menu survives sub Escape" false)
    sub_idx;
  P.close_cm st

let test_cm_submenu_target () =
  check "block submenus anchor beside their trigger"
    (Popups_view.cm_submenu_target 7
     = Lui_elements.Anchor
         { side = `right; source = Lui_elements.Target "cm-sub-7"
         ; align = `start; offset = (-4.); align_offset = (-4.) })
;;

(* menu keyboard traversal — ArrowUp/Down/Home/End walk the interactive
   items (Ci_item + Ci_sub only; separators and composite rows are
   skipped), Enter runs the highlighted command. The cljs menu owns
   keys only while the target sits inside #block-context-menu *)
let test_cm_keynav st s =
  let document = Stub_dom.get_field Stub_dom.global "document" in
  let prev_byid : string -> Js.Json.t =
    Stub_dom.get_field document "getElementById" in
  let previous_focus : Js.Json.t = Stub_dom.get_field document "activeElement" in
  let menu_el = Stub_dom.make_element "div" in
  let item_el = Stub_dom.make_element "div" in
  let picker_item_el = Stub_dom.make_element "div" in
  let sub_item_el = Stub_dom.make_element "div" in
  let sub_trigger_id = ref "" in
  let rect =
    Js.Json.object_
      (Js.Dict.fromList
         [ "x", Js.Json.number 0.; "y", Js.Json.number 0.
         ; "width", Js.Json.number 200.; "height", Js.Json.number 100. ])
  in
  Stub_dom.set_field menu_el "getBoundingClientRect" (fun () -> rect);
  ignore (Stub_dom.append_child menu_el item_el);
  let set_attr : string -> string -> unit =
    Stub_dom.get_field menu_el "setAttribute" in
  let set_item_attr : string -> string -> unit =
    Stub_dom.get_field item_el "setAttribute" in
  set_attr "id" "block-context-menu";
  Stub_dom.set_field menu_el "className" "ls-context-menu-content";
  ignore (Stub_dom.append_child (Stub_dom.get_field document "body") menu_el);
  ignore (Stub_dom.append_child (Stub_dom.get_field document "body") picker_item_el);
  ignore (Stub_dom.append_child (Stub_dom.get_field document "body") sub_item_el);
  Stub_dom.set_field document "getElementById" (fun id ->
      if id = "block-context-menu" then menu_el
      else if id = !sub_trigger_id then item_el
      else if id = "cm-sub-item-0" then sub_item_el
      else if Str_util.starts_with id "cm-item-"
           || Str_util.starts_with id "cm-sub-"
      then menu_el
      else prev_byid id);
  Fun.protect
    ~finally:(fun () ->
      Stub_dom.set_field document "getElementById" prev_byid;
      Stub_dom.detach menu_el;
      Stub_dom.detach picker_item_el;
      Stub_dom.detach sub_item_el;
      Ui_services.storage_remove "developer-mode";
      Stub_dom.set_field document "activeElement" previous_focus)
    (fun () ->
      P.open_cm ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:false;
      S.flush s;
      let popup = List.find (fun n ->
        M.string_prop n "accessibility-identifier" = Some "block-context-menu")
          (nodes s) in
      S.appear s popup.M.id;
      check "A pointer-opened block menu focuses its container without selecting an action"
        (Option.fold ~none:false ~some:(fun cm -> cm.P.highlighted = None) (cm_of st)
         && Stub_dom.get_field document "activeElement" == menu_el);
      let first_interactive_idx entries =
        Option.get
          (List.find_mapi
             (fun i -> function
               | P.Ci_item _ | P.Ci_sub _ -> Some i | _ -> None)
             entries)
      in
      let last_interactive_idx entries =
        List.fold_left
          (fun acc (i, it) ->
            match it with
            | P.Ci_item _ | P.Ci_sub _ -> i
            | _ -> acc)
          (-1)
          (List.mapi (fun i it -> (i, it)) entries)
      in
      let ev ?(consumed = ref false) key =
        { (key_event key) with
          Ui_services.target = Some (Ui_dom_web.el_of item_el)
        ; prevent_default = (fun () -> consumed := true)
        ; stop_immediate = (fun () -> consumed := true) }
      in
      Popups_view.handle_keydown st (ev "ArrowDown");
      (match cm_of st with
       | Some cm ->
           check "first down highlights the first interactive item"
             (cm.P.highlighted
              = Some
                  (P.Main_item (first_interactive_idx cm.P.entries)))
       | None -> check "menu stays open" false);
      Popups_view.handle_keydown st (ev "ArrowUp");
      (match cm_of st with
       | Some cm ->
           check "up from the first item wraps to the last interactive"
             (cm.P.highlighted
              = Some
                  (P.Main_item (last_interactive_idx cm.P.entries)))
       | None -> check "menu stays open" false);
      Popups_view.handle_keydown st (ev "End");
      (match cm_of st with
       | Some cm ->
           check "End stays on the last interactive"
             (cm.P.highlighted
              = Some
                  (P.Main_item (last_interactive_idx cm.P.entries)))
       | None -> check "menu stays open" false);
      Popups_view.handle_keydown st (ev "Home");
      (match cm_of st with
       | Some cm ->
           check "Home returns to the first interactive"
             (cm.P.highlighted
              = Some
                  (P.Main_item (first_interactive_idx cm.P.entries)))
       | None -> check "menu stays open" false);
      (match cm_of st with
       | Some cm -> (
           match
             List.find_mapi
               (fun i -> function P.Ci_sub _ -> Some i | _ -> None)
               cm.P.entries
           with
           | Some sub_idx ->
               sub_trigger_id := "cm-sub-" ^ string_of_int sub_idx;
               set_attr "data-cm-sub" (string_of_int sub_idx);
               set_item_attr "id" !sub_trigger_id;
               set_item_attr "data-cm-sub" (string_of_int sub_idx);
               Popups_view.handle_keydown st (ev "ArrowRight");
               (match cm_of st with
                | Some cm ->
                    check "ArrowRight opens the focused submenu row"
                      (cm.P.sub_open = sub_idx)
                | None -> check "ArrowRight keeps the menu open" false);
               let alt_left_consumed = ref false in
               Popups_view.handle_keydown st
                 { (ev ~consumed:alt_left_consumed "ArrowLeft") with
                   Ui_services.alt = true };
               check "Alt+Left is not consumed as submenu navigation"
                 (not !alt_left_consumed);
               let editable_item =
                 { (Ui_dom_web.el_of item_el) with
                   Ui_services.editable = (fun () -> true) }
               in
               Popups_view.handle_keydown st
                 { (ev "ArrowLeft") with
                   Ui_services.target = Some editable_item };
               (match cm_of st with
                | Some cm ->
                    check "editable caret keys keep picker submenus open"
                      (cm.P.sub_open = sub_idx)
                | None -> check "editable ArrowLeft keeps the menu open" false);
               Popups_view.handle_keydown st (ev "ArrowLeft");
               (match cm_of st with
                | Some cm ->
                    check "ArrowLeft closes the submenu and refocuses its trigger"
                      (cm.P.sub_open = -1
                       && cm.P.highlighted = Some (P.Main_item sub_idx)
                       && Stub_dom.get_field document "activeElement" == item_el)
                | None -> check "ArrowLeft keeps the root menu open" false);
               Popups_view.handle_keydown st (ev "ArrowRight");
               Stub_dom.set_field document "activeElement" picker_item_el;
               Popups_view.handle_keydown st
                 ({ (ev "Tab") with Ui_services.shift = true });
               (match cm_of st with
                | Some cm ->
                    check "Shift+Tab closes only the submenu and refocuses its trigger"
                      (cm.P.sub_open = -1
                       && cm.P.highlighted = Some (P.Main_item sub_idx)
                       && Stub_dom.get_field document "activeElement" == item_el)
                | None -> check "Shift+Tab keeps the root menu open" false)
           | None -> check "block context menu fixture has a submenu" false)
       | None -> check "menu stays open for submenu keys" false);
      Ui_services.storage_set "developer-mode" "true";
      P.close_cm st;
      P.open_cm ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:false;
      S.flush s;
      (match cm_of st with
       | Some cm -> (
           match
             List.find_mapi
               (fun i -> function
                 | P.Ci_sub (_, P.Sub_menu _) -> Some i
                 | _ -> None)
               cm.P.entries
           with
           | Some nested_idx ->
               sub_trigger_id := "cm-sub-" ^ string_of_int nested_idx;
               set_item_attr "id" !sub_trigger_id;
               set_item_attr "data-cm-sub" (string_of_int nested_idx);
               Popups_view.handle_keydown st (ev "ArrowRight");
               (match cm_of st with
                | Some opened ->
                    check "ArrowRight focuses the first nested submenu row"
                      (opened.P.highlighted = Some (P.Sub_item 0)
                       && Stub_dom.get_field document "activeElement" == sub_item_el)
                | None -> check "nested submenu stays open" false)
           | None -> check "developer menu exposes a nested submenu" false)
       | None -> check "developer menu opens" false);
      Ui_services.storage_remove "developer-mode";
      P.close_cm st;
      P.open_cm ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:false;
      Popups_view.handle_keydown st (ev "Tab");
      check "Tab closes the block context menu" (cm_of st = None);
      P.open_cm ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:false;
      S.flush s;
      Popups_view.handle_keydown st
        ({ (ev "Tab") with Ui_services.shift = true });
      check "Shift+Tab closes the block context menu" (cm_of st = None);
      P.open_cm ~scope:"main" st ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:false;
      S.flush s;
      Popups_view.handle_keydown st (ev "Home");
      (* Enter on the highlighted row runs it and closes the menu;
         commands land on the document's ls:editor-command channel *)
      let prev_dispatch : Js.Json.t -> bool =
        Stub_dom.get_field document "dispatchEvent" in
      let fired = ref [] in
      Stub_dom.set_field document "dispatchEvent" (fun e ->
          let name : string = Stub_dom.get_field e "type" in
          if name = "ls:editor-command" then (
            let detail = Stub_dom.get_field e "detail" in
            (match Js.Json.decodeObject detail with
             | Some o -> (
                 match Js.Dict.get o "command" with
                 | Some c ->
                     fired :=
                       Option.value (Js.Json.decodeString c) ~default:"?"
                       :: !fired
                 | None -> ())
             | None -> ());
            true)
          else prev_dispatch e);
      Fun.protect
        ~finally:(fun () ->
          Stub_dom.set_field document "dispatchEvent" prev_dispatch)
        (fun () ->
          Popups_view.handle_keydown st (ev "Enter");
          check "Enter activates the highlighted item and closes"
            (cm_of st = None && !fired = [ "open-in-sidebar" ])))

(* ================================================================
   D. Page menu — cljs components/header.cljs toolbar-dots-menu +
   page_menu.cljs (page items ahead of app items; delete/convert hidden
   for built-in pages)
   ================================================================ *)

let test_page_menu () =
  let document = Stub_dom.get_field Stub_dom.global "document" in
  let previous_query : string -> Js.Json.t =
    Stub_dom.get_field document "querySelectorAll" in
  let previous_focus : Js.Json.t = Stub_dom.get_field document "activeElement" in
  let previous_model = !Runtime.read_model in
  let root = Stub_dom.make_element "div" in
  let first = Stub_dom.make_element "button" in
  let second = Stub_dom.make_element "button" in
  ignore (Stub_dom.append_child root first);
  ignore (Stub_dom.append_child root second);
  ignore (Stub_dom.append_child (Stub_dom.get_field document "body") root);
  let entries = ref [| first; second |] in
  let initial_entries = ref [||] in
  let open_menu = ref (Some (100., 10., 100., true, None)) in
  Fun.protect ~finally:(fun () ->
    Runtime.read_model := previous_model;
    Stub_dom.set_field document "querySelectorAll" previous_query;
    Stub_dom.detach root;
    Stub_dom.set_field document "activeElement" previous_focus) (fun () ->
      Runtime.read_model := (fun () ->
        { Model.initial with Model.page_menu = !open_menu });
      Stub_dom.set_field document "querySelectorAll" (fun selector ->
        if selector = ".ls-dots-menu [role='menuitem']:not([aria-disabled='true'])"
        then Stub_dom.with_item_fn (Stub_dom.arr_of !entries)
        else if selector = ".ls-dots-menu [role='menuitem']:not([aria-disabled='true']):not([data-menu-tail])"
        then Stub_dom.with_item_fn (Stub_dom.arr_of !initial_entries)
        else previous_query selector);
      Stub_dom.set_field document "activeElement" root;
      Editor_keys.on_global_key (key_event "ArrowDown");
      check "The first page-menu Down focuses its first action"
        (Stub_dom.get_field document "activeElement" == first);
      Editor_keys.on_global_key (key_event "ArrowDown");
      check "The next page-menu Down advances past the focused action"
        (Stub_dom.get_field document "activeElement" == second);
      open_menu := Some (101., 10., 100., true, None);
      let token = Ui_services.storage_get "id-token" in
      Ui_services.storage_remove "id-token";
      let toolbar = S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
        ~initial:Model.initial ~reducer:(fun m _ -> m)
        ~view:(fun _ _ _ -> Page_menu.view (100., 10., 100., true) None) () in
      Fun.protect ~finally:(fun () ->
        ignore (Lui_app.dispose toolbar.S.app);
        Option.iter (Ui_services.storage_set "id-token") token) (fun () ->
        S.flush toolbar;
        let rows = nodes toolbar |> List.filter (fun node -> node.M.kind="menu-item")
          |> List.map (fun node ->
            let element = Stub_dom.make_element "button" in
            ignore (Stub_dom.append_child root element);
            node, element) in
        entries := Array.of_list (List.map snd rows);
        initial_entries := Array.of_list (List.filter_map (fun (node, element) ->
          if data_attr node "data-menu-tail" = None then Some element else None) rows);
        let login = List.find (fun (node, _) ->
          M.string_prop node "text" = Some (I18n.t "ui/login")) rows |> snd in
        let popup = List.find (fun node -> has_tok node "ls-dots-menu") (nodes toolbar) in
        Stub_dom.set_field document "activeElement" root;
        Stub_dom.set_field document "activeElement" (!entries).(0);
        S.appear toolbar popup.M.id;
        Editor_keys.on_global_key (key_event "ArrowDown");
        check "The mounted toolbar's first Down focuses Login"
          (Stub_dom.get_field document "activeElement" == login);
        Editor_keys.on_global_key (key_event "ArrowDown");
        check "The toolbar's next Down wraps to its first action"
          (Stub_dom.get_field document "activeElement" == (!entries).(0));
        Stub_dom.set_field document "activeElement" root;
        Editor_keys.on_global_key (key_event "ArrowDown");
        check "Rapid toolbar entry focuses Login before appearance is delivered"
          (Stub_dom.get_field document "activeElement" == login);
        S.appear toolbar popup.M.id;
        check "Deferred appearance preserves the user's rapid menu navigation"
          (Stub_dom.get_field document "activeElement" == login);
        Editor_keys.on_global_key (key_event "ArrowDown");
        check "Rapid toolbar entry then wraps to its first action"
          (Stub_dom.get_field document "activeElement" == (!entries).(0));
        let active_entries = !entries and active_initial = !initial_entries in
        let retiring = Stub_dom.make_element "div" in
        let set : string -> string -> unit = Stub_dom.get_field retiring "setAttribute" in
        set "inert" "";
        ignore (Stub_dom.append_child root retiring);
        let old_rows = Array.map (fun _ ->
          let row = Stub_dom.make_element "button" in
          ignore (Stub_dom.append_child retiring row);
          row) active_entries in
        entries := Array.append old_rows active_entries;
        initial_entries := Array.append
          (Array.sub old_rows 0 (Array.length active_initial)) active_initial;
        open_menu := Some (102., 10., 100., true, None);
        S.appear toolbar popup.M.id;
        Editor_keys.on_global_key (key_event "ArrowDown");
        check "Reopened toolbar first Down focuses its live Login"
          (Stub_dom.get_field document "activeElement" == login);
        Editor_keys.on_global_key (key_event "ArrowDown");
        check "Reopened toolbar wraps past the inert exit-transition menu"
          (Stub_dom.get_field document "activeElement" == active_entries.(0));
        Stub_dom.detach retiring;
        entries := [||]; initial_entries := [||];
        Stub_dom.set_field document "activeElement" root;
        S.appear toolbar popup.M.id;
        check "An empty toolbar DOM does not steal focus on appearance"
          (Stub_dom.get_field document "activeElement" == root));
      entries := [||];
      check "An empty page menu does not claim arrow navigation"
        (not (Editor_keys.page_menu_key (key_event "ArrowDown")));
      open_menu := None;
      check "A closed page menu does not claim arrow navigation"
        (not (Editor_keys.page_menu_key (key_event "ArrowDown"))));
  let session =
    S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
      ~initial:Model.initial ~reducer:(fun m _ -> m)
      ~view:(fun _ _ _ -> Lui_elements.spacer []) ()
  in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app))
    (fun () ->
      (* a plain user page: export + publish only (no favorite — the
         sidebar is unmounted here — and no convert/delete extras) *)
      let normal =
        Page_menu.page_items
          { (page [ block "b1" "x" ]) with
            Model.page_uuid = Some "pu" }
      in
      ignore normal;
      (* mount the menu for a normal page and inspect rows *)
      let menu =
        S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
          ~initial:Model.initial ~reducer:(fun m _ -> m)
          ~view:(fun _ _ _ ->
            Page_menu.view (100., 10., 100., false)
              (Some
                 { (page [ block "b1" "x" ]) with
                   Model.page_uuid = Some "pu" }))
            ()
      in
      let texts n = M.string_prop n "text" in
      let menu_texts () =
        List.filter_map texts (M.all_nodes menu.S.tree)
      in
      Fun.protect
        ~finally:(fun () -> ignore (Lui_app.dispose menu.S.app))
        (fun () ->
          S.flush menu;
          check "normal page menu offers delete"
            (List.mem (I18n.t "page/delete") (menu_texts ()));
          check "normal page menu offers export"
            (List.mem (I18n.t "export/page") (menu_texts ()));
          check "normal page menu offers publish"
            (List.mem (I18n.t "publish/dialog-title") (menu_texts ()));
          check "non-internal page has no convert-to-tag"
            (not (List.mem (I18n.t "page/convert-to-tag") (menu_texts ()))));
      (* built-in page: delete + convert hidden *)
      let builtin =
        S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
          ~initial:Model.initial ~reducer:(fun m _ -> m)
          ~view:(fun _ _ _ ->
            Page_menu.view (100., 10., 100., false)
              (Some
                 { (page [ block "b1" "x" ]) with
                   Model.page_uuid = Some "pu"
                 ; page_built_in = true }))
            ()
      in
      Fun.protect
        ~finally:(fun () -> ignore (Lui_app.dispose builtin.S.app))
        (fun () ->
          S.flush builtin;
          let texts () =
            List.filter_map texts (M.all_nodes builtin.S.tree)
          in
          check "built-in page hides delete"
            (not (List.mem (I18n.t "page/delete") (texts ())));
          check "built-in page keeps export"
            (List.mem (I18n.t "export/page") (texts ())));
      (* internal (non-tag, non-built-in) page gets convert-to-tag *)
      let internal =
        S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
          ~initial:Model.initial ~reducer:(fun m _ -> m)
          ~view:(fun _ _ _ ->
            Page_menu.view (100., 10., 100., false)
              (Some
                 { (page [ block "b1" "x" ]) with
                   Model.page_uuid = Some "pu"
                 ; page_db_id = Some 7
                 ; page_internal = true }))
            ()
      in
      Fun.protect
        ~finally:(fun () -> ignore (Lui_app.dispose internal.S.app))
        (fun () ->
          S.flush internal;
          let texts () =
            List.filter_map texts (M.all_nodes internal.S.tree)
          in
          check "internal page offers convert-to-tag"
            (List.mem (I18n.t "page/convert-to-tag") (texts ())));
      (* tag page gets convert-tag-to-page instead *)
      let tagpage =
        S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
          ~initial:Model.initial ~reducer:(fun m _ -> m)
          ~view:(fun _ _ _ ->
            Page_menu.view (100., 10., 100., false)
              (Some
                 { (page [ block "b1" "x" ]) with
                   Model.page_uuid = Some "pu"
                 ; page_db_id = Some 8
                 ; page_is_tag = true }))
            ()
      in
      Fun.protect
        ~finally:(fun () -> ignore (Lui_app.dispose tagpage.S.app))
        (fun () ->
          S.flush tagpage;
          let texts () =
            List.filter_map texts (M.all_nodes tagpage.S.tree)
          in
          check "tag page offers convert-tag-to-page"
            (List.mem
               (I18n.t "page.convert/tag-to-page-action")
               (texts ())));
      (* a recycled page keeps recovery actions but drops live-page operations *)
      let recycled_page =
        { (page [ block "b1" "hidden" ]) with
          Model.page_uuid = Some "pu"
        ; page_recycled = true
        ; page_can_restore = true }
      in
      let recycled =
        S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
          ~initial:Model.initial ~reducer:(fun m _ -> m)
          ~view:(fun _ _ _ ->
            Page_menu.view (100., 10., 100., false) (Some recycled_page))
            ()
      in
      Fun.protect
        ~finally:(fun () -> ignore (Lui_app.dispose recycled.S.app))
        (fun () ->
          S.flush recycled;
          let texts () =
            List.filter_map texts (M.all_nodes recycled.S.tree)
          in
          check "recycled page menu offers restore"
            (List.mem (I18n.t "storage.recycle/restore") (texts ()));
          check "recycled page menu offers open-recycle"
            (List.mem (I18n.t "storage.recycle/open") (texts ()));
          List.iter
            (fun label ->
              check ("recycled page menu hides " ^ label)
                (not (List.mem label (texts ()))))
            [ I18n.t "page/rename"; I18n.t "page/delete"
            ; I18n.t "export/page"; I18n.t "publish/dialog-title"
            ; I18n.t "page/copy-url" ]);
      let recycled_route =
        S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
          ~initial:{ Model.initial with Model.route_page = Some recycled_page }
          ~reducer:Update.apply
          ~view:(fun _ ms _ -> Page.page_view_ms ms)
          ()
      in
      Fun.protect
        ~finally:(fun () -> ignore (Lui_app.dispose recycled_route.S.app))
        (fun () ->
          S.flush recycled_route;
          check "recycled route keeps the moved-to-recycle notice"
            (find_text recycled_route (I18n.t "page/moved-to-recycle"));
          check "recycled route offers direct restore"
            (find_text recycled_route (I18n.t "storage.recycle/restore"));
          check "recycled route offers open-recycle"
            (find_text recycled_route (I18n.t "storage.recycle/open"));
          ignore
            (Lui_app.send recycled_route.S.app
               (Action.Page_loaded
                  { recycled_page with Model.page_can_restore = false }));
          S.flush recycled_route;
          check "same recycled route drops restore when eligibility expires"
            (not (find_text recycled_route (I18n.t "storage.recycle/restore"))));
      (* expired pages stay addressable for journal replay, but manual restore
         is outside the retention window and would shadow replacement pages *)
      let expired_page =
        { recycled_page with Model.page_can_restore = false }
      in
      let expired_menu =
        S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
          ~initial:Model.initial ~reducer:(fun m _ -> m)
          ~view:(fun _ _ _ ->
            Page_menu.view (100., 10., 100., false) (Some expired_page))
            ()
      in
      Fun.protect
        ~finally:(fun () -> ignore (Lui_app.dispose expired_menu.S.app))
        (fun () ->
          S.flush expired_menu;
          let texts () =
            List.filter_map texts (M.all_nodes expired_menu.S.tree)
          in
          check "expired recycled page menu hides restore"
            (not (List.mem (I18n.t "storage.recycle/restore") (texts ())));
          check "expired recycled page menu keeps open-recycle"
            (List.mem (I18n.t "storage.recycle/open") (texts ())));
      let expired_route =
        S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
          ~initial:{ Model.initial with Model.route_page = Some expired_page }
          ~reducer:(fun m _ -> m)
          ~view:(fun _ ms _ -> Page.page_view_ms ms)
          ()
      in
      Fun.protect
        ~finally:(fun () -> ignore (Lui_app.dispose expired_route.S.app))
        (fun () ->
          S.flush expired_route;
          check "expired recycled route keeps the moved-to-recycle notice"
            (find_text expired_route (I18n.t "page/moved-to-recycle"));
          check "expired recycled route hides direct restore"
            (not (find_text expired_route (I18n.t "storage.recycle/restore")));
          check "expired recycled route keeps open-recycle"
            (find_text expired_route (I18n.t "storage.recycle/open"))))

(* ================================================================
   E. Settings dialog — cljs components/settings.cljs: nav items
   (general/editor/keymap/advanced/features) switch panes
   ================================================================ *)

let test_settings_tabs () =
  let prev_settings = !Settings_state.st in
  Settings_state.st := None;
  let session =
    S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
      ~initial:Model.initial ~reducer:(fun m _ -> m)
      ~view:(fun ctx ms _ ->
        Settings_state.ensure ctx;
        Settings_page.modal_body ms)
      ()
  in
  Fun.protect
    ~finally:(fun () ->
      Settings_state.st := prev_settings;
      ignore (Lui_app.dispose session.S.app))
    (fun () ->
      S.flush session;
      (* cljs settings nav order: general, editor, keymap, advanced,
         features *)
      List.iter
        (fun label ->
          check ("settings nav lists " ^ label) (find_text session label))
        [ I18n.t "settings/general"; I18n.t "settings/editor"
        ; I18n.t "settings/keymap"; I18n.t "settings/advanced"
        ; I18n.t "settings/features" ];
      (* tab switching swaps the active pane *)
      Settings_state.set_tab "editor";
      S.flush session;
      check "editor tab renders the show-brackets row"
        (find_text session (I18n.t "settings.editor/show-brackets"));
      Settings_state.set_tab "general";
      S.flush session;
      check "switching back renders the general pane"
        (not
           (find_text session
              (I18n.t "settings.editor/show-brackets"))))

(* ================================================================
   F. Properties — cljs components/property.cljs: blank submit on a
   single cardinality removes the row; a populated many-cardinality row
   must not be deleted by a blank submit
   ================================================================ *)

let prop_ctx : Properties_value.ctx =
  { owner_key = "parity-fixture"
  ; navigation_owner = Property_navigation.owner ~scope:"main" ~container:"b1"
  ; block_uuid = "b1"
  ; block_id = None
  ; refresh = (fun () -> ())
  ; is_page = false
  ; class_schema = false }

let prop_row ~ident ~ty ?(many = false) ?(value = W.Nil) () : W.t =
  let property =
    [ W.Keyword "logseq.property/type", W.Keyword ty
    ; W.Keyword "block/title", W.String "P" ]
    @
    if many then
      [ W.Keyword "db/cardinality", W.Keyword "db.cardinality/many" ]
    else []
  in
  W.Map
    [ W.String "property-id", W.Keyword ident
    ; W.String "property", W.Map property
    ; W.String "value", value ]

let test_property_blank_submit () =
  let base = List.length !ops_log in
  check "Empty multi-value text is accepted"
    (Properties_value.commit_or_cancel prop_ctx
       (prop_row ~ident:"user.property/many" ~ty:"default" ~many:true
          ~value:(W.String "keep") ())
       "");
  check "Empty single-value text is accepted"
    (Properties_value.commit_or_cancel prop_ctx
       (prop_row ~ident:"user.property/single" ~ty:"default" ()) "");
  check "Empty number removes its value"
    (Properties_value.commit_or_cancel prop_ctx
       (prop_row ~ident:"user.property/num" ~ty:"number" ()) "");
  after 8 (fun () ->
      let new_ops = List.drop base !ops_log in
      let serialized =
        List.filter_map
          (fun op ->
            match W.elems op with
            | [ W.Keyword n; W.Array args ] ->
                Some
                  (n ^ "|"
                   ^ String.concat "|"
                       (List.map Test_drive.props_w_str args))
            | _ -> None)
          new_ops
      in
      check "blank submit on populated many writes nothing"
        (not
           (List.exists
              (fun s -> Str_util.ends_with s "user.property/many")
              serialized));
      check "blank submit on single removes the property"
        (List.exists
           (fun s -> Str_util.contains s "remove-block-property"
                     && Str_util.contains s "user.property/single")
           serialized);
      check "blank submit on number removes the property"
        (List.exists
           (fun s -> Str_util.contains s "remove-block-property"
                     && Str_util.contains s "user.property/num")
           serialized))

let test_property_commits () =
  check "Invalid number keeps the editor open"
    (not (Properties_value.commit_or_cancel prop_ctx
       (prop_row ~ident:"user.property/num2" ~ty:"number" ()) "abc"));
  (* number + valid text writes Float through set-block-property *)
  check "Valid number is accepted"
    (Properties_value.commit_or_cancel prop_ctx
       (prop_row ~ident:"user.property/num2" ~ty:"number" ()) "12.5");
  (* string + text writes String *)
  check "String is accepted"
    (Properties_value.commit_or_cancel prop_ctx
       (prop_row ~ident:"user.property/str" ~ty:"string" ()) "abc");
  after 8 (fun () ->
      check "number text commits Float 12.5"
        (List.exists
           (function
             | [ _; W.Keyword "user.property/num2"; W.Float 12.5 ] -> true
             | _ -> false)
           (ops_named "set-block-property"));
      check "string text commits String"
        (List.exists
           (function
             | [ _; W.Keyword "user.property/str"; W.String "abc" ] -> true
             | _ -> false)
           (ops_named "set-block-property")))

(* ================================================================
   G. Sidebar nav — cljs components/sidebar.cljs: the left nav lists
   All pages always, flashcards only when the feature flag is on
   ================================================================ *)

let test_sidebar_nav () =
  let session =
    S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
      ~initial:Model.initial ~reducer:(fun m _ -> m)
      ~view:(fun ctx ms _ ->
        let state v = Signal.state ctx.Lui_ui.ui_scheduler v in
        let sidebar : Sidebar_state.t =
          { favorites = state []
          ; home_page = state None
          ; favorite_drop = state None
          ; recents = state []
          ; nav_checked = state [ "flashcards"; "all-pages" ]
          ; nav_tag_uuids = state []
          ; block_sources = Hashtbl.create 8; items = state []
          ; open_menu = state ""
          ; groups_collapsed = state []
          ; left_width = state 246.
          ; right_fraction = state 0.3
          ; viewport_w = state 1280.
          ; restored_repo = ref None; restoring = ref true
          ; history_repo = ref None; history_state = ref None }
        in
        Left_sidebar_view.nav_group ms sidebar)
      ()
  in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app))
    (fun () ->
      S.flush session;
      check "nav lists all pages"
        (find_where session (fun n -> has_tok n "all-pages-nav") <> []))

(* ================================================================
   async ops assertions (worker-fed writes settle on promise ticks)
   ================================================================ *)

let async_checks () =
  check "Tab indents the editing block"
    (List.exists
       (function
         | [ _; W.Bool true; _ ] -> true
         | _ -> false)
       (ops_named "indent-outdent-blocks"));
  check "shift+Tab outdents the editing block"
    (List.exists
       (function
         | [ _; W.Bool false; _ ] -> true
         | _ -> false)
       (ops_named "indent-outdent-blocks"));
  check "blank editing block conversion sends a scalar Comments tag"
    (List.exists
       (function
         | [ W.Uuid "bblank"; W.Keyword "block/tags"
           ; W.Keyword "logseq.class/Comments" ] -> true
         | _ -> false)
       (ops_named "set-block-property"));
  (* Enter splits the block at the caret — cljs keydown-new-block.
     The split commits insert/save ops; editing moves to the sibling
     unless the canned worker reply trips the restore path *)
  check "Enter emits the split commit"
    (ops_named "insert-blocks" <> [] || ops_named "save-block" <> []
     || (Editor_state.editing_uuid () <> Some "b1"
         && Editor_state.editing_uuid () <> None));
  check "Copied blocks paste into the selected empty journal footer"
    (List.exists
       (function
         | [ _; W.Uuid target; W.Map _ as opts ]
           when target = empty_journal_owner ->
             W.get opts "sibling?" = Some (W.Bool false)
             && W.get opts "outliner-op" = Some (W.Keyword "paste")
         | _ -> false)
       (ops_named "insert-blocks"))


let test_comments_area () =
  let editor = !Editor_state.st and fields = !Editor_state.field_sigs_opt in
  let previous_language = Platform.local_storage_get "preferred-language" in
  let previous_dictionary = Hashtbl.find_opt I18n.locale_tbls "zh-CN" in
  Editor_state.st := None;
  Editor_state.field_sigs_opt := None;
  let dictionary = Hashtbl.create 4 in
  Hashtbl.replace dictionary "block.comments/label" "评论";
  Hashtbl.replace I18n.locale_tbls "zh-CN" (Some dictionary);
  Platform.local_storage_set "preferred-language" "\"zh-CN\"";
  let area =
    { (block "thread" "Stored English title") with Model.block_is_comments_area = true }
  in
  let comment = { (block "reply" "First reply") with
    Model.block_created_at = Some 1704110400000.; block_reactions_loaded = true } in
  let session =
    S.mount ~registry:(registry ()) ~profile:Logseq_el.web_profile
      ~initial:area ~reducer:(fun m children -> { m with Model.block_children = children })
      ~view:(fun ctx blocks _ -> Editor_state.ensure ctx; Comments_view.area_el blocks) ()
  in
  let matches cls = find_where session (fun n -> has_tok n cls) in
  Fun.protect ~finally:(fun () ->
      ignore (Lui_app.dispose session.S.app);
      Editor_state.st := editor;
      Editor_state.field_sigs_opt := fields;
      (match previous_language with
       | Some language -> Platform.local_storage_set "preferred-language" language
       | None -> Platform.local_storage_remove "preferred-language");
      (match previous_dictionary with
       | Some existing -> Hashtbl.replace I18n.locale_tbls "zh-CN" existing
       | None -> Hashtbl.remove I18n.locale_tbls "zh-CN"))
    (fun () ->
      S.flush session;
      check "comments header is localized static text independent of the stored title"
        (match matches "ls-comments-label" with
         | [label] ->
             label.M.kind = "text" && M.string_prop label "text" = Some "评论"
         | _ -> false);
      check "comments header never mounts a title editor"
        (matches "ls-comments-title-editor" = []);
      check "empty thread shows reply without a scroll region"
        (matches "ls-comment-reply-placeholder" <> [] && matches "ls-comments-list" = []);
      ignore (Lui_app.send session.S.app [comment]);
      S.flush session;
      check "first reply mounts the list and exposes the full local timestamp"
        (matches "ls-comments-list" <> [] &&
         match matches "ls-comment-time" with
         | [time] -> Option.fold ~none:false ~some:(fun date -> String.length date = 16)
                       (data_attr time "data-tooltip")
         | _ -> false);
      ignore (Lui_app.send session.S.app []);
      S.flush session;
      check "removing the last reply leaves the composer mounted"
        (matches "ls-comments-list" = [] && matches "ls-comment-reply-placeholder" <> []))

(* G4 add-comment-ctrl-space: ctrl+space while editing ensures a comments
   area for the edited block (cljs add-comment-to-current-context!). *)
let test_add_comment_ctrl_space () =
  let previous_worker = !Runtime.worker in
  let ensured = ref [] in
  Runtime.worker := Some { (Option.get previous_worker) with Worker_client.invoke_fn =
    (fun name args ->
      (match name, args with
       | "thread-api/ensure-comments-area-for-blocks", [_; uuids] ->
           ensured := uuids :: !ensured
       | _ -> ());
      match name with
      | "thread-api/ensure-comments-area-for-blocks" ->
          Js.Promise.resolve
            (W.Map [ W.kw "block/uuid", W.Uuid "00000000-0000-0000-0000-0000000000c1" ])
      | "thread-api/get-page-blocks-tree"
      | "thread-api/get-block-refs" | "thread-api/get-blocks" ->
          Js.Promise.resolve (W.Array [])
      | _ -> (Option.get previous_worker).Worker_client.invoke_fn name args) };
  stage_main_session [ block "b1" "comment host" ];
  Outliner_ops.invalidate_autosave "b1";
  set_editing "b1" "comment host" ~caret:12;
  let prevented = ref false in
  Editor_keys.on_global_key
    { (key_event ~ctrl:true " ") with
      Ui_services.prevent_default = (fun () -> prevented := true)
    ; stop_immediate = (fun () -> prevented := true) };
  check "Ctrl+Space while editing is consumed by add-comment" !prevented;
  check "Ctrl+Space while editing ensures a comments area"
    (match !ensured with
     | W.List [ W.String "b1" ] :: _ | W.Array [ W.String "b1" ] :: _ -> true
     | _ -> false);
  clear_editing ();
  Runtime.worker := previous_worker

(* cljs add-comment-to-current-context!: a blank editing block is tagged as
   the comments area itself. Master sends the tag as one scalar keyword to
   set-block-property, not a cardinality-many collection. *)
let test_add_comment_blank_ctrl_space_scalar_tag () =
  stage_main_session [ block "bblank" "" ];
  set_editing "bblank" "" ~caret:0;
  Comments.add_comment ();
  clear_editing ()


(* G4 go-back-fwd-clean: mod+[ / mod+] use KeyboardEvent.code when the
   host reports Escape (or another corrupted key) under modifiers.
   Meta keeps the portable cases folded to mod+ on every platform; the
   Ctrl-only case covers the non-mac recovery path. *)
let test_go_back_fwd_brackets () =
  let fire ?(code = None) ?(ctrl = false) ?(meta = true) key =
    let prevented = ref false in
    Editor_keys.on_global_key
      { (key_event ~meta ~ctrl ~code key) with
        Ui_services.prevent_default = (fun () -> prevented := true)
      ; stop_immediate = (fun () -> prevented := true) };
    !prevented
  in
  check "mod+[ with BracketLeft code matches go/backward"
    (fire ~code:(Some "BracketLeft") "[");
  check "mod+] with BracketRight code matches go/forward"
    (fire ~code:(Some "BracketRight") "]");
  check "mod+Escape without code still matches go/backward"
    (fire "Escape");
  check "Ctrl+Escape without code still matches go/backward on non-mac"
    (Ui_services.env_is_mac () || fire ~ctrl:true ~code:None "Escape");
  check "Ctrl-only Escape with BracketLeft code matches go/backward on non-mac"
    (Ui_services.env_is_mac ()
     || fire ~meta:false ~ctrl:true ~code:(Some "BracketLeft") "Escape")

let test_modified_escape_preserves_selection () =
  stage_main_session [ block "b1" "First" ];
  Editor_state.set (fun state ->
    { state with Editor_state.selection_scope = "main"
    ; selected = Editor_state.String_set.singleton "b1"
    ; anchor = Some "b1"; action_bar = false });
  Editor_keys.on_keydown
    (key_event ~meta:true ~code:(Some "BracketLeft") "Escape");
  check "modified Escape does not clear the block selection"
    (Editor_state.selected () = Editor_state.String_set.singleton "b1");
  Editor_actions.clear_selection ()

(* G4 select-theme-color: t i opens the classic themes-select dialog. *)
let test_select_theme_color () =
  let prev_dialogs = !Dialogs_state.st in
  let state = Signal.state (Signal.scheduler ()) Dialogs_state.initial in
  Dialogs_state.st := Some state;
  (Cmdk_host.services ()).Cmdk_services.open_themes_select ();
  check "t i / ui/select-theme-color opens the classic themes dialog"
    (Dialogs_state.is_open "themes-select");
  Dialogs_state.close_named "themes-select";
  Dialogs_state.st := prev_dialogs

(* G4 toggle-contents + sidebar-clear: second Alt+Shift+C removes Contents
   and closes an empty right sidebar; clear hides after emptying. *)
let test_toggle_contents_and_clear () =
  let previous_sidebar = !Sidebar_state.st_ref in
  let previous_model = Runtime.model () in
  let svs = Cmdk_host.services () in
  let state v = Signal.state (Signal.scheduler ()) v in
  let sidebar : Sidebar_state.t =
    { favorites = state []; home_page = state None
    ; favorite_drop = state None; recents = state []
    ; nav_checked = state []; nav_tag_uuids = state []
    ; block_sources = Hashtbl.create 4; items = state []
    ; open_menu = state ""; groups_collapsed = state []
    ; left_width = state 246.; right_fraction = state 0.3
    ; viewport_w = state 1280.
    ; restored_repo = ref None; restoring = ref true
    ; history_repo = ref None; history_state = ref None }
  in
  Sidebar_state.st_ref := Some sidebar;
  if not previous_model.Model.right_sidebar_open then
    Runtime.send Action.Toggle_right_sidebar;
  let contents : Sidebar_state.item =
    { key = "contents"; kind = "contents"; uuid = None; title = "Contents"
    ; icon = None; breadcrumb = []; breadcrumb_watch = ([], false); blocks = []; linked_refs = []
    ; page = None; props_collapsed = true; collapsed = false; page_ref = None }
  in
  Signal.set sidebar.items [ contents ];
  svs.Cmdk_services.sidebar_ensure_contents ();
  check "second Alt+Shift+C removes Contents"
    (Runtime.signal_get sidebar.items = []);
  check "removing the last Contents item closes the right sidebar"
    (not (Runtime.model ()).Model.right_sidebar_open);
  Runtime.send Action.Toggle_right_sidebar;
  Signal.set sidebar.items
    [ contents
    ; { contents with key = "help"; kind = "help"; title = "Help" } ];
  svs.Cmdk_services.sidebar_clear ();
  check "sidebar/clear empties items"
    (Runtime.signal_get sidebar.items = []);
  check "sidebar/clear closes the right sidebar"
    (not (Runtime.model ()).Model.right_sidebar_open);
  Sidebar_state.st_ref := previous_sidebar;
  if (Runtime.model ()).Model.right_sidebar_open
     <> previous_model.Model.right_sidebar_open then
    Runtime.send Action.Toggle_right_sidebar

(* ---------- runner ---------- *)

(* State_cell singletons + first-mount refs: this suite mounts the app
   before the shared drive mount, so any signal cell created on our
   session's scheduler must be put back for the following mounts
   ("map inputs must share one scheduler" otherwise). Snapshot every
   ref the mounts or the tests below can create or replace. *)
type snapshot =
  { editor_st : Editor_state.t Signal.state option
  ; editor_fields : Editor_state.field_sigs option
  ; editor_pending_focus : Editor_state.focus_request option
  ; editor_focused : string option
  ; editor_pending_actions : Editor_state.focus_action list
  ; editor_display_overrides : (string, Editor_state.title_override) Hashtbl.t
  ; sidebar : Sidebar_state.t option
  ; cards : Cards_state.t option
  ; due : int Signal.state option
  ; settings : Settings_state.t Signal.state option
  ; dialogs : Dialogs_state.t Signal.state option
  ; quick_add : Quick_add_state.t Signal.state option
  ; dirty : int Signal.state option
  ; cmdk_vs : Cmdk_state.view Signal.signal option
  ; cmdk_t : Cmdk_state.t option
  ; cmdk_st : Cmdk_state.t option
  ; cmdk_svs : Cmdk_services.t option
  ; popups : Popups_state.t option
  ; views_stack : (Signal.scheduler * Views_popup.popup list Signal.state) list
  ; overlays : Properties_state.view_overlay list Signal.state option
  ; editor_cmds : Editor_commands.popup option
  ; editor_popup_vs : Editor_commands.popup option Signal.state option }

let snapshot () =
  { editor_st = !Editor_state.st
  ; editor_fields = !Editor_state.field_sigs_opt
  ; editor_pending_focus = !Editor_state.pending_focus
  ; editor_focused = !Editor_state.focused_block
  ; editor_pending_actions = !Editor_state.pending_focus_actions
  ; editor_display_overrides = Hashtbl.copy Editor_state.display_overrides
  ; sidebar = !Sidebar_state.st_ref
  ; cards = !Cards_state.st_ref
  ; due = !Cards_state.Due_count.st
  ; settings = !Settings_state.st
  ; dialogs = !Dialogs_state.st
  ; quick_add = !Quick_add_state.st
  ; dirty = !Plugin_host.Dirty.st
  ; cmdk_vs = !Cmdk_state.latest_vs
  ; cmdk_t = !Cmdk_state.latest_t
  ; cmdk_st = !Cmdk_state.latest_st
  ; cmdk_svs = !Cmdk_state.services_ref
  ; popups = !P.active
  ; views_stack = !Views_popup.stack_cells
  ; overlays = !Properties_state.view_overlays_state
  ; editor_cmds = !Editor_commands.active
  ; editor_popup_vs = !Editor_commands.popup_vs }

let restore snap =
  Editor_state.st := snap.editor_st;
  Editor_state.field_sigs_opt := snap.editor_fields;
  Editor_state.pending_focus := snap.editor_pending_focus;
  Editor_state.focused_block := snap.editor_focused;
  Editor_state.pending_focus_actions := snap.editor_pending_actions;
  Hashtbl.clear Editor_state.display_overrides;
  Hashtbl.iter (Hashtbl.replace Editor_state.display_overrides)
    snap.editor_display_overrides;
  Editor_state.structure_owner := None;
  Editor_state.optimistic_input_replay := [];
  Editor_state.pending_edit_real := 0;
  Sidebar_state.st_ref := snap.sidebar;
  Cards_state.st_ref := snap.cards;
  Cards_state.Due_count.st := snap.due;
  Settings_state.st := snap.settings;
  Dialogs_state.st := snap.dialogs;
  Quick_add_state.st := snap.quick_add;
  Plugin_host.Dirty.st := snap.dirty;
  Cmdk_state.latest_vs := snap.cmdk_vs;
  Cmdk_state.latest_t := snap.cmdk_t;
  Cmdk_state.latest_st := snap.cmdk_st;
  Cmdk_state.services_ref := snap.cmdk_svs;
  P.active := snap.popups;
  Views_popup.stack_cells := snap.views_stack;
  Properties_state.view_overlays_state := snap.overlays;
  Editor_commands.active := snap.editor_cmds;
  Editor_commands.popup_vs := snap.editor_popup_vs

let test_preview_lifetime st ~finish =
  let previews ancestors =
    let element classes =
      let el = Stub_dom.make_element "span" in
      let set : string -> string -> unit = Stub_dom.get_field el "setAttribute" in
      set "class" classes;
      el in
    let link = element "preview-ref-link page-ref" in
    ignore (List.fold_left (fun child classes ->
      let parent = element classes in
      Stub_dom.append_child parent child;
      parent) link ancestors);
    Option.is_some (Popups_view.preview_link (Ui_dom_web.el_of link)) in
  check "References in text properties allow hover previews"
    (previews ["property-value-title"; "property-block-container"; "property-value-container"]);
  check "A property chip keeps its own hover behavior"
    (not (previews ["property-value-title"; "property-value-container"]));
  check "Table references still allow hover previews" (previews ["ls-table-cell"]);
  let previous_worker = !Runtime.worker in
  let child = "00000000-0000-0000-0000-000000000321" in
  let rejected = ref false and reads = ref 0 in
  let targets = ref [] in
  Runtime.worker := Some { (Option.get previous_worker) with Worker_client.invoke_fn =
    (fun name args ->
      incr reads;
      (match name, args with
       | "thread-api/get-page-route-info", [_; target] -> targets := target :: !targets
       | _ -> ());
      Js.Promise.resolve
        (if !rejected then W.Tagged ("error", W.String "preview fixture failure")
         else match name with
         | "thread-api/get-page-route-info" ->
             W.Map [W.kw "block/title", W.String "Preview heading"]
         | "thread-api/get-page-blocks-tree" ->
             W.Array [W.Map [W.kw "block/uuid", W.Uuid child;
                            W.kw "block/title", W.String "Preview content"]]
         | "thread-api/get-render-snapshots" ->
             W.Map [W.kw "slots", W.Map
               [W.Array [W.kw "resource"; Views_wire.key_ref_counts [child]],
                W.Map [W.kw "value", W.Map [W.Uuid child, W.Int 2]]]]
         | _ -> W.Nil)) };
  let trigger ?uuid name =
    let wrap = Stub_dom.make_element "span" and link = Stub_dom.make_element "a" in
    let set : string -> string -> unit = Stub_dom.get_field link "setAttribute" in
    set "data-ref" name;
    Option.iter (set "data-uuid") uuid;
    Stub_dom.append_child wrap link;
    Ui_dom_web.el_of wrap in
  let open_preview ?uuid name =
    Popups_view.close_pv st;
    let handle = trigger ?uuid name in
    Popups_view.pv_open st handle;
    for _ = 1 to 2048 do
      ignore (Ui_dom_web.el_of (Stub_dom.make_element "span"))
    done;
    check "A live preview handle still refers to its original node after many lookups"
      (handle.contains handle) in
  let rec run = function
    | [] ->
        Popups_view.close_pv st;
        let before = !reads in
        Popups_view.pv_open st (Ui_dom_web.el_of (Stub_dom.make_element "span"));
        check "An empty reference trigger does not fetch preview data" (!reads = before);
        targets := [];
        open_preview ~uuid:child "lowercased block title";
        after 40 (fun () ->
          check "Resolved block hover fetches by entity identity rather than its lowercased display title"
            (List.mem (W.Uuid child) !targets
             && not (List.mem (W.String "lowercased block title") !targets));
        rejected := true;
        open_preview "rejected preview";
        after 40 (fun () ->
          check "A failed reference preview does not leave stale content" ((P.get st).P.pv = None);
          Popups_view.close_pv st;
          Runtime.worker := previous_worker;
          finish ()))
    | name :: rest ->
        open_preview name;
        after 40 (fun () ->
          check "Reference previews survive host element-token churn while loading"
            (match (P.get st).P.pv with
             | Some preview ->
                 preview.P.pv_content.P.pc_title = "Preview heading"
                 && List.map (fun block -> block.Model.block_title)
                      preview.P.pv_content.P.pc_blocks = ["Preview content"]
                 && preview.P.pv_content.P.pc_ref_counts = Some [child,2]
             | None -> false);
          run rest)
  in
  let link = trigger "Cancelled preview" in
  let measured = ref false in
  let rect () =
    measured := true;
    Popups_view.close_pv st;
    (120., 240., 80., 20.)
  in
  Popups_view.pv_open st {link with rect};
  after 40 (fun () ->
    check "A measurement completed after pointer exit cannot reopen the preview"
      (!measured && (P.get st).P.pv = None);
    let rect () =
      P.open_cm_link st ~scope:"main" ~ax:120. ~atop:240. ~abot:260.
        ~block_id:child ~target:"Preview page";
      (120., 240., 80., 20.) in
    Popups_view.pv_open st {link with rect};
    after 40 (fun () ->
      check "Opening a context menu during measurement prevents a late reference preview"
        ((P.get st).P.cm <> None && (P.get st).P.pv = None);
      P.close_cm st;
      run ["Preview page"; "00000000-0000-0000-0000-000000000123"]))

let run ~finish =
  ignore (Fake_worker.install worker_handler);
  let snap = snapshot () in
  let s, st = mount_app () in
  let prev_reader = !Runtime.read_model
  and prev_page = !Runtime.current_page
  and prev_send = !Runtime.app_send
  and prev_flush = !Runtime.app_flush
  and prev_schedule = !Runtime.schedule_flush in
  Runtime.app_send :=
    (fun a ->
      let changed = Lui_app.send s.S.app a in
      ignore (Lui_app.flush s.S.app);
      changed);
  Runtime.app_flush :=
    (fun () ->
      ignore (Lui_app.flush s.S.app);
      Editor_actions.focus_pending ());
  Runtime.schedule_flush := (fun cb -> cb ());
  (* A. autocomplete popups *)
  let previous_sink = !Editor_sink.current in
  let measured = ref None and requested_offset = ref None in
  Editor_sink.register { previous_sink with caret_geometry = (fun _ offset ->
    requested_offset := Some offset;
    !measured) };
  let mounted () =
    find_where s (fun n -> M.string_prop n "accessibility-identifier" = Some "ui__ac") <> [] in
  List.iter (fun (trigger, query) ->
    let prefix = "note " in
    stage_main_session [ block "b1" prefix ];
    set_editing ~caret:(String.length prefix) "b1" prefix;
    measured := None;
    String.iter (fun c -> type_char "b1" (String.make 1 c)) trigger;
    S.flush s;
    check (trigger ^ " waits for its anchor before mounting")
      (P.ac_open () && not (mounted ()));
    type_char "b1" query;
    measured := Some (100., 96., 26.);
    P.position_ac st (Option.get (ac_of st));
    S.flush s;
    check (trigger ^ " anchors at the trigger end after delayed layout")
      (mounted () && !requested_offset = Some (String.length (prefix ^ trigger))
       && match ac_of st with
          | Some ac -> ac.anchor = Some {left = 80.; top = 120.; line_top = 96.}
          | None -> false);
    P.close_ac st;
    clear_editing ())
    ["[[", "foo"; "#", "tag"; "/", "da"];
  test_ac_slash st s;
  test_ac_slash_switch st s;
  test_ac_slash_embed st s;
  test_ac_page_ref st s;
  test_fullwidth_refs st;
  test_ac_navigate_page_ref st;
  test_ac_delete_in_page_ref st;
  test_ac_template st s;
  test_ac_tag st s;
  test_ac_parens s;
  Editor_sink.register previous_sink;
  (* C. block context menu *)
  test_cm_entries st;
  test_cm_dismissal st;
  test_cm_activation st;
  test_cm_scope st;
  test_cm_submenu st;
  test_cm_submenu_target ();
  test_cm_keynav st s;
  (* B. editor keys *)
  test_add_comment_blank_ctrl_space_scalar_tag ();
  test_editor_shift_enter ();
  test_editor_format_wraps ();
  test_editor_cocoa_key_guards ();
  test_editor_word_nav ();
  test_editor_link ();
  test_follow_link_sidebar ();
  test_add_comment_ctrl_space ();
  test_comments_area ();
  test_go_back_fwd_brackets ();
  test_modified_escape_preserves_selection ();
  test_select_theme_color ();
  test_toggle_contents_and_clear ();
  test_editor_ac_tab st s;
  test_editor_quick_add_clipboard_override ();
  test_editor_unbound_enter ();
  test_code_editor_enter ();
  test_outline_serialization_text ();
  test_editor_paste_link ();
  test_editor_paste_newline_normalization ();
  test_editor_paste_source_block ();
  test_editor_paste_url_over_visual_selection ();
  test_selected_clipboard_target ();
  test_editor_ctrl_np ();
  test_editor_enter_split ();
  (* D. page menu *)
  test_page_menu ();
  (* E. settings *)
  test_settings_tabs ();
  (* F. properties *)
  test_property_blank_submit ();
  test_property_commits ();
  (* G. sidebar *)
  test_sidebar_nav ();
  test_empty_journal_footer_paste ();
  after 30 (fun () ->
      test_ac_template_display_title st s ~finish:(fun () ->
      test_editor_tab ~finish:(fun () ->
      async_checks ();
      test_editor_escape ~finish:(fun () ->
      test_arrow_left_first_block ~finish:(fun () ->
      test_shift_click_from_edit ~finish:(fun () ->
      test_preview_lifetime st ~finish:(fun () ->
      (* cleanup after the deferred stage so async ops still resolve
         against the live session *)
      Runtime.read_model := prev_reader;
      Runtime.current_page := prev_page;
      Runtime.app_send := prev_send;
      Runtime.app_flush := prev_flush;
      Runtime.schedule_flush := prev_schedule;
      clear_editing ();
      P.close_ac st;
      P.close_cm st;
      ignore (Lui_app.dispose s.S.app);
      restore snap;
      finish ())))))))
