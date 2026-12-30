(* Autocomplete popups + block context menu state — mirrors
   src/main/frontend/components/editor.cljs (auto-complete) and
   src/main/frontend/components/content.cljs (custom context menu).

   Documented cross-area hooks dispatched on document:
   - "ls:editor-insert"  CustomEvent {text, from, to, back}
     replace buffer range [from,to) (the typed trigger text) with text;
     `back` pulls the caret back (cljs backward-pos).
   - "ls:editor-command" CustomEvent {command, block, from?, to?}
     editor-owned side effect (heading/status/priority/color/…) consumed
     by editor/editor_commands.ml. `from`/`to` is the slash-command range
     the consumer clears before running the command.
   The editor area wires the listeners; see e2e-contract.md. *)

open Promise_ext
module S = String
module U = I18n

type ac_kind =
    Slash | Page_ref | Tag_search
  | Template_search | Embed_ref | Emoji_search
type tag_choice =
  { label : string
  ; title : string
  ; alias : string option
  ; class_id : int
  ; show_chip : bool
  ; flashcard_class : bool
  ; icon : string option
  }

type item_action =
  | Journal of string
  | Emit of string * int (* ls:editor-insert {text, back} *)
  | Insert_emoji of string
  | Switch of ac_kind (* reopen as another autocomplete *)
  | Editor_cmd of string (* ls:editor-command {command, block, from, to} *)
  | Embed_target of int (* selected entity id *)
  | Tag_apply of tag_choice (* canonical title and class id *)
  | Tag_create of string (* "New tag" row — always creates a class *)
  | Template_apply of string (* template block uuid — apply-template op *)
  | Run_query of bool (* cljs editor/run-query-command; arg = advanced? *)
  | Plugin_slash of string * string (* plugin pid + trigger tag *)
  | Portable_command of Plugin_protocol.command_handle
  | Configured of Wire.t
  | Noop (* "No matched commands" row — applies to nothing *)

(* cljs commands-map item doc: title attr text, label echo, formatted
   desc, or the vector help tooltip (Query) *)
type ac_desc =
  | Desc_none
  | Desc_key of string
  | Desc_self
  | Desc_fmt of string
  | Desc_custom of string
  | Desc_help

type ac_item =
  { ai_key : string
  ; ai_label : string
  ; ai_english : string
  ; ai_icon : string option (* tabler/tabler-ext icon name *)

  ; ai_group : string option
  ; ai_info : string option
  ; ai_title : string option (* cljs item-render div[title] *)
  ; ai_help : bool (* cljs item-render div.has-help > small help icon *)
  ; ai_node : bool (* cljs node-render shape (page/tag/block search) *)
  ; ai_node_icon : (Node_icon.t * bool) option
  (* resolved icon for the h-5 slot; bool = wrap in .icon-cp-container *)
  ; ai_title_icon : string option
  (* entity icon → gap-1 wrap around the title (block-title-with-icon) *)
  ; ai_breadcrumb : string option (* mb-1 breadcrumb row; Some "" = empty *)
  ; ai_idx : int
  ; ai_hdr : string option (* group-name banner, only on group starts *)
  ; ai_act : item_action
  }

(* webview plugin asset creation commands, manifest-driven — installed
   by the webview layer at startup; empty before registration completes *)
let webview_asset_creators_hook :
    (unit -> (string * string * string * string option) list) ref =
  ref (fun () -> [])

let mk_item ~key ~label ?english ?icon ?group ?info ?(desc = Desc_none)
    ?(node = false) ?node_icon ?node_entity ?title_icon ?breadcrumb act =
  let node_icon = Option.bind node_icon (fun (name, wrapped) ->
    let fallback = Node_icon.tabler name in
    let resolved = match node_entity with
      | Some entity -> Node_icon.of_entity ~fallback:(Some fallback) entity
      | None -> Some fallback in
    Option.map (fun value -> value, wrapped) resolved) in
  let title, help =
    match desc with
    | Desc_none -> (None, false)
    | Desc_key k -> (Some (U.t k), false)
    | Desc_self -> (Some label, false)
    | Desc_fmt k -> (Some (U.tf k [ label ]), false)
    | Desc_custom t -> (Some t, false)
    | Desc_help -> (None, true)
  in
  { ai_key = key; ai_label = label; ai_icon = icon; ai_group = group
  ; ai_english = Option.value english ~default:label
  ; ai_info = info; ai_title = title; ai_help = help
  ; ai_node = node; ai_node_icon = node_icon
  ; ai_title_icon = title_icon; ai_breadcrumb = breadcrumb
  ; ai_idx = -1
  ; ai_hdr = None; ai_act = act }

let empty_key = "__ac_empty__"
let empty_item = mk_item ~key:empty_key ~label:"" Noop

type ac =
  { kind : ac_kind
  ; anchor : Editor_sink.popup_anchor option
  ; flip : (float * float) option
    (* Some (top, avail-h) once the popup measured too tall for the
       space below the caret — base-ui avoidCollisions flips it above *)
  ; flipx : float option
    (* Some left' when the popup measured wider than the space to the
       right of the caret — base-ui flips align start->end, so the
       right edge lands at the caret; x keeps the caret anchor *)
  ; query : string
  ; tpos : int (* query-trigger offset (the "/" "[[" "#" start) *)
  ; tlen : int
  ; items : ac_item list
  (* While searching, render the last complete rows and their highlights
     together. Only the live query's items may be committed. *)
  ; previous_results : (string * ac_item list) option
  ; chosen : int
  ; auuid : string (* editing uuid the popup was opened on — a remount
     swaps editing_uuid before the position check can run *)
  ; editor : Editor_state.editing option
  ; title_editor : Edit_view.standalone_editor option
  ; replaced_source : string option
  }

let displayed_results ac =
  match ac.previous_results with
  | Some results -> results
  | None -> ac.query, ac.items

let draft_editing () = Option.fold ~none:false ~some:Editor_state.is_draft (Editor_state.editing ())
let draft_ac_kind = function Page_ref -> true | _ -> false
let title_editing uuid = Option.is_some (Edit_view.standalone_for_block uuid)

let ac_current ac =
  match ac.title_editor with
  | Some owner -> Option.exists ((==) owner) (Edit_view.standalone_for_block ac.auuid)
  | None ->
      let live = Editor_state.editing () in
      Editor_state.replay_current ac.editor live
      && match ac.editor, live with
         | Some before, Some after -> before.epoch == after.epoch
             && before.uuid = after.uuid && before.scope = after.scope
         | _ -> true

let ac_has_editor ac =
  ac.auuid = "" ||
  if Option.is_some ac.title_editor then ac_current ac
  else Editor_state.editing_uuid () = Some ac.auuid

let edit_model uuid =
  match Edit_view.standalone_for_block uuid with
  | Some editor -> Some (editor.read_model ())
  | None -> Editor_actions.edit_model uuid

let update_model uuid apply =
  match Edit_view.standalone_for_block uuid with
  | Some editor -> editor.update_model apply
  | None -> Editor_actions.update_model uuid apply

let ac_height_limit kind ~flipped available =
  let inset, cap =
    match kind, flipped with
    | Slash, true -> 60., 460.
    | Tag_search, _ -> 20., 288.
    | _ -> 20., 480.
  in
  Float.max 0. (Float.min (available -. inset) cap)
;;

type cm_picker = Picker_emoji | Picker_icon

type cm_item =
  (* label, optional (binding, display caps) shortcut, command id —
     mirrors ui/dropdown-shortcut output; the id is what
     ls:editor-command carries *)
  | Ci_item of string * (string * string list) option * string
  | Ci_sub of string * cm_sub
  | Ci_sep
  | Ci_colors
  | Ci_headings

and cm_sub =
  (* Sub_menu renders a dropdown-menu-sub-content of items; Sub_picker
     opens the icon/emoji picker anchored to the trigger *)
  | Sub_menu of cm_item list
  | Sub_picker of cm_picker

type cm_highlight = Main_item of int | Sub_item of int

type cm =
  { epoch : int
  ; cx : float
    (* anchor element center-x — cljs popup-show! re-anchors
       pointer-opened dropdowns to the event target's rect and centers
       the content on it *)
  ; cy : float (* preferred menu edge: anchor bottom, or anchor top when flipped *)
  ; atop : float (* anchor element top — bounds the flipped menu's
                    available height *)
  ; abot : float (* anchor element bottom — bounds the menu below *)
  ; flip : bool (* menu opens above the anchor *)
  ; block_id : string (* owner block/page entity of the menu target *)
  ; occurrence_id : string option
  ; occurrence_type : string option
    (* portable macro occurrence containing the invocation point, when the
       right-click landed inside one — block_id alone cannot distinguish
       multiple renderer macros in that same block *)
  ; scope : string
  ; multi : bool
  ; entries : cm_item list
  ; sub_open : int (* index into entries, -1 = none *)
  ; sub_xy : float * float
  ; sub_focus_first : bool
  ; highlighted : cm_highlight option
  ; tag : (string * int * bool) option
    (* Some (uuid, db/id, private?) => block-tag chip menu, not the
       block context menu *)
  ; ref_target : (string * string) option
    (* Some (uuid, title) => property-reference menu, matching the
       property value context menu in cljs *)
  ; link_target : string option
    (* Some ref => page/block link menu; the ref keeps its destination
       exactly as the rendered anchor resolved it *)
  ; math_tex : string option
  }

type preview_content =
  { pc_title : string
  ; pc_page : Model.page option
  ; pc_root_uuid : string option
  ; pc_blocks : Model.block list
  ; pc_ref_counts : (string * int) list option
  }

type pv =
  { pv_rect : float * float * float * float
  ; pv_content : preview_content
  }

type view =
  { ac : ac option
  ; cm : cm option
  ; pv : pv option
  }

type t =
  { vs : view Signal.state
  ; gen : int ref (* stale-response guard *)
  ; pending_embed : (ac -> unit) option ref
  ; session : int ref
  ; cm_epoch : int ref
  ; cm_space_epoch : int option ref
  ; cache_repo : string option ref
  ; page_exact_titles : string list ref (* parentless internal pages/journals *)
  ; tag_titles : tag_choice list ref
  ; tag_page_class : tag_choice list ref
    (* cljs get-matched-classes: Page is only a # candidate while a
       non-page block is being edited AND the query is non-empty. Empty
       `#` uses get-all-classes with private tags excluded (no Page). *)
  ; tag_exact_titles : string list ref
    (* every class + alias title — feeds only the exact-match check that
       suppresses the "New tag" row (cljs page-exists?/class-alias?); the
       candidate list stays private-tag-filtered *)
  ; templates : (string * string) list ref (* (uuid, title) *)  }

(* the live popups layer — exactly one exists per app; lets editor key
   handling yield to an open autocomplete (cljs: the commands popup consumes
   arrows/enter/tab/escape before the editor sees them) *)
let active : t option ref = ref None

let make scheduler : t =
  let t =
    { vs = Signal.state scheduler { ac = None; cm = None; pv = None }
  ; gen = ref 0
  ; pending_embed = ref None
  ; session = ref 0
  ; cm_epoch = ref 0
  ; cm_space_epoch = ref None
  ; cache_repo = ref None
  ; page_exact_titles = ref []
    ; tag_titles = ref []
    ; tag_page_class = ref []
    ; tag_exact_titles = ref []
    ; templates = ref []  }
  in
  active := Some t;
  t

let get t = Runtime.signal_get t.vs

let () =
  Outliner_ops.set_autocomplete_save_block_owner (fun uuid ->
      match !active with
      | Some t -> (
          match (get t).ac with
          (* Emoji queries are literal text until a suggestion is chosen. *)
          | Some ac -> ac.kind <> Emoji_search && ac.auuid = uuid && ac_current ac
          | None -> false)
      | None -> false)

(* Keep an unmatched shortcode attached to its edit so Backspace can
   restore suggestions without reopening a dismissed popup. *)
let ac_visible = function
  | Some ({ kind = Emoji_search; _ } as ac) -> snd (displayed_results ac) <> []
  | Some _ -> true
  | None -> false

(* signal of whether any popover layer (autocomplete / context menu /
   picker popup) is open — drives chrome that must hide while one is up *)
let popup_signal () =
  match !active with
  | Some t ->
      Some
        (Signal.map
           (fun v -> ac_visible v.ac || v.cm <> None || v.pv <> None)
           (Signal.value (t.vs)))
  | None -> None

(* signal of whether a popover layer other than the context menu is open.
   The dots menu path hides the action bar via open_cm (matching cljs
   shui/popup-hide! before the dropdown); other layers still drive the
   bar's reactive hide through this signal. *)
let non_cm_popup_signal () =
  match !active with
  | Some t ->
      Some
        (Signal.map
           (fun v -> ac_visible v.ac || v.pv <> None)
           (Signal.value (t.vs)))
  | None -> None

let ac_open () =
  match !active with
  | Some t -> ac_visible (get t).ac
  | None -> false

let accepts_fullwidth_ref () =
  match Option.bind !active (fun t -> (get t).ac) with
  | None | Some { kind = Tag_search; title_editor = None; _ } -> true
  | Some _ -> false

(* Resolve popup ownership from the event target's ancestors. Web
   popovers use a portal; native editor popovers retain their own roots
   without a DOM portal or coordinate hit-test. *)
let inside (el : Ui_services.el) =
  el.Ui_services.closest ".cp__overlays" <> None
  || el.Ui_services.closest ".lui-popup-portal" <> None
  || el.Ui_services.closest
       "[data-popup-owner=\"block-context-menu\"]" <> None
  || el.Ui_services.closest "#date-time-picker, .ls-editor-link-form" <> None
  || Properties_state.overlay_contains el

(* whether any popup layer is up, for code paths that only need the
   boolean (the per-layer popup_signal above drives reactive chrome) *)
let any_open () =
  (match popup_signal () with
   | Some s -> Signal.get s
   | None -> false)
  || Cmdk_state.is_open ()
  || Properties_state.overlay_open ()
  || !Runtime.editor_popup_open

(* While the picker loads, the previous rows are visible but cannot be
   selected. Let the editor handle navigation and block splits. *)
let emoji_without_choices ac = ac.kind = Emoji_search && ac.items = []

(* popup bound to the block currently being edited (unanchored popups
   like cmdk-spawned search count as attached too) *)
let ac_attached () =
  match !active with
  | Some t -> (
      match (get t).ac with
      | Some ac -> ac_has_editor ac && not (emoji_without_choices ac)
      | None -> false)
  | None -> false

let set t v = Runtime.signal_set t.vs v

(* field writes must compose onto the staged value: Signal.set stages a
   whole-record pending value, so a setter built from `get` (the last
   published view) would clobber another field's pending write queued in
   the same flush — e.g. close_ac/close_cm/close_pv in the outside-click
   handler would leave the menu open forever *)
let update t f =
  Signal.update t.vs f;
  Runtime.flush ()

let set_ac t ac =
  update t (fun v -> { v with ac });
  if Option.is_none ac then Outliner_ops.resume_pending_save ()
let set_cm t cm = update t (fun v -> { v with cm })
let set_pv t pv = update t (fun v -> { v with pv })

let cm_focus_return = ref None
let cm_editing_return = ref None

let prepare_context_menu () =
  Properties_state.close_transient_view_overlays ();
  cm_editing_return := Editor_state.editing ();
  cm_focus_return :=
    (if Ui_services.env_native_block_controls ()
     then Ui_services.dom_active_element ()
     else None)

let restore_cm_focus () =
  let target = !cm_focus_return in
  let editing = !cm_editing_return in
  let selection =
    match !active with
    | Some t -> (
        match (get t).cm with
        | Some cm when not cm.multi && cm.block_id <> "" && cm.tag = None ->
            Some (cm.scope, cm.block_id)
        | _ -> None)
    | None -> None
  in
  cm_focus_return := None;
  cm_editing_return := None;
  (* The caller restores before removing the menu. Wait for that removal so
     a recreated editor is not immediately dismissed as an outside press. *)
  Ui_services.timers_later ~ms:0 (fun () ->
      let superseded =
        match editing, Editor_state.editing () with
        | Some snapshot, Some current ->
            current.Editor_state.uuid <> snapshot.Editor_state.uuid
            || current.Editor_state.scope <> snapshot.Editor_state.scope
        | _ -> false
      in
      match editing with
      | Some _ when superseded -> ()
      | Some editing ->
          Editor_actions.restore_editing_session editing
      | None -> (
          match target with
          | Some el when el.Ui_services.connected () -> el.Ui_services.focus ()
          | _ ->
              Option.iter
                (fun (scope, uuid) -> Editor_actions.select_single_in ~scope uuid)
                selection))

let invalidate_query t =
  t.pending_embed := None;
  incr t.gen

let invalidate_ac t =
  invalidate_query t;
  incr t.session

let ac_keys = Keymap_data.chord ()

let close_ac t =
  Keymap_data.reset_chord ac_keys;
  invalidate_ac t;
  set_ac t None

let close_ac_attached uuid =
  match !active with
  | Some t ->
      (match (get t).ac with
       | Some ac when ac.auuid = uuid -> close_ac t
       | _ -> ())
  | None -> ()

let close_cm t =
  cm_focus_return := None;
  cm_editing_return := None;
  t.cm_space_epoch := None;
  set_cm t None
let next_cm_epoch t =
  incr t.cm_epoch;
  !(t.cm_epoch)

let highlight_cm t highlighted =
  match (get t).cm with
  | Some cm when cm.highlighted <> highlighted ->
      update t (fun v ->
        match v.cm with
        | Some cm -> { v with cm = Some { cm with highlighted } }
        | None -> v)
  | _ -> ()

let close_pv t = set_pv t None

(* The same Escape that leaves a preview block editor must not also
   dismiss the hover card. A cancellation that finishes during that key's
   dispatch needs this marker when popup handling follows the editor. When
   popup handling runs first, the still-active editor consumes that key and
   explicitly suppresses the marker for the exit it is about to start. *)
let preview_edit_exited = ref false
let preview_edit_exit_suppressed = ref None

let suppress_preview_edit_exit uuid =
  preview_edit_exit_suppressed := Some uuid

let consume_preview_edit_exit () =
  let pending = !preview_edit_exited in
  preview_edit_exited := false;
  pending

let preview_editor_scope scope =
  scope = "preview"
  || Option.exists (fun (owner : Property_navigation.owner) -> owner.scope = "preview")
       (Property_navigation.field_owner scope)

let () = Editor_state.on_edit_exit (fun ~scope uuid ->
    let suppressed =
      match !preview_edit_exit_suppressed with
      | Some suppressed_uuid when suppressed_uuid = uuid ->
          preview_edit_exit_suppressed := None;
          true
      | _ -> false
    in
    match !active with
    | Some t ->
        let keep_preview = preview_editor_scope scope in
        if keep_preview && not suppressed
           && Editor_actions.escape_edit_exit_in_progress () then
          preview_edit_exited := true;
        update t (fun v ->
          { v with ac = None; pv = if keep_preview then v.pv else None });
        Outliner_ops.resume_pending_save ()
    | None -> ())

(* title + blocks of the page a .preview-ref-link points at — same bare
   uuid/name ref as sidebar_state.fetch_blocks *)

let preview_ref_counts repo blocks =
  (let* counts = Outliner_ops.tree_ref_counts repo blocks in
   let positive = Hashtbl.fold (fun uuid n acc ->
     if n > 0 then (uuid, n) :: acc else acc) counts [] in
   Js.Promise.resolve (Some positive))
    |> Js.Promise.catch (fun error ->
      Ui_services.log_error ("preview reference counts failed",error);
      Js.Promise.resolve None)

let fetch_preview repo name : preview_content Js.Promise.t =
  let* info =
    Runtime.invoke2 "thread-api/get-page-route-info" (Wire.String repo)
      (Wire.page_ref name)
  in
  Outliner_ops.check_loader_result info;
  let root = Decode.page_of_summary info in
  let* w =
    Runtime.invoke3 "thread-api/get-page-blocks-tree"
      (Wire.String repo) (Wire.page_ref name) Wire.Nil
  in
  Outliner_ops.check_loader_result w;
  let blocks = Decode.blocks_of_wire w in
  let* page = match Wire.page_ref name with
    | Wire.Uuid uuid ->
        let* parent = Runtime.invoke2 "thread-api/get-block-page-info"
          (Wire.String repo) (Wire.Uuid uuid) in
        Outliner_ops.check_loader_result parent;
        (match Wire.map_get_uuid parent "block/uuid" with
         | Some parent_uuid when parent_uuid <> uuid ->
             let* parent_info = Runtime.invoke2 "thread-api/get-page-route-info"
               (Wire.String repo) (Wire.Uuid parent_uuid) in
             Outliner_ops.check_loader_result parent_info;
             Js.Promise.resolve (Decode.page_of_summary parent_info)
         | _ -> Js.Promise.resolve root)
    | _ -> Js.Promise.resolve root
  in
  let* counts = preview_ref_counts repo blocks in
  Js.Promise.resolve
    { pc_title = (match page with Some page -> page.Model.page_title | None -> name)
    ; pc_page = page
    ; pc_root_uuid = Option.bind root (fun page -> page.Model.page_uuid)
    ; pc_blocks = blocks
    ; pc_ref_counts = counts
    }

let ac_class_of_kind = function
  | Slash -> "cp__commands-slash"
  | Page_ref | Tag_search | Template_search | Embed_ref | Emoji_search
      -> "black"
;;

let trigger_len_of_kind = function
  | Slash | Tag_search | Template_search | Emoji_search -> 1
  | Page_ref -> 2
  | Embed_ref -> 0 (* only reachable via Switch — no typed trigger *)

(* cljs data-editor-popup-ref values drive popup sizing in editor.css *)
let popup_ref_of_kind = function
  | Slash -> "commands"
  | Emoji_search -> "emoji-search"
  | Page_ref | Embed_ref | Template_search -> "page-search"
  | Tag_search -> "page-search-hashtag"
;;

let trigger_text_of_kind = function
  | Page_ref -> "[["
  | Embed_ref -> ""
  | Tag_search -> "#"
  | Emoji_search -> ":"
  | Slash | Template_search -> "/"
;;

(* ---- slash command table ---- *)

let journal_offset days =
  let d = Dates.shift_day (Dates.date_now ()) days in
  Journal (Dates.journal_title_of d)
;;

let current_time () =
  let f = Dates.fields (Dates.date_now ()) in
  Printf.sprintf "%02d:%02d" f.hours f.minutes
;;

(* (i18n key, icon, desc, action) — icon names mirror commands.cljs :icon/*
   values verbatim (custom-pack names like pageRef stay camelCase); desc
   mirrors each command tuple's doc slot (title attr / help tooltip) *)
let group_items grp entries =
  let g = Some (U.t grp) in
  List.map
    (fun (key, icon, desc, act) ->
      mk_item ~key ~label:(U.t key) ~english:(U.en_text key) ~icon ?group:g ~desc act)
    entries

;;

let cmd label = Editor_cmd label

(* has_heading gates "Clear heading" (cljs filter-commands drops it when
   the edited block has no heading prop, leaving "No matched commands") *)
let configured_slash_items () =
  let optional_text = function
    | None | Some Wire.Nil -> None
    | Some (Wire.String text) | Some (Wire.Keyword text) -> Some text
    | _ -> None
  in
  match Wire.get (Runtime.model ()).Model.graph_config "commands" with
  | None | Some Wire.Nil -> []
  | Some (Wire.Array rows) ->
      List.filter_map
        (fun (index, row) ->
           match row with
           | Wire.Array (Wire.String label :: output :: rest)
             when List.length rest <= 3 ->
               let doc = optional_text (List.nth_opt rest 0) in
               let icon =
                 match List.nth_opt rest 1 with
                 | Some (Wire.Map _ as options) -> optional_text (Wire.get options "icon")
                 | icon -> optional_text icon
               in
               let group = optional_text (List.nth_opt rest 2) in
               Some
                 (mk_item ~key:("configured:" ^ string_of_int index) ~label ?icon ?group
                    ~desc:(match doc with Some text -> Desc_custom text | None -> Desc_none)
                    (Configured output))
           | _ -> None)
        (List.mapi (fun index row -> index, row) rows)
  | _ -> []

let slash_value_label translate value =
  let title = Properties_data.ref_title value in
  let prefix = "logseq.property/" in
  match Properties_data.getk (Properties_data.untag value) "db/ident" with
  | Some ident when S.starts_with ~prefix ident ->
      let name = S.sub ident (S.length prefix) (S.length ident - S.length prefix) in
      (match S.index_opt name '.' with
       | Some dot ->
           let key = "property." ^ S.sub name 0 dot ^ "/"
             ^ S.sub name (dot + 1) (S.length name - dot - 1) in
           let label = translate key in
           if label = key then title else label
       | None -> title)
  | _ -> title

let slash_items ~statuses ~priorities ~has_heading : ac_item list =
  let items = List.concat
    [ group_items "editor.slash/group-basic"
        [ "editor.slash/node-reference", "pageRef"
          , Desc_key "editor.slash/node-reference-desc", Switch Page_ref
        ; "editor.slash/node-embed", "blockEmbed"
          , Desc_key "editor.slash/node-embed-desc", Switch Embed_ref ]
    ; group_items "editor.slash/group-format"
        [ "ui/link", "link", Desc_key "editor.slash/link-desc", cmd "link"
        ; "editor.slash/image-link", "photoLink"
          , Desc_key "editor.slash/image-link-desc", cmd "image-link"
        ; "editor.slash/underline", "underline"
          , Desc_key "editor.slash/underline-desc", Emit ("<ins></ins>", 6)
        ; "editor.slash/code-block", "code"
          , Desc_key "editor.slash/code-block-desc", cmd "code-block"
        ; "class.built-in/quote-block", "quote"
          , Desc_key "editor.slash/quote-desc", cmd "quote"
        ; "editor.slash/math-block", "math"
          , Desc_key "editor.slash/math-block-desc", cmd "math-block" ]
    ; (let g = Some (U.t "editor.slash/group-heading") in
       List.init 6 (fun i ->
           let l = string_of_int (i + 1) in
           mk_item ~key:("heading-" ^ l)
             ~label:(U.tf "editor.slash/heading-label" [ l ])
             ~english:(U.sub (U.en_text "editor.slash/heading-label") [ l ])
             ~icon:("h-" ^ l) ?group:g ~desc:Desc_self
             (cmd ("heading:" ^ l)))
       @ (if has_heading then
            [ mk_item ~key:"editor.slash/clear-heading"
                ~label:(U.t "editor.slash/clear-heading") ~icon:"heading-off"
                ~english:(U.en_text "editor.slash/clear-heading")
                ?group:g ~desc:(Desc_key "editor.slash/normal-text-desc")
                (cmd "clear-heading") ]
          else []))
    ; List.filter_map (fun value ->
        Option.map (fun title ->
          let label = slash_value_label U.t value in
          let icon = match title with
            | "Canceled" -> "Cancelled" | "Doing" -> "InProgress50" | _ -> title
          in
          mk_item ~key:("status:" ^ title) ~label
            ~english:(slash_value_label U.en_text value) ~icon
            ~group:(U.t "editor.slash/group-task-status")
            ~desc:(Desc_custom (U.tf "editor.slash/status-desc" [label]))
            (cmd ("status:" ^ title))) (Properties_data.entity_title_of value)) statuses
    ; group_items "editor.slash/group-task-date"
        [ "property.built-in/deadline", "calendar-stats"
          , Desc_none, cmd "deadline"
        ; "property.built-in/scheduled", "calendar-month"
          , Desc_none, cmd "scheduled" ]
    ; (let g = Some (U.t "editor.slash/group-priority") in
       List.filter_map (fun value ->
            Option.map (fun title ->
              let label = slash_value_label U.t value in
              mk_item ~key:("priority:" ^ title)
                ~label:(U.tf "editor.slash/priority-label" [label])
                ~english:(U.sub (U.en_text "editor.slash/priority-label")
                  [slash_value_label U.en_text value])
                ~icon:("priorityLvl" ^ title)
                ~desc:(Desc_custom (U.tf "editor.slash/priority-desc" [label]))
                ?group:g (cmd ("priority:" ^ title)))
              (Properties_data.entity_title_of value)) priorities
       @ [mk_item ~key:"editor.slash/no-priority"
           ~label:(U.t "editor.slash/no-priority")
           ~english:(U.en_text "editor.slash/no-priority")
           ~icon:"priorityLvlNone" ?group:g (cmd "priority:")])

    ; group_items "editor.slash/group-time-and-date"
        [ "date.nlp/tomorrow", "tomorrow"
          , Desc_key "editor.slash/tomorrow-desc", journal_offset 1
        ; "date.nlp/yesterday", "yesterday"
          , Desc_key "editor.slash/yesterday-desc"
          , journal_offset (-1)
        ; "date.nlp/today", "calendar", Desc_key "editor.slash/today-desc"
          , journal_offset 0
        ; "editor.slash/current-time", "clock"
          , Desc_key "editor.slash/current-time-desc"
          , Emit (current_time (), 0)
        ; "editor.slash/date-picker", "calendar-dots"
          , Desc_key "editor.slash/date-picker-desc", cmd "date-picker" ]    ; group_items "editor.slash/group-list-type"
        [ "editor.slash/number-list", "numberedParents"
          , Desc_self, cmd "number-list"
        ; "editor.slash/number-children", "numberedChildren"
          , Desc_self, cmd "number-children" ]    ; group_items "editor.slash/group-advanced"
        [ "block.comments/add-comment", "messageCircle"
          , Desc_key "block.comments/add-comment-command-desc"
          , cmd "add-comment"
        ; "property.built-in/query", "query", Desc_help, Run_query false
        ; "editor.slash/advanced-query", "query"
          , Desc_key "editor.slash/advanced-query-desc", Run_query true
        ; "editor.slash/query-function", "queryCode"
          , Desc_key "editor.slash/query-function-desc"
          , Emit ("{{function }}", 2)
        ; "editor.slash/calculator", "calculator"
          , Desc_key "editor.slash/calculator-desc", cmd "calculator"
        ; "editor.slash/upload-asset", "upload"
          , Desc_key "editor.slash/upload-asset-desc", cmd "upload"
        ; "class.built-in/template", "template"
          , Desc_key "editor.slash/template-desc", Switch Template_search
        ; "editor.slash/embed-html", "htmlEmbed", Desc_none
          , Emit ("@@html: @@", 2)
        ; "editor.slash/embed-video-url", "videoEmbed", Desc_none
          , Emit ("{{video }}", 2)
        ; "editor.slash/embed-youtube-timestamp", "videoEmbed", Desc_none
          , cmd "youtube-timestamp"
        ; "editor.slash/embed-twitter-tweet", "xEmbed", Desc_none
          , Emit ("{{tweet }}", 2)
        ; "command.editor/add-property", "cube-plus", Desc_none
          , cmd "add-property" ]
    ; configured_slash_items ()
    ; (match !webview_asset_creators_hook () with
       | [] -> []
       | xs ->
           let g = Some (U.t "editor.slash/group-plugins") in
           List.filter_map
             (fun (pid, ext, slash, desc) ->
               if ext = "excalidraw" || ext = "tldr" then None
               else Some (
                 mk_item ~key:("webview-asset." ^ pid ^ "/" ^ ext) ~label:slash
                 ~english:slash ~icon:"whiteboard" ?group:g
                 ~desc:(match desc with Some d -> Desc_custom d | None -> Desc_none)
                 (Editor_cmd ("wbcreate/" ^ ext))))
             xs)
    ; List.map (fun handle ->
        let descriptor = Plugin_protocol.command_metadata handle in
        let id = Plugin_protocol.plugin_id_value (Plugin_protocol.command_plugin handle) in
        mk_item ~key:("quickjs." ^ id ^ "/" ^
            string_of_int (Plugin_protocol.command_generation handle) ^ "/" ^
            Plugin_protocol.command_key descriptor)
          ~label:(Plugin_protocol.command_label descriptor) ~icon:"puzzle"
          ~group:(U.t "editor.slash/group-plugins")
          (Portable_command handle)) (Plugin_host.portable_commands ())
    ; (match Plugin_host.slash_cmd_tags () with
       | [] -> []
       | xs ->
           (* cljs get-plugins-slash-commands — one "PLUGINS" group,
              puzzle icon *)
           let g = Some (U.t "editor.slash/group-plugins") in
           List.map
             (fun (pid, tag) ->
               mk_item ~key:("plugin." ^ pid ^ "/" ^ tag) ~label:tag
                 ~icon:"puzzle" ?group:g ~desc:Desc_none
                 (Plugin_slash (pid, tag)))
             xs)
    ; [mk_item ~key:"editor.slash/cloze" ~label:(U.t "editor.slash/cloze")
         ~english:(U.en_text "editor.slash/cloze") ~icon:"brackets-contain"
         (Emit ("{{cloze }}", 2))]
    ] in
  let items =
    if Settings_state.config_bool "ui/show-command-doc?" ~default:true then items
    else List.map (fun item -> {item with ai_title = None; ai_help = false}) items in
  let labels = Hashtbl.create (List.length items) in
  let items = List.fold_right (fun item result ->
      if (match item.ai_act with Portable_command _ -> true | _ -> false) then item :: result
      else if Hashtbl.mem labels item.ai_label then result
      else begin Hashtbl.add labels item.ai_label (); item :: result end) items [] in
  let page =
    match Runtime.route () with
    | Model.Block_zoom _ -> false
    | _ ->
        Option.fold ~none:false ~some:Editor_actions.anchor_is_page_title
          (Editor_state.editing_uuid ())
  in
  if not page then items else
    let groups = List.map U.t ["editor.slash/group-task-status";
      "editor.slash/group-task-date"; "editor.slash/group-priority"] in
    List.filter (fun item -> item.ai_label = U.t "command.editor/add-property"
      || Option.fold ~none:false ~some:(fun group -> List.mem group groups) item.ai_group) items
;;

(* cljs hardcodes English; LUI uses the shared dict key so locales localize. *)
let slash_fallback () =
  mk_item ~key:"editor.slash/no-matched-commands"
    ~label:(U.t "editor.slash/no-matched-commands")
    ~english:(U.en_text "editor.slash/no-matched-commands") Noop
;;

(* ---- filtering ---- *)

(* cljs *latest-matched-command — close when typed >2 chars past last hit *)
let latest_matched_slash_q = ref ""

let rec take n xs =
  if n <= 0 then [] else match xs with [] -> [] | x :: tl -> x :: take (n - 1) tl
;;

(* index + .ui__ac-group-name banners — cljs auto-complete keeps group
   headers for filtered slash results via get-group-name *)
let with_headers show items =
  let rec go last idx = function
    | [] -> []
    | it :: tl ->
        let hdr =
          if show then
            match it.ai_group with
            | Some g when not (last = Some g) -> Some g
            | _ -> None
          else None
        in
        { it with ai_idx = idx; ai_hdr = hdr } :: go it.ai_group (idx + 1) tl
  in
  go None 0 items
;;

let renumber items = with_headers false items

let editing_has_heading () =
  match Editor_state.editing_uuid () with
  | Some u -> (
      match Editor_state.find u with
      | Some b -> b.Model.block_heading <> None
      | None -> false)
  | None -> false
;;

(* cljs get-matched-commands extract-fns include command-group-name so
   "/head" keeps the Heading group; headers stay on filtered results *)
let filter_slash_matches q items =
  let fields =
    [ (fun it -> it.ai_label)
    ; (fun it -> it.ai_english)
    ; (fun it -> Option.value it.ai_group ~default:"") ]
  in
  let fields =
    if U.current_lang () = "zh-CN" then
      fields
      @ [ (fun it -> Fuzzy.hanzi_initials it.ai_label)
        ; (fun it ->
             match it.ai_group with
             | Some g -> Fuzzy.hanzi_initials g
             | None -> "") ]
    else fields
  in
  if q = "" then items
  else Fuzzy.fuzzy_search_multi ~extract_fns:fields ~limit:50 items q

type slash_filter =
  | Slash_items of ac_item list
  | Slash_close

let filter_slash_result q items =
  if q <> "" && String.trim q = "" then Slash_close
  else
    let fs = filter_slash_matches q items in
    match fs with
    | [] ->
        if S.length q - S.length !latest_matched_slash_q > 2 then Slash_close
        else Slash_items (with_headers true [ slash_fallback () ])
    | xs ->
        latest_matched_slash_q := q;
        Slash_items (with_headers true xs)

let filter_slash q items =
  match filter_slash_result q items with
  | Slash_close -> with_headers true [ slash_fallback () ]
  | Slash_items xs -> xs
;;

(* cljs editor.cljs page-search: an empty [[ query lists the i18n nlp
   date pages (calendar icon); choosing one emits [[<journal title>]]
   parsed from the english name *)
let nlp_weekdays =
  ["Monday",1;"Tuesday",2;"Wednesday",3;"Thursday",4;"Friday",5;"Saturday",6;"Sunday",0]

let nlp_date_of ?(now = Dates.date_now ()) (en : string) : Dates.t =
  let add n = Dates.add_days now (int_of_float n) in
  let shift_month n = Dates.shift_month now (int_of_float n) in
  let shift_year n = Dates.shift_year now (int_of_float n) in
  let f = Dates.fields now in
  let noon ?(month = f.month) day = Dates.make ~year:f.year ~month ~day ~hours:12 () in
  match en with
  | "Today" -> now
  | "Tomorrow" -> add 1.
  | "Yesterday" -> add (-1.)
  | "Next week" -> add 7.
  | "This week" -> noon (f.day - f.wday)
  | "Last week" -> add (-7.)
  | "Next month" -> shift_month 1.
  | "This month" -> noon 1
  | "Last month" -> shift_month (-1.)
  | "Next year" -> shift_year 1.
  | "This year" -> noon ~month:1 1
  | "Last year" -> shift_year (-1.)
  | _ ->
      match String.split_on_char ' ' en with
      | [prefix; weekday] ->
          (match List.assoc_opt weekday nlp_weekdays with
           | Some day ->
               let delta = match prefix with
                 | "This" -> (day - f.wday + 7) mod 7
                 | "Last" -> -1 - ((f.wday - day + 6) mod 7)
                 | "Next" -> 7 - ((f.wday + 6) mod 7) + ((day + 6) mod 7)
                 | _ -> invalid_arg "Unknown weekday reference" in
               noon (f.day + delta)
           | None -> now)
      | _ -> now

let nlp_en_names =
  [ "Today"; "Tomorrow"; "Yesterday"; "Next week"; "This week"
  ; "Last week"; "Next month"; "This month"; "Last month"; "Next year"; "This year"; "Last year" ]
  @ List.concat_map (fun prefix -> List.map (fun (day, _) -> prefix ^ " " ^ day) nlp_weekdays)
      ["Last";"This";"Next"]

let nlp_i18n_key en =
  "date.nlp/"
  ^ String.concat "-"
      (List.map String.lowercase_ascii (String.split_on_char ' ' en))

let nlp_items () =
  List.map (fun en ->
    let title = Dates.journal_title_of (nlp_date_of en) in
    mk_item ~key:("nlp:" ^ en) ~label:(U.t (nlp_i18n_key en)) ~english:en
      ~node:true ~node_icon:("calendar", false) ~icon:"calendar"
      (Journal title)) nlp_en_names

let node_search_text item =
  item.ai_label ^ " " ^
    (if Str_util.starts_with_ci item.ai_key "nlp:" then item.ai_english else "")

let page_items_for t kind q =
  let q = String.trim q in
  let act_of title =
    match kind with
    | Tag_search -> Tag_create title
    | _ -> Emit ("[[" ^ title ^ "]]", 0)
  in
  let wrap_tag choice =
    (* db-tag rows skip the h-5 icon slot; the entity icon wraps the
       title instead, and tags always have a parent → breadcrumb row *)
    mk_item ~key:("tag:" ^ string_of_int choice.class_id) ~label:choice.label ~node:true
      ?title_icon:choice.icon ~breadcrumb:"" (Tag_apply choice)
  in
  let matched =
    match kind with
    | Tag_search ->
        (* cljs search-pages blank q: all classes (private excluded, no
           Page). Non-empty q: get-matched-classes fuzzy (limit 20), and
           a non-page block edit also fuzzies the Page class. *)
        let show_flashcards = Model.flashcards_enabled (Runtime.model ()) in
        let visible choices =
          if show_flashcards then choices
          else List.filter (fun choice -> not choice.flashcard_class) choices
        in
        if q = "" then
          List.filter (fun choice -> choice.label = choice.title) (visible !(t.tag_titles))
          |> List.map wrap_tag
        else
          let choices = visible !(t.tag_titles) @ !(t.tag_page_class) in
          let seen = Hashtbl.create 20 in
          Fuzzy.fuzzy_search
            ~extract:(fun choice ->
              String.trim
                (choice.title
                 ^ (match choice.alias with
                    | Some alias -> " " ^ alias
                    | None -> "")))
            ~limit:(List.length choices) choices q
          |> List.filter (fun choice ->
                 if Hashtbl.mem seen choice.class_id then false
                 else (Hashtbl.add seen choice.class_id (); true))
          |> take 20 |> List.map wrap_tag
    | Page_ref ->
        (* cljs page-search-aux: blank [[ lists the first 10 nlp date
           pages; non-empty queries fuzzy the full nlp set (plus async
           node search). *)
        if q = "" then take 10 (nlp_items ())
        else
          Fuzzy.fuzzy_search ~extract:node_search_text ~limit:50
            (nlp_items ()) q
    | _ -> invalid_arg "Expected page or tag completion"
  in
  (* cljs <get-block by name is case-insensitive; suppress New page/tag
     when an exact parentless page/journal (or class/alias) exists. *)
  let title_eq a b =
    S.equal (S.lowercase_ascii a) (S.lowercase_ascii b)
  in
  let exact =
    match kind with
    | Tag_search ->
        (* cljs search-pages db-tag?: the "New tag" row is suppressed when
           the query exactly names an existing class (internal ones like
           Page count) or a class alias *)
        List.exists (fun ti -> title_eq ti q) !(t.tag_exact_titles)
    | _ -> List.exists (fun ti -> title_eq ti q) !(t.page_exact_titles)
  in
  (* Tag completion prefers reuse. Page completion retains its prefix rule. *)
  let with_new xs =
    if q <> "" && not exact then
      let label =
        (match kind with
         | Tag_search -> U.t "editor/new-tag"
         | _ -> U.t "editor/new-page")
        ^ " " ^ q
      in
      (* cljs node-render: new-tag/new-page rows show a bare plus icon *)
      mk_item ~key:("new:" ^ q) ~label ~node:true
        ~node_icon:("plus", false) (act_of q)
      :: xs
    else xs
  in
  let items =
    match matched with
    | _ when q = "" || exact -> matched
    | _ when kind = Tag_search -> matched @ with_new []
    | first :: rest
      when S.length first.ai_label >= S.length q
           && S.equal
                (S.lowercase_ascii
                   (S.sub first.ai_label 0 (S.length q)))
                (S.lowercase_ascii q) ->
        first :: with_new rest
    | _ -> with_new matched
  in
  renumber items
;;
let template_items_for t q =
  let q = S.trim q in
  (* cljs template-search → fuzzy-search (block/title, limit 100) *)
  renumber
    (List.map
       (fun (uuid, title) ->
         mk_item ~key:("tpl:" ^ uuid) ~label:title (Template_apply uuid))
       (Fuzzy.fuzzy_search ~extract:snd ~limit:100 !(t.templates) q))
;;

(* ---- async loads ---- *)

let repo = Runtime.repo

let page_item_of_row ?(kind = Page_ref) i w =
  let title =
    match
      [ Cmdk_state.str_field w "block/title"
      ; Cmdk_state.str_field w "block.temp/original-title" ]
      |> List.filter_map Fun.id
    with
    | t :: _ -> t
    | [] -> ""
  in
  let uuid =
    match Wire.map_get_uuid w "block/uuid" with
    | Some u -> u
    | None -> Option.value (Cmdk_state.str_field w "block/uuid") ~default:""
  in
  let is_page =
    match Wire.get w "page?" with
    | Some (Wire.Bool b) -> b
    | _ -> false
  in
  (* cljs page-on-chosen-handler: page-ref search rows carry the exact
     target to insert — a title only for a unique page, otherwise the
     target uuid. Non-page rows always use uuid refs so retitling the
     target renames the link. *)
  let page_ref_target () =
    match Wire.get w "page-ref" with
    | Some (Wire.Uuid u) -> u
    | Some (Wire.String s) when s <> "" -> s
    | _ -> if is_page then title else uuid
  in
  let act =
    if kind = Embed_ref then
      match Wire.map_get_int w "db/id" with
      | Some id -> Embed_target id
      | None -> invalid_arg "Node embed search result is missing db/id"
    else Emit ("[[" ^ page_ref_target () ^ "]]", 0)
  in
  (* cljs node-render: node icon + title, block rows carry a .breadcrumb
     row with the parent page path *)
  mk_item
    ~key:("node-" ^ uuid ^ "-" ^ string_of_int i)
    ~label:title ~node:true
    ~node_icon:((if is_page then "file" else "point-filled"), true)
    ~node_entity:w
    ?breadcrumb:(if is_page then None else Cmdk_state.breadcrumb_of w)
    act
;;

let node_search_items ~kind rows query =
  let page_keys = Hashtbl.create 20 in
  let nodes = List.mapi (fun index row ->
    let item = page_item_of_row ~kind index row in
    if Wire.get row "page?" = Some (Wire.Bool true) then
      Hashtbl.replace page_keys item.ai_key ();
    item) rows in
  let dates = if kind = Page_ref then nlp_items () else [] in
  let ranked = Fuzzy.fuzzy_search ~extract:node_search_text ~limit:50 (nodes @ dates) query in
  let seen = Hashtbl.create 50 in
  List.iter (fun item -> Hashtbl.replace seen item.ai_key ()) ranked;
  let unmatched = List.filter (fun item -> not (Hashtbl.mem seen item.ai_key)) nodes in
  let pages, blocks = List.partition (fun item ->
    Hashtbl.mem page_keys item.ai_key || Str_util.starts_with_ci item.ai_key "nlp:")
      (ranked @ unmatched) in
  pages @ blocks

let emoji_items ids =
  ids |> take 8
  |> List.map (fun id ->
       mk_item ~key:id ~label:(":" ^ id ^ ":") (Insert_emoji id))
  |> renumber

(* An untouched selection is already a complete reference. Give its
   literal name priority over prefix matches and journal shortcuts. *)
let wrapped_end ac m =
  match Edit_model.selection_range m with
  | Some (lo, hi) when lo = ac.tpos + ac.tlen && hi - lo = S.length ac.query
                       && Str_util.starts_at m.source hi "]]" -> Some (hi + 2)
  | _ -> None

let wrapped_page ac =
  ac.kind = Page_ref && Option.is_some (Option.bind (edit_model ac.auuid) (wrapped_end ac))

let wrapped_page_results ac items =
  let literal = Emit ("[[" ^ ac.query ^ "]]", 0) in
  let first = mk_item ~key:"selection" ~label:ac.query ~node:true
      ~node_icon:("file", true) literal in
  let items = renumber (first :: List.filter (fun it ->
    it.ai_act <> literal && not (Str_util.starts_with it.ai_key "new:")) items) in
  (* Keep an explicit keyboard choice when the worker fills in the list. *)
  let chosen = match List.nth_opt ac.items ac.chosen with
    | Some old -> List.find_index (fun it -> it.ai_key = old.ai_key) items
    | None -> None in
  { ac with items; chosen = Option.value chosen ~default:0; previous_results = None }

let refresh_items t ac =
  match ac.kind with
  | Slash ->
      let graph = repo () and session = !(t.session) in
      let slash_pool ~statuses ~priorities =
        slash_items ~statuses ~priorities ~has_heading:(editing_has_heading ())
      in
      let apply_slash_filter current query statuses priorities =
        match filter_slash_result query (slash_pool ~statuses ~priorities) with
        | Slash_close -> close_ac t
        | Slash_items items ->
            set_ac t (Some { current with query; items; chosen = 0 })
      in
      ignore (let* values = Js.Promise.all [|
        Properties_data.closed_values (Wire.Keyword "logseq.property/status");
        Properties_data.closed_values (Wire.Keyword "logseq.property/priority") |] in
        (match (get t).ac with
         | Some current when session = !(t.session) && graph = repo ()
              && current.kind = Slash && current.auuid = ac.auuid
              && current.query = ac.query ->
             apply_slash_filter current current.query
               (Wire.elems values.(0)) (Wire.elems values.(1))
         | _ -> ());
        Js.Promise.resolve ());
      (match filter_slash_result ac.query
               (slash_pool ~statuses:[] ~priorities:[]) with
       | Slash_close -> { ac with items = []; chosen = 0 }
       | Slash_items items -> { ac with items })
  | Page_ref when wrapped_page ac ->
      wrapped_page_results ac (page_items_for t ac.kind ac.query)
  | Page_ref | Tag_search ->
      { ac with items = page_items_for t ac.kind ac.query }
  | Template_search -> { ac with items = template_items_for t ac.query }
  | Embed_ref -> { ac with items = [] }
  | Emoji_search -> { ac with items = emoji_items (Icon_picker.suggested_emoji_ids ()) }
;;

(* cljs search-pages/<get-matched-blocks: [[ ]] completion matches pages
   AND blocks via block-search; block rows carry their page breadcrumb.
   Results replace the sync title matches; a "New page" row is kept first
   (or second, when the first match starts with the query). *)
let run_node_search t ac =
  let gen = !(t.gen) and graph = repo () and session = !(t.session) in
  let query = String.trim ac.query in
  let current () =
    match (get t).ac with
    | Some a when gen = !(t.gen) && session = !(t.session) && graph = repo ()
                  && a.kind = ac.kind && a.auuid = ac.auuid && a.query = ac.query
                  && ac_current a && Option.is_some a.editor -> Some a
    | _ -> None
  in
  ignore
    ((let* w =
       Runtime.invoke3 "thread-api/search-blocks"
         (Wire.String graph)
         (Wire.String query)
         (* cljs <get-matched-blocks passes :enable-snippet? false — the
            page-ref menu renders no snippets and snippet() is the
            expensive part of the FTS query *)
         (Wire.Map
            [ (Wire.kw "limit", Wire.Int 20)
            ; (Wire.kw "search-limit", Wire.Int 100)
            ; (Wire.kw "enable-snippet?", Wire.Bool false)
            ; (Wire.kw "include-breadcrumb?", Wire.Bool true)
            ; (Wire.kw "include-matched-count?", Wire.Bool true)
            ; (Wire.kw "built-in?", Wire.Bool (ac.kind = Page_ref))
            ; (Wire.kw "page-ref?", Wire.Bool (ac.kind = Page_ref))
            ; (Wire.kw "dev?", Wire.Bool false) ])
     in
     let rows =
       match w with
       | Wire.Map _ -> (
           match Wire.get w "items" with
           | Some (Wire.Array xs) | Some (Wire.List xs) -> xs
           | _ -> [])
       | Wire.Array xs | Wire.List xs -> xs
       | _ -> []
     in
     (match current () with
      | Some a ->
          let rows = List.filter (fun row ->
                Wire.map_get_uuid row "block/uuid" <> Some a.auuid
                && Cmdk_state.str_field row "block/uuid" <> Some a.auuid) rows
          in
          let matched = node_search_items ~kind:a.kind rows query in
          let items =
            if a.kind = Embed_ref then matched
            else begin
          match
              List.filter
                (fun it -> S.sub it.ai_key 0 4 = "new:")
                (page_items_for t a.kind a.query)
            with
            | [] -> matched
            | new_items ->
                let first_starts =
                  match matched with
                  | m :: _ -> Str_util.starts_with_ci m.ai_label query
                  | [] -> false
                in
                if first_starts then
                  (match matched with
                   | m :: rest -> m :: new_items @ rest
                   | [] -> new_items)
                else new_items @ matched
            end
          in
          let next =
            if wrapped_page a then wrapped_page_results a items
            else { a with items = renumber items; chosen = 0; previous_results = None } in
          let pending = !(t.pending_embed) in
          t.pending_embed := None;
          set_ac t (Some next);
          Option.iter (fun complete -> complete next) pending
      | None -> ());
     Js.Promise.resolve ())
     |> Js.Promise.catch (fun e ->
            Option.iter (fun a ->
              t.pending_embed := None;
              set_ac t (Some { a with previous_results = None })) (current ());
            Ui_services.log_error ("popups node search failed", e);
            Js.Promise.resolve ()))
;;

let load_page_titles t =
  let session = !(t.session) and graph = repo () in
  ignore
    ((let* exact =
       Runtime.invoke2 "thread-api/q" (Wire.String graph)
         (Wire.Array
            [ Wire.String
                "[:find ?title :where (or [?page :block/tags :logseq.class/Page] [?page :block/tags :logseq.class/Journal]) [?page :block/title ?title] (not [?page :block/parent])]" ])
     in
     if session = !(t.session) && graph = repo () then (
     t.page_exact_titles :=
       List.filter_map
         (fun row ->
           match Wire.elems row with
           | [ Wire.String title ] -> Some title
           | _ -> None)
         (Wire.elems exact);
     (match (get t).ac with
      | Some ({ kind = Page_ref; query; _ } as ac) when String.trim query <> "" ->
          (* The title index only affects whether creation is offered.
             Its arrival must not restart or replace the node search. *)
          let normalized = S.lowercase_ascii (String.trim query) in
          if not (wrapped_page ac) &&
             List.exists (fun title -> S.lowercase_ascii title = normalized) !(t.page_exact_titles) then
            let items = List.filter (fun item -> not (Str_util.starts_with_ci item.ai_key "new:")) ac.items in
            set_ac t (Some { ac with items = renumber items; chosen = 0 })
      | Some ({ kind = Page_ref | Tag_search; _ } as ac) ->
          set_ac t (Some (refresh_items t ac))
      | _ -> ()));
     Js.Promise.resolve ())
     |> Js.Promise.catch (fun e ->
            Ui_services.log_error ("popups titles failed", e);
            Js.Promise.resolve ()))
;;

(* cljs get-matched-classes: all classes except the root tag (plus the
   Page class when editing a non-page block), alias titles included.
   Entity maps carry block/title and block/alias rows. *)
let class_titles_of rows =
  (* cljs icon-component/get-node-icon: logseq.property/icon of the class,
     shape {:type :tabler-icon :id <name>} *)
  let icon_of row =
    match Wire.get row "logseq.property/icon" with
    | Some m -> (
        match Wire.get m "id" with
        | Some (Wire.String id) -> Some id
        | _ -> None)
    | None -> None
  in
  List.concat_map
    (fun row ->
      let title = Cmdk_state.str_field row "block/title" in
      let icon = icon_of row in
      let aliases =
        match Wire.get row "block/alias" with
        | Some (Wire.Array xs) | Some (Wire.List xs) ->
            List.filter_map
              (fun a -> Cmdk_state.str_field a "block/title")
              xs
        | _ -> []
      in
      match title, Wire.map_get_int row "db/id" with
      | Some title, Some class_id ->
          let flashcard_class =
            match Wire.get row "db/ident" with
            | Some (Wire.Keyword ("logseq.class/Card" | "logseq.class/Cards")) -> true
            | _ -> false
          in
          let show_chip = not (Decode.tag_hidden row) &&
            match Wire.get row "db/ident" with
            | Some (Wire.Keyword ident) -> not (Outliner_ops.internal_tag_ident ident)
            | _ -> true in
          let choice =
            { label = title; title; alias = None; icon; class_id; flashcard_class; show_chip }
          in
          choice
          :: List.map
               (fun alias ->
                  { choice with
                    label = title ^ " -> alias: " ^ alias
                  ; alias = Some alias })
               aliases
      | _ -> [])
    rows

let load_tag_titles t =
  let session = !(t.session) and graph = repo () in
  (* cljs get-matched-classes: Page joins candidates only while editing a
     non-page block (page-title edits are page? entities). *)
  let editing_block =
    match Editor_state.editing_uuid () with
    | Some u -> not (Editor_actions.anchor_is_page_title u)
    | None -> false
  in
  let wopts extra =
    Wire.Map
      (List.map
         (fun (k, v) -> (Wire.kw k, v))
         ([ ("except-root-class?", Wire.Bool true) ]
          @ extra))
  in
  ignore
    ((let* w =
       Runtime.invoke2 "thread-api/get-all-classes"
         (Wire.String graph)
         (wopts [ ("except-private-tags?", Wire.Bool true) ])
     in
     let rows = Wire.elems w in
     let* () =
       let titles = class_titles_of rows in
       (* the full class list (private tags included) feeds only
          tag_exact_titles; Page is kept separately and only joins the
          fuzzy candidates for a non-empty query on a non-page block
          (cljs get-matched-classes / empty search-pages). *)
       let* w2 =
         Runtime.invoke2 "thread-api/get-all-classes"
           (Wire.String graph)
           (wopts [ ("except-private-tags?", Wire.Bool false) ])
       in
       let rows2 = Wire.elems w2 in
       if session = !(t.session) && graph = repo () then (
       t.tag_titles := titles;
       t.tag_exact_titles :=
         List.concat_map
           (fun choice ->
              choice.title
              :: (match choice.alias with Some alias -> [ alias ] | None -> []))
           (class_titles_of rows2);
       t.tag_page_class :=
         if editing_block then
           let page_class =
             List.filter
               (fun r ->
                 (* entity_map_wire emits db/ident as a keyword
                    value, not a string *)
                 Wire.get r "db/ident"
                 = Some (Wire.Keyword "logseq.class/Page"))
               rows2
           in
           class_titles_of page_class
         else []);
       Js.Promise.resolve ()
     in
     (match (get t).ac with
      | _ when session <> !(t.session) || graph <> repo () -> ()
      | Some ({ kind = Tag_search; _ } as ac) ->
          set_ac t (Some (refresh_items t ac))
      | _ -> ());
     Js.Promise.resolve ())
     |> Js.Promise.catch (fun e ->
            Ui_services.log_error ("popups classes failed", e);            Js.Promise.resolve ()))
;;

let load_templates t =
  let session = !(t.session) and graph = repo () in
  let current () = session = !(t.session) && graph = repo () in
  ignore
    ((let* tag = Runtime.invoke3 "thread-api/pull" (Wire.String graph)
         (Wire.Array [Wire.Keyword "db/id"]) (Wire.Keyword "logseq.class/Template") in
      if not (current ()) then Js.Promise.resolve () else
      let id = match Wire.map_get_int tag "db/id" with
        | Some id -> id
        | None -> failwith "Missing Template class" in
      let* objects = Runtime.invoke2 "thread-api/get-class-objects"
          (Wire.String graph) (Wire.Int id) in
      if not (current ()) then Js.Promise.resolve () else
      let rows = match objects with
        | Wire.Array rows -> rows
        | _ -> failwith "Invalid Template class objects" in
      let template row =
        match Wire.map_get_uuid row "block/uuid", Wire.map_get_string row "block/title" with
        | Some uuid, Some title ->
            (* The worker expands references even inside literal source ranges. *)
            Some (match Wire.map_get_string row "block/raw-title" with
              | Some raw when raw <> title && Title_refs.source_ranges raw <> [] ->
                  let* label = Outliner_ops.title_for_edit raw in
                  Js.Promise.resolve (uuid, label)
              | _ -> Js.Promise.resolve (uuid, title))
        | _ -> None
      in
      let* templates = List.filter_map template rows |> Array.of_list |> Js.Promise.all in
      (match (get t).ac with
       | Some ({ kind = Template_search; _ } as ac) when current () ->
           t.templates := Array.to_list templates;
           set_ac t (Some (refresh_items t ac))
       | _ -> ());
      Js.Promise.resolve ())
     |> Views_db.catch_quiet ~on_error:(fun () ->
          if current () then Toast.error (U.t "editor/template-load-error")))
;;

(* ---- open / update ---- *)

let measure_ac ?(retries = 120) t kind =
  let session = !(t.session) in
  (* base-ui avoidCollisions: the popup mounts below the caret, then
     flips above when it overflows the viewport and there is more room
     above — measure once mounted and record (top, avail). Items can
     resolve well after the mount (first query after a cold load), so
     retry while the popup is up (~2s) to match base-ui's continuous
     collision re-check. Measure the scroll content independently of
     its clipped viewport; layout constraints stay in typed view props. *)
  let rec measure tries =
    match (get t).ac with
    | Some ({ anchor = Some anchor; _ } as a) when session = !(t.session) && a.kind = kind -> (
        match Ui_services.dom_query "#ui__ac-inner" with
        | Some inner -> (
            match inner.Ui_services.closest ".ui__popover-content",
                  inner.Ui_services.query "#ui__ac-items" with
            | Some pop, Some items ->
                let _, _, w, popup_height = pop.Ui_services.rect () in
                let _, _, _, viewport_height = inner.Ui_services.rect () in
                let _, _, _, content_height = items.Ui_services.rect () in
                if w <= 0. || popup_height <= 0. || content_height <= 0.
                then retry tries
                else (
                  let chrome =
                    Float.max 0. (popup_height -. viewport_height)
                  in
                  let height ~flipped available =
                    chrome +. Float.min content_height
                      (ac_height_limit a.kind ~flipped available)
                  in
                  let fx =
                    if anchor.left +. w > Ui_services.dom_viewport_width () -. 5.
                    then Some (Float.max 8. (anchor.left -. w))
                    else None
                  in
                  let below =
                    Float.max 0.
                      (Ui_services.dom_viewport_height () -. anchor.top -. 5.)
                  in
                  let above = Float.max 0. (anchor.line_top -. 5.) in
                  (* Compare the natural bottom-side height, not the
                     current clipped height, so flipping cannot feed
                     back into its own overflow decision. *)
                  let flip' =
                    if height ~flipped:false Float.infinity > below
                       && above > below then
                      let avail = above in
                      let h_eff = height ~flipped:true avail in
                      Some (Float.max 5.0 (anchor.line_top -. 5. -. h_eff), avail)
                    else None
                  in
                  if flip' <> a.flip || fx <> a.flipx then
                    set_ac t (Some { a with flip = flip'; flipx = fx });
                  retry tries)
            | _ -> retry tries)
        | None -> retry tries)
    | _ -> ()
  and retry tries =
    if tries > 0 then
      ignore (Ui_services.timers_timeout (fun () -> measure (tries - 1)) 16)
  in
  measure retries
;;

let position_ac t ac =
  let session = !(t.session) in
  let current_session () =
    session = !(t.session) && ac_current ac &&
    match (get t).ac with Some { anchor = None; _ } -> true | _ -> false
  in
  Editor_sink.position_popup ac.auuid ~offset:(ac.tpos + ac.tlen) ~current_session
    ~cancel:(fun () -> close_ac t)
    ~place:(fun anchor ->
      match (get t).ac with
      | Some live ->
          set_ac t (Some { live with anchor = Some anchor });
          measure_ac t live.kind
      | None -> ())
;;

let ac_update t ac q =
  invalidate_query t;
  if ac.kind = Emoji_search && q <> "" then begin
    let gen = !(t.gen) in
    let previous_results = Some (displayed_results ac) in
    set_ac t (Some { ac with query = q; items = []; chosen = 0; previous_results });
    Emoji_mart.search q (fun entries ->
      match (get t).ac with
      | Some current when gen = !(t.gen) && ac_current current ->
          let items = emoji_items (List.map fst entries) in
          set_ac t (Some { current with items; previous_results = None })
      | _ -> ())
  end else if ac.kind = Slash then
    match
      filter_slash_result q
        (slash_items ~statuses:[] ~priorities:[]
           ~has_heading:(editing_has_heading ()))
    with
    | Slash_close -> close_ac t
    | Slash_items items ->
        set_ac t (Some { ac with query = q; chosen = 0; items });
        (* async refresh with status/priority closed values *)
        ignore (refresh_items t { ac with query = q; chosen = 0; items })
  else if (ac.kind = Page_ref || ac.kind = Embed_ref) && String.trim q <> "" then begin
    let previous_results = Some (displayed_results ac) in
    let next = refresh_items t { ac with query = q; chosen = 0; previous_results } in
    set_ac t (Some next);
    (* Coalesce continued typing, as in page-search-aux. Invalidate old
       responses immediately, including during the debounce interval. *)
    let gen = !(t.gen) in
    let search () =
      if gen = !(t.gen) && ac_current next then run_node_search t next
    in
    if ac.items = [] && ac.previous_results = None then search ()
    else ignore (Ui_services.timers_timeout search 150)
  end else (
    let ac = { ac with query = q; chosen = 0; previous_results = None } in
    set_ac t (Some (refresh_items t ac)))
;;

let tag_ref_trigger = "#[["

let bracketed_tag ac = ac.kind = Tag_search && ac.tlen = S.length tag_ref_trigger

let open_ac ?auuid ?tpos ?(autopair = true) ?(query = "") ?replaced_source
    ?(tag_ref = false) t kind =
  if not (draft_editing ()) || draft_ac_kind kind then begin
  invalidate_ac t;
  if kind = Slash then latest_matched_slash_q := "";
  let graph = repo () in
  if !(t.cache_repo) <> Some graph then (
    t.cache_repo := Some graph;
    t.page_exact_titles := [];
    t.tag_titles := [];
    t.tag_page_class := [];
    t.tag_exact_titles := [];
    t.templates := []);
  let auuid =
    match auuid with
    | Some uuid -> uuid
    | None -> Option.value (Editor_state.editing_uuid ()) ~default:""
  in
  let tlen = if tag_ref then S.length tag_ref_trigger else trigger_len_of_kind kind in
  let tpos =
    match tpos, edit_model auuid with
    | Some pos, _ -> pos
    | None, Some model -> fst (Editor_actions.sel_span_of model) - tlen
    | None, None -> 0
  in
  let title_editor = Edit_view.standalone_for_block auuid in
  let ac =
    { kind; anchor = None
    ; flip = None; flipx = None; query = ""
    ; tpos; tlen
    ; items = []; previous_results = None; chosen = 0; auuid
    ; editor = (if Option.is_some title_editor then None else Editor_state.editing ())
    ; title_editor; replaced_source }
  in
  (* cljs autopair: typing [[ inputs ]] immediately with the caret kept
     inside the brackets; insert_text consumes the ghost pair on choice *)
  if autopair && (kind = Page_ref || tag_ref) then
    (match edit_model auuid with
     | Some m ->
         let source = m.Edit_model.source in
         let source_len = S.length source in
         let pos = ac.tpos + tlen in
         let sel_start, sel_end = Editor_actions.sel_span_of m in
         let close_pos = if sel_start = pos then sel_end else pos in
         if not (close_pos + 1 < source_len
                 && S.sub source close_pos 2 = "]]") then
           update_model auuid (fun _ ->
               let updated = Edit_model.splice m close_pos close_pos "]]" in
               match m.Edit_model.anchor with
               | Some anchor ->
                   Edit_model.select updated ~anchor ~focus:m.Edit_model.caret
               | None ->
                   Edit_model.select updated ~anchor:close_pos ~focus:close_pos)
     | None -> ());
  (match kind with
   | Page_ref -> load_page_titles t
   | Tag_search -> load_tag_titles t
   | Template_search -> t.templates := []
   | Embed_ref | Slash | Emoji_search -> ());
  set_cm t None;
  if query = "" then set_ac t (Some (refresh_items t ac))
  else ac_update t ac query;
  if kind = Template_search then load_templates t;
  position_ac t ac
  end
;;

(* The query always begins after [[. In #[[...]] the tag owns the
   whole expression, including the hash and both closing brackets. *)
let open_reference ?replaced_source t uuid source ~start ~stop ~autopair =
  let query = S.sub source (start + 2) (stop - start - 2) in
  if Str_util.starts_at source (start - 1) tag_ref_trigger && not (draft_editing ()) then
    open_ac ~auuid:uuid ~tpos:(start - 1) ~autopair ~query ?replaced_source
      ~tag_ref:true t Tag_search
  else open_ac ~auuid:uuid ~tpos:start ~autopair ~query ?replaced_source t Page_ref

let query_closed_kind kind q =
  match kind with
  | Page_ref -> S.contains q ']'
  | Emoji_search ->
      not (S.for_all (function
        | 'a'..'z' | 'A'..'Z' | '0'..'9' | '_' | '-' | '+' -> true
        | _ -> false) q)
  | Slash | Tag_search | Template_search | Embed_ref -> S.contains q '\n'
;;

let query_closed ac q =
  query_closed_kind ac.kind q
  || (bracketed_tag ac && S.contains q ']')
  (* An input event may insert the entire Org directive after the hash. *)
  || (ac.kind = Tag_search && (q = " " || (not (bracketed_tag ac) && S.starts_with ~prefix:"+" q)))

let title_tag_matches ac source =
  let tag = "#" ^ ac.query in
  ac.tpos >= 0 && ac.tpos + S.length tag <= S.length source
  && S.sub source ac.tpos (S.length tag) = tag

(* A title can be edited on either side of an open tag. Keep those edits
   outside the query even when the caret moves across existing text. *)
let update_title_tag t ac (before : Edit_model.t) (after : Edit_model.t) =
  let start = ac.tpos + ac.tlen in
  let stop = start + S.length ac.query in
  let delta = S.length after.source - S.length before.source in
  let next_stop = stop + delta in
  if not (title_tag_matches ac before.source) then close_ac t
  else if after.caret >= start && after.caret <= next_stop
          && S.starts_with ~prefix:(S.sub before.source 0 start) after.source
          && S.ends_with ~suffix:(S.sub before.source stop (S.length before.source - stop))
               after.source then begin
    let query = S.sub after.source start (next_stop - start) in
    if query_closed ac query then close_ac t
    else ac_update t ac query
  end else if after.caret <= ac.tpos + delta then begin
    let shifted = { ac with tpos = ac.tpos + delta } in
    if title_tag_matches shifted after.source then begin
      set_ac t (Some shifted);
      position_ac t shifted
    end else close_ac t
  end else if not (title_tag_matches ac after.source) then close_ac t

let whitespace cp =
  (cp >= 0x09 && cp <= 0x0D) || cp = 0x20 || cp = 0xA0 || cp = 0x1680
  || (cp >= 0x2000 && cp <= 0x200A) || cp = 0x2028 || cp = 0x2029
  || cp = 0x202F || cp = 0x205F || cp = 0x3000 || cp = 0xFEFF

let bare_slash_before_whitespace units source pos =
  let after = pos + 1 in
  after < S.length source && source.[pos] = '/'
  && (pos = 0 || whitespace (Edit_model.decode_cp units source (Edit_model.prev_cp units source pos)))
  && String.trim (S.sub source after (S.length source - after)) = ""

let emoji_trigger_at units source pos =
  source.[pos] = ':'
  && (pos = 0 || whitespace (Edit_model.decode_cp units source (Edit_model.prev_cp units source pos)))
  && not (List.exists (fun (run : Edit_runs.run) ->
       run.start_off <= pos && pos < run.end_off
       && List.mem "ed-code" (S.split_on_char ' ' run.cls))
       (Edit_runs.runs source))

(* after a buffer change in the open block editor — the model carries
   the new text/caret. Deletion can update or close a popup without
   starting a new typed trigger. *)
let on_buffer_change ?before t ~deleted uuid =
  let replaced_source = Option.bind before (fun model ->
    match Edit_model.selection_range model with
    | Some _ -> Some model.source
    | _ -> None) in
  let open_for_change kind = open_ac ~auuid:uuid ?replaced_source t kind in
  let title_input = title_editing uuid in
  match edit_model uuid with
  | None -> ()
  | Some m when not m.Edit_model.markup ->
      (match (get t).ac with
       | Some ac when ac.auuid = uuid -> close_ac t
       | _ -> ())
  | Some m ->
      let v = m.Edit_model.source in
      let pos, stop = Editor_actions.sel_span_of m in
      let open_typed_reference () =
        open_reference ?replaced_source t uuid v ~start:(pos - 2) ~stop ~autopair:true
      in
      match (get t).ac with
      | Some ac when Option.is_some ac.title_editor ->
          (match before with
           | Some previous when ac_current ac -> update_title_tag t ac previous m
           | _ -> close_ac t)
      | Some ac ->
          let trig_missing =
            ac.tpos + ac.tlen > S.length v
            || S.sub v ac.tpos ac.tlen <>
               (if bracketed_tag ac then tag_ref_trigger else trigger_text_of_kind ac.kind)
          in
          if pos < ac.tpos + ac.tlen then close_ac t
          else if ac.kind = Slash && not trig_missing && bare_slash_before_whitespace m.units v ac.tpos then close_ac t
          else
            (* cljs handle-last-input runs the /, [[ and # openers
               regardless of an open popup, so a trigger char typed
               while an ac is open replaces it (e.g. / inside a #tag
               query starts the slash menu); # followed by another #
               clears instead *)
            let c =
              if pos >= 1 && pos <= S.length v then Some (S.get v (pos - 1))
              else None
            in
            let two ch = pos >= 2 && S.get v (pos - 2) = ch in
            let bounded =
              pos < 2 || (let p = S.get v (pos - 2) in p = ' ' || p = '\n')
            in
            let switched =
              match (if deleted then None else c) with
              | Some '/' when bounded ->
                  close_ac t;
                  open_for_change Slash;
                  true
              | Some '[' when two '[' ->
                  close_ac t;
                  open_typed_reference ();
                  true
              | Some '#' when bounded || two '#' ->
                  if bounded && not (two '#') then open_for_change Tag_search
                  else close_ac t;
                  true
              | _ -> false
            in
            if switched then ()
            else if trig_missing && ac.kind = Emoji_search then close_ac t
            else if trig_missing then
              (* cljs ac state isn't tied to the trigger still being in
                 the buffer: a whole-buffer replacement wipes the
                 trigger but the popup stays open with the buffer as
                 its query. Only a real delete removes it *)
              if deleted then close_ac t
              else
                ac_update t { ac with tpos = 0; tlen = 0 }
                  (S.sub v 0 pos)
            else
              let qend = pos - ac.tpos - ac.tlen in
              if qend > S.length v then close_ac t
              else
                let q = S.sub v (ac.tpos + ac.tlen) qend in
                if query_closed ac q then close_ac t
                else ac_update t ac q
      | None when deleted -> ()
      | None ->
          if pos < 1 || pos > S.length v then ()
          else
            let c = S.get v (pos - 1) in
            let two = pos >= 2 && S.get v (pos - 1) = S.get v (pos - 2) in
            (* cljs opens "/" / "#" menus when any line already starts
               with the trigger, or when the char starts a new word
               (preceded by space or tab); "#" also opens right after
               "]]" *)
            let line_starts_with ch =
              (S.length v > 0 && S.get v 0 = ch)
              ||
                let rec scan i =
                  if i + 1 >= S.length v then false
                  else if S.get v i = '\n' && S.get v (i + 1) = ch then true
                  else scan (i + 1)
                in
                scan 0
            in
            let word_before =
              pos >= 2
              &&
                let p = S.get v (pos - 2) in
                p = ' ' || p = '\t'
            in
            let url_before =
              (* A slash command immediately after a pasted or typed bare URL
                 must remain reachable; treating "/" as literal text there
                 makes conversion commands impossible without a space. *)
              let stop = pos - 1 in
              let rec start i =
                if i <= 0 then 0
                else
                  let ch = S.get v (i - 1) in
                  if ch = ' ' || ch = '\t' || ch = '\n' then i else start (i - 1)
              in
              let first = start stop in
              let len = stop - first in
              len > 7
              && (S.sub v first (min len 7) = "http://"
                  || (len > 8 && S.sub v first 8 = "https://"))
            in
            let ref_before =
              pos >= 3 && S.get v (pos - 2) = ']' && S.get v (pos - 3) = ']'
            in
            if c = '/' && not title_input
               && (line_starts_with '/' || word_before || url_before) then
              open_for_change Slash
            else if not title_input && emoji_trigger_at m.units v (pos - 1) then
              open_for_change Emoji_search
            else if c = '[' && two && not title_input then open_typed_reference ()
            else if
              c = '#' && (line_starts_with '#' || word_before || ref_before)
              && not (pos < S.length v && S.get v pos = '+')
            then open_for_change Tag_search
            else ()

type page_ref_range = { start_off : int; end_off : int }

let page_reference_at (m : Edit_model.t) pos : page_ref_range option =
  let rec find = function
    | [] -> None
    | (r : Edit_runs.run) :: rest ->
        let start_off, end_off =
          Option.value r.page_ref_range ~default:(r.start_off, r.end_off)
        in
        if r.start_off > pos then None
        else if r.kind <> Edit_runs.Atomic || pos > end_off - 2 then find rest
        else if start_off + 2 <= pos && Str_util.contains r.cls "ed-page-ref" then
          Some { start_off; end_off }
        else if start_off + S.length tag_ref_trigger <= pos
                && Str_util.contains r.cls "ed-tag"
                && Str_util.starts_at m.source start_off tag_ref_trigger then
          Some { start_off = start_off + 1; end_off }
        else find rest
  in
  find m.runs

(* When editing an existing reference, use its actual opening brackets
   and leave the closing brackets in place. *)
let on_model_input ?before ?(typing = true) ~deleted uuid =
  match !active with
  | None -> ()
  | Some t when not typing -> close_ac t
  | Some t ->
      let edited_reference =
        match (get t).ac, edit_model uuid with
        | None, Some m
          when not deleted && not (title_editing uuid) && not (Edit_model.has_selection m) ->
            Option.map (fun range -> m, range) (page_reference_at m m.caret)
        | _ -> None
      in
      match edited_reference with
      | None -> on_buffer_change ?before t ~deleted uuid
      | Some (m, range) ->
          open_reference t uuid m.source ~start:range.start_off ~stop:m.caret ~autopair:false

(* Navigation invalidates the query prefix. Only a buffer change may
   start a search, even when the new caret is inside another reference. *)
let on_caret_move uuid =
  match !active with
  | Some t ->
      (match (get t).ac with
       | Some ac when ac.auuid = uuid &&
           (ac.kind = Page_ref || ac.kind = Embed_ref || ac.kind = Emoji_search || bracketed_tag ac) -> close_ac t
       | _ -> ())
  | None -> ()

let on_edit_markup_changed uuid =
  match edit_model uuid with
  | Some m when not m.Edit_model.markup -> close_ac_attached uuid
  | _ -> ()

let () = Editor_state.caret_changed := on_caret_move
let () = Editor_state.edit_markup_changed := on_edit_markup_changed

(* ---- events ---- *)

let detail_obj pairs = Json.Object pairs;;

let reference_end ac (m : Edit_model.t) pos =
  (* A selected name can itself end in a bracket. The selection gives
     the exact span even when the parser sees an earlier closing pair. *)
  match wrapped_end ac m with
  | Some stop -> stop
  | None ->
      match page_reference_at m pos with
      | Some range when range.start_off + 2 = ac.tpos + ac.tlen -> range.end_off
      | _ when Str_util.starts_at m.source pos "]]" -> pos + 2
      | _ -> pos

(* replace [tpos, caret) with text in the editing model — equivalent
   to cljs's ls:editor-insert handler *)
let insert_text (ac : ac) text back =
  if ac_current ac then
  match edit_model ac.auuid with
  | Some m ->
      let v = m.Edit_model.source in
      let n = S.length v in
      let tpos = max 0 (min ac.tpos n) in
      (* Title navigation can move the caret beyond an open tag query.
         Never consume existing title text after the query. *)
      let pos = match ac.title_editor with
        | Some _ -> min n (tpos + ac.tlen + S.length ac.query)
        | None -> max tpos (min (fst (Editor_actions.sel_span_of m)) n) in
      (* consume the autopaired ]] sitting right after the caret *)
      let pos =
        if ac.kind = Page_ref || bracketed_tag ac then
          reference_end ac m pos
        else pos
      in
      let caret = tpos + S.length text - back in
      let updated_model =
        Edit_model.select
          (Edit_model.splice m tpos pos text)
          ~anchor:caret ~focus:caret
      in
      update_model ac.auuid (fun _ -> updated_model);
      if Option.is_none ac.title_editor && updated_model.source <> m.source then begin
        (* Tag attachment flushes this save immediately. Keep the separator
           in the live editor without persisting it at the end of the block. *)
        let title = if ac.kind = Tag_search && text = "" then
            Outliner_ops.trim_title ac.auuid updated_model.source
          else updated_model.source in
        Outliner_ops.schedule_save ac.auuid title
      end;
      Editor_sink.focus_input ac.auuid
  | None -> ()

let emit auuid tpos text =
  Ui_services.dom_dispatch_json "ls:editor-insert"
    (detail_obj
       [ "text", Json.String text
       ; "from", Json.Number (float_of_int tpos)
       ; "to"
         , Json.Number
             (float_of_int (fst (Editor_actions.sel_span auuid))) ]);
  (* cljs refocuses the editor input after a chosen item *)
  Editor_sink.focus_input auuid
;;

let emit_cmd ?range command extra =
  Ui_services.dom_dispatch_json "ls:editor-command"
    (detail_obj
       (("command", Json.String command)
        :: (match range with
            | Some (from, to_) ->
                [ "from", Json.Number (float_of_int from)
                ; "to", Json.Number (float_of_int to_) ]
            | None -> [])
        @ extra))
;;

(* erase the typed trigger range [tpos, caret) from the editor and
   hand focus back to the input — a clicked menu-link steals focus to
   its anchor, and Switch keeps no literal text (cljs [:editor/input ""]) *)
let erase_trigger_text (ac : ac) =
  match edit_model ac.auuid with
  | Some m ->
      let v = m.Edit_model.source in
      let n = S.length v in
      let tpos = max 0 (min ac.tpos n) in
      let pos = max tpos (min (fst (Editor_actions.sel_span_of m)) n) in
      let pos =
        if ac.kind = Page_ref
           && pos + 1 < n && S.sub v pos 2 = "]]"
        then pos + 2
        else pos
      in
      update_model ac.auuid (fun _ ->
          Edit_model.select
            (Edit_model.splice m tpos pos "")
            ~anchor:tpos ~focus:tpos);
      Editor_sink.focus_input ac.auuid
  | None -> ()
;;
(* cljs auto-complete/meta-complete on a tag item inserts the tag
   inline: "#last-part" (page-ref-wrapped when the last namespace part
   has whitespace, or not wrapped at all when the "#" already sits
   inside a [[ pair]). *)
let inline_tag_text ac (m : Edit_model.t) pos title =
  let last_part =
    match String.rindex_opt title '/' with
    | Some i -> S.sub title (i + 1) (S.length title - i - 1)
    | None -> title
  in
  let needs_boundary =
    bracketed_tag ac &&
    not (Outliner_ops.tag_ends_at m.source (reference_end ac m pos)) in
  if not (bracketed_tag ac) && Str_util.starts_at m.source (pos - 2) "[[" then
    "#" ^ last_part
  else if needs_boundary || S.exists (fun c -> c = ' ' || c = '\t' || c = '\n') last_part then
    "#[[" ^ last_part ^ "]]"
  else "#" ^ last_part

(* A class can share its title with a page, and a namespace path is
   stored under its leaf name. Only the creation result identifies it. *)
let resolve_tag ~graph ~existing title =
  match existing with
  | Some choice -> Js.Promise.resolve (Some choice.class_id)
  | None ->
      let current () = graph = repo () in
      let* result = Outliner_ops.apply_result ~current ~flush_save:false
        [Outliner_ops.create_class title] in
      match result with
      | None -> Js.Promise.resolve None
      | Some result ->
          let uuid = match Cmdk_state.created_uuid result with
            | Some uuid -> uuid
            | None -> invalid_arg "create-class returned no UUID" in
          let* tag = Runtime.invoke2 "thread-api/get-case-page"
            (Wire.String graph) (Wire.Uuid uuid) in
          Outliner_ops.check_loader_result tag;
          if not (current ()) then Js.Promise.resolve None
          else match Wire.map_get_int tag "db/id" with
            | Some id -> Js.Promise.resolve (Some id)
            | None -> invalid_arg "created class has no db/id"

let trim_page_title_after_cancel ac =
  match edit_model ac.auuid with
  | None -> ()
  | Some m ->
      let source = m.Edit_model.source in
      let trimmed = Outliner_ops.trim_title ac.auuid source in
      if trimmed <> source then begin
        let leading = ref 0 in
        while !leading < S.length source && Char.code source.[!leading] <= 32 do
          incr leading
        done;
        let caret = max 0 (min (S.length trimmed) (m.caret - !leading)) in
        update_model ac.auuid (fun _ ->
          Edit_model.select (Edit_model.splice m 0 (S.length source) trimmed)
            ~anchor:caret ~focus:caret)
      end

(* Only an immediately preceding [[reference]] owns a completed tag.
   Scan from the trigger, since the caret can be in the middle of a block. *)
let adjacent_tag_reference source pos =
  let rec scan i =
    if i < 1 then None
    else match source.[i] with
    | '[' when source.[i - 1] = '[' ->
        let name = S.sub source (i + 1) (pos - i - 3) in
        if S.trim name = "" || Title_refs.in_source (Title_refs.source_ranges source) (i - 1)
        then None else Some name
    | '[' | ']' | '\r' | '\n' -> None
    | _ -> scan (i - 1)
  in
  if Str_util.starts_at source (pos - 2) "]]" then scan (pos - 3) else None

let resolve_tag_reference graph uuid raw =
  let name = S.trim raw in
  let* target = Outliner_ops.lookup_page_reference ~origin_repo:graph uuid name in
  Outliner_ops.check_loader_result target;
  if graph <> repo () then Js.Promise.resolve Wire.Nil else
  let target_id = Wire.map_get_uuid target "block/uuid" in
  let resolved_ref = match target_id with
    | Some id -> Some (raw, id)
    | None when raw <> name -> Some (raw, name)
    | None -> None in
  (* A keystroke during parsing replaces the queued revision. Carry the
     same identity into its replacement until the link is persisted. *)
  let rec persist () =
    match Outliner_ops.take_pending_save_for uuid with
    | None -> Js.Promise.resolve None
    | Some save ->
        let* result = Outliner_ops.save_pending_result ?resolved_ref save in
        if Option.is_none result && Option.is_some resolved_ref && graph = repo ()
           && Option.is_some (Outliner_ops.pending_autosave_revision uuid)
        then persist () else Js.Promise.resolve result in
  let* saved = persist () in
  if Option.is_some target_id || graph <> repo () then Js.Promise.resolve target
  else
    (* A new link materializes on save. If more typing superseded that
       revision, wait for the replacement before resolving the link. *)
    let* () = if Option.is_none saved &&
                 Option.is_some (Outliner_ops.pending_autosave_revision uuid)
      then Outliner_ops.await_saves graph else Js.Promise.resolve () in
    Sdk_util.get_by_id_for_repo graph (Wire.page_ref name)

let apply_tag t ac ~existing ~inline title =
  match edit_model ac.auuid with
  | Some before when ac_current ac ->
      let graph = repo () in
      let pos = fst (Editor_actions.sel_span_of before) in
      (* A surrounding page reference owns the tag query inside it. *)
      let in_ref = not (bracketed_tag ac) && Option.is_none ac.title_editor &&
        pos + 2 <= S.length before.source && S.sub before.source pos 2 = "]]" in
      let text =
        if inline && Option.is_none ac.title_editor && title <> "Page"
        then inline_tag_text ac before pos title else "" in
      let reference = match ac.title_editor with
        | None when not in_ref -> adjacent_tag_reference before.source ac.tpos
        | _ -> None in
      insert_text ac text 0;
      close_ac t;
      if not in_ref then begin
        (* Consume the query before the next keystroke. A failed write
           must never overwrite a later edit or a replacement editor. *)
        let completed = edit_model ac.auuid in
        let finish_preview = match existing with
          | Some { class_id = id; show_chip = true; _ } when not inline
              && Option.is_none ac.title_editor && Option.is_none reference ->
              Editor_state.preview_tag ~repo:graph ~uuid:ac.auuid ~id ~title
          | _ -> fun () -> () in
        let write =
          let* id = resolve_tag ~graph ~existing title in
          match id with
          | Some id when graph = repo () ->
              let attach uuid = Outliner_ops.apply_result ~flush_save:(Option.is_none reference)
                [Outliner_ops.set_block_property uuid "block/tags" (Wire.Int id)] in
              (match reference with
               | None -> attach ac.auuid
               | Some name ->
                   let* target = resolve_tag_reference graph ac.auuid name in
                   if graph <> repo () then Js.Promise.resolve None
                   else begin
                     Outliner_ops.check_loader_result target;
                     let uuid = match Wire.map_get_uuid target "block/uuid" with
                       | Some uuid -> uuid
                       | None -> invalid_arg "Missing adjacent tag reference" in
                     let* result = attach uuid in
                     if graph = repo () && Option.is_some result then begin
                       let label = Option.value (Wire.map_get_string target "block/title") ~default:(S.trim name) in
                       Toast.success (U.tf "page/added-tag-to-node" [ title; label ])
                     end;
                     Js.Promise.resolve result
                   end)
          | _ -> Js.Promise.resolve None
        in
        let saved = write |> Js.Promise.catch (fun error ->
          (match completed, edit_model ac.auuid with
           | Some expected, Some current
             when graph = repo () && ac_current ac && current == expected ->
               update_model ac.auuid (fun _ -> before);
               if Option.is_none ac.title_editor then
                 Outliner_ops.schedule_save ac.auuid before.source
           | _ when graph = repo () && Option.is_some reference ->
               Toast.error (U.t "ui/save-changes-error")
           | _ -> ());
          Ui_services.log_error ("Tag completion failed", error);
          Js.Promise.resolve None) in
        (* A refresh error cannot undo a committed tag attachment. *)
        ignore (saved |> Js.Promise.then_ (function
          | Some _ as result when graph = repo () ->
              Outliner_ops.refresh_via_delta result
          | _ -> Js.Promise.resolve ())
          |> Js.Promise.catch (fun error ->
            Ui_services.log_error ("Tag refresh failed", error);
            Js.Promise.resolve ())
          |> Js.Promise.then_ (fun () -> finish_preview (); Js.Promise.resolve ()))
      end
  | _ -> close_ac t

let apply_template t ac uuid =
  match Editor_state.editing_uuid () with
  | None -> ()
  | Some buuid ->
      erase_trigger_text ac;
      let buf = Editor_actions.live_buffer buuid in
      let editor = Editor_state.editing () in
      let input_seq = !Editor_state.edit_input_seq in
      let session_current = Editor_actions.paste_session_current () in
      let context = Runtime.repo (), Runtime.route () in
      let current () = context = (Runtime.repo (), Runtime.route ())
        && session_current () && input_seq = !Editor_state.edit_input_seq in
      let focus = Editor_actions.paste_focus () in
      close_ac t;
      ignore
        ((let* sop = Outliner_ops.save_block_parsed buuid buf in
         if not (current ()) then Js.Promise.resolve () else
         let* result = Outliner_ops.apply_and_refresh_result
           ~opts:(Outliner_ops.op_opts "apply-template")
           [ sop; Outliner_ops.apply_template uuid buuid ] in
         let unchanged () = current ()
           && match editor, Editor_state.editing () with
              | Some before, Some live -> before.epoch == live.epoch
                  && before.model.version = live.model.version
                  && live.buffer = buf
              | _ -> false in
         let* () =
           if not (unchanged ()) then Js.Promise.resolve ()
           else if Option.bind result (fun r -> Wire.get r "result") = Some Wire.Nil then begin
             Toast.warning (U.t "editor/template-empty-hint");
             Js.Promise.resolve ()
           end else if Option.is_some (Outliner_ops.last_inserted_uuid result) then begin
             Editor_state.set_silent (fun st ->
               match st.Editor_state.editing with
               | Some e -> {st with Editor_state.editing = Some {e with base = buf}}
               | None -> st);
             let* () = Outliner_ops.resync_open_editor () in
             if current () then focus result;
             Js.Promise.resolve ()
           end else Js.Promise.resolve () in
         Js.Promise.resolve ())
         |> Views_db.catch_quiet)
(* cljs query-steps: clear slash then run-query-command! (move title into
   logseq.property/query, tag Query, empty host). advanced-query-steps:
   clear slash, tag Query, empty query property marked code/clojure,
   keep host title, exit. *)
let query_property_uuid w =
  match Wire.args_list w with
  | res :: _ -> (
      let b =
        match Wire.get res "block" with Some b -> b | None -> res
      in
      match Wire.get b "logseq.property/query" with
      | Some v -> (
          match Wire.map_get_uuid v "block/uuid" with
          | Some u -> u
          | None -> (match Wire.as_uuid v with Some u -> u | None -> ""))
      | None -> "")
  | [] -> ""

let run_query t ac ~advanced =
  match ac.editor, Editor_state.editing () with
  | Some _, Some editing when ac_current ac ->
      let buuid = editing.Editor_state.uuid in
      Outliner_ops.cancel_pending_save ();
      close_ac t;
      let model = editing.Editor_state.model in
      let first = max 0 (min ac.tpos (S.length model.Edit_model.source)) in
      let trigger_last = max first (min (fst (Editor_actions.sel_span_of model))
        (S.length model.source)) in
      let paired_slash = Option.fold ~none:false ~some:(fun snapshot ->
        let initial = snapshot.Editor_state.model in
        match Edit_model.selection_range initial with
        | Some (lo, hi) -> lo = ac.tpos + ac.tlen && hi < S.length initial.source
            && S.get initial.source hi = '/'
        | None -> false) ac.editor in
      let last = if paired_slash && trigger_last < S.length model.source
        && S.get model.source trigger_last = '/' then trigger_last + 1 else trigger_last in
      let cleared_model = Edit_model.splice model first last "" in
      let title = String.trim cleared_model.Edit_model.source in
      let query_title = String.trim (Option.value ac.replaced_source ~default:title) in
      let conversion_buffer = ref editing.buffer in
      let editor_current () = ac_current ac && match Editor_state.editing () with
        | Some current -> current.buffer = !conversion_buffer
        | None -> false in
      if advanced then begin
        Editor_actions.update_model buuid (fun _ -> Edit_model.set_source cleared_model title);
        conversion_buffer := title
      end;
      let context = Runtime.model () in
      let repo_v = repo () in
      let fetch_query_uuid () =
        Runtime.invoke2 "thread-api/get-blocks" (Wire.String repo_v)
          (Wire.Array
             [ Wire.Map
                 [ (Wire.Keyword "id", Wire.Uuid buuid)
                 ; ( Wire.Keyword "opts"
                   , Wire.Map
                       [ (Wire.Keyword "children?", Wire.Bool true)
                       ; ( Wire.Keyword "include-property-block?"
                         , Wire.Bool true ) ] ) ] ])
      in
      let ensure_query_prop () =
        Outliner_ops.op "create-property-text-block"
          [ Wire.Uuid buuid
          ; Wire.Keyword "logseq.property/query"
          ; Wire.String ""
          ; Wire.Map
              [ (Wire.Keyword "set-block-property?", Wire.Bool true) ] ]
      in
      ignore
        ((let* sop = Outliner_ops.save_block_parsed buuid title in
          let* _ =
            Outliner_ops.apply
              (if advanced then
                 [ sop
                 ; Outliner_ops.set_block_property buuid "block/tags"
                     (Wire.Keyword "logseq.class/Query")
                 ; ensure_query_prop () ]
               else [ sop; ensure_query_prop () ])
          in
          let* w = fetch_query_uuid () in
          let quuid = query_property_uuid w in
          if quuid = "" then failwith "Query property was not created";
          let* () = if advanced then
            (* keep host title; query child stays empty code block *)
            Outliner_ops.apply_parsed
              ~rest:
                [ Outliner_ops.set_block_property quuid
                    "logseq.property.node/display-type"
                    (Wire.Keyword "code")
                ; Outliner_ops.set_block_property quuid
                    "logseq.property.code/lang" (Wire.String "clojure") ]
              [ (quuid, "") ]
          else
            let* query = Outliner_ops.save_query_source ~advanced:false quuid query_title in
            let* host = Outliner_ops.save_block_parsed buuid "" in
            let* _ = Outliner_ops.apply_result_for context
              [ query; host; Outliner_ops.set_block_property buuid "block/tags"
                  (Wire.Keyword "logseq.class/Query") ] in
            Js.Promise.resolve () in
          if editor_current () then begin
            Editor_actions.last_edit_uuid := Some buuid;
            Editor_actions.cancel_pending_focus ();
            Editor_sink.invalidate buuid;
            Editor_state.clear_editor_start_pos ();
            Editor_state.retire_title_override buuid !conversion_buffer;
            Editor_state.set (fun st -> {st with Editor_state.editing = None});
            Editor_state.notify_edit_exit ~scope:editing.scope buuid
          end;
          Js.Promise.resolve ())
        |> Views_db.catch_quiet ~on_error:(fun () ->
          if editor_current () then begin
            if advanced then
              Editor_actions.update_model buuid (fun _ -> model);
            Outliner_ops.schedule_save buuid editing.buffer;
            Editor_sink.focus_input buuid
          end))
  | _ -> ()

exception Unsupported_configured_input

let configured_blank units text =
  let rec blank index =
    index = S.length text ||
    let cp = Edit_model.decode_cp units text index in
    whitespace cp
    && blank (index + Edit_model.cp_len units text index) in
  blank 0

let configured_cjk cp =
  (cp >= 0x3040 && cp <= 0x30FF) || (cp >= 0x3400 && cp <= 0x4DBF)
  || (cp >= 0x4E00 && cp <= 0x9FFF) || (cp >= 0xF900 && cp <= 0xFAFF)
  || (cp >= 0xFF66 && cp <= 0xFF9F)

let configured_has_cjk units text =
  let rec has index =
    index < S.length text
    && (configured_cjk (Edit_model.decode_cp units text index)
        || has (index + Edit_model.cp_len units text index)) in
  has 0

let configured_concat ~units left right =
  let horizontal = function ' ' | '\t' | '\r' -> true | _ -> false in
  let end_ = ref (S.length left) and start = ref 0 in
  while !end_ > 0 && horizontal left.[!end_ - 1] do decr end_ done;
  while !start < S.length right && horizontal right.[!start] do incr start done;
  let left = S.sub left 0 !end_ in
  left ^ (if configured_blank units left || left.[S.length left - 1] = '\n' then "" else " ")
    ^ S.sub right !start (S.length right - !start)

let configured_last_index text pattern =
  if pattern = "" then Some (S.length text) else
  let rec find start found = match Str_util.index_from text start pattern with
    | None -> found
    | Some index -> find (index + 1) (Some index) in
  find 0 None

let configured_input ?(backward_pos = 0) ?(last_pattern = Some "/")
    ?end_pattern ?backward_truncate_number ?(only_breakline = false)
    ?(block_input = false) ?(at_block_start = false) ?(page_ref = false)
    value (model : Edit_model.t) =
  let text =
    if block_input && not at_block_start && model.caret > 0
       && model.source.[model.caret - 1] <> '\n'
    then "\n" ^ value else value in
  let rewind ?(truncate = false) text count =
    match model.units with
    | Edit_model.U16 -> max 0 (S.length text - count)
    | Edit_model.Bytes ->
        let rec back pos count =
          if count <= 0 || pos = 0 then pos else
          let prev = Edit_model.prev_cp model.units text pos in
          let width = if Edit_model.decode_cp model.units text prev > 0xFFFF then 2 else 1 in
          if truncate && count < width then raise Unsupported_configured_input;
          back prev (count - width) in
        back (S.length text) count in
  let pos = match end_pattern with
    | None -> model.caret
    | Some pattern ->
        Option.value (Str_util.index_from model.source model.caret pattern)
          ~default:model.caret in
  let last_pattern = if backward_truncate_number = None then last_pattern else None in
  let prefix = S.sub model.source 0 pos in
  let suffix = S.sub model.source pos (S.length model.source - pos) in
  let index = Option.bind last_pattern (configured_last_index prefix) in
  let cjk_adjacent =
    page_ref && configured_has_cjk model.units text
    && ((prefix <> "" && configured_cjk (Edit_model.decode_cp model.units prefix
           (Edit_model.prev_cp model.units prefix (S.length prefix))))
        || (suffix <> "" && configured_cjk (Edit_model.decode_cp model.units suffix 0))) in
  let space = match last_pattern with
    | None -> false
    | Some pattern ->
        not (cjk_adjacent || Str_util.starts_with pattern "::" || Str_util.ends_with pattern "::"
             || Str_util.starts_with pattern "#[[" || Str_util.starts_with pattern "```"
             || Option.fold ~none:false ~some:(fun index ->
                  let before = S.sub prefix 0 index in
                  (Str_util.ends_with before "("
                   && Str_util.starts_with pattern "[[")
                  || (Str_util.ends_with before "#" && Str_util.starts_with pattern "[[")) index) in
  let concat left right = if space then configured_concat ~units:model.units left right else left ^ right in
  let prefix = match backward_truncate_number with
    | Some 0 -> prefix
    | Some count -> S.sub prefix 0 (rewind ~truncate:true prefix count) ^ text
    | None ->
        (match last_pattern, index with
         | None, _ -> prefix ^ text
         | Some pattern, _ when configured_blank model.units pattern -> concat prefix text
         | Some _, Some index -> concat (S.sub prefix 0 index) text
         | Some _, None -> prefix) in
  let suffix =
    if only_breakline && Str_util.starts_with suffix "\n" then
      S.sub suffix 1 (S.length suffix - 1)
    else suffix in
  let source = if configured_blank model.units suffix then prefix else concat prefix suffix in
  let pos = rewind prefix backward_pos in
  if not (configured_blank model.units text) && configured_blank model.units source then model else
    Edit_model.select (Edit_model.splice model 0 (S.length model.source) source)
      ~anchor:pos ~focus:pos

let configured_steps ?(at_block_start = false) output =
  let move direction count model =
    let rec loop count model = if count <= 0 then model else
      loop (count - 1) (Edit_model.move model direction ~extend:false) in
    loop count model in
  let input text fields =
    let supported = List.for_all (function
      | Wire.Keyword ("backward-pos" | "backward-truncate-number"), Wire.Int n -> n >= 0
      | Wire.Keyword "last-pattern", (Wire.String _ | Wire.Keyword "skip-check")
      | Wire.Keyword "end-pattern", Wire.String _
      | Wire.Keyword "only-breakline?", Wire.Bool _
      | Wire.Keyword ("type" | "command"), _
      | Wire.Keyword ("backward-pos" | "backward-truncate-number" | "last-pattern"
                      | "end-pattern" | "only-breakline?"), Wire.Nil -> true
      | _ -> false) fields in
    if not supported then None else
    let options = Wire.Map fields in
    let integer key = match Wire.get options key with
      | Some (Wire.Int n) -> Some n | _ -> None in
    let last_pattern = match Wire.get options "last-pattern" with
      | Some (Wire.Keyword "skip-check") -> None
      | Some (Wire.String pattern) -> Some pattern
      | _ -> Some "/" in
    let end_pattern = match Wire.get options "end-pattern" with
      | Some (Wire.String pattern) -> Some pattern | _ -> None in
    Some (configured_input ~last_pattern ?end_pattern
      ?backward_pos:(integer "backward-pos")
      ?backward_truncate_number:(integer "backward-truncate-number")
      ~at_block_start
      ~block_input:(match Wire.get options "type" with
        | Some (Wire.String ("block" | "properties")) -> true | _ -> false)
      ~page_ref:(Wire.get options "command" = Some (Wire.Keyword "page-ref"))
      ~only_breakline:(Wire.get options "only-breakline?" = Some (Wire.Bool true)) text) in
  let step = function
    | Wire.Array [Wire.Keyword "editor/input"; Wire.String text]
    | Wire.Array [Wire.Keyword "editor/input"; Wire.String text; Wire.Nil] ->
        Some (configured_input text)
    | Wire.Array [Wire.Keyword "editor/input"; Wire.String text; Wire.Map fields] ->
        input text fields
    | Wire.Array [Wire.Keyword "editor/replace-block"; Wire.String text] ->
        Some (fun (model : Edit_model.t) ->
          Edit_model.select (Edit_model.splice model 0 (S.length model.source) text)
            ~anchor:(S.length text) ~focus:(S.length text))
    | Wire.Array [Wire.Keyword "editor/cursor-back"; Wire.Int count] when count >= 0 ->
        Some (move Edit_model.Left count)
    | Wire.Array [Wire.Keyword "editor/cursor-forward"; Wire.Int count] when count >= 0 ->
        Some (move Edit_model.Right count)
    | Wire.Array [Wire.Keyword "editor/move-cursor-to-end"] ->
        Some (move Edit_model.Doc_end 1)
    | Wire.Array [Wire.Keyword "editor/clear-current-slash"]
    | Wire.Array [Wire.Keyword "editor/clear-current-slash"; Wire.Bool false]
    | Wire.Array [Wire.Keyword "editor/clear-current-slash"; Wire.Nil] ->
        Some (fun (model : Edit_model.t) ->
          let prefix = S.sub model.source 0 model.caret in
          match S.rindex_opt prefix '/' with
          | None -> model
          | Some index -> Edit_model.select (Edit_model.splice model index model.caret "")
              ~anchor:index ~focus:index)
    | Wire.Array [Wire.Keyword "editor/clear-current-slash"; Wire.Bool true] ->
        Some (fun (model : Edit_model.t) ->
          let prefix = S.sub model.source 0 model.caret in
          match S.rindex_opt prefix '/' with
          | None -> model
          | Some index ->
              let prefix = configured_concat ~units:model.units (S.sub prefix 0 index) "" in
              let suffix = S.sub model.source model.caret (S.length model.source - model.caret) in
              Edit_model.select (Edit_model.splice model 0 (S.length model.source) (prefix ^ suffix))
                ~anchor:(S.length prefix) ~focus:(S.length prefix))
    | _ -> None in
  match output with
  | Wire.String text -> Some [configured_input text]
  | Wire.Array steps ->
      List.fold_right (fun value result -> match step value, result with
        | Some step, Some steps -> Some (step :: steps)
        | _ -> None) steps (Some [])
  | _ -> None

type configured_effect =
  | Configured_property of Wire.t * Wire.t
  | Configured_nested_property of Wire.t * Wire.t * Wire.t
  | Configured_closed_value of string * Wire.t
  | Configured_heading of Wire.t
  | Configured_own_list of bool
  | Configured_children_list

type configured_ui =
  | Configured_new_property of string option
  | Configured_date_picker
  | Configured_link_form of bool

type configured_checkpoint =
  { configured_uuid : string
  ; configured_caret : int
  ; configured_editor : Editor_state.editing
  ; configured_repo : string
  ; configured_route : Model.route
  ; configured_input_seq : int
  ; configured_popup_session : int ref
  ; configured_popup_generation : int
  ; configured_lease : unit -> bool
  }

let configured_checkpoint_current checkpoint =
  checkpoint.configured_lease ()
  && checkpoint.configured_repo = Runtime.repo ()
  && checkpoint.configured_route = Runtime.route ()
  && checkpoint.configured_input_seq = !Editor_state.edit_input_seq
  && checkpoint.configured_popup_generation = !(checkpoint.configured_popup_session)
  && match Editor_state.editing () with
     | Some live ->
         let before = checkpoint.configured_editor in
         live.uuid = checkpoint.configured_uuid && live.epoch == before.epoch
         && live.scope = before.scope && live.model.source = before.model.source
         && live.buffer = before.buffer
         && live.model.caret = checkpoint.configured_caret
         && live.model.anchor = before.model.anchor
         && not (Edit_model.composing live.model)
     | None -> false

type configured_ui_entry =
  configured_checkpoint -> current:(unit -> bool) -> configured_ui -> bool

let configured_ui_entry : configured_ui_entry option ref = ref None
let install_configured_ui entry = configured_ui_entry := Some entry

type configured_terminal =
  | Configured_search of ac_kind
  | Configured_exit
  | Configured_ui of configured_ui

type configured_step =
  | Configured_models of (Edit_model.t -> Edit_model.t) list
  | Configured_effect of configured_effect
  | Configured_terminal of configured_terminal

let configured_link_form = function
  | Wire.Array [Wire.Map url; Wire.Map label] ->
      let first = Wire.Map url and second = Wire.Map label in
      let command = Wire.get first "command" in
      let fields expected_id expected_placeholder fields =
        List.for_all (function
          | Wire.Keyword "command", value -> Some value = command
          | Wire.Keyword "id", Wire.Keyword id -> id = expected_id
          | Wire.Keyword "placeholder", Wire.String text -> text = U.t expected_placeholder
          | Wire.Keyword "auto-focus", Wire.Bool value -> value = (expected_id = "link")
          | _ -> false) fields in
      if Wire.get first "id" <> Some (Wire.kw "link")
         || Wire.get second "id" <> Some (Wire.kw "label")
         || Wire.get second "command" <> command
         || Wire.get first "placeholder" <> Some (Wire.String (U.t "ui/link"))
         || Wire.get second "placeholder" <> Some (Wire.String (U.t "ui/label"))
         || Wire.get first "auto-focus" <> Some (Wire.Bool true)
         || not (fields "link" "ui/link" url && fields "label" "ui/label" label)
      then None else
      (match command with
       | Some (Wire.Keyword "link") -> Some (Configured_link_form false)
       | Some (Wire.Keyword "image-link") -> Some (Configured_link_form true)
       | _ -> None)
  | _ -> None

let configured_property_ref = function
  | Wire.Keyword ident ->
      (match S.index_opt ident '/' with
       | Some index -> index > 0 && index < S.length ident - 1
       | None -> false)
  | Wire.Int id -> id > 0
  | _ -> false

let configured_program ?command_document ?(at_block_start = false) output =
  let step value =
    match configured_steps ~at_block_start (Wire.Array [value]) with
    | Some models -> Some (Configured_models models)
    | None ->
      let terminal action = Some (Configured_terminal action) in
      match value with
      | Wire.Array [Wire.Keyword "editor/replace-range"; Wire.Int from; Wire.Int to_; Wire.String text] ->
          Option.bind command_document (fun document ->
            let model = Lazy.force document in
            match Edit_model.offset_of_utf16 model from, Edit_model.offset_of_utf16 model to_ with
            | Some lo, Some hi when lo <= hi
                && Edit_model.snap_ref model lo ~forward:false = lo
                && Edit_model.snap_ref model hi ~forward:true = hi ->
                (* The view last saw the physical slash text. The splice's
                   dirty span only describes the second of the two edits. *)
                let edited = Edit_model.splice model lo hi text in
                Some (Configured_models [(fun _ -> {edited with dirty = None})])
            | _ -> None)
      | Wire.Array [Wire.Keyword "editor/exit"] -> terminal Configured_exit
      | Wire.Array [Wire.Keyword "editor/search-page"] -> terminal (Configured_search Page_ref)
      | Wire.Array [Wire.Keyword "editor/search-page-hashtag"] -> terminal (Configured_search Tag_search)
      | Wire.Array [Wire.Keyword "editor/search-block"; Wire.Keyword "embed"] ->
          terminal (Configured_search Embed_ref)
      | Wire.Array [Wire.Keyword "editor/new-property"] ->
          terminal (Configured_ui (Configured_new_property None))
      | Wire.Array [Wire.Keyword "editor/set-scheduled"] ->
          terminal (Configured_ui (Configured_new_property (Some "logseq.property/scheduled")))
      | Wire.Array [Wire.Keyword "editor/set-deadline"] ->
          terminal (Configured_ui (Configured_new_property (Some "logseq.property/deadline")))
      | Wire.Array [Wire.Keyword "editor/show-date-picker"]
      | Wire.Array [Wire.Keyword "editor/show-date-picker"; Wire.Nil] ->
          terminal (Configured_ui Configured_date_picker)
      | Wire.Array [Wire.Keyword "editor/show-input"; options] ->
          Option.map (fun action -> Configured_terminal (Configured_ui action))
            (configured_link_form options)
      | _ ->
        Option.map (fun action -> Configured_effect action) (match value with
          | Wire.Array [Wire.Keyword "editor/toggle-own-number-list"] ->
              Some (Configured_own_list true)
          | Wire.Array [Wire.Keyword "editor/remove-own-number-list"] ->
              Some (Configured_own_list false)
          | Wire.Array [Wire.Keyword "editor/toggle-children-number-list"] ->
              Some Configured_children_list
          | Wire.Array [Wire.Keyword "editor/set-status"; value] ->
              Some (Configured_closed_value ("logseq.property/status", value))
          | Wire.Array [Wire.Keyword "editor/set-priority"; Wire.Nil] ->
              Some (Configured_property (Wire.kw "logseq.property/priority",
                Wire.kw "logseq.property/empty-placeholder"))
          | Wire.Array [Wire.Keyword "editor/set-priority"; value] ->
              Some (Configured_closed_value ("logseq.property/priority", value))
          | Wire.Array [Wire.Keyword "editor/set-heading"; (Wire.Nil | Wire.Int _ as value)] ->
              Some (Configured_heading value)
          | Wire.Array [Wire.Keyword "editor/set-property"; ident; value]
            when configured_property_ref ident ->
              Some (Configured_property (ident, value))
          | Wire.Array [Wire.Keyword "editor/set-property-on-block-property";
              parent; ident; value]
            when configured_property_ref parent && configured_property_ref ident ->
              Some (Configured_nested_property (parent, ident, value))
          | _ -> None)
  in
  match output with
  | Wire.String _ -> Option.map (fun models -> [Configured_models models])
      (configured_steps ~at_block_start output)
  | Wire.Array values ->
      List.fold_right (fun value result -> match step value, result with
        | Some (Configured_terminal _), Some (_ :: _) -> None
        | Some step, Some steps -> Some (step :: steps)
        | _ -> None) values (Some [])
  | _ -> None

let configured_pull ~current ~repo query target =
  if not (current ()) then Js.Promise.resolve None else
  let* entity = Runtime.invoke "thread-api/pull" [Wire.String repo; query; target] in
  Js.Promise.resolve (if current () then Some entity else None)

let configured_property_ident ~current ~repo = function
  | Wire.Keyword ident -> Js.Promise.resolve (if current () then Some ident else None)
  | Wire.Int id ->
      let* entity = configured_pull ~current ~repo
          (Wire.Array [Wire.kw "db/ident"]) (Wire.Int id) in
      (match entity with
       | None -> Js.Promise.resolve None
       | Some entity ->
           match Properties_data.getk (Properties_data.untag entity) "db/ident" with
           | Some ident -> Js.Promise.resolve (Some ident)
           | None -> invalid_arg "Configured command property has no db/ident")
  | _ -> invalid_arg "Invalid configured command property reference"

let configured_effect_ops ~current ~repo uuid action =
  let ( let*? ) pending next =
    let* value = pending in
    match value with None -> Js.Promise.resolve None | Some value -> next value in
  if not (current ()) then Js.Promise.resolve None else
  match action with
  | Configured_own_list toggle ->
      let ordered = match Editor_state.find uuid with
        | Some block -> block.Model.block_order_list = Some "number" | None -> false in
      Js.Promise.resolve (Some (if not toggle && not ordered then [] else [if ordered then
        Outliner_ops.remove_block_property uuid "logseq.property/order-list-type"
      else Outliner_ops.set_block_property uuid "logseq.property/order-list-type"
        (Wire.String "number")]))
  | Configured_children_list ->
      let* wire = Runtime.invoke2 "thread-api/get-block-immediate-children"
          (Wire.String repo) (Wire.Uuid uuid) in
      if not (current ()) then Js.Promise.resolve None else
      let children = match wire with
        | Wire.Array children | Wire.List children -> children
        | _ -> invalid_arg "Invalid configured child list response" in
      let ordered = List.for_all (fun child ->
        Decode.order_list_type_of_wire child = Some "number") children in
      let ops = List.map (fun child ->
        let target = match Wire.map_get_uuid child "block/uuid" with
          | Some uuid -> uuid
          | None -> invalid_arg "Configured child list target has no block/uuid" in
        if ordered then Outliner_ops.remove_block_property target "logseq.property/order-list-type"
        else Outliner_ops.set_block_property target "logseq.property/order-list-type" (Wire.String "number")) children in
      Js.Promise.resolve (Some ops)
  | Configured_property (property, value) ->
      let*? ident = configured_property_ident ~current ~repo property in
      Js.Promise.resolve (Some [Outliner_ops.set_block_property uuid ident value])
  | Configured_heading Wire.Nil ->
      Js.Promise.resolve (Some [Outliner_ops.remove_block_property uuid "logseq.property/heading"])
  | Configured_heading value ->
      Js.Promise.resolve (Some [Outliner_ops.set_block_property uuid "logseq.property/heading" value])
  | Configured_closed_value (ident, value) ->
      let* values = Properties_data.closed_values (Wire.kw ident) in
      if not (current ()) then Js.Promise.resolve None else
      let id = List.find_map (fun entity ->
        let entity = Properties_data.untag entity in
        let content = match Wire.get entity "block/title" with
          | Some Wire.Nil | None -> Wire.get entity "logseq.property/value"
          | content -> content in
        if content = Some value then Properties_data.geti entity "db/id" else None)
          (Wire.elems values) in
      (match id with
       | Some id -> Js.Promise.resolve (Some
           [Outliner_ops.batch_set_property [uuid] ident (Wire.Int id) ~entity_id:true])
       | None ->
           Ui_services.log_error ("No entity found for configured closed value", value);
           Js.Promise.resolve (Some []))
  | Configured_nested_property (parent, property, value) ->
      let*? parent = configured_property_ident ~current ~repo parent in
      let*? ident = configured_property_ident ~current ~repo property in
      let*? entity = configured_pull ~current ~repo
          (Wire.Array [Wire.Map [Wire.kw parent, Wire.Array [Wire.kw "block/uuid"]]])
          (Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]) in
      (match Wire.get (Properties_data.untag entity) parent with
       | None | Some Wire.Nil -> Js.Promise.resolve (Some [])
       | Some target ->
           match Properties_data.entity_uuid_of target with
           | Some target -> Js.Promise.resolve (Some
               [Outliner_ops.set_block_property target ident value])
           | None -> invalid_arg "Configured block property has no block/uuid")

let apply_configured_models uuid steps =
  match Editor_actions.edit_model uuid with
  | None -> None
  | Some before ->
      let model = List.fold_left (fun model step -> step model) before steps in
      Editor_actions.update_model uuid (fun _ -> model);
      if before.Edit_model.source <> model.Edit_model.source then
        Outliner_ops.schedule_save uuid model.Edit_model.source;
      Some model

let open_configured_search t checkpoint kind =
  let model = checkpoint.configured_editor.model in
  let caret = checkpoint.configured_caret in
  if Option.fold ~none:false ~some:(( <> ) caret) model.anchor then false else
  let trigger = trigger_text_of_kind kind in
  let length = S.length trigger in
  let prefix = S.sub model.source 0 caret in
  let start = if length = 0 then Some caret else
    Option.bind (S.rindex_opt prefix (S.get trigger (length - 1))) (fun index ->
      let start = index - length + 1 in
      if start >= 0 && S.sub prefix start length = trigger then Some start else None) in
  match start with
  | None -> false
  | Some start ->
      let query = S.sub prefix (start + length) (caret - start - length) in
      if query_closed_kind kind query
      then false else begin
        open_ac ~tpos:start ~autopair:false ~query t kind;
        Option.is_some (get t).ac
      end

let prepare_configured ?(lease = fun () -> true) t ac =
  match Editor_state.editing (), Runtime.capture_reload_origin () with
  | Some editor, Some origin when editor.uuid = ac.auuid
      && (match ac.editor with
          | Some captured -> captured.epoch == editor.epoch && captured.scope = editor.scope
              && captured.uuid = editor.uuid
          | None -> false) ->
      let context = Runtime.model () in
      let owner = Outliner_ops.refresh_owner origin in
      let input_seq = !Editor_state.edit_input_seq in
      let expected = ref editor.model in
      close_ac t;
      let session = !(t.session) in
      let current () =
        lease () && session = !(t.session) && input_seq = !Editor_state.edit_input_seq
        && Outliner_ops.refresh_current ~owner context
        && match Editor_state.editing () with
           | Some live -> live.epoch == editor.epoch && live.uuid = editor.uuid
               && live.scope = editor.scope && live.model.source = (!expected).source
               && live.buffer = (!expected).source
               && live.model.caret = (!expected).caret && live.model.anchor = (!expected).anchor
               && not (Edit_model.composing live.model)
           | None -> false
      in
      let execute ~unsupported steps =
      let rec run = function
        | _ when not (current ()) -> Js.Promise.resolve ()
        | [] -> Editor_sink.focus_input ac.auuid; Js.Promise.resolve ()
        | [Configured_terminal action] ->
            let editor = Option.get (Editor_state.editing ()) in
            let checkpoint =
              {configured_uuid=ac.auuid; configured_caret=editor.model.caret;
               configured_editor=editor; configured_repo=origin.reload_repo;
               configured_route=origin.reload_route; configured_input_seq=input_seq;
               configured_popup_session=t.session; configured_popup_generation=session;
               configured_lease=current} in
            (match action with
             | Configured_exit -> Editor_actions.exit_edit ~select:false
             | Configured_search kind ->
                 if not (open_configured_search t checkpoint kind) then unsupported ()
             | Configured_ui action ->
                 match !configured_ui_entry with
                 | Some entry -> if not (entry checkpoint ~current action) then unsupported ()
                 | None -> invalid_arg "Configured UI entries are not installed");
            Js.Promise.resolve ()
        | Configured_terminal _ :: _ ->
            invalid_arg "Configured terminal action escaped structural validation"
        | Configured_models models :: rest ->
            let rec gather models = function
              | Configured_models next :: rest -> gather (next :: models) rest
              | rest -> List.concat (List.rev models), rest in
            let models, rest = gather [models] rest in
            (try
               Option.iter (fun model -> expected := model)
                 (apply_configured_models ac.auuid models);
               run rest
             with Unsupported_configured_input -> unsupported (); Js.Promise.resolve ())
        | Configured_effect action :: rest ->
            let* ops = configured_effect_ops ~current ~repo:origin.reload_repo ac.auuid action in
            if not (current ()) then Js.Promise.resolve () else
            match ops with
            | None -> Js.Promise.resolve ()
            | Some [] -> run rest
            | Some ops ->
                let* result = Outliner_ops.apply_result_for ~current context ops in
                if not (current ()) || Option.is_none result then Js.Promise.resolve () else
                let* () = Outliner_ops.refresh_via_delta ~owner result in
                let* () = Outliner_ops.require_refresh_success owner in
                if current () then
                  Properties_state.refresh_entity ac.auuid;
                run rest
      in
      Editor_sink.focus_input ac.auuid;
      run steps in
      Some (current, execute)
  | _ -> None

let run_configured t ac ~unsupported steps =
  match prepare_configured t ac with
  | None -> Js.Promise.resolve ()
  | Some (_, execute) -> execute ~unsupported steps

type command_ticket =
  { ticket_current : unit -> bool
  ; ticket_execute : unsupported:(unit -> unit) -> configured_step list -> unit Js.Promise.t
  ; ticket_services : Plugin_broker.services
  ; ticket_reads : Plugin_broker.read_services
  ; ticket_writes : Plugin_broker.write_services
  ; ticket_handle : Plugin_protocol.command_handle
  ; ticket_at_start : bool
  ; ticket_document : Edit_model.t Lazy.t
  ; mutable ticket_consumed : bool
  }

let prepare_command t ac handle =
  if not (Plugin_host.command_current handle) then Error Plugin_protocol.Cancelled
  else if not (ac_current ac) ||
    not (match (get t).ac with Some live -> live == ac | None -> false)
  then Error Plugin_protocol.Stale_context
  else match Editor_state.editing () with
  | Some editor when not (Edit_model.composing editor.model)
      && Option.fold ~none:true ~some:(( = ) editor.model.caret) editor.model.anchor ->
      let lease () = Plugin_host.command_current handle in
      (match prepare_configured ~lease t ac with
      | None -> Error Plugin_protocol.Stale_context
      | Some (current, execute) ->
          (* Reserve the physical trigger in place until a validated program
             applies. Reads expose the logical document with that menu input
             removed, while the configured editor transaction still replaces
             the physical trigger atomically after validation. *)
          let logical_text text =
            let n = S.length text in
            let tpos = max 0 (min ac.tpos n) in
            let pos = max tpos (min editor.model.caret n) in
            S.sub text 0 tpos ^ S.sub text pos (n - pos)
          in
          let editing_transform text = Some (logical_text text) in
          let services, reads, writes = Plugin_read_services.capture_editor_with_editing_transform ~editing_transform
            ~id:(Plugin_protocol.command_plugin handle) in
          let services = {services with Plugin_broker.current =
            (fun () -> current () && services.current ())} in
          Ok {ticket_current=current; ticket_execute=execute;
              ticket_services=services; ticket_reads=reads; ticket_writes=writes; ticket_handle=handle;
              ticket_document=lazy (Edit_model.set_source editor.model (logical_text editor.model.source));
              ticket_at_start=ac.tpos = 0; ticket_consumed=false})
  | Some _ | None -> Error Plugin_protocol.Invalid_request

let execute_command ticket program =
  if ticket.ticket_consumed then Ui_task.resolve (Error Plugin_protocol.Cancelled)
  else begin
    ticket.ticket_consumed <- true;
    if not (ticket.ticket_current ()) then Ui_task.resolve (Error Plugin_protocol.Stale_context)
    else match configured_program ~command_document:ticket.ticket_document
        ~at_block_start:ticket.ticket_at_start (Plugin_configured.output program) with
    | None -> Ui_task.resolve (Error Plugin_protocol.Invalid_request)
    | Some steps ->
        Ui_task.create (fun ~resolve ~reject:_ ->
          let unsupported = ref false in
          ignore (ticket.ticket_execute ~unsupported:(fun () -> unsupported := true) steps
            |> Js.Promise.then_ (fun () ->
              resolve (if !unsupported then Error Plugin_protocol.Unsupported else Ok ());
              Js.Promise.resolve ())
            |> Js.Promise.catch (fun _ ->
              resolve (Error Plugin_protocol.Runtime_failure); Js.Promise.resolve ())))
  end

let invoke_command ticket =
  if ticket.ticket_consumed then Ui_task.resolve (Error Plugin_protocol.Cancelled) else
  let invocation = Plugin_host.invoke_command ~writes:ticket.ticket_writes ticket.ticket_handle
      ticket.ticket_services ticket.ticket_reads in
  let completion = Ui_task.bind invocation (function
    | Error error -> ticket.ticket_consumed <- true; Ui_task.resolve (Error error)
    | Ok program -> execute_command ticket program) in
  Ui_task.create ~cancel:(fun () ->
    ticket.ticket_consumed <- true; Ui_task.cancel invocation; Ui_task.cancel completion)
    (fun ~resolve ~reject ->
      ignore (Ui_task.catch
        (Ui_task.bind completion (fun result -> resolve result; Ui_task.resolve ()))
        (fun error -> reject error; Ui_task.resolve ())))

let run_portable_command t ac handle =
  match prepare_command t ac handle with
  | Error error -> Ui_task.resolve (Error error)
  | Ok ticket -> invoke_command ticket

let apply_item t ac ~meta it =
  let draft_allowed = match it.ai_act with
    | Journal _ | Emit _ | Noop -> true
    | Switch kind -> draft_ac_kind kind
    | _ -> false in
  if not (ac_current ac) || (draft_editing () && not draft_allowed) then close_ac t else
  match it.ai_act with
  | Portable_command handle ->
      ignore (Ui_task.bind (run_portable_command t ac handle) (fun result ->
        (match result with
        | Ok () -> ()
        | Error error -> Toast.error (U.t1 "plugin/remote-error" (Plugin_protocol.error_name error)));
        Ui_task.resolve ()))
  | Configured output ->
      let unsupported () =
        Toast.error (U.t1 "editor.slash/unsupported-configured-command-error" it.ai_label) in
      (match configured_steps ~at_block_start:(ac.tpos = 0) output with
       | None ->
           (match configured_program ~at_block_start:(ac.tpos = 0) output with
            | None -> unsupported ()
            | Some steps -> ignore (run_configured t ac ~unsupported steps))
       | Some steps -> (try
           ignore (apply_configured_models ac.auuid steps);
           close_ac t;
           Editor_sink.focus_input ac.auuid
           with Unsupported_configured_input -> unsupported ()))
  | Switch kind ->
      (* cljs embed-block/page-ref clear the slash trigger before the
         follow-up search opens — mutate the buffer before invalidating
         so insert_text's ac_current check still passes *)
      (match kind with
       | Template_search -> insert_text ac "/" 0
       | Page_ref -> insert_text ac "[[]]" 2
       | Embed_ref -> insert_text ac "" 0
       | _ -> erase_trigger_text ac);
      open_ac ~auuid:ac.auuid ~tpos:ac.tpos ~autopair:false ?replaced_source:ac.replaced_source t kind
  | Embed_target target_id ->
      insert_text ac "" 0;
      close_ac t;
      Editor_actions.insert_embed ~target_id
  | Journal title ->
      if not (draft_editing ()) then Outliner_ops.ensure_journal title;
      insert_text ac ("[[" ^ title ^ "]]") 0;
      close_ac t
  | Insert_emoji id ->
      Option.iter (fun glyph ->
        insert_text ac glyph 0;
        Icon_picker.remember_emoji id) (Emoji_mart.emoji_char id);
      close_ac t
  | Emit (text, back) -> insert_text ac text back; close_ac t
  | Editor_cmd "youtube-timestamp" ->
      (match !(Runtime.video_timestamp) () with
       | Runtime.Playback_time seconds ->
           insert_text ac
             (Printf.sprintf "{{youtube-timestamp %d}}" seconds) 0
       | Runtime.Player_pending | Runtime.No_video ->
           (* Without a ready player there is no timestamp to insert. Keep
              the typed slash command and caret exactly as they were. *)
           Toast.warning (I18n.t "youtube/player-not-ready");
           Editor_sink.focus_input ac.auuid);
      close_ac t
  | Editor_cmd c ->
      let to_ = ac.tpos + ac.tlen + S.length ac.query in
      emit_cmd ~range:(ac.tpos, to_) c [ "block", Json.String ac.auuid ];
      close_ac t
  | Plugin_slash (pid, tag) ->
      (* cljs handle-steps — strip the "/tag" trigger like an Emit ""
         insert, then run each step (editor/input inserts text;
         editor/hook fires the plugin's event) *)
      emit ac.auuid ac.tpos "";
      close_ac t;
      Plugin_host.exec_slash_command
        ~insert:(fun text -> insert_text ac text 0)
        pid tag
  | Run_query advanced -> run_query t ac ~advanced

  | Tag_apply choice -> apply_tag t ac ~existing:(Some choice) ~inline:meta choice.title
  | Tag_create title -> apply_tag t ac ~existing:None ~inline:meta title
  | Template_apply uuid -> apply_template t ac uuid
  | Noop -> close_ac t
;;

let chosen_scroll t chosen =
  let session = !(t.session) in
  ignore
    (Ui_services.timers_timeout
       (fun () ->
         if session = !(t.session)
            && (match (get t).ac with
                | Some ac -> ac.chosen = chosen
                | None -> false)
         then
         match Ui_services.dom_query "#ui__ac-inner" with
         | Some scroller -> (
             match
               Ui_services.dom_query ("#ac-" ^ string_of_int chosen)
             with
             | Some row ->
                 Ui_services.dom_scroll_row_into_view ~scroller ~row
             | None -> ())
         | None -> ())
       0)
;;

(* Visible rows from an earlier query have no indices in the new one. *)
let selectable_ac t =
  match (get t).ac with
  | Some { previous_results = Some _; _ } -> None
  | ac -> ac

let move_chosen t dir =
  match selectable_ac t with
  | Some ac ->
      let n = List.length ac.items in
      if n > 0 then (
        let chosen = (ac.chosen + dir + n) mod n in
        set_ac t (Some { ac with chosen });
        chosen_scroll t chosen)
  | None -> ()
;;

let set_chosen t i =
  match selectable_ac t with
  | Some ac -> set_ac t (Some { ac with chosen = i })
  | None -> ()
;;

let defer_embed t ac complete =
  let model = edit_model ac.auuid in
  t.pending_embed := Some (fun fresh ->
    match model, edit_model fresh.auuid with
    | Some before, Some after when before == after && not (Edit_model.composing after) ->
        complete fresh
    | _ -> ())

let apply_index t i =
  match (get t).ac with
  | Some ({ kind = Embed_ref; previous_results = Some (_, rows); _ } as ac) ->
      (match List.nth_opt rows i with
       | Some { ai_act = Embed_target id; _ } ->
           (* The clicked node can move or disappear in the new results. *)
           defer_embed t ac (fun fresh ->
             List.find_opt (fun it -> it.ai_act = Embed_target id) fresh.items
             |> Option.iter (apply_item t fresh ~meta:false))
       | _ -> ())
  | Some { previous_results = Some _; _ } -> ()
  | Some ac ->
      Option.iter (fun it -> apply_item t ac ~meta:false it)
        (List.nth_opt ac.items i)
  | None -> ()
;;

(* Only the bracketed reference has closing delimiters to skip. *)
let ac_on_enter t ac =
  match ac.kind with
  | Page_ref ->
      let pos = fst (Editor_actions.sel_span ac.auuid) in
      Editor_actions.set_caret ac.auuid (pos + 2);
      close_ac t
  | Embed_ref | Template_search -> close_ac t
  | Slash | Tag_search | Emoji_search -> ()
;;

(* true if the keydown was consumed by the open popup *)
(* cljs closes the mention/search popup on keyup once the caret is no
   longer wrapped by its trigger pair (close-autocomplete-if-outside).
   Our editor `]`/`)` autopair-overtype skips the caret past the ghost
   bracket without a buffer change, so no event reaches
   on_buffer_change — check the same close condition on leftover keys:
   the model caret moved before the trigger, or the buffer shows a
   completed closer in the query *)
let ac_position_closed ac =
  match edit_model ac.auuid with
  | None -> true
  | Some m when Option.is_some ac.title_editor -> not (title_tag_matches ac m.source)
  | Some m ->
      let pos = fst (Editor_actions.sel_span_of m) in
      let v = m.Edit_model.source in
      let qend = pos - ac.tpos - ac.tlen in
      qend < 0 || qend > S.length v
      || query_closed ac (S.sub v (ac.tpos + ac.tlen) qend)
;;

let dismiss_ac t =
  (* A literal # cannot be saved in a page title. *)
  (match (get t).ac with
   | Some ({ title_editor = Some _; _ } as ac)
     when ac_current ac && not (ac_position_closed ac) ->
       insert_text ac "" 0;
       trim_page_title_after_cancel ac
   | _ -> ());
  close_ac t

(* true if the keydown was consumed by the open popup *)
let ac_keydown t ev =
  if ev.Ui_services.composing then false
  else match (get t).ac with
  | None -> false
  | Some ac when Option.fold ~none:false ~some:Edit_model.composing
      (edit_model ac.auuid) -> false
  | Some ac ->
      (* the ac outlives its editor sink on remount — Enter/Tab reach
         apply_chosen before the position check could close it, eating
         the key forever; once the editing session it opened on is gone
         the popup is dead, so close it and let the key through *)
      if not (ac_has_editor ac) then (
        close_ac t;
        false)
      else if emoji_without_choices ac then
        (match ev.Ui_services.key with
         | Some "Escape" -> close_ac t; ac_visible (Some ac)
         | Some ("Enter" | "ArrowUp" | "ArrowDown" | "Tab") -> close_ac t; false
         | _ -> false)
      else (
        match Keymap_data.match_event ~editing:true ac_keys
            ~ids:["auto-complete/next"; "auto-complete/prev"; "auto-complete/complete";
              "auto-complete/meta-complete"; "auto-complete/shift-complete"] ev with
        | Keymap_data.Command "auto-complete/next" -> move_chosen t 1; true
        | Keymap_data.Command "auto-complete/prev" -> move_chosen t (-1); true
        (* cljs enter/meta-complete/shift-complete: apply the chosen
           item — mod+enter inlines a tag — or the kind's on-enter when
           no item matched. shift+enter shares enter: no AC supplies
           on-shift-chosen. Tab is not an ac binding; master's active
           editor action leaves browser focus traversal intact. *)
        | Keymap_data.Command command ->
            let complete ac =
              match List.nth_opt ac.items ac.chosen with
              | Some it -> apply_item t ac ~meta:(command = "auto-complete/meta-complete") it
              | None -> ac_on_enter t ac
            in
            if ac.kind = Embed_ref && Option.is_some ac.previous_results then
              defer_embed t ac complete
            else complete ac;
            true
        | Keymap_data.Prefix -> true
        | Keymap_data.No_match when ev.Ui_services.key = Some "Escape" ->
            (* cljs: Escape only dismisses the popup — the block stays
               in edit mode (the editor's own Escape exits editing on
               the next press) *)
            dismiss_ac t;
            true
        | _ ->
            (if ac_position_closed ac then close_ac t);
            false)
;;

let ac_mousemove t (el : Ui_services.el) =
  match el.Ui_services.attr "id" with
  | Some id
    when S.length id > 3 && S.sub id 0 3 = "ac-" -> (
      match int_of_string_opt (S.sub id 3 (S.length id - 3)) with
      | Some i -> set_chosen t i
      | None -> ())
  | _ -> ()
;;

(* ---- context menu ---- *)

let colors = [ "yellow"; "red"; "pink"; "green"; "blue"; "purple"; "gray" ]

(* color name -> hex; the LUI swatch row and the native spec share the
   table so both paint identical dots *)
let color_hex = function
  | "yellow" -> "#eab308"
  | "red" -> "#ef4444"
  | "pink" -> "#ec4899"
  | "green" -> "#22c55e"
  | "blue" -> "#3b82f6"
  | "purple" -> "#a855f7"
  | _ -> "#6b7280"

(* mod keycap: ⌘ on macOS, Ctrl elsewhere — mirrors tag_entries and
   cljs decorate-binding/print-shortcut-key *)
let mod_cap () =
  if Ui_services.env_is_mac () then {js|⌘|js} else "Ctrl"

(* mirrors content.cljs block-context-menu-content. Shortcut caps match
   shortcut utils decorate-binding/print-shortcut-key output *)
let block_entries ~show_file_in_folder ~delete_label =
  let mod_ = mod_cap () in
  [ Ci_colors; Ci_headings; Ci_sep
  ; Ci_item (U.t "block.comments/add-comment", None, "add-comment")
  ; Ci_sub (U.t "command.editor/add-reaction", Sub_picker Picker_emoji)
  ; Ci_sub (U.t "context-menu/set-icon", Sub_picker Picker_icon)
  ; Ci_sep
  ; Ci_item (U.t "block/copy-ref", None, "copy-ref")
  ]
  @ (if Ui_services.env_native_block_controls () then
       [Ci_item (U.t "block/copy-url", None, "copy-block-url")]
     else [])
  @ (if show_file_in_folder then
       [Ci_item (U.t "asset/show-file-in-folder", None, "show-file-in-folder")]
     else [])
  @ [
    Ci_item (U.t "export/copy-or-export-as", None, "copy-export-as")
  ; Ci_item (U.t "editor/cut", Some ("meta+x", [ mod_; "X" ]), "cut")
  ; Ci_item (delete_label, Some ("delete", [ "Delete" ]), "delete")
  ; Ci_sep
  ; Ci_item (U.t "context-menu/make-a-flashcard", None, "make-flashcard")
  ; Ci_item (U.t "context-menu/toggle-number-list", None, "toggle-numbered-list")
  ; Ci_sep
  ; Ci_item (U.t "editor/expand-block-children", Some ("meta+down", [ mod_; {js|↓|js} ]), "expand-children")
  ; Ci_item (U.t "editor/collapse-block-children", Some ("meta+up", [ mod_; {js|↑|js} ]), "collapse-children")
  ]
  (* cljs block-context-menu-item simple commands append below *)
  @ (match
       Plugin_host.simple_commands_of_type "block-context-menu-item"
     with
     | [] -> []
     | cmds ->
         Ci_sep
         :: List.map
              (fun (pid, key, label) ->
                Ci_item
                  ( label
                  , None
                  , "plugin-ctx:" ^ pid ^ "/" ^ key ))
              cmds)
  (* Portable block-context chrome contributions are plugin-owned labels,
     so they intentionally bypass host i18n. The action carries only the
     owning plugin/key; invocation injects the context block UUID. *)
  @ (match
       List.filter
         (fun item ->
           Plugin_protocol.chrome_kind_of item.Plugin_host.chrome_descriptor
           = Plugin_protocol.Chrome_block_context_menu)
         (Plugin_host.portable_chrome_items ())
     with
     | [] -> []
     | items ->
         Ci_sep
         :: List.map
              (fun item ->
                let descriptor = item.Plugin_host.chrome_descriptor in
                Ci_item
                  ( Plugin_protocol.chrome_label_of descriptor
                  , None
                  , "plugin-portable-ctx:" ^ item.Plugin_host.chrome_plugin_id ^ "/"
                    ^ Plugin_protocol.chrome_key descriptor ))
              items)
;;

(* mirrors content.cljs custom-context-menu-content (multi-select) *)
let multi_entries ~delete_label ?(allow_cut = true) ?(allow_delete = true) () =
  let mod_ = mod_cap () in
  [ Ci_colors; Ci_headings
  ; Ci_sub (U.t "context-menu/set-icon", Sub_picker Picker_icon)
  ; Ci_sep
  ]
  @ (if allow_cut then
       [ Ci_item (U.t "editor/cut", Some ("meta+x", [ mod_; "X" ]), "cut") ]
     else [])
  @ (if allow_delete then
       [ Ci_item (delete_label, Some ("delete", [ "Delete" ]), "delete") ]
     else [])
  @ [ Ci_item (U.t "ui/copy", Some ("meta+c", [ mod_; "C" ]), "copy")
  ; Ci_item (U.t "export/copy-or-export-as", None, "copy-export-as")
  ; Ci_item (U.t "block/copy-ref", None, "copy-ref")  ; Ci_sep
  ; Ci_item (U.t "context-menu/make-a-flashcard", None, "make-flashcard")
  ; Ci_item (U.t "block.comments/add-comment", None, "add-comment")
  ; Ci_item (U.t "context-menu/toggle-number-list", None, "toggle-numbered-list")
  ; Ci_item (U.t "editor/cycle-todo", Some ("meta+enter", [ mod_; {js|↵|js} ]), "cycle-todo")
  ; Ci_sep
  ; Ci_item (U.t "editor/expand-block-children", Some ("meta+down", [ mod_; {js|↓|js} ]), "expand-children")
  ; Ci_item (U.t "editor/collapse-block-children", Some ("meta+up", [ mod_; {js|↑|js} ]), "collapse-children")
  ]
;;

(* Editing commands for hosts without a system text menu and clicks
   outside the active selection. *)
let edit_entries () =
  let mod_ = mod_cap () in
  [ Ci_item (U.t "editor/cut", Some ("meta+x", [ mod_; "X" ]), "edit-cut")
  ; Ci_item (U.t "ui/copy", Some ("meta+c", [ mod_; "C" ]), "edit-copy")
  ; Ci_item (U.t "editor/paste", Some ("meta+v", [ mod_; "V" ]), "edit-paste")
  ; Ci_sep
  ; Ci_item (U.t "editor/select-all", Some ("meta+a", [ mod_; "A" ]), "edit-select-all") ]
;;

(* cljs state/developer-mode? — storage holds raw "true" (ours) or a
   JSON-quoted "\"true\"" (cljs storage) *)
let dev_mode () =
  match Ui_services.storage_get "developer-mode" with
  | Some "true" | Some "\"true\"" -> true
  | _ -> false

(* cljs adds a Developer tools submenu to the block context menu in
   developer-mode (content.cljs block-context-menu-content) *)
let dev_entries () =
  if dev_mode () then
    [ Ci_sep
    ; Ci_sub
        ( U.t "context-menu/developer-tools"
        , Sub_menu
            [ Ci_item ("(Dev) Show block data", None, "dev/show-block-data")
            ; Ci_item ("(Dev) Show block AST", None, "dev/show-block-ast") ] )
    ]
  else []

(* cljs state/enable-flashcards? — the :feature/enable-flashcards?
   config flag (default on) gates the make-a-flashcard menu items *)
let flashcards_enabled () =
  Model.flashcards_enabled (Runtime.model ())

(* cljs base-ui auto-side: stay below while the space under the
   anchor exceeds 280px, flip above only when the top side wins by
   more than 100px; the flipped menu's top needs the measured popup
   height, applied after mount by flip_cm_if_pending *)
let anchor_above atop abot =
  let bh = Ui_services.dom_viewport_height () -. abot in
  bh <= 280. && atop -. bh > 100.

(* cm anchor: (center-x, top, bottom) of the event target element; a
   native host without hit-testing synthesizes a 1px rect at the
   pointer *)

let anchor_at_point ~x ~y = (x, y, y)

let icon_of_cmd = function
  | "cut" | "edit-cut" -> "scissors"
  | "delete" -> "trash"
  | "copy" | "edit-copy" | "read-copy" -> "copy"
  | "edit-paste" -> "clipboard"
  | "edit-select-all" | "read-select-all" -> "select-all"
  | "copy-ref" | "copy-block-url" -> "link"
  | "show-file-in-folder" -> "folder-pin"
  | "copy-export-as" -> "export"
  | "add-comment" -> "message-circle-plus"
  | "make-flashcard" -> "cards"
  | "toggle-numbered-list" -> "list-numbers"
  | "cycle-todo" -> "checkbox"
  | "expand-children" -> "chevrons-down"
  | "collapse-children" -> "chevrons-up"
  | "dev/show-block-data" -> "database"
  | "dev/show-block-ast" -> "code"
  | _ -> ""

let selection_can_comment ~scope =
  Editor_state.selection_scope () = scope
  && (let selected = Editor_state.selected () in
      let rec any_target ~parent = function
        | [] -> false
        | (b : Model.block) :: rest ->
            (Option.fold ~none:false
               ~some:(fun uuid -> Editor_state.String_set.mem uuid selected)
               b.block_uuid
             && Comments_ops.comment_target_block_p ~parent b)
            || any_target ~parent:(Some b) (Editor_state.children_of b)
            || any_target ~parent rest
      in
      any_target ~parent:None (Editor_state.blocks_in_scope scope))
;;

let initial_cm_highlight ~keyboard entries =
  if keyboard then
    List.find_index (function Ci_item _ | Ci_sub _ -> true | _ -> false) entries
    |> Option.map (fun index -> Main_item index)
  else None

let open_cm ?allow_cut ?allow_delete ?(occurrence_id = None) ?(occurrence_type = None)
    ?(keyboard = false) t ~scope ~ax ~atop ~abot ~block_id ~multi =
  prepare_context_menu ();
  let entries =
    (* cljs adds Developer tools only to the single-block menu *)
    let base =
      let delete_label =
        if Editor_actions.library_context ~scope () then U.t "library/remove-pages"
        else U.t "editor/delete-selection" in
      if multi then multi_entries ~delete_label ?allow_cut ?allow_delete ()
      else
        let show_file_in_folder =
          Ui_services.env_native_block_controls ()
          && Option.is_some (Option.bind (Editor_state.find block_id) (Editor_state.local_asset_file block_id))
        in
        block_entries ~show_file_in_folder ~delete_label @ dev_entries ()
    in
    let available =
      if not multi || selection_can_comment ~scope then base
      else List.filter
          (function Ci_item (_, _, "add-comment") -> false | _ -> true)
          base
    in
    if flashcards_enabled () then available
    else
      List.filter
        (fun e ->
          match e with
          | Ci_item (_, _, action) -> action <> "make-flashcard"
          | _ -> true)
        available
  in
  close_ac t;
  (* cljs selection dots: shui/popup-hide! before popup-show! dismisses
     the :selection-action-bar popup while the context menu is open *)
  Editor_actions.hide_action_bar ();
  let flip = anchor_above atop abot in
  let cm =
    { epoch = next_cm_epoch t
    ; cx = ax; cy = (if flip then atop else abot); atop; abot; flip
    ; block_id; occurrence_id; occurrence_type; scope; multi; entries; sub_open = -1; sub_xy = (0., 0.)
    ; sub_focus_first = false; highlighted = initial_cm_highlight ~keyboard entries
    ; tag = None; ref_target = None; link_target = None
    ; math_tex = None }
  in
  set_cm t (Some cm)
;;

let open_cm_for_block ?math_tex ?link_target t ~scope ~ax ~atop ~abot ~block_id ~entries ~highlighted =
  prepare_context_menu ();
  close_ac t;
  let flip = anchor_above atop abot in
  set_cm t (Some
    { epoch = next_cm_epoch t
    ; cx = ax; cy = (if flip then atop else abot); atop; abot; flip
    ; block_id; occurrence_id = None; occurrence_type = None; scope; multi = false; entries
    ; sub_open = -1; sub_xy = (0., 0.); sub_focus_first = false; tag = None
    ; ref_target = None; link_target; highlighted; math_tex })
;;

let open_cm_edit ?math_tex ?(keyboard = false) t ~scope ~ax ~atop ~abot ~block_id =
  let entries = match math_tex with
    | Some _ -> [ Ci_item (U.t "ui/copy-to-clipboard", None, "copy-math-tex") ]
    | None -> edit_entries ()
  in
  open_cm_for_block ?math_tex t ~scope ~ax ~atop ~abot ~block_id
    ~entries ~highlighted:(initial_cm_highlight ~keyboard entries)
;;

let open_cm_read t ~scope ~ax ~atop ~abot ~block_id =
  open_cm_for_block t ~scope ~ax ~atop ~abot ~block_id ~highlighted:None
    ~entries:
      [ Ci_item (U.t "ui/copy", Some ("meta+c", [mod_cap (); "C"]), "read-copy")
      ; Ci_item (U.t "editor/select-all", None, "read-select-all") ]

let open_cm_link_block t ~scope ~ax ~atop ~abot ~block_id =
  open_cm_for_block t ~scope ~ax ~atop ~abot ~block_id
    ~entries:[Ci_item (U.t "editor/edit-block", None, "edit-block")]
    ~highlighted:(Some (Main_item 0))
;;

let link_window_entry () =
  Ci_item (U.t "context-menu/open-link-in-new-window", None, "open-link-in-new-window")

let open_cm_link t ~scope ~ax ~atop ~abot ~block_id ~target =
  let entries =
    link_window_entry ()
    :: (if block_id = "" then [] else [Ci_sep; Ci_item (U.t "editor/edit-block", None, "edit-block")])
  in
  open_cm_for_block ~link_target:target t ~scope ~ax ~atop ~abot ~block_id ~entries
    ~highlighted:(Some (Main_item 0))
;;

(* Tag menu: Open #tag (click) / Remove tag — the last hidden for private
   class idents *)
let tag_entries ~title ~priv =
  [ Ci_item
      ( U.t1 "ui/open-named" ("#" ^ title), None, "go-to-tag" )
  ; link_window_entry () ]
  @ if priv then []
    else [ Ci_item (U.t "block/remove-tag", None, "remove-tag") ]

let open_cm_tag t ~scope ~ax ~atop ~abot ~block_id ~tag_uuid ~tag_id ~tag_title
    ~priv =
  prepare_context_menu ();
  close_ac t;
  let flip = anchor_above atop abot in
  set_cm t (Some
    { epoch = next_cm_epoch t
    ; cx = ax; cy = (if flip then atop else abot); atop; abot; flip
    ; block_id; occurrence_id = None; occurrence_type = None; scope; multi = false
    ; entries = tag_entries ~title:tag_title ~priv
    ; sub_open = -1; sub_xy = (0., 0.); sub_focus_first = false
    ; tag = Some (tag_uuid, tag_id, priv); ref_target = None; link_target = Some tag_uuid; math_tex = None
    ; highlighted = None })
;;

(* cljs property/value.cljs: page-like reference values expose Open
   <title> instead of the owner block menu. *)
let open_cm_property_ref t ~scope ~ax ~atop ~abot ~ref_uuid ~ref_title =
  prepare_context_menu ();
  close_ac t;
  let flip = anchor_above atop abot in
  set_cm t (Some
    { epoch = next_cm_epoch t
    ; cx = ax; cy = (if flip then atop else abot); atop; abot; flip
    ; block_id = ""; occurrence_id = None; occurrence_type = None; scope
    ; multi = false
    ; entries =
        [ Ci_item (U.tf "ui/open-named" [ ref_title ], None, "open-property-ref")
        ; link_window_entry () ]
    ; sub_open = -1; sub_xy = (0., 0.); sub_focus_first = false
    ; tag = None; ref_target = Some (ref_uuid, ref_title); link_target = Some ref_uuid; math_tex = None
    ; highlighted = None })
;;

let open_cm_sub t ~index ~x ~y =
  match (get t).cm with
  | Some cm when cm.sub_open <> index ->
      set_cm t (Some { cm with sub_open = index; sub_xy = (x, y)
                            ; sub_focus_first = false
                            ; highlighted = Some (Main_item index) })
  | _ -> ()
;;

let close_cm_sub ?(restore_trigger = true) t =
  match (get t).cm with
  | Some cm when cm.sub_open <> -1 ->
      set_cm t (Some { cm with sub_open = -1; sub_focus_first = false
                            ; highlighted = if restore_trigger then Some (Main_item cm.sub_open)
                              else cm.highlighted })
  | _ -> ()
;;

let arm_cm_sub_focus t =
  match (get t).cm with
  | Some cm when cm.sub_open >= 0 && not cm.sub_focus_first ->
      set_cm t (Some { cm with sub_focus_first = true })
  | _ -> ()
;;

let disarm_cm_sub_focus t =
  match (get t).cm with
  | Some cm when cm.sub_focus_first ->
      set_cm t (Some { cm with sub_focus_first = false })
  | _ -> ()
;;

let cm_sub_at t index =
  match (get t).cm with
  | Some cm -> (
      match List.nth_opt cm.entries index with
      | Some (Ci_sub (_, sub)) -> Some sub
      | _ -> None)
  | None -> None
;;

let run_cm_item t label =
  match (get t).cm with
  | Some _ when label = "read-copy" ->
      Option.iter Ui_services.clipboard_copy (Ui_services.dom_selection_copy ());
      close_cm t
  | Some _ when label = "read-select-all" ->
      Ui_services.dom_select_all_text ();
      close_cm t
  | Some cm when label = "edit-block" ->
      close_cm t;
      Editor_actions.enter_edit ~scope:cm.scope cm.block_id (-1)
  | Some cm when label = "open-link-in-new-window" ->
      Option.iter Page_ops.open_ref_in_new_window cm.link_target;
      close_cm t
  | Some cm ->
      (match cm.ref_target with
       | Some (ruuid, _) -> (
           match label with
           | "open-property-ref" ->
               Runtime.mark_nav ();
               Ui_services.nav_set_hash
                 (Runtime.nav_hash ("#/page/" ^ ruuid))
           | _ -> ())
       | None ->
       (match cm.tag, cm.math_tex, label with
       | None, Some tex, "copy-math-tex" -> Ui_services.clipboard_copy tex
       | Some (tuuid, tid, _), _, _ -> (
           match label with
           | "go-to-tag" ->
               Ui_services.nav_set_hash
                 (Runtime.nav_hash ("#/page/" ^ tuuid))
           | "remove-tag" ->
               ignore
                 (Outliner_ops.apply_and_refresh
                    [ Outliner_ops.op "delete-property-value"
                        [ Wire.Uuid cm.block_id
                        ; Wire.Keyword "block/tags"
                        ; Wire.Int tid ] ])
           | _ -> ())
       | None, None, _ ->
           let command =
             match label with
             | "cut" when not cm.multi -> "cut-from-block-menu"
             | "delete" when not cm.multi -> "delete-from-block-menu"
             | _ -> label
           in
           emit_cmd command
             ([ "block", Json.String cm.block_id; "scope", Json.String cm.scope ]
              @ (match cm.occurrence_id with
                 | Some occurrence -> [ "occurrenceId", Json.String occurrence ]
                 | None -> [])
              @ (match cm.occurrence_type with
                 | Some kind -> [ "occurrenceType", Json.String kind ]
                 | None -> []))
       | None, Some _, _ -> ()));
      (match cm.tag, label with
       | None, ("copy-ref" | "toggle-numbered-list" | "expand-children" | "collapse-children") ->
           Editor_actions.clear_selection ()
       | _ -> ());
      close_cm t
  | None -> ()
;;

let run_cm_color t color =
  match (get t).cm with
  | Some cm ->
      emit_cmd "set-color"        [ "block", Json.String cm.block_id
        ; "scope", Json.String cm.scope
        ; "value", Json.String color ];
      close_cm t
  | None -> ()
;;

let run_cm_heading t h =
  match (get t).cm with
  | Some cm ->
      emit_cmd "set-heading"        [ "block", Json.String cm.block_id
        ; "scope", Json.String cm.scope
        ; "value", Json.String h ];
      close_cm t
  | None -> ()
;;
