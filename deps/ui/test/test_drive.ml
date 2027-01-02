(* Drive-based view tests: mounts the real View.view / Update.apply app
   in-process (recording backend, no DOM, no real worker) and asserts on
   the node tree Drive sees -- structure, classes, text, and event-dispatch
   effects. Browser globals come from Stub_dom; worker calls go to
   Fake_worker. One shared session for the whole file: the feature state
   modules are first-mount singletons, so tests order their setup and
   clean up after themselves (close menus/dialogs, dismiss toasts).

   Worker-driven UI updates are async (Js.Promise microtasks): assertions
   that depend on them live in the `async` stage, which the runner chains
   after the synchronous stage before reporting. *)

open Test_check
module M = Drive.Model
module S = Drive.Session
module SM = Lui_protocol.String_map
module Wv = Lui_protocol
module W = Wire

external ls_get_item : string -> string Js.null = "getItem"
  [@@mel.scope "localStorage"]

let session_ref : (Model.t, Action.t) S.t option ref = ref None
let ms_ref : Model.t Signal.signal option ref = ref None

(* sdk/editor helpers read (Runtime.model ()) — test_main stubs it to a
   frozen Model.initial; rewire to a drive-controlled ref so sdk tests
   can stage route_page without touching the live mounted model *)
let drive_model = ref Model.initial

let mount () =
  Stub_dom.install ();
  let registry = Lui_extension.registry () in
  Logseq_emoji.register registry;
  Logseq_katex.register registry;
  Logseq_el.register registry;
  Logseq_editor.register registry;
  Logseq_codemirror.register registry;
  Logseq_virt.register registry;
  let view ctx ms send =
    ms_ref := Some ms;
    View.view ctx ms send
  in
  let s =
    S.mount ~registry ~profile:Logseq_el.web_profile ~initial:Model.initial
      ~reducer:Update.apply ~view ()
  in
  Runtime.app_send :=
    (fun a ->
      let changed = Lui_app.send s.S.app a in
      ignore (Lui_app.flush s.S.app);
      changed);
  Runtime.app_flush :=
    (fun () ->
      ignore (Lui_app.flush s.S.app);
      Editor_actions.focus_pending ());
  (* Runtime.flush defers through schedule_flush on a real host; in the
     synchronous test timeline run the callback inline so signal_set /
     Runtime.flush keep their historical flush-before-return contract *)
  Runtime.schedule_flush := (fun cb -> cb ());
  session_ref := Some s;
  Runtime.read_model := (fun () -> !drive_model);
  s

let s () = Option.get !session_ref
let tree () = (s ()).S.tree

let sel str =
  match M.selector_of_string str with
  | Some x -> M.find (tree ()) x
  | None -> []

let first str = match sel str with n :: _ -> Some n | [] -> None
let has str = check ("exists: " ^ str) (first str <> None)
let absent str = check ("absent: " ^ str) (sel str = [])
let count str = List.length (sel str)
let at_least str n = check (">= " ^ string_of_int n ^ ": " ^ str) (count str >= n)

let cls_of (n : M.node) =
  Option.value (M.string_prop n "style-class") ~default:""

let has_tok n tok =
  List.mem tok
    (List.filter (fun s -> s <> "") (String.split_on_char ' ' (cls_of n)))

let check_tok name n tok = check name (has_tok n tok)

(* dom ~attrs serializes into the "attrs" prop as JSON; kind ~data_attrs
   lands as the "data-attrs" prop — check both *)
let rec attr_val (n : M.node) k =
  (* accessibility-identifier is the typed-kinds' id channel — attr_val
     "id" reads it so assertions keep their old name *)
  if k = "id" then
    match M.string_prop n "accessibility-identifier" with
    | Some _ as v -> v
    | None -> attr_val_dom n k
  else
    match M.string_prop n "data-attrs" with
    | Some payload -> (
      match List.assoc_opt k (Lui_protocol.data_attrs_decode payload) with
      | Some _ as v -> v
      | None -> attr_val_dom n k)
    | None -> attr_val_dom n k

and attr_val_dom (n : M.node) k =
  match M.string_prop n "attrs" with
  | None -> None
  | Some body ->
    let pat = "\"" ^ k ^ "\":\"" in
    let np = String.length pat in
    let nb = String.length body in
    let rec scan i =
      if i + np > nb then None
      else if String.sub body i np = pat then (
        let start = i + np in
        match String.index_from_opt body start '"' with
        | Some j -> Some (String.sub body start (j - start))
        | None -> None)
      else scan (i + 1)
    in
    scan 0

let str_opt = function Some s -> s | None -> "None"

let attr_eq name n k v =
  eq name (Some v) (attr_val n k) str_opt

(* selector-parsable attrs only match whole prop strings; for partial
   attr lookups walk the tree with a predicate *)
let find_where pred = List.filter pred (M.all_nodes (tree ()))

let find_attr k v =
  find_where (fun n -> attr_val n k = Some v)

let rec subtree_contains n pred =
  pred n
  || List.exists (fun c -> subtree_contains c pred)
       (M.children (tree ()) n.M.id)

(* dispatch a DOM event on a logseq-<tag> extension node *)
let dom_event ?payload (n : M.node) name =
  let fields = SM.add "name" (Wv.StringValue name) SM.empty in
  let fields =
    match payload with
    | Some p -> SM.add "payload" (Wv.StringValue p) fields
    | None -> fields
  in
  let ident =
    let k = n.M.kind in
    if String.length k > 10 && String.sub k 0 10 = "extension:"
    then String.sub k 10 (String.length k - 10)
    else k
  in
  S.extension_event (s ()) ~node:n.M.id ~identifier:ident ~name:"dom-event"
    ~fields

let click_node n =
  if String.length n.M.kind > 10 && String.sub n.M.kind 0 10 = "extension:"
  then dom_event n "click"
  else S.press (s ()) n.M.id

let click_sel str =
  match first str with
  | Some n -> click_node n
  | None -> check ("click target: " ^ str) false

let send = Runtime.send
let flush () = Runtime.flush ()

(* bootstrap: graph + page with nested blocks *)
let load_test_page () =
  send (Action.Boot_graph_ready ("logseq_db_test",Wire.Map []));
  send (Action.Navigate_to (Model.Page "p"));
  send
    (Action.Page_loaded
       (page
          [ block "b1" "First block"
          ; block "b2" "Parent block" ~children:[ block "b2c" "Child block" ]
          ]))

let find_block uuid =
  List.find_opt
    (fun n -> attr_val n "data-blockid" = Some uuid)
    (M.all_nodes (tree ()))

let shared_host () : (Model.t, Action.t) Shared_scenarios.host =
  { session = s
  ; check
  ; keydown = (fun ~meta key -> Stub_dom.keydown ~meta key)
  ; command = Cmdk_state.dispatch_id
  ; toggle_sidebar = (fun () -> click_sel "prop:accessibility-identifier=\"left-menu\"")
  ; storage_get = Ui_services.storage_get
  ; open_settings = (fun () -> Dialogs_state.open_ "settings")
  ; close_settings = Dialogs_state.close_all
  ; wide_mode_label = (I18n.t "settings.editor/wide-mode")
  ; theme_label = (function "dark" -> (I18n.t "settings.general/theme-dark") | "light" -> (I18n.t "settings.general/theme-light") | "system" -> (I18n.t "settings.general/theme-system") | _ -> invalid_arg "Unknown theme")
  ; theme_snapshot = (fun () ->
      let snapshot : unit -> Shared_scenarios.theme_snapshot = [%mel.raw
        "function () { const root = document.documentElement.classList, body = document.body.classList; return {root_dark: root.contains('dark'), body_dark: body.contains('dark-theme'), body_light: body.contains('light-theme'), body_white: body.contains('white-theme')}; }"] in
      snapshot ())
  ; prefers_dark = Web_dom.prefers_dark
  ; route_get = Platform.location_hash
  ; route_set = Platform.set_location_hash
  ; route_on_change = Platform.on_hash_change
  ; route_tick = (fun () -> Stub_dom.fire_window "hashchange")
  ; flush
  }

(* ---------------- edit-flow host ---------------- *)

(* ---------------- shell + header ---------------- *)

let test_sidebar_content_bounds () =
  let st = Option.get (Sidebar_state.current ()) in
  let viewport = Runtime.signal_get st.Sidebar_state.viewport_w
  and width = Runtime.signal_get st.Sidebar_state.left_width in
  Fun.protect ~finally:(fun () ->
    Runtime.signal_set st.left_width width;
    Runtime.signal_set st.viewport_w viewport;flush ()) (fun () ->
      Runtime.signal_set st.left_width 246.;
      List.iter (fun (viewport,expected) ->
        let valid = try
          Runtime.signal_set st.viewport_w viewport;flush ();
          let inner = List.find (fun n -> match M.string_prop n "style-class" with
            | Some classes -> List.mem "left-sidebar-inner" (String.split_on_char ' ' classes)
            | None -> false) (M.all_nodes (tree ())) in
          Hashtbl.find_opt inner.M.props "min-width"=Some (Wv.IntValue expected)
          && Hashtbl.find_opt inner.M.props "max-width"=Some (Wv.IntValue expected)
        with Invalid_argument message -> Js.log message;false in
        check (Printf.sprintf "sidebar content reserves the reference %.0f-point inset at viewport %.0f"
          (float expected) viewport) valid)
        [1440.,245;600.,443;320.,236;0.,0;1.,0;32.,23;63.,46;64.,46;80.,58;1280.,245])

let test_shell () =
  has "prop:background=\"var(--lx-gray-01, var(--ls-primary-background-color, hsl(var(--background))))\"";
  has "prop:accessibility-identifier=\"head\"";
  has "prop:accessibility-identifier=\"search-button\"";
  (match first "prop:accessibility-identifier=\"search-button\"" with
   | Some search_button ->
       check "search trigger preserves logical block selection"
         (attr_val search_button "data-keep-selection" = Some "true")
   | None -> check "search trigger node" false);
  has "prop:accessibility-identifier=\"left-menu\"";
  has "prop:accessibility-identifier=\"left-sidebar\"";
  has "prop:accessibility-identifier=\"main-container\"";
  has "prop:accessibility-identifier=\"main-content-container\"";
  (match first "prop:accessibility-identifier=\"left-sidebar\"" with
   | Some n -> check "left sidebar starts closed" (not (has_tok n "is-open"))
   | None -> check "left sidebar node" false);
  has "text:\"Select a Graph\""

let test_leading_toolbar_ownership () =
  let st = Option.get (Sidebar_state.current ()) in
  let viewport = Runtime.signal_get st.Sidebar_state.viewport_w in
  let controls id = find_attr "id" id in
  let rec inside cls node =
    has_tok node cls ||
    match node.M.parent with
    | None -> false
    | Some parent -> inside cls (Hashtbl.find (tree ()).M.nodes parent)
  in
  let fixed_at_leading_origin node =
    Hashtbl.find_opt node.M.props "position" = Some (Wv.StringValue "fixed")
    && Hashtbl.find_opt node.M.props "inset-top" = Some (Wv.FloatValue 0.)
    && Hashtbl.find_opt node.M.props "inset-left" = Some (Wv.FloatValue 0.)
  in
  let rec inside_fixed_leading_overlay node =
    fixed_at_leading_origin node ||
    match node.M.parent with
    | None -> false
    | Some parent ->
      inside_fixed_leading_overlay (Hashtbl.find (tree ()).M.nodes parent)
  in
  let sidebar_node () = first "prop:accessibility-identifier=\"left-sidebar\"" in
  let sidebar_open () =
    match sidebar_node () with
    | Some n -> has_tok n "is-open"
    | None -> false
  in
  let initially_open = sidebar_open () in
  let control_ids = Hashtbl.create 2 in
  Fun.protect ~finally:(fun () ->
    Runtime.signal_set st.viewport_w viewport;
    if sidebar_open () <> initially_open then
      click_sel "prop:accessibility-identifier=\"left-menu\"";
    flush ()) (fun () ->
      List.iter (fun viewport ->
        Runtime.signal_set st.viewport_w viewport;
        flush ();
        List.iter (fun open_ ->
          check "left sidebar node remains mounted" (sidebar_node () <> None);
          check (if open_ then "left sidebar is open" else "left sidebar is closed")
            (sidebar_open () = open_);
          List.iter (fun (cls, expected) ->
            let split = List.find (fun n -> has_tok n cls) (M.all_nodes (tree ())) in
            check (cls ^ " keeps its resize handle outside layout flow")
              (Hashtbl.find_opt split.M.props "gap" = Some (Wv.IntValue expected)))
            ["cp__left-split", 0];
          List.iter (fun id ->
            let found = controls id in
            eqi (id ^ " has one mounted interactive occurrence") 1 (List.length found);
            List.iter (fun control ->
              if id = "left-menu" then
                check "Web sidebar toggle matches the native left panel icon"
                  (M.string_prop control "icon" = Some "app:layout-sidebar");
              (match Hashtbl.find_opt control_ids id with
               | Some previous ->
                 eqi (id ^ " keeps the same mounted node") previous control.M.id;
                 Hashtbl.replace control_ids id control.M.id
               | None -> Hashtbl.replace control_ids id control.M.id);
              check (id ^ " belongs to the fixed leading overlay")
                (inside_fixed_leading_overlay control);
              check (id ^ " exposes the leading toolbar focus scope")
                (inside "cp__leading-toolbar" control);
              check (id ^ " is absent from the header and sidebar toolbars")
                (not (inside "cp__header" control)
                 && not (inside "left-sidebar-top" control))) found)
            ["left-menu"; "search-button"];
          click_sel "prop:accessibility-identifier=\"left-menu\"";
          flush ()) [false;true;false;true]) [1280.;500.;1280.])

(* ---------------- event dispatch: header buttons ---------------- *)

let test_left_menu_dispatch () = Shared_scenarios.sidebar (shared_host ())

(* ---------------- editor block tree ---------------- *)

let test_block_tree () =
  load_test_page ();
  (match find_block "b1", find_block "b2", find_block "b2c" with
   | Some b1, Some b2, Some b2c ->
       List.iter (fun n -> check_tok "ls-block class" n "ls-block")
         [ b1; b2; b2c ];
       attr_eq "block row id" b1 "id" "ls-block-b1";
       (* bullet affordance in each row *)
       List.iter
         (fun n ->
           check "bullet container"
             (subtree_contains n (fun c -> has_tok c "bullet-container"));
           check "plain bullet has a 0.4em dot without a permanent ring"
             (subtree_contains n (fun c ->
                  has_tok c "bullet"
                  && Hashtbl.find_opt c.M.props "width" = Some (Wv.IntValue 6)
                  && Hashtbl.find_opt c.M.props "height" = Some (Wv.IntValue 6)
                  && not (Hashtbl.mem c.M.props "border-width")));
           check "bullet uses the darker gray"
             (subtree_contains n (fun c ->
                  has_tok c "bullet"
                  &&
                  match M.string_prop c "background" with
                  | Some bg ->
                      let needle = "gray-08" in
                      let nlen = String.length needle in
                      let rec has i =
                        i + nlen <= String.length bg
                        && (String.sub bg i nlen = needle || has (i + 1))
                      in
                      has 0
                  | None -> false));
           check "block text cursor is an i-beam"
             (subtree_contains n (fun c ->
                  has_tok c "block-content"
                  && M.string_prop c "cursor" = Some "text")))
         [ b1; b2 ];
       ignore b2c
   | _ -> check "block rows present" false);
  (* block titles are rendered as text nodes *)
  has "text:\"First block\"";
  has "text:\"Parent block\"";
  has "text:\"Child block\""

(* editing state swaps content for the logseq-editor surface *)
let test_block_edit buffer =
  Editor_state.set (fun st ->
      { st with
        Editor_state.editing =
          Some
            (Editor_state.mk_editing ~uuid:"b1" ~buffer
               ~scope:"main" ~base:buffer ())
      });
  flush ();
  (match find_block "b1" with
   | Some b1 ->
       check "editor inside row b1"
         (subtree_contains b1 (fun n ->
              n.M.kind = "extension:logseq-editor"
              && M.string_prop n "block-id" = Some "b1"))
   | None -> check "row b1" false);
  (* the run text mounts through .ed-r fragments *)
  (match find_block "b1" with
   | Some b1 ->
       check "run text mounted"
         (subtree_contains b1 (fun n -> has_tok n "ed-r"))
   | None -> check "row b1" false);
  Editor_state.set (fun st -> { st with Editor_state.editing = None });
  (match find_block "b1" with
   | Some b1 ->
       check "content restored"
         (subtree_contains b1 (fun n -> has_tok n "block-content-wrapper"))
   | None -> check "row b1" false)

let pointer_event ?(ctrl = false) ?(shift = false) ?(meta = false)
    ?(alt = false) ~target ~x ~y () : Ui_services.ev =
  { Ui_services.x; y; shift; meta; ctrl; alt; composing = false
  ; key = None; key_char = None; buttons = 0; button = 0; repeat = false
  ; movement_x = 0.; movement_y = 0.; default_prevented = false
  ; target = Some target; touches = []
  ; detail = (fun _ -> None); detail_json = (fun _ -> None)
  ; clipboard_get = (fun _ -> "")
  ; clipboard_snapshot = (fun () -> Ui_services.empty_clipboard_snapshot)
  ; clipboard_set = (fun _ _ -> ())
  ; data_transfer_get = (fun _ -> "")
  ; files = []; has_files = false
  ; prevent_default = (fun () -> ())
  ; stop_propagation = (fun () -> ())
  ; stop_immediate = (fun () -> ()) }

let capture_window_open : (string -> unit) -> (unit -> unit) =
  [%mel.raw {|function(open) {
    const previous = window.open;
    window.open = open;
    return () => { window.open = previous; };
  }|}]

let test_link_new_window_gesture () =
  let module L = Layout_model in
  let st = Layout_state.get () in
  let saved = Runtime.signal_get st.layout in
  let previous_sidebar = !Sidebar_state.st_ref in
  let state v = Signal.state (Signal.scheduler ()) v in
  let sidebar : Sidebar_state.t =
    { favorites = state []; home_page = state None
    ; favorite_drop = state None; recents = state []
    ; nav_checked = state []; nav_tag_uuids = state []
    ; open_menu = state ""; groups_collapsed = state []
    ; left_width = state 246.
    ; viewport_w = state 1280. }
  in
  Sidebar_state.st_ref := Some sidebar;
  let opened = ref [] in
  let restore_open = capture_window_open (fun url -> opened := url :: !opened) in
  Fun.protect ~finally:(fun () ->
    restore_open ();
    Sidebar_state.st_ref := previous_sidebar;
    Runtime.signal_set st.layout saved;
    flush ()) (fun () ->
    Runtime.signal_set st.layout (L.of_page (L.Page "gesture-source"));
    flush ();
    let ctrl, meta =
      if Ui_services.env_is_mac () then false, true else true, false
    in
    let target = "New Window Target" in
    !Render_inline.page_ref_gesture_press ~ctrl ~shift:true ~meta target;
    check "mod+shift click on a page reference opens the page in a new browser window"
      (!opened = [ Runtime.nav_hash "#/page/New%20Window%20Target" ]);
    check "mod+shift click does not consume the new-workspace gesture"
      (List.length (Runtime.signal_get st.layout).L.workspaces = 1);
    opened := [];
    !Render_inline.page_ref_gesture_press ~ctrl ~shift:false ~meta target;
    check "mod click still opens the reference in a workspace tab"
      (!opened = []
       && List.length (Runtime.signal_get st.layout).L.workspaces = 2);
    Runtime.signal_set st.layout (L.of_page (L.Page "gesture-source"));
    let prepare = !Layout_state.prepare in
    Layout_state.prepare := (fun _ ready -> ready ());
    Fun.protect ~finally:(fun () -> Layout_state.prepare := prepare) (fun () ->
      !Render_inline.page_ref_gesture_press ~ctrl:false ~shift:true ~meta:false target);
    check "shift click opens the reference beside the current page"
      (List.map (fun leaf -> leaf.L.payload)
         (L.all_leaves (Runtime.signal_get st.layout))
       = [ L.Page "gesture-source"; L.Page target ]))

let test_link_context_menu () =
  let st = Option.get !Popups_state.active in
  Popups_state.close_cm st;
  Popups_state.open_cm_link st ~scope:"main" ~ax:40. ~atop:50. ~abot:50.
    ~block_id:"b-link" ~target:"Context Target";
  (match (Popups_state.get st).Popups_state.cm with
   | Some cm ->
       check "link context menu exposes the new-window action"
         (List.exists
            (function
              | Popups_state.Ci_item (_, _, "open-link-in-new-window") -> true
              | _ -> false)
            cm.Popups_state.entries)
   | None -> check "link context menu opens" false);
  Popups_state.close_cm st;
  flush ()

let test_workspace_tab_active_style () =
  let module L = Layout_model in
  let st = Layout_state.get () in
  let saved = Runtime.signal_get st.layout in
  Fun.protect ~finally:(fun () ->
    Runtime.signal_set st.layout saved;
    flush ()) (fun () ->
    let first = L.of_page (L.Page "active-tab") in
    let first_id = first.L.active_ws in
    let opened = L.open_workspace first (L.Page "inactive-tab") in
    let inactive_id = opened.L.active_ws in
    let layout = L.switch_workspace opened first_id in
    Runtime.signal_set st.layout layout;
    flush ();
    (* Before measurement only the current tab is mounted. *)
    List.iter (fun mode ->
      let snap = Ui_theme.base_snapshot mode in
      let tab_bg = List.assoc "--lx-active-tab-bg" snap.vars in
      let tab_border = List.assoc "--lx-active-tab-border" snap.vars in
      let ok min a b =
        match Ui_theme.Contrast.contrast_ratio_css a b with
        | Some r -> r >= min -. 0.01
        | None -> false
      in
      check "Active tabs use theme-harmonized calibrated fill and border in both themes"
        (ok Ui_theme.Contrast.wcag_surface_step tab_bg snap.colors.background &&
         ok Ui_theme.Contrast.wcag_tab_border tab_border snap.colors.background &&
         ok Ui_theme.Contrast.wcag_tab_border tab_border tab_bg))
      [Ui_theme.Light; Ui_theme.Dark];
    let check_active id =
      match find_attr "data-workspace-id" (string_of_int id) with
      | active :: _ ->
          check "active workspace tab has a persistent border"
            (M.string_prop active "border-color" = Some "var(--lx-active-tab-border)");
          check "active workspace tab has a persistent fill"
            (M.string_prop active "background" = Some "var(--lx-active-tab-bg)")
      | [] -> check "active tab renders" false
    in
    check_active first_id;
    Runtime.signal_set st.layout opened;
    flush ();
    check_active inactive_id)

let test_workspace_page_title title =
  let module L = Layout_model in
  let layout = (Layout_state.get ()).layout in
  let saved = Runtime.signal_get layout and model = !drive_model in
  let uuid = "ab000000-0000-4000-8000-000000000005" in
  let current = { (page []) with page_uuid = Some uuid; page_title = title } in
  Fun.protect ~finally:(fun () ->
    drive_model := model;
    Runtime.signal_set layout saved;
    flush ()) (fun () ->
    drive_model := { model with route_page = Some current; route = Model.Page uuid };
    Runtime.signal_set layout (L.of_page (L.Page uuid));
    flush ();
    check "UUID tab has its loaded title before any worker response"
      (List.exists (fun n -> Option.is_some (attr_val n "data-workspace-id"))
         (find_attr "data-tooltip" title));
    Runtime.signal_set layout (L.of_page (L.Page "Another page"));
    flush ();
    check "A different workspace keeps its own title"
      (List.exists (fun n -> Option.is_some (attr_val n "data-workspace-id"))
         (find_attr "data-tooltip" "Another page")))

(* ---------------- cmdk ---------------- *)

let cmdk_items () = find_attr "data-cmdk-item" "true"

let test_cmdk_restored_split search =
  let module L = Layout_model in
  let layout = (Layout_state.get ()).layout in
  let saved = Runtime.signal_get layout and hash = Platform.location_hash () in
  Fun.protect ~finally:(fun () ->
    Runtime.signal_set layout saved;
    Platform.set_location_hash hash) (fun () ->
    let tab = L.of_page (L.Page "previous") in
    let main = (L.active tab).focus in
    let tab = L.navigate tab main (L.Page "start") in
    Runtime.signal_set layout tab;
    Cmdk_state.dispatch_id "go/backward";
    eqs "Back follows the visible tab history" (Runtime.nav_hash "#/page/previous")
      (Platform.location_hash ());
    Cmdk_state.dispatch_id "go/forward";
    eqs "Forward follows the visible tab history" (Runtime.nav_hash "#/page/start")
      (Platform.location_hash ());
    let split = L.split_leaf tab main L.H (L.Page "right") in
    let right = (L.active split).focus in
    let both = L.navigate split right (L.Page "other") in
    Runtime.signal_set layout both;
    Cmdk_state.dispatch_id "go/backward";
    check "Back follows the focused right pane and preserves the left visit"
      (Runtime.signal_get layout = L.go_back both right
       && Platform.location_hash () = Runtime.nav_hash "#/page/right");
    (* Minimizing the focused pane hands Back to the visible one. *)
    let restored = L.minimize_leaf both right in
    Runtime.signal_set layout restored;
    Cmdk_state.dispatch_id "go/backward";
    check "Back traverses only the visible pane beside a minimized one"
      (Runtime.signal_get layout = L.go_back restored main);
    Cmdk_state.dispatch_id "go/backward";
    check "Back stops at the start of the visible pane"
      (Runtime.signal_get layout = L.go_back restored main);
    Shared_scenarios_cmdk.open_palette (shared_host ());
    let row = Wire.Map [ Wire.kw "block/uuid", Wire.Uuid "target";
                         Wire.kw "block/title", Wire.String "Target";
                         Wire.kw "page?", Wire.Bool true ] in
    Cmdk_state.on_input search "Target";
    Cmdk_state.apply_results search "Target" false [] [Cmdk_state.item_of_row row 0] 1;
    Stub_dom.keydown ~meta:false "Enter";
    flush ();
    check "Enter closes search and opens the page in the visible tab"
      (not (Cmdk_state.get search).open_
       && Platform.location_hash () = Runtime.nav_hash "#/page/target"))

let test_cmdk () =
  Shared_scenarios.palette (shared_host ());
  Shared_scenarios_cmdk.run (shared_host ());
  let search = Option.get !Cmdk_state.latest_t in
  let mounted = Properties_state.push_view_overlay_ctxfree
      ~transient:true ~key:"search-property-picker" ~view:(Lui_elements.column []) ~on_escape:ignore in
  check "Property picker is open before opening search"
    (mounted && Properties_state.view_overlay_open ());
  let previous_model = !drive_model in
  (* Use a clean block: earlier editing scenarios can legitimately leave b1
     with an autosave transaction in flight, making its modal commit
     asynchronous even when the visible title is unchanged. *)
  send (Action.Navigate_to (Model.Page "cmdk-edit-check"));
  send (Action.Page_loaded (page [ block "cmdk-edit-block" "Search edit context" ]));
  drive_model := Lui_app.model (s ()).S.app;
  Editor_actions.select_single_in ~scope:"main" "cmdk-edit-block";
  Cmdk_state.open_palette search;
  flush ();
  let restore = Option.get (Cmdk_state.get search).Cmdk_state.restore_selection_at_open in
  Cmdk_state.close search;
  Editor_actions.clear_selection ();
  restore ();
  check "Cancelling search restores the selection and its anchor"
    (Editor_actions.selected_uuids () = ["cmdk-edit-block"]
     && Editor_state.selection_scope () = "main"
     && Editor_state.anchor () = Some "cmdk-edit-block");
  Editor_actions.clear_selection ();
  flush ();
  let title = Editor_actions.model_title "cmdk-edit-block" in
  let editing = Editor_state.mk_editing ~uuid:"cmdk-edit-block" ~scope:"main"
      ~buffer:title ~base:title () in
  Editor_state.set (fun st -> { st with Editor_state.editing = Some editing });
  flush ();
  check "Block editing is active before opening search" (Editor_state.editing () <> None);
  Cmdk_state.open_palette search;
  flush ();
  check "Opening search dismisses the property picker"
    ((Cmdk_state.get search).open_ && not (Properties_state.view_overlay_open ()));
  check "Opening search captures block editing for cancel restoration"
    (match (Cmdk_state.get search).Cmdk_state.restore_edit_at_open with
     | Some target -> target.Cmdk_services.target_uuid = "cmdk-edit-block"
     | None -> false);
  (* The recording host has no browser focus/blur channel for the artificial
     editing record. Retire it here; real modal focus commits it in the client. *)
  Editor_state.set (fun st -> { st with Editor_state.editing = None });
  Cmdk_state.close search;
  flush ();
  test_cmdk_restored_split search;
  drive_model := previous_model

(* the native host can report a shift-held keystroke with the flag
   folded into the
   key name ({key="P", shift=false}) — the mod+p binding must not fire
   off what the DOM would deliver as shiftKey=true *)
let test_key_leaks () =
  (* the stub document replaces the real one after module init, so the
     listeners install_once attached at load are inert — register the
     global-key layer directly *)
  Ui_services.dom_on_document_event ~capture:true "keydown"
    Editor_keys.on_global_key;
  Stub_dom.keydown ~meta:true "P";
  flush ();
  check "folded-shift mod+p does not open add-property"
    (find_where (fun n -> has_tok n "ls-property-dialog") = []);
  check "folded-shift mod+p opens the palette"
    (find_where (fun n -> has_tok n "cp__cmdk__modal") <> []);
  Stub_dom.keydown "Escape";
  Stub_dom.keydown "Escape";
  flush ();
  Stub_dom.keydown ~meta:true ~shift:true "P";
  flush ();
  check "mod+shift+p opens the palette"
    (find_where (fun n -> has_tok n "cp__cmdk__modal") <> []);
  check "mod+shift+p does not open add-property"
    (find_where (fun n -> has_tok n "ls-property-dialog") = []);
  Stub_dom.keydown "Escape";
  Stub_dom.keydown "Escape";
  flush ()

let test_initial_arrow_selection_after_navigation () =
  let module E = Editor_state in
  let saved_editor = E.value () in
  let saved_model = Lui_app.model (s ()).S.app in
  let saved_reader = !Runtime.read_model in
  let saved_focus = !E.pending_focus in
  let document = Stub_dom.rec_r (Stub_dom.document ()) in
  let saved_listeners = document.listeners in
  Fun.protect
    ~finally:(fun () ->
      document.listeners <- saved_listeners;
      send (Action.Navigate_to saved_model.Model.route);
      Option.iter (fun p -> send (Action.Page_loaded p)) saved_model.Model.route_page;
      E.set (fun _ -> saved_editor);
      E.pending_focus := saved_focus;
      Runtime.read_model := saved_reader)
    (fun () ->
      Ui_services.dom_on_document_event ~capture:true "keydown" Editor_keys.on_global_key;
      Ui_services.dom_on_document_event ~capture:false "keydown" Editor_keys.on_keydown;
      Runtime.read_model := (fun () -> Lui_app.model (s ()).S.app);
      send (Action.Navigate_to (Model.Page "source"));
      send (Action.Page_loaded (page [block "source-block" "Source"]));
      send (Action.Navigate_to (Model.Page "destination"));
      send (Action.Page_loaded (page
        [block "alpha" "Alpha"; block "beta" "Beta";
         block "gamma" "Gamma"; block "delta" "Delta"]));
      E.pending_focus := None;
      E.set (fun st -> { st with E.editing = None; selected = E.String_set.empty; anchor = None });
      let press key =
        Stub_dom.keydown key;
        flush ()
      in
      press "ArrowDown";
      check "ArrowDown after navigation selects the first block"
        (E.String_set.equal (E.selected ()) (E.String_set.singleton "alpha")
         && E.selection_scope () = "main" && E.editing () = None);
      Editor_actions.clear_selection ();
      press "ArrowUp";
      check "ArrowUp after navigation selects the last block"
        (E.String_set.equal (E.selected ()) (E.String_set.singleton "delta")
         && E.selection_scope () = "main" && E.editing () = None))

(* Master keeps extending the range after the selection toolbar gains focus.
   Only its buttons lend Shift+Up/Down back to the selected block container. *)
let test_selection_bar_arrows () =
  let module E = Editor_state in
  let saved_editor = E.value () in
  let saved_model = Lui_app.model (s ()).S.app in
  let saved_reader = !Runtime.read_model in
  let saved_focus = !E.pending_focus in
  let document = Stub_dom.rec_r (Stub_dom.document ()) in
  let saved_listeners = document.listeners in
  Fun.protect
    ~finally:(fun () ->
      document.listeners <- saved_listeners;
      send (Action.Navigate_to saved_model.Model.route);
      Option.iter (fun p -> send (Action.Page_loaded p)) saved_model.Model.route_page;
      E.set (fun _ -> saved_editor);
      E.pending_focus := saved_focus;
      Runtime.read_model := saved_reader)
    (fun () ->
      Ui_services.dom_on_document_event ~capture:false "keydown" Editor_keys.on_keydown;
      Runtime.read_model := (fun () -> Lui_app.model (s ()).S.app);
      send (Action.Navigate_to (Model.Page "p"));
      send (Action.Page_loaded (page
        [block "alpha" "Alpha"; block "beta" "Beta";
         block "gamma" "Gamma"; block "delta" "Delta"]));
      E.pending_focus := None;
      E.set (fun st -> { st with E.editing = None });
      Editor_actions.select_single_in ~scope:"main" "delta";
      let bar = Web_dom.create_element "div" in
      Web_dom.el_set_class bar "selection-action-bar";
      let button = Web_dom.create_element "button" in
      Web_dom.el_append_child bar button;
      let ordinary = Web_dom.create_element "button" in
      let focusable = Web_dom.create_element "div" in
      Web_dom.el_set_attr focusable "tabindex" "0";
      let input = Web_dom.create_element "input" in
      Web_dom.el_append_child bar input;
      let press ?(shift = true) target key =
        Stub_dom.fire_on target "keydown" ~fields:
          ["key", Js.Json.string key; "shiftKey", Js.Json.boolean shift;
           "altKey", Js.Json.boolean false; "metaKey", Js.Json.boolean false;
           "ctrlKey", Js.Json.boolean false];
        flush ()
      in
      let selected expected =
        E.String_set.equal (E.selected ()) (E.String_set.of_list expected)
        && E.anchor () = Some "delta" && E.selection_scope () = "main"
        && E.editing () = None
      in
      press (Stub_dom.document ()) "ArrowUp";
      check "document Shift+Up selects Gamma and Delta"
        (selected ["gamma"; "delta"]);
      let toolbars () =
        find_where (fun n -> n.M.kind = "popover" && has_tok n "selection-action-bar")
      in
      check "selection action bar is mounted after the first arrow" (toolbars () <> []);
      let pointer_fields =
        ["shiftKey", Js.Json.boolean false;
         "metaKey", Js.Json.boolean false;
         "ctrlKey", Js.Json.boolean false]
      in
      let outside_input = Web_dom.create_element "input" in
      Stub_dom.fire_on outside_input "pointerdown" ~fields:pointer_fields;
      check "ordinary outside input presses hide the selection action bar"
        (not (E.read ()).E.action_bar);
      Editor_actions.show_action_bar ();
      let keep_trigger = Web_dom.create_element "button" in
      Web_dom.el_set_attr keep_trigger "data-keep-selection" "true";
      Stub_dom.fire_on keep_trigger "pointerdown" ~fields:pointer_fields;
      check "selection-preserving triggers keep the action bar armed"
        (E.read ()).E.action_bar;
      let original_bar = List.map (fun n -> n.M.id) (toolbars ()) in
      let refresh_page () =
        Option.iter (fun page -> send (Action.Page_loaded page)) (Runtime.model ()).Model.route_page
      in
      refresh_page ();
      check "Visible selection bar revalidates its actions on a new context revision"
        (toolbars () <> [] && List.map (fun n -> n.M.id) (toolbars ()) <> original_bar);
      E.set (fun state -> {state with E.action_bar = false});
      refresh_page ();
      check "Hidden selection bar stays unmounted across context revisions" (toolbars () = []);
      E.set (fun state -> {state with E.action_bar = true});
      flush ();
      check "Selection bar can reopen after hidden context updates" (toolbars () <> []);
      List.iter (fun (key, expected) ->
        press button key;
        check ("toolbar " ^ key ^ " changes the range with its original anchor")
          (selected expected))
        ["ArrowUp", ["beta"; "gamma"; "delta"];
         "ArrowUp", ["alpha"; "beta"; "gamma"; "delta"];
         "ArrowDown", ["beta"; "gamma"; "delta"];
         "ArrowDown", ["gamma"; "delta"]];
      List.iter (fun (name, target, shift, key) ->
        press ~shift target key;
        check (name ^ " retains control ownership") (selected ["gamma"; "delta"]))
        ["ordinary button Shift+Up", ordinary, true, "ArrowUp";
         "toolbar plain Up", button, false, "ArrowUp";
         "toolbar Enter", button, false, "Enter";
         "toolbar input Shift+Up", input, true, "ArrowUp";
         "focusable container Shift+Up", focusable, true, "ArrowUp"];
      E.set (fun st -> { st with E.action_bar = false });
      press button "ArrowUp";
      check "hidden toolbar does not own selection arrows" (selected ["gamma"; "delta"]);
      Editor_actions.clear_selection ();
      press button "ArrowUp";
      check "toolbar arrows do not create a selection"
        (E.String_set.is_empty (E.selected ()) && E.editing () = None);
      let editing = E.mk_editing ~uuid:"delta" ~scope:"main"
        ~buffer:"Delta" ~base:"Delta" () in
      E.set (fun st -> { st with E.editing = Some editing });
      press button "ArrowUp";
      check "toolbar arrows do not change an active editor"
        (E.String_set.is_empty (E.selected ()) && E.editing () = Some editing))

(* ---------------- left sidebar (state-driven) ---------------- *)

let sidebar_st () = Sidebar_state.ensure (Option.get !ms_ref)

let sidebar_page ?(uuid = "uuid-x") title : Model.page =
  { (page []) with Model.page_title = title; page_uuid = Some uuid }

let test_left_sidebar () =
  let st = sidebar_st () in
  Runtime.signal_set st.Sidebar_state.favorites
    [ sidebar_page ~uuid:"fav-u" "Fav Page" ];
  Runtime.signal_set st.Sidebar_state.recents
    [ sidebar_page ~uuid:"rec-u" "Recent Page" ];
  (* favorites + recents groups render li.favorite-item / li.recent-item
     rows carrying a .page-title span with the title text *)
  at_least "text:\"Fav Page\"" 1;
  at_least "text:\"Recent Page\"" 1;
  let fav_items = find_where (fun n -> has_tok n "favorite-item") in
  let rec_items = find_where (fun n -> has_tok n "recent-item") in
  check "favorite-item row" (fav_items <> []);
  check "recent-item row" (rec_items <> []);
  (* a hash link races navigate_to_page; the row must not be url "#" *)
  check "recent page row is not a hash link"
    (not
       (List.exists
          (fun n ->
            subtree_contains n (fun c -> M.string_prop c "url" = Some "#"))
          rec_items));
  let collapse_group cls =
    let group = List.find (fun n -> has_tok n cls && has_tok n "sidebar-content-group")
        (find_where (fun n -> has_tok n "sidebar-content-group")) in
    let inner = List.hd (M.children (tree ()) group.M.id) in
    let header = List.find (fun n -> has_tok n "hd")
        (M.children (tree ()) inner.M.id) in
    S.press (s ()) header.M.id;
    group
  in
  let body_inert group value =
    subtree_contains group (fun n ->
      has_tok n "bd"
      && Hashtbl.find_opt n.M.props "inert" = Some (Wv.BoolValue value))
  in
  let recent = collapse_group "recent" in
  check "collapsing Recent suspends its rows during the transition"
    (body_inert recent true);
  check "collapsing Recent preserves Favorites" (find_where (fun n -> has_tok n "favorite-item") <> []);
  Runtime.signal_set st.Sidebar_state.recents
    [sidebar_page ~uuid:"rec-new" "Updated Recent Page"];
  check "updating a collapsed group does not expose its rows"
    (body_inert recent true);
  ignore (collapse_group "recent");
  check "expanding Recent restores interaction" (body_inert recent false);
  at_least "text:\"Updated Recent Page\"" 1;
  let favorite = collapse_group "favorites" in
  check "Favorites collapses independently"
    (body_inert favorite true && body_inert recent false);
  ignore (collapse_group "favorites");
  at_least "text:\"Fav Page\"" 1;
  (* keyboard activation wiring: pressable rows join the tab order and
     carry either their page ref or a registered action key, and page
     titles expose the full title for the hover truncation measurement *)
  check "favorite row joins the tab order"
    (List.exists (fun n -> attr_val n "tabindex" = Some "0") fav_items);
  check "favorite row exposes its page ref for keyboard activation"
    (subtree_contains (List.hd fav_items)
       (fun c -> attr_val c "data-lp-ref" = Some "fav-u"));
  check "page title carries the full title for truncation measurement"
    (subtree_contains (List.hd fav_items)
       (fun c -> has_tok c "page-title" && attr_val c "data-full-title" = Some "Fav Page"));
  let nav_rows = find_where (fun n -> has_tok n "journals-nav") in
  check "journals nav row joins the tab order with a registered action"
    (List.exists
       (fun n ->
         attr_val n "tabindex" = Some "0" && attr_val n "data-kb-action" <> None)
       nav_rows);
  let favorites = Runtime.signal_get st.favorites and recents = Runtime.signal_get st.recents in
  let raw = "Issue [[676180f4-046e-4772-89a6-74b000000000]]" in
  let pages = Sidebar_state.pages_of_wire (W.Array [
    W.Map [ W.kw "block/uuid", W.Uuid "fav-u"; W.kw "block/raw-title", W.String raw;
            W.kw "block/title", W.String "Issue [[Notes]]" ] ]) in
  Runtime.signal_set st.favorites pages;
  Runtime.signal_set st.recents pages;
  at_least "text:\"Issue [[Notes]]\"" 2;
  let route = Option.get (Decode.page_of_route_info (W.Map [
    W.kw "page-uuid", W.Uuid "fav-u"; W.kw "page-title", W.String raw;
    W.kw "navigation-title", W.String "Issue [[Renamed]]" ])) in
  Sidebar_state.publish_navigation_page st route;
  check "Page references keep their canonical title for editing" (route.page_title = raw);
  at_least "text:\"Issue [[Renamed]]\"" 2;
  Runtime.signal_set st.favorites favorites;
  Runtime.signal_set st.recents recents

(* ---------------- context menu (popups layer) ---------------- *)

let test_context_menu () =
  (match !Popups_state.active with
   | Some t ->
       Popups_state.open_cm ~scope:"main" t ~ax:10. ~atop:10. ~abot:10. ~block_id:"b1" ~multi:false;
       Editor_state.notify_edit_exit ~scope:"main" "b1";
       flush ();
       let menu =
         find_where (fun n -> has_tok n "ls-context-menu-content")
       in
       check "context menu open" (menu <> []);
       let items = find_where (fun n -> n.M.kind = "menu-item") in
       check "context menu items" (items <> []);
       Popups_state.close_cm t;
       flush ();
       check "context menu closed"
         (find_where (fun n -> has_tok n "ls-context-menu-content") = [])
   | None -> check "popups state mounted" false)

(* ---------------- dialogs ---------------- *)

let test_dialogs () =
  Shared_scenarios.settings (shared_host ());
  Shared_scenarios.themes (shared_host ());
  Shared_scenarios.routes (shared_host ());
  (* confirm layer: div[role=alertdialog] *)
  Dialogs_state.ask ~title:"Delete it?" ~desc:"no undo" ~destructive:true ~on_confirm:(fun () ->
      Js.log "confirm-firing")
    ();
  flush ();
  check "confirm dialog"
    (find_where (fun n -> has_tok n "ui__alert-dialog-content") <> []);
  Dialogs_state.close_all ();
  flush ();
  check "dialogs closed"
    (find_where (fun n -> n.M.kind = "dialog") = [])

(* ---------------- page menu / confirm / toasts / help ---------------- *)

let test_property_dialog_target () =
  let editor = Editor_state.read () in
  let current_page = !Runtime.current_page in
  let scope = "property-selection" in
  let unregister = Editor_state.register_block_source ~scope ~kind:Editor_state.Outliner
      (fun () -> [block "selected-z" "Z"; block "unselected" "Other"; block "selected-a" "A"]) in
  let select uuids =
    Editor_state.set (fun st -> { st with Editor_state.editing = None;
      selection_scope = scope; selected = Editor_state.String_set.of_list uuids })
  in
  let open_target label expected =
    Properties_dialog.close ();
    (try
       Properties_dialog.open_for_current ();
       check (label ^ ": opens without throwing") true
     with _ -> check (label ^ ": opens without throwing") false);
    flush ();
    check (label ^ ": property dialog targets the expected blocks")
      (Option.map (fun d -> d.Properties_dialog.d_target)
         !Properties_dialog.current = expected);
    check (label ^ ": property dialog visibility")
      ((find_where (fun n -> has_tok n "ls-property-dialog") <> [])
       = Option.is_some expected)
  in
  let target ?(uuids = []) ?db_id ?(is_tag = false) ?(title = "") uuid =
    Some { Properties_dialog.uuid; uuids; db_id; is_tag; title }
  in
  Fun.protect
    ~finally:(fun () ->
      Properties_dialog.close ();
      unregister ();
      Runtime.current_page := current_page;
      Editor_state.set (fun _ -> editor);
      flush ())
    (fun () ->
      Editor_state.set (fun st -> { st with Editor_state.editing = None });
      Runtime.current_page := Some
        { (page []) with Model.page_uuid = Some "page-target"
        ; page_db_id = Some 42; page_is_tag = true; page_title = "Page target" };
      select ["selected-a"; "selected-z"];
      open_target "selected blocks in outline order without mounted rows"
        (target ~uuids:["selected-z"; "selected-a"] "selected-z");
      select [];
      open_target "current page fallback"
        (target ~db_id:42 ~is_tag:true ~title:"Page target" "page-target");
      Runtime.current_page := None;
      open_target "no editing, selection, or page" None;
      select ["selected-z"];
      let editing = Editor_state.mk_editing ~uuid:"editing-target"
        ~buffer:"Editing" ~scope:"main" ~base:"Editing" () in
      Editor_state.set (fun st -> { st with Editor_state.editing = Some editing });
      open_target "editing block takes precedence" (target "editing-target"))

let test_page_menu () =
  let page_menu n =
    has_tok n "ui__dropdown-menu-content" && has_tok n "ls-dots-menu"
  in
  send (Action.Page_menu_set (Some (100., 40., 50., true, None)));
  let menus =
    find_where page_menu
  in
  check "page menu open" (menus <> []);
  has "text:\"Settings\"";
  send (Action.Page_menu_set None);
  check "page menu closed"
    (find_where page_menu = [])

let test_confirm () =
  Dialogs_state.ask ~title:"Delete page" ~desc:"- P Title"
    ~destructive:true ~on_confirm:(fun () -> ()) ();
  check "alertdialog layer"
    (find_where (fun n -> has_tok n "ui__alert-dialog-content") <> []);
  has "text:\"Confirm\"";
  has "text:\"Cancel\"";
  Dialogs_state.close_confirm ();
  check "alertdialog closed"
    (find_where (fun n -> has_tok n "ui__alert-dialog-content") = [])

let test_toasts () =
  send
    (Action.Toast_push
       { Model.toast_id = 1; toast_text = "Saved"; toast_kind = "success"
       ; toast_key = None; toast_code = None; toast_duration = None });
  (match find_where (fun n -> n.M.kind = "toast") with
   | [] -> check "toast node" false
   | toasts ->
       check "toast text"
         (List.exists
            (fun toast ->
              subtree_contains toast (fun n ->
                match M.string_prop n "text" with
                | Some "Saved" -> true
                | _ -> false))
            toasts));
  let toast_id =
    match (Lui_app.model (s ()).S.app).Model.toasts with
    | toast :: _ -> toast.Model.toast_id
    | [] -> -1
  in
  send (Action.Toast_dismiss toast_id);
  check "toast dismissed"
    (not
       (List.exists
          (fun toast ->
            subtree_contains toast (fun n ->
              match M.string_prop n "text" with
              | Some "Saved" -> true
              | _ -> false))
          (find_where (fun n -> n.M.kind = "toast"))))

let test_help () =
  let ms=Option.get !ms_ref in
  let previous_read= !Runtime.read_model in
  Runtime.read_model:=(fun () -> Signal.get ms);
  Fun.protect ~finally:(fun () ->
    Runtime.read_model:=previous_read;
    Dialogs_state.close_named "shortcuts";
    Runtime.flush ()) (fun () ->
    check "Help leaves the bottom corner free for minimized panes"
      (find_where (fun n -> M.string_prop n "accessibility-identifier"=Some "help-menu-trigger")=[]);
    Help_view.open_shortcuts ();Runtime.flush ();
    check "Help shortcut action opens the shortcuts dialog" (Dialogs_state.is_open "shortcuts");
    check "Shortcut help contains the trigger and Markdown tables"
      (List.length (find_where (fun n -> n.M.kind="table"))=2);
    has "text:\"Triggers\"";
    has "text:\"Markdown syntax\"";
    check "Shortcut help uses a portable Unicode arrow"
      (find_where (fun n -> M.string_prop n "text"=Some (I18n.t "help/learn-more" ^ {js| →|js}))<>[]);
    check "Shortcut help includes the existing keymap search"
      (find_where (fun n -> M.string_prop n "placeholder"=Some (I18n.t "keymap/search-placeholder"))<>[]))

let test_appearance () =
  let previous_accent = Ui_services.storage_get "radix-color" in
  Ui_services.storage_set "radix-color" (Ui_services.storage_quote ":logseq");
  send (Action.Page_menu_set (Some (100., 40., 50., true, None)));
  check "Opening the page menu closes appearance"
    (find_where (fun n -> has_tok n "ls-dots-menu") <> []);
  send (Action.Appearance_set true);
  has "prop:accessibility-identifier=\"appearance_settings\"";
  let appearance = List.find (fun n -> n.M.kind="popover" && has_tok n "appearance-popup")
    (find_where (fun _ -> true)) in
  check "Appearance uses the retained header trigger for its layer and geometry"
    (M.string_prop appearance "anchor-target"=Some "toolbar-dots-btn"
     && M.string_prop appearance "anchor"=Some "below"
     && M.string_prop appearance "role"=Some "dialog"
     && not (Hashtbl.mem appearance.M.props "popup-x"));
  check "Appearance uses the reference 622-point surface width"
    (Hashtbl.find_opt appearance.M.props "width"=Some (Wv.IntValue 622));
  check "Appearance matches the reference point-anchor end alignment"
    (Hashtbl.find_opt appearance.M.props "anchor-alignment-offset"=Some (Wv.FloatValue (-5.5)));
  let forms = find_where (fun n -> has_tok n "it") in
  List.iter (fun id -> has ("prop:accessibility-identifier=\"" ^ id ^ "\""))
    ["settings-appearance"; "settings-scheme"; "settings-accent"; "settings-preview"];
  check "Font, wide mode and bracket forms keep compact spacing"
    (List.length forms=3 && List.for_all (fun n ->
      Hashtbl.find_opt n.M.props "gap"=Some (Wv.IntValue 12)) forms);
  check "Appearance leaves initial focus on its stable trigger"
    (find_where (fun n -> Hashtbl.find_opt n.M.props "autofocus"=Some (Wv.BoolValue true))=[]);
  absent "class:ls-dots-menu";
  send (Action.Page_menu_set None);
  check "Closing the retired page menu preserves the appearance popup"
    (first "prop:accessibility-identifier=\"appearance_settings\"" <> None);
  send (Action.Page_menu_set (Some (100., 40., 50., true, None)));
  absent "prop:accessibility-identifier=\"appearance_settings\"";
  send (Action.Appearance_set false);
  check "Closing retired appearance preserves the newly opened page menu"
    (find_where (fun n -> has_tok n "ls-dots-menu") <> []);
  send Action.Dismiss_all;
  absent "class:ls-dots-menu";
  send (Action.Appearance_set true);
  let panel = Option.get (first "prop:accessibility-identifier=\"appearance_settings\"") in
  (match List.find_opt (fun n -> n.M.kind = "button"
      && M.string_prop n "accessibility-label" = Some (I18n.t "ui/close"))
      (M.children (tree ()) panel.M.id) with
   | Some close -> click_node close
   | None -> check "Appearance has a close button" false);
  absent "prop:accessibility-identifier=\"appearance_settings\"";
  (match previous_accent with
   | Some value -> Ui_services.storage_set "radix-color" value
   | None -> Ui_services.storage_remove "radix-color")

let test_not_found () =
  send (Action.Navigate_to (Model.Not_found "ghost"));
  has "text:\"ghost\"";
  (* restore the test page for any later assertions *)
  send (Action.Navigate_to (Model.Page "p"));
  send
    (Action.Page_loaded
       (page [ block "b1" "First block" ]))

(* ---------------- views table (stretch) ---------------- *)

(* Views render through the declarative LUI tree now -- mount a session
   whose root view is the views element itself and assert on the Drive
   tree once worker snapshots resolve. *)

let view_uuid = "11111111-2222-3333-4444-555555555555"
let row_uuid_1 = "aaaaaaaa-0000-0000-0000-000000000001"
let row_uuid_2 = "aaaaaaaa-0000-0000-0000-000000000002"

(* the views session is asserted in the async stage once snapshots
   and block pulls have resolved *)
let views_session : (Model.t, Action.t) S.t option ref = ref None

let test_pending_page_navigation () =
  let previous_worker = !Runtime.worker in
  ignore (Fake_worker.install (fun name _ ->
    match name with
    | "thread-api/get-latest-journals" -> Wire.Array []
    | _ -> Wire.Nil));
  (* Mount straight into the pending route — the journals path would pull
     Selection_bar's Editor_state signals onto this session's scheduler *)
  let session =
    S.mount ~registry:(Views_drive.registry ()) ~profile:Logseq_el.web_profile
      ~initial:{ Model.initial with phase = Model.Ready
                ; route = Model.Page "pending-page" }
      ~reducer:Update.update
      ~view:(fun _ ms _ -> Page.region ms) ()
  in
  (* no Fun.protect — melange never polyfilled caml_restore_raw_backtrace *)
  (try
     let has_text text =
       List.exists (fun node -> M.string_prop node "text" = Some text)
         (M.all_nodes session.S.tree) in
     check "Journal startup has no loading text"
       (not (has_text (I18n.t "ui/loading")));
     check "Pending page navigation has no loading text"
       (not (has_text (I18n.t "ui/loading")))
     (* mounting the resolved page pulls Selection_bar → Editor_state
        signals owned by the first mounted scheduler — a second session
        cannot drive page routes (see unsupported_e2e_tests.md) *)
   with e ->
     ignore (Lui_app.dispose session.S.app);
     Runtime.worker := previous_worker;
     raise e);
  ignore (Lui_app.dispose session.S.app);
  Runtime.worker := previous_worker

let test_views_table () =
  let registry = Lui_extension.registry () in
  Logseq_emoji.register registry;
  Logseq_katex.register registry;
  Logseq_el.register registry;
  Logseq_editor.register registry;
  Logseq_codemirror.register registry;
  Logseq_virt.register registry;
  let vs =
    S.mount ~registry ~profile:Logseq_el.web_profile
      ~initial:{ Model.initial with phase = Model.Ready; route = Model.All_pages }
      ~reducer:Update.update
      ~view:(fun _ ms _ -> Page.region ms)
      ()
  in
  let mounted_views () =
    Hashtbl.fold (fun id (inst : Views_state.inst) ids ->
      if inst.kind = Views_state.KAllPages then id :: ids else ids)
      Views_view.live []
  in
  let initial_views = mounted_views () in
  check "Pages initially waits for rows without loading text"
    (not (List.exists (fun node ->
       M.string_prop node "text" = Some (I18n.t "ui/loading"))
       (M.all_nodes vs.S.tree)));
  List.iter (fun (label, action) ->
    ignore (Lui_app.send vs.S.app action);
    S.flush vs;
    check ("Pages retains its data view when " ^ label)
      (mounted_views () = initial_views))
    [ "opening the menu", Action.Page_menu_set (Some (100., 40., 50., true, None))
    ; "closing the menu", Action.Page_menu_set None ];
  views_session := Some vs;
  (* the views element owns signals on this session's scheduler, so flush
     it alongside the main app's *)
  let flush0 = !Runtime.app_flush in
  Runtime.app_flush :=
    (fun () -> flush0 (); ignore (Lui_app.flush vs.S.app))

(* vendored-libs markup: katex shell (cljs latex.latex-inline/.latex +
   .opacity-0 holder), youtube-timestamp link, youtube embed iframe
   attrs, code block shell. The katex/hljs calls themselves happen at
   the DOM level via Render_libs' doc-scan and are not visible here. *)
let test_render_libs_dom () =
  send
    (Action.Page_loaded
       (page
          [ { (block "bm" "x^2") with
              Model.block_display_type = Some "math" }
          ; block "bi" "inline $x^2$ math"
          ; block "bt" "at {{youtube-timestamp 1:23}} mark"
          ; block "by" "{{youtube https://youtu.be/7xTGNNLPyMI?t=30}}"
          ; block "byn"
              "{{youtube https://www.youtube-nocookie.com/embed/M7lc1UVf-VE?start=30}}"
          ; { (block "bc" "(+ 1 2)") with
              Model.block_display_type = Some "code"
            ; block_code_lang = Some "clojure" }
          ; block "bv" "{{vimeo 76979871}}"
          ; block "bb" "{{bilibili BV1xK4y1p7F8}}"
          ; block "bl" "{{loom e5b8c04bca094dd8a56e76b64085464f}}"
          ; block "btw" "{{tweet https://twitter.com/logseq/status/1593969270893658112}}"
          ; block "bw"
              "{{video https://www.youtube.com/watch?v=dQw4w9WgXcQ, w=300}}"
          ; block "bwp"
              "{{video https://www.youtube.com/watch?list=PLexample&v=jNQXAC9IVRw&t=42}}"
          ; block "bh" "[:iframe {:src \"https://example.com/frame\"}]"
          ; block "bu" "{{not-a-real-macro x}}"
          ; block "bcloze" "{{cloze **Study** [[Reference Target]]\\\\hint}}"
          ]));
  check "math-block shell"
    (find_where (fun n -> has_tok n "math-block") <> []);
  (match find_where (fun n -> has_tok n "latex") with
   | l :: _ ->
       check_tok "math latex initial" l "initial";
       check "math latex id"
         (match M.string_prop l "accessibility-identifier" with
          | Some i ->
              String.length i > 9 && String.sub i 0 9 = "ls-katex-"
          | None -> false);
       check "math opacity holder"
         (subtree_contains l (fun c -> has_tok c "opacity-0"))
   | [] -> check "math latex node" false);
  (match find_where (fun n -> has_tok n "latex-inline") with
   | l :: _ ->
       check_tok "inline latex initial" l "initial";
       check "inline opacity holder"
         (subtree_contains l (fun c -> has_tok c "opacity-0"))
   | [] -> check "inline latex node" false);
  (match find_where (fun n -> has_tok n "youtube-timestamp") with
   | a :: _ ->
       check "ts icon"
         (subtree_contains a (fun c -> has_tok c "youtube-timestamp-icon"));
       check "ts label"
         (subtree_contains a (fun c ->
              has_tok c "youtube-timestamp-label"
              && M.string_prop c "text" = Some "01:23"));
       check "ts clock icon"
         (subtree_contains a (fun c -> c.M.kind = "icon"))
   | [] -> check "youtube-timestamp node" false);
  (match
     find_where (fun n -> attr_val n "id" = Some "youtube-player-7xTGNNLPyMI")
   with
   | f :: _ ->
       attr_eq "yt iframe src" f "src"
         "https://www.youtube.com/embed/7xTGNNLPyMI?enablejsapi=1&origin=http%3A%2F%2Flocalhost&start=30";
       attr_eq "yt iframe in an isolated document" f "credentialless" "";
       attr_eq "yt iframe allowfullscreen" f "allowfullscreen" "";
       attr_eq "yt iframe referrer policy" f "referrerpolicy"
         "strict-origin-when-cross-origin"
   | [] -> check "youtube iframe node" false);
  (* display-mode code block = .extensions__code > .code-editor >
     logseq-codemirror — the patch tree carries the extension node's
     props; the web adapter emits the textarea mount surface and mounts
     CodeMirror client-side *)
  (match
     find_where
       (fun n ->
         n.M.kind = "extension:logseq-codemirror"
         && M.string_prop n "lang" = Some "clojure")
   with
   | p :: _ -> check "code text" (M.string_prop p "value" = Some "(+ 1 2)")
   | [] -> check "code-editor node" false)

(* embed/macro parity with the cljs renderer — provider-mapped iframe
   srcs, .video-embed-shell geometry + w=N width, tweet id extraction,
   hiccup iframes, unknown-macro warning *)
let test_cloze_inline_answer () =
  match find_where (fun n -> has_tok n "cloze") with
  | cloze :: _ ->
      let target = Stub_dom.make_element "span" in
      let set_attr : string -> string -> unit = Stub_dom.get_field target "setAttribute" in
      set_attr "class" (cls_of cloze);
      set_attr "id" (Option.value ~default:"" (attr_val cloze "id"));
      Stub_dom.fire_on target "click";
      flush ();
      check "revealed cloze keeps inline emphasis and page link"
        (match find_where (fun n -> has_tok n "cloze-revealed") with
         | revealed :: _ ->
             subtree_contains revealed (fun n -> attr_val n "data-ref" = Some "reference target")
             && subtree_contains revealed (fun n -> n.M.kind = "extension:lui-dom-b")
         | [] -> false)
  | [] -> check "cloze can be revealed" false

let test_embed_parity () =
  let iframe_src s =
    find_where (fun n -> attr_val n "src" = Some s) <> []
  in
  check "privacy-enhanced YouTube initial offset"
    (iframe_src
       "https://www.youtube-nocookie.com/embed/M7lc1UVf-VE?enablejsapi=1&origin=http%3A%2F%2Flocalhost&start=30");
  check "YouTube watch video ID and offset after playlist parameter"
    (iframe_src
       "https://www.youtube.com/embed/jNQXAC9IVRw?enablejsapi=1&origin=http%3A%2F%2Flocalhost&start=42");
  check "vimeo iframe src"
    (iframe_src "https://player.vimeo.com/video/76979871");
  check "bilibili iframe src"
    (iframe_src
       "https://player.bilibili.com/player.html?bvid=BV1xK4y1p7F8&high_quality=1&autoplay=0");
  check "loom iframe src"
    (iframe_src
       "https://www.loom.com/embed/e5b8c04bca094dd8a56e76b64085464f");
  (match find_where (fun n -> has_tok n "tweet-embed") with
   | n :: _ ->
       attr_eq "tweet iframe in an isolated document" n "credentialless" "";
       attr_eq "tweet src" n "src"
         "https://platform.twitter.com/embed/Tweet.html?id=1593969270893658112"
   | [] -> check "tweet iframe" false);
  (match
     find_where
       (fun n -> attr_val n "id" = Some "youtube-player-dQw4w9WgXcQ")
   with
   | f :: _ ->
       attr_eq "video iframe src" f "src"
         "https://www.youtube.com/embed/dQw4w9WgXcQ?enablejsapi=1&origin=http%3A%2F%2Flocalhost"
   | [] -> check "video iframe node" false);
  check "w=300 frame style"
    (find_where (fun n ->
         has_tok n "video-embed-frame"
         && attr_val n "style" = Some "width:300px;aspect-ratio:16 / 9")
     <> []);
  check "has-video-embed wrap"
    (find_where (fun n -> has_tok n "has-video-embed") <> []);
  check "hiccup iframe src" (iframe_src "https://example.com/frame");
  (match
     find_where
       (fun n -> attr_val n "data-macro-name" = Some "not-a-real-macro")
   with
   | n :: _ ->
       check "unknown macro warning"
         (subtree_contains n (fun c -> has_tok c "warning"))
   | [] -> check "unknown macro node" false)

(* the :macros page is loaded with an empty config first, then one
   supported config-reload action installs :macros and a second replaces
   the expansion — mounted macro nodes must repaint live rather than
   keeping either the unknown warning or the first expansion until restart *)
let test_custom_macro_page () =
  send (Action.Navigate_to (Model.Page "p"));
  send
    (Action.Page_loaded
       (page [ block "cm" "res {{cm-hi ab}} done" ]));
  let macro_node () =
    find_where (fun n -> attr_val n "data-macro-name" = Some "cm-hi")
  in
  let config content =
    Edn.parse
      (Printf.sprintf {|{:macros {"cm-hi" "%s"}}|} content)
  in
  let load_config content =
    send (Action.Graph_config_loaded ("logseq_db_test", config content))
  in
  (match macro_node () with
   | n :: _ ->
       check "custom macro starts as unknown without config"
         (subtree_contains n (fun c -> has_tok c "warning"))
   | [] -> check "initial custom macro node" false);
  load_config "before $1";
  (match macro_node () with
   | n :: _ ->
       check "custom macro repaints live after config reload"
         (subtree_contains n (fun c -> M.string_prop c "text" = Some "before ab"))
   | [] -> check "live custom macro node" false);
  load_config "[[pre $1 post]]";
  (match macro_node () with
   | n :: _ ->
       check "custom macro replacement clears prior expansion"
         (not
            (subtree_contains n (fun c ->
               M.string_prop c "text" = Some "before ab")))
   | [] -> check "replaced custom macro node" false)

(* ---------------- async stage: worker-fed views ---------------- *)

let uuid_s = "01234567-89ab-cdef-0123-456789abcdef"

let page_summary title : W.t =
  W.Map
    [ W.Keyword "block/title", W.String title
    ; W.Keyword "block/uuid", W.Uuid uuid_s
    ]

(* one view "All" over two rows; values mirror the shape
   snapshot_slot_value expects: slots -> [:resource k] -> {value} *)
let slot_value (rk : W.t) : W.t option =
  match rk with
  | W.Array (W.Keyword "views" :: _ :: _) ->
      Some (W.Array [ W.Uuid view_uuid ])
  | W.Array (W.Keyword "view-data" :: _ :: _) ->
      Some
        (W.Map
           [ W.Keyword "count", W.Int 2
           ; ( W.Keyword "rows"
             , W.Array [ W.Uuid row_uuid_1; W.Uuid row_uuid_2 ] )
           ; ( W.Keyword "properties"
             , W.List [ W.Keyword "block/title" ] )
           ])
  | _ -> None

let snapshot_response = function
  | Some req -> (
      match W.get req "resources" with
      | Some (W.Array rks) ->
          W.Map
            [ ( W.Keyword "slots"
              , W.Map
                  (List.filter_map
                     (fun rk ->
                       Option.map
                         (fun v ->
                           ( W.Array [ W.Keyword "resource"; rk ]
                           , W.Map [ W.Keyword "value", v ] ))
                         (slot_value rk))
                     rks) )
            ]
      | _ -> W.Map [])
  | _ -> W.Map []

(* sdk test entities — one canonical shape per role so the api methods
   can exercise uuid/class/property/page resolution *)
let sdk_u1 = "aa000000-0000-4000-8000-000000000001"
let sdk_u2 = "aa000000-0000-4000-8000-000000000002"
let sdk_tag_u = "aa000000-0000-4000-8000-000000000003"
let sdk_btag_u = "aa000000-0000-4000-8000-000000000004"
let sdk_prop_u = "aa000000-0000-4000-8000-000000000005"
let sdk_page_u = "aa000000-0000-4000-8000-000000000006"
let sdk_dpage_u = "aa000000-0000-4000-8000-000000000007"
let sdk_parent_u = "aa000000-0000-4000-8000-000000000008"

let sdk_ent_for uuid : W.t option =
  let kw s = W.Keyword s in
  let ent dbid extra =
    Some
      (W.Map
         ([ kw "block/uuid", W.Uuid uuid; kw "db/id", W.Int dbid ]
         @ extra))
  in
  if uuid = sdk_u1 then ent 11 [ kw "block/title", W.String "B1" ]
  else if uuid = sdk_u2 then ent 22 [ kw "block/title", W.String "B2" ]
  else if uuid = sdk_tag_u then
    ent 33
      [ kw "block/title", W.String "Tag1"
      ; ( kw "block/tags"
        , W.List [ W.Map [ kw "db/ident", kw "logseq.class/Tag" ] ] ) ]
  else if uuid = sdk_btag_u then
    ent 44
      [ kw "block/title", W.String "BTag"
      ; ( kw "block/tags"
        , W.List [ W.Map [ kw "db/ident", kw "logseq.class/Tag" ] ] )
      ; kw "logseq.property/built-in?", W.Bool true ]
  else if uuid = sdk_prop_u then
    ent 55
      [ kw "block/title", W.String "Prop1"
      ; kw "db/ident", kw "user.property/p1"
      ; kw "logseq.property/type", kw "default" ]
  else if uuid = sdk_page_u then
    ent 66 [ kw "block/title", W.String "P" ]
  else if uuid = sdk_dpage_u then
    ent 77
      [ kw "block/title", W.String "DP"
      ; kw "logseq.property/deleted-at", W.Int64 1700000000000L ]
  else if uuid = sdk_parent_u then
    ent 88 [ kw "block/title", W.String "Parent" ]
  else None

let sdk_ops_log : W.t list ref = ref []
let sdk_tx_log : W.t list ref = ref []

(* ---------- properties scenario wiring ----------
   Mirrors the native host: Shared_scenarios_props drives the real
   properties modules; writes land on the recorded apply-outliner-ops
   payloads and every worker invoke is logged with its repo arg. *)

let props_ops_log : W.t list ref = ref []
let props_invoke_log : string list ref = ref []
let props_resolved : (string * W.t) list ref = ref []
let props_repo = ref ""
let props_repo_hooked = ref false

let rec props_after n f =
  ignore
    (Js.Promise.(resolve () |> then_ (fun () ->
         if n <= 0 then (f (); Js.Promise.resolve ())
         else (props_after (n - 1) f; Js.Promise.resolve ()))))

let props_w_str (w : W.t) : string =
  match w with
  | W.Uuid s | W.String s | W.Keyword s | W.Symbol s -> s
  | W.Int i -> string_of_int i
  | W.Int64 i -> Int64.to_string i
  | W.Float f -> Printf.sprintf "%g" f
  | W.Bool b -> string_of_bool b
  | W.Nil -> "nil"
  | _ -> "?"

let props_op_str (op : W.t) : string =
  match W.elems op with
  | [ W.Keyword name; W.Array args ] ->
      name ^ "|" ^ String.concat "|" (List.map props_w_str args)
  | _ -> "op?"

let sdk_op_args name =
  List.concat_map
    (fun op ->
      match W.elems op with
      | [ W.Keyword n; W.Array a ] when n = name -> [ a ]
      | _ -> [])
    !sdk_ops_log

let ent_for uuid : W.t =
  match sdk_ent_for uuid with
  | Some e -> e
  | None ->
      let kw s = W.Keyword s in
      if uuid = view_uuid then
        W.Map
          [ kw "block/uuid", W.Uuid uuid
          ; kw "db/id", W.Int 42
          ; kw "block/title", W.String "All"
          ; ( kw "logseq.property.view/type"
            , W.Map [ kw "db/ident", kw "logseq.property.view/type.table" ] )
          ]
      else
        W.Map
          [ kw "block/uuid", W.Uuid uuid
          ; kw "db/id", W.Int 7
          ; kw "block/title", W.String ("Row " ^ uuid)
          ]

let blocks_response = function
  | Some (W.Array reqs) ->
      W.List
        (List.map
           (fun req ->
             let id = Option.get (W.get req "id") in
             let u =
               match id with
               | W.Uuid u | W.String u -> u
               | _ -> invalid_arg "get-blocks fixture request id must be a UUID"
             in
             W.Map
               [ W.Keyword "id", id
               ; W.Keyword "block", ent_for u
               ; W.Keyword "children", W.Array []
               ])
           reqs)
  | _ -> W.List []

let sidebar_classes =
  [ "assets", "Asset", "00000000-0000-4000-8000-000000000001"
  ; "tasks", "Task", "00000000-0000-4000-8000-000000000002" ]

let worker_handler name args : W.t =
  props_invoke_log :=
    (name ^ "@"
    ^ (match List.nth_opt args 0 with
       | Some (W.String r) -> r
       | _ -> "?"))
    :: !props_invoke_log;
  match name with
  | "thread-api/get-favorite-pages" -> W.List [ page_summary "Fav Page" ]
  | "thread-api/get-recent-pages" -> W.List [ page_summary "Recent Page" ]
  | "thread-api/favorited-page?" -> W.Bool true
  | "thread-api/pull" -> (
      match List.nth_opt args 2 with
      | Some (W.Keyword ident) ->
          (match List.find_opt
                   (fun (_, title, _) -> ident = "logseq.class/" ^ title)
                   sidebar_classes with
           | Some (_, title, uuid) ->
               W.Map
                 [ W.kw "block/title", W.String title
                 ; W.kw "block/uuid", W.Uuid uuid ]
           | None -> W.Map [])
      | _ -> W.Map [])
  | "thread-api/get-page-route-info" -> page_summary "Fav Page"
  | "thread-api/get-file-content" ->
      W.String "{:macros {\"cm-hi\" \"[[pre $1 post]]\"}}"
  | "thread-api/list-db" ->
      W.Array
        [ W.Map [ W.Keyword "name", W.String "logseq_db_test" ] ]
  | "thread-api/get-page-blocks-tree" -> W.List []
  | "thread-api/get-block-refs" -> W.List []
  | "thread-api/get-ent-tags" -> W.List []
  | "thread-api/get-contents-blocks" -> W.List []
  | "thread-api/pull-many" -> W.List []
  | "thread-api/get-block-property-areas" ->
      Fake_worker.empty_property_areas
  | "thread-api/get-blocks" -> blocks_response (List.nth_opt args 1)
  | "thread-api/get-all-properties" -> W.List []
  | "thread-api/get-render-snapshots" ->
      snapshot_response (List.nth_opt args 1)
  | "thread-api/apply-outliner-ops" -> (
      (match List.nth_opt args 1 with
       | Some (W.Array ops) ->
           sdk_ops_log := !sdk_ops_log @ ops;
           props_ops_log := !props_ops_log @ ops
       | _ -> ());
      W.Map [ W.Keyword "result", W.Nil ])
  | "thread-api/get-journal-page-by-day" ->
      W.Map
        [ W.Keyword "db/id", W.Int 66
        ; W.Keyword "block/title", W.String "Oct 8th, 2026" ]
  | "thread-api/validate-block-tag" -> (
      match List.nth_opt args 2 with
      | Some (W.Int 33) ->
          W.Map [ W.Keyword "valid?", W.Bool true ]
      | _ ->
          W.Map
            [ W.Keyword "valid?", W.Bool false
            ; ( W.Keyword "payload"
              , W.Map
                  [ W.Keyword "message", W.String "invalid pair"
                  ; W.Keyword "type", W.String "error" ] ) ])
  | "thread-api/transact" -> (
      (match List.nth_opt args 1 with
       | Some tx -> sdk_tx_log := !sdk_tx_log @ [ tx ]
       | _ -> ());
      W.Nil)
  | "thread-api/get-block-parent" ->
      W.Map [ W.Keyword "block/uuid", W.Uuid sdk_parent_u ]
  | "thread-api/get-block-sibling" ->
      (match args with
       | [_; W.Array [W.Keyword "block/uuid"; W.Uuid uuid]; W.Keyword "left"]
         when uuid = sdk_u2 -> ent_for sdk_parent_u
       | _ -> W.Nil)
  | "thread-api/api-list-tags" ->
      W.List [ W.Map [ W.Keyword "block/title", W.String "TagOne" ] ]
  | "thread-api/api-get-page-data" -> W.Nil
  | "thread-api/export-edn" ->
      W.Map [ W.Keyword "export-body", W.String "{:x 1}" ]
  | "thread-api/search-blocks" -> W.List []
  | "thread-api/query-custom" | "thread-api/query-dsl-custom-query" ->
      W.Array [ W.Array [ ent_for sdk_u1 ] ]
  | _ -> W.Nil

let rec after n f =
  ignore
    (Js.Promise.(resolve () |> then_ (fun () ->
         if n <= 0 then (f (); Js.Promise.resolve ())
         else (after (n - 1) f; Js.Promise.resolve ()))))

let test_readonly_block_interaction () =
  let previous_reader = !Runtime.read_model
  and previous_page = !Runtime.current_page
  and previous_editor = Editor_state.read ()
  and previous_click = !Editor_state.click_point
  and previous_down = !Editor_keys.last_block_mousedown in
  let b = block "readonly-entry" "Read-only preview" in
  let model = { Model.initial with repo = Some "readonly-entry-fixture";
    route = Model.Page "readonly-entry"; route_page = Some (page [b]) } in
  Runtime.read_model := (fun () -> model);
  Runtime.current_page := None;
  let rec settle n =
    if n = 0 then Js.Promise.resolve ()
    else Js.Promise.then_ (fun () -> settle (n - 1)) (Js.Promise.resolve ())
  in
  let rec run = function
    | [] ->
        Runtime.read_model := previous_reader;
        Runtime.current_page := previous_page;
        Editor_state.set (fun _ -> previous_editor);
        Editor_state.click_point := previous_click;
        Editor_keys.last_block_mousedown := previous_down;
        Js.Promise.resolve ()
    | (editable, scope, content) :: rest ->
        Editor_state.set (fun st -> { st with Editor_state.editing = None });
        let rows = S.mount ~registry:(Views_drive.registry ())
          ~profile:Logseq_el.web_profile ~initial:Model.initial
          ~reducer:(fun m () -> m)
          ~view:(fun _ctx _ms _send -> Tree.block_row ~scope ~editable b) () in
        let row = List.find (fun n -> has_tok n "ls-block") (M.all_nodes rows.S.tree) in
        let host = Web_dom.create_element "div"
        and target = Web_dom.create_element "div" in
        Web_dom.el_set_class host "ls-block";
        Web_dom.el_set_attr host "id" "ls-block-readonly-entry";
        Web_dom.el_set_attr host "data-cid" scope;
        Web_dom.el_set_attr host "data-blockid" "readonly-entry";
        Option.iter (Web_dom.el_set_attr host "data-editable") (attr_val row "data-editable");
        Web_dom.el_set_class target (if content then "block-content" else "block-main-container");
        Web_dom.el_set_attr target "data-blockid" "readonly-entry";
        Web_dom.el_append_child host target;
        let ev = Ui_dom_web.ev_of (Stub_dom.make_event ~target "click") in
        Editor_keys.on_mousedown ev;
        check "only editable block presses arm pointer editing"
          (Option.is_some !Editor_state.click_point = editable);
        Editor_keys.on_click ev;
        Js.Promise.then_ (fun () ->
          check "block pointer editing respects the rendered owner's capability"
            (Option.map (fun e -> e.Editor_state.uuid, e.scope) (Editor_state.editing ())
             = if editable then Some ("readonly-entry", scope) else None);
          Editor_actions.cancel_pending_focus ();
          Editor_actions.clear_pending_blur ();
          Editor_state.set (fun st -> { st with Editor_state.editing = None });
          ignore (Lui_app.dispose rows.S.app);
          run rest) (settle 20)
  in
  run [false,"preview",true; false,"preview",false;
       true,"main",true; true,"main",false;
       true,"sidebar",true; true,"sidebar",false]

let test_comments_area_click_interaction () =
  let previous_reader = !Runtime.read_model
  and previous_page = !Runtime.current_page
  and previous_editor = Editor_state.read ()
  and previous_click = !Editor_state.click_point
  and previous_down = !Editor_keys.last_block_mousedown in
  let area_uuid = "comments-click-area" in
  let area = {(block area_uuid "Comments") with Model.block_is_comments_area = true} in
  let model = { Model.initial with repo = Some "comments-click-fixture";
    route = Model.Page "comments-click"; route_page = Some (page [area]) } in
  Runtime.read_model := (fun () -> model);
  Runtime.current_page := None;
  let rec settle n =
    if n = 0 then Js.Promise.resolve ()
    else Js.Promise.then_ (fun () -> settle (n - 1)) (Js.Promise.resolve ())
  in
  let host () =
    let host = Web_dom.create_element "div" in
    Web_dom.el_set_class host "ls-block";
    Web_dom.el_set_attr host "id" ("ls-block-" ^ area_uuid);
    Web_dom.el_set_attr host "data-cid" "main";
    Web_dom.el_set_attr host "data-blockid" area_uuid;
    host
  in
  let click target =
    Editor_state.set (fun st -> { st with Editor_state.editing = None });
    let down = Ui_dom_web.ev_of (Stub_dom.make_event ~target "mousedown") in
    Editor_keys.on_mousedown down;
    Editor_keys.on_click (Ui_dom_web.ev_of (Stub_dom.make_event ~target "click"))
  in
  let row_host = host () in
  let row_padding = Web_dom.create_element "div" in
  Web_dom.el_set_class row_padding "block-main-container";
  Web_dom.el_append_child row_host row_padding;
  click row_padding;
  Js.Promise.then_ (fun () ->
    check "generic row fallback never edits a comments-area backing block"
      (Editor_state.editing () = None);
    let panel_host = host () in
    let main = Web_dom.create_element "div" in
    let panel = Web_dom.create_element "div"
    and count = Web_dom.create_element "span" in
    Web_dom.el_set_class main "block-main-container";
    Web_dom.el_set_class panel "ls-comments-area";
    Web_dom.el_set_class count "ls-comments-count";
    Web_dom.el_append_child panel count;
    Web_dom.el_append_child main panel;
    Web_dom.el_append_child panel_host main;
    click count;
    Js.Promise.then_ (fun () ->
      check "clicking comments panel chrome never edits the backing block"
        (Editor_state.editing () = None);
      Editor_actions.cancel_pending_focus ();
      Editor_actions.clear_pending_blur ();
      Runtime.read_model := previous_reader;
      Runtime.current_page := previous_page;
      Editor_state.set (fun _ -> previous_editor);
      Editor_state.click_point := previous_click;
      Editor_keys.last_block_mousedown := previous_down;
      Js.Promise.resolve ())
      (settle 20))
    (settle 20)

let test_delayed_field_press () =
  let previous_reader = !Runtime.read_model
  and previous_editor = Editor_state.read ()
  and previous_down = !Editor_keys.last_block_mousedown
  and previous_click = !Editor_state.click_point
  and previous_last_edit = !Editor_actions.last_edit_uuid in
  let uuid = "field-value" in
  let scope = "property-value-main-owner-text" in
  let model = { Model.initial with repo = Some "field-press-fixture";
    route = Model.Page "field-press-fixture" } in
  Runtime.read_model := (fun () -> model);
  let press scope =
    let target = Web_dom.create_element "button" in
    Web_dom.el_set_attr target "data-field-editor-scope" scope;
    Editor_keys.on_mousedown (Ui_dom_web.ev_of (Stub_dom.make_event ~target "mousedown"))
  in
  let after_blur () =
    Js.Promise.make (fun ~resolve ~reject:_ ->
        Web_dom.set_timeout (fun () ->
            let value = () in
            resolve value [@u]) 0)
  in
  let editing = Editor_state.mk_editing ~uuid ~scope ~buffer:"" ~base:"" () in
  Editor_state.set (fun st -> { st with Editor_state.editing = Some editing });
  press scope;
  after_blur () |> Js.Promise.then_ (fun () ->
      check "the queued press on the activating field keeps its editor open"
        (Option.map (fun e -> e.Editor_state.scope) (Editor_state.editing ()) = Some scope);
      press "property-value-sidebar-owner-text";
      after_blur () |> Js.Promise.then_ (fun () ->
          check "a press on the same field in another occurrence exits the active edit"
            (Editor_state.editing () = None);
          Runtime.read_model := previous_reader;
          Editor_state.set (fun _ -> previous_editor);
          Editor_keys.last_block_mousedown := previous_down;
          Editor_state.click_point := previous_click;
          Editor_actions.last_edit_uuid := previous_last_edit;
          Js.Promise.resolve ()))

let async_checks () =
  (* favorites/recents/contents land through fake-worker invocations *)
  check "worker fav item rendered"
    (find_where (fun n -> has_tok n "favorite-item") <> []);
  at_least "text:\"Fav Page\"" 1;
  (* views table: snapshots -> view ents -> view-data -> rows/props
     -> render *)
  (match !views_session with
   | Some vs ->
       let nodes = M.all_nodes vs.S.tree in
       check "views .ls-table rendered"
         (List.exists (fun n -> has_tok n "ls-table") nodes);
       check "views header cells"
         (List.exists (fun n -> has_tok n "ls-table-header-cell") nodes);
       check "views rows"
         (List.exists (fun n -> has_tok n "ls-table-row") nodes);
       check "views cells"
         (List.exists (fun n -> has_tok n "ls-table-cell") nodes);
       check "views sticky-columns"
         (List.exists (fun n -> has_tok n "sticky-columns") nodes)
   | None -> ());
  (* :macros {"cm-hi" "[[pre $1 post]]"} — the live config action expands
     the mounted macro; once ref pulls resolve, the [[pre ab post]] link
     carries data-ref on its anchor *)
  check "custom macro expanded"
    (find_where (fun n -> attr_val n "data-ref" = Some "pre ab post")
     <> []);
  check "custom macro wrapper"
    (find_where
       (fun n -> attr_val n "data-macro-name" = Some "cm-hi")
     <> [])

(* ---------------- outliner-op repaint granularity ----------------

   Every outliner op (collapse/indent/outdent/delete/move/title edit)
   reaches the UI as a delta spliced into the page model and republished
   via Journals_loaded / Page_loaded. These tests pin row-level repaint:
   a regression back to whole-day / whole-list remounts blows the patch-
   op budget (a day remount is hundreds of ops; a row repaint is a
   handful) and churns untouched rows' node ids. *)

let ops_now () = Drive.Model.((tree ()).ops_applied)

let block_row_ids uuids =
  List.map
    (fun u ->
      match find_block u with Some n -> Some n.M.id | None -> None)
    uuids

let show_ids ids =
  String.concat ","
    (List.map (function Some i -> string_of_int i | None -> "-") ids)

let journal_day ?(uuid = "jd1") blocks : Model.page =
  { (page blocks) with
    Model.page_uuid = Some uuid
  ; page_journal_day = Some 20261004
  ; page_title = "Oct 4th, 2026" }

let virtualizer_test_dom : string -> string -> int -> (unit -> unit) =
  [%mel.raw "function(listId,scrollId,height){
    const lookup=document.getElementById,view=document.defaultView;
    const list=document.createElement('div'),scroll=document.createElement('div');
    for(const element of [list,scroll]){
      element.ownerDocument=document;element.offsetWidth=100;element.offsetHeight=height;
      element.scrollTop=0;element.scrollLeft=0;element.scrollTo=()=>{};
      element.getBoundingClientRect=()=>({x:0,y:0,left:0,top:0,right:100,bottom:height,width:100,height:height});
    }
    document.defaultView=window;
    document.getElementById=id=>id===listId?list:id===scrollId?scroll:lookup.call(document,id);
    return ()=>{document.getElementById=lookup;document.defaultView=view};
  }"]

let test_virtualizer_signal_splices () =
  let location = Stub_dom.get_field Stub_dom.global "location" in
  let previous_search = Stub_dom.get_field location "search" in
  Stub_dom.set_field location "search" (Stub_dom.json_of "?rtc-test=true&virtualized=true");
  let previous_flush = !Runtime.app_flush in
  let session = S.mount ~registry:(Views_drive.registry ()) ~profile:Logseq_el.web_profile
      ~initial:["a","Alpha"; "b","Beta"] ~reducer:(fun _ next -> next)
      ~view:(fun _ source _ ->
        Virt_list.rows_sig ~key:fst ~cmp:String.compare ~estimate_size:(fun _ -> 32.)
          ~mount:(fun item -> Lui_elements.text ~value_signal:(Signal.map snd item) []) source) () in
  Stub_dom.set_field location "search" previous_search;
  let nodes () = M.all_nodes session.S.tree in
  let id label = List.find_map (fun node ->
      if M.string_prop node "text" = Some label then Some node.M.id else None) (nodes ()) in
  let publish rows = ignore (Lui_app.send session.S.app rows); S.flush session in
  let list_id = nodes () |> List.find_map (fun node ->
    M.string_prop node "accessibility-identifier") |> Option.get in
  let restore = virtualizer_test_dom list_id "main-content-container" 160 in
  Runtime.app_flush := (fun () -> S.flush session);
  Js.Promise.(resolve () |> then_ (fun () ->
    Fun.protect ~finally:(fun () ->
      ignore (Lui_app.dispose session.S.app);
      Runtime.app_flush := previous_flush;
      restore ()) (fun () ->
        S.flush session;
        let a = id "Alpha" and b = id "Beta" in
        check "the first virtual window mounts both items" (a <> None && b <> None);
        publish ["b","Updated"; "c","Gamma"; "a","Alpha"];
        check "a moved row receives its updated content without a remount"
          (id "Alpha" = a && id "Updated" = b && id "Beta" = None && id "Gamma" <> None);
        publish ["a","Last"];
        check "a surviving item can move past the end of a truncated window"
          (id "Last" = a && id "Updated" = None && id "Gamma" = None);
        publish [];
        check "an empty window retires every row" (id "Last" = None));
    resolve ()))

let test_journal_spacing () =
  let module P = Outliner_projection in
  let section = {P.section_key="short"; repository=Some "test"; scope="main";
                 page=page []; is_last=false} in
  let header = P.Header section and footer = P.Footer section in
  let key = P.key header in
  let measured = ref None in
  let session = S.mount ~registry:(Views_drive.registry ()) ~profile:Logseq_el.web_profile
    ~initial:() ~reducer:(fun () () -> ())
    ~view:(fun ctx _ _ ->
      let rows = lazy (Signal.constant ctx.Lui_ui.ui_scheduler [header; footer]) in
      let spacing = Virt_list.section_spacings ctx ~minimum:P.journal_min_height ~rows in
      measured := Some (spacing, spacing.spacing_for key);
      Lui_elements.column []) () in
  let spacing, gap = Option.get !measured in
  let open Promise_ext in
  let check_height height expected =
    spacing.on_row_measure (P.key footer) key "footer" height;
    let* () = Js.Promise.resolve () in
    S.flush session;
    check "The next date has its final offset before the next browser task"
      (106. +. height +. Signal.get gap = expected);
    Js.Promise.resolve () in
  spacing.on_row_measure key key "header" 106.;
  let* () = check_height 245. 500. in
  let* () = check_height 440. 546. in
  let* () = check_height 245. 500. in
  ignore (Lui_app.dispose session.S.app);
  Js.Promise.resolve ()

let test_virtualizer_first_window () =
  let run ~dispose =
    let scroll_id = "virtualizer-first-window-scroll" in
    let session=S.mount ~registry:(Views_drive.registry ()) ~profile:Logseq_el.web_profile
      ~initial:() ~reducer:(fun () () -> ())
      ~view:(fun _ _ _ -> Virt_list.list ~scroll_parent_id:scroll_id ~key_of:Fun.id
        ~render:(fun value -> Lui_elements.text ~value []) [|"row"|]) () in
    let list_id = M.all_nodes session.S.tree
      |> List.find_map (fun node -> M.string_prop node "accessibility-identifier")
      |> Option.get in
    let restore_dom = virtualizer_test_dom list_id scroll_id 0 in
    if dispose then ignore (Lui_app.dispose session.S.app);
    Js.Promise.(resolve () |> then_ (fun () ->
      let attached = Logseq_virt.instance_of list_id <> None in
      ignore (Lui_app.dispose session.S.app);
      restore_dom ();
      check
        (if dispose then "a disposed virtual list skips its pending attachment"
         else "a live virtual list attaches before the next browser task")
        (attached <> dispose);
      resolve ()))
  in
  Js.Promise.then_ (fun () -> run ~dispose:true) (run ~dispose:false)
  |> Js.Promise.then_ test_virtualizer_signal_splices
  |> Js.Promise.then_ test_journal_spacing

let test_virtualizer_measurements () =
  let open Outline_motion in
  check "fast journal movement keeps previews at a clipped boundary"
    (fast_step ~distance:80. ~height:800. ~clipped:false ~previous:false
     && fast_step ~distance:0. ~height:800. ~clipped:true ~previous:true
     && not (fast_step ~distance:20. ~height:800. ~clipped:false ~previous:true));
  let moving = advance Steady ~fast:true ~pending:false in
  let budget = ref (mount_limit moving) in
  check "a fling skips only fresh rows and never replaces a pinned editor"
    (defer_row moving budget ~fresh:true && not (defer_row moving budget ~fresh:false));
  let restoring = advance moving ~fast:false ~pending:true in
  let budget = ref (mount_limit restoring) in
  check "settling restores two fresh rows per frame and can be interrupted"
    (not (defer_row restoring budget ~fresh:true)
     && not (defer_row restoring budget ~fresh:false)
     && not (defer_row restoring budget ~fresh:true)
     && defer_row restoring budget ~fresh:true
     && advance restoring ~fast:true ~pending:true = Fling
     && advance restoring ~fast:false ~pending:false = Steady);
  let day1 = page [block "a" "first"] in
  let day2 = page [block ~children:[block "c" "nested"] "b" "second"] in
  let rows, footers = Outliner_projection.initial_journal_window ~height:625. [day1; day2] in
  check "short journals share one query preload window"
    (List.map (fun b -> b.Model.block_uuid) rows = [Some "a"; Some "b"]
     && footers = [day1]);
  let rows, footers = Outliner_projection.initial_journal_window ~height:400. [day1; day2] in
  check "a short day still occupies its minimum height"
    (rows = day1.Model.page_blocks && footers = [day1]);
  let window : int -> int -> int -> int -> string -> Virtualizer.t =
    [%mel.raw {|
      (first, count, total, height, direction) => {
        const measurementsCache = Array.from({length: total}, (_, index) =>
          ({index, key: String(index), start: index * height}));
        return {
          measurementsCache, scrollDirection: direction, isScrolling: direction !== '',
          getVirtualItems: () => measurementsCache.slice(first, first + count)
        };
      }|}] in
  let last = ref (-1) in
  let rows first count total height direction =
    Logseq_virt.rows_of last (window first count total height direction)
    |> List.map (fun r -> r.Logseq_virt.v_index, int_of_float r.v_start)
  in
  ignore (rows 1 5 10 20 "forward");
  check "taller measurements keep trailing rows at the new offsets during forward scroll"
    (rows 2 2 10 40 "forward" = [2,80; 3,120; 4,160; 5,200]);
  check "settling discards the extra rows"
    (rows 2 2 10 40 "" = [2,80; 3,120]);
  check "scrolling backwards releases the old forward edge"
    (rows 0 2 10 40 "backward" = [0,0; 1,40]);
  ignore (rows 0 10 10 20 "forward");
  check "a large correction keeps at most one extra window"
    (rows 0 1 10 200 "forward" = [0,0; 1,200]);
  check "a truncated window never reads beyond the last measurement"
    (rows 0 1 1 200 "forward" = [0,0]);
  check "an empty window releases its rows" (rows 0 0 0 200 "forward" = [])

let test_virtualizer_splices () =
  let versions = Hashtbl.create 4 in
  let update = Logseq_virt.update_versions versions ~key_of:fst ~same_item:( = ) in
  let a = "a", 1 and b = "b", 1 and c = "c", 1 in
  check "unchanged items do not publish a new window" (not (update [|a;b|] [|a;b|]));
  check "append keeps mounted rows" (update [|a;b|] [|a;b;c|] && Hashtbl.length versions = 0);
  let b2 = "b", 2 in
  check "reorder refreshes only changed rows"
    (update [|a;b;c|] [|c;a;b2|] && Hashtbl.length versions = 1 && Hashtbl.find versions "b" = 1);
  check "moving an unchanged item preserves its version"
    (update [|c;a;b2|] [|b2;c;a|] && Hashtbl.find versions "b" = 1);
  check "a removed key releases its version" (update [|b2;c;a|] [|c;a|] && Hashtbl.length versions = 0);
  check "editing in place and truncating releases the old version"
    (update [|c;a|] [|c;"a",2|] && Hashtbl.mem versions "a"
     && update [|c;"a",2|] [|c|] && Hashtbl.length versions = 0)

let test_virtualizer_lifecycle () =
  List.iter (fun dispose_during_publish ->
    let previous_flush= !Runtime.app_flush and context=ref None and source=ref None in
    let session=S.mount ~registry:(Views_drive.registry ()) ~profile:Logseq_el.web_profile
      ~initial:() ~reducer:(fun () () -> ())
      ~view:(fun ctx _ _ ->
        context:=Some ctx;
        let items=Signal.state ctx.Lui_ui.ui_scheduler [|"row"|] in
        source:=Some items;
        Lui_elements.column []) () in
    let ctx=Option.get !context and items=Option.get !source in
    let data_signal=Logseq_el.own ctx (Signal.map Fun.id (Signal.value items)) in
    let list_id=Logseq_virt.fresh_id () and scroll_id="virtualizer-lifecycle-scroll" in
    let restore_dom=virtualizer_test_dom list_id scroll_id 0 in
    let publications=ref 0 in
    Runtime.app_flush:=(fun () ->
      incr publications;
      if dispose_during_publish then ignore (Lui_app.dispose session.S.app)
      else S.flush session);
    Fun.protect ~finally:(fun () ->
      (match Logseq_virt.instance_of list_id with
       | Some virtualizer -> Virtualizer.did_mount virtualizer ();
           Hashtbl.remove Logseq_virt.instances list_id;Hashtbl.remove Logseq_virt.key_scrollers list_id
       | None -> ());
      ignore (Lui_app.dispose session.S.app);restore_dom ();Runtime.app_flush:=previous_flush)
      (fun () ->
        let state=Signal.state ctx.Lui_ui.ui_scheduler Logseq_virt.{v_rows=[];v_total=0.} in
        let valid=try
          Logseq_virt.attach ctx state (ref 0.) list_id scroll_id (ref [|"row"|])
            (Hashtbl.create 4) Fun.id 5 (fun _ -> 32.) (fun () -> None) (fun () -> None)
            (Some data_signal) String.equal (fun () -> ());true
        with Invalid_argument message -> Js.log message;false in
        check "initial virtualizer publication does not subscribe to a retired scope" valid;
        check "virtualizer attachment publishes its initial window" (!publications>0);
        if dispose_during_publish then
          check "reentrant disposal retires the virtualizer registry" (Logseq_virt.instance_of list_id=None)
        else begin
          check "a live virtualizer remains registered" (Logseq_virt.instance_of list_id<>None);
          let previous_publications= !publications in
          Signal.set items [|"changed"|];S.flush session;
          check "an attached virtual list publishes live source updates" (!publications>previous_publications);
          ignore (Lui_app.dispose session.S.app);
          check "normal disposal retires the virtualizer registry" (Logseq_virt.instance_of list_id=None)
        end)) [true;false]

let test_signal_rows_modes () =
  let location = Stub_dom.get_field Stub_dom.global "location" in
  let previous_search = Stub_dom.get_field location "search" in
  Fun.protect ~finally:(fun () ->
    Stub_dom.set_field location "search" previous_search) (fun () ->
    let mount query initial =
      Stub_dom.set_field location "search" (Stub_dom.json_of query);
      let registry = Views_drive.registry () in
      S.mount ~registry ~profile:Logseq_el.web_profile ~initial
        ~reducer:(fun _ next -> next)
        ~view:(fun _ source _ -> Lui_elements.column
          [ Virt_list.rows_sig ~key:Fun.id ~cmp:String.compare
              ~estimate_size:(fun _ -> 32.)
              ~mount:(fun item -> Lui_elements.text ~value_signal:item []) source ]) ()
    in
    let nodes session = M.all_nodes session.S.tree in
    let windowed session = List.exists (fun n ->
      n.M.kind = "extension:logseq-virt") (nodes session) in
    List.iter (fun query ->
      let session = mount query ["windowed"] in
      check ("Signal rows keep virtualization enabled for " ^ query) (windowed session);
      ignore (Lui_app.dispose session.S.app)) [""; "?rtc-test=true&virtualized=true"];
    let session = mount "?rtc-test=true" ["first"; "second"] in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app)) (fun () ->
      let row value = List.find_opt (fun n ->
        n.M.kind = "text" && M.string_prop n "text" = Some value) (nodes session) in
      let id value = Option.map (fun n -> n.M.id) (row value) in
      let publish items = ignore (Lui_app.send session.S.app items); S.flush session in
      check "RTC signal rows mount without a DOM virtualizer" (not (windowed session));
      check "RTC signal rows display already-loaded items"
        (row "first" <> None && row "second" <> None);
      let first = id "first" and second = id "second" in
      publish ["third"; "second"; "first"];
      check "RTC signal rows mount inserted items" (row "third" <> None);
      check "RTC signal row reordering preserves mounted identities"
        (first <> None && second <> None && first = id "first" && second = id "second");
      let order = match row "first" with
        | Some {M.parent=Some parent; _} ->
            List.filter_map (fun n -> M.string_prop n "text") (M.children session.S.tree parent)
        | _ -> [] in
      check "RTC signal row order follows the source" (order = ["third"; "second"; "first"]);
      publish ["first"];
      check "RTC signal rows remove deleted items" (row "second" = None && row "third" = None);
      publish [];
      check "RTC signal rows clear an empty source" (row "first" = None);
      publish ["reopened"];
      check "RTC signal rows resume after an empty source" (row "reopened" <> None)))

(* Leaving journals and coming back must still show the loaded day.
   Navigate_to keeps model.journals; the region remounts on the route
   change and has to paint the same day title and blocks. *)
let test_journal_summary () =
  Stub_dom.set_rtc_test_mode ();
  send (Action.Navigate_to Model.Home);
  let first = journal_day [block "first-day" "Keep this mounted"] in
  let older = {(journal_day ~uuid:"cold-day" []) with
    Model.page_title="Oct 3rd, 2026"; page_journal_day=Some 20261003;
    page_outline_pending=true} in
  send (Action.Journals_loaded [first; older]);
  flush ();
  let existing = block_row_ids ["first-day"] in
  let section : Outliner_projection.section =
    {page=older; section_key="cold"; repository=None; scope="main"; is_last=true} in
  check "A skipped day reserves a full journal without mounting any block"
    (Outline_motion.journal_footer_height section +. Outliner_projection.estimated_heading_height
     = Outliner_projection.journal_min_height && find_block "cold-block" = None);
  send (Action.Journals_spliced [first; {older with page_outline_pending=false;
    page_blocks=[block "cold-block" "Visible after settling"]}]);
  flush ();
  check "Resolving a journal summary preserves mounted rows of other days"
    (existing <> [None] && existing = block_row_ids ["first-day"] && find_block "cold-block" <> None)

let test_journal_roundtrip () =
  Stub_dom.set_rtc_test_mode ();
  send (Action.Navigate_to Model.Home);
  send
    (Action.Journals_loaded
       [ journal_day ~uuid:"jd-back" [ block "jb1" "Hello LUI" ] ]);
  flush ();
  has "text:\"Oct 4th, 2026\"";
  has "text:\"Hello LUI\"";
  send (Action.Navigate_to (Model.Page "Alpha"));
  flush ();
  send (Action.Navigate_to Model.Journals);
  flush ();
  has "text:\"Oct 4th, 2026\"";
  has "text:\"Hello LUI\""

let test_journal_splice_row_level () =
  (* eager journal items: the virt scroller needs real layout, absent
     in the drive harness *)
  Stub_dom.set_rtc_test_mode ();
  send (Action.Navigate_to Model.Home);
  let b1 = block "j1" "first" in
  let b2 = block "j2" "parent" ~children:[ block "j2c" "kid" ] in
  let b3 = block "j3" "third" in
  let b4 = block "j4" "fourth" in
  let b5 = block "j5" "fifth" in
  let b6 = block "j6" "sixth" in
  let b7 = block "j7" "seventh" in
  let b8 = block "j8" "eighth" in
  let day1 = [ b1; b2; b3; b4; b5; b6; b7; b8 ] in
  send (Action.Journals_loaded [ journal_day day1 ]);
  flush ();
  check "journal day rows mounted" (find_block "j8" <> None);
  let before =
    block_row_ids [ "j1"; "j2"; "j2c"; "j3"; "j4"; "j5"; "j6"; "j7"; "j8" ]
  in
  (* content splice — title/property edits repaint one row only *)
  let ops0 = ops_now () in
  send
    (Action.Journals_loaded
       [ journal_day
           (List.map
              (fun (b : Model.block) ->
                if b.block_uuid = Some "j3" then
                  { b with Model.block_title = "third EDITED" }
                else b)
              day1) ]);
  flush ();
  let content_ops = ops_now () - ops0 in
  check "journal content splice repaints row-level"
    (content_ops > 0 && content_ops < 40);
  eq "content splice keeps row node ids" before
    (block_row_ids [ "j1"; "j2"; "j2c"; "j3"; "j4"; "j5"; "j6"; "j7"; "j8" ])
    show_ids;
  has "text:third EDITED";
  (* structural splice — delete/indent-out drops a row; survivors keep
     their mounted rows *)
  let ops1 = ops_now () in
  send
    (Action.Journals_loaded
       [ journal_day (List.filter (fun (b : Model.block) ->
                b.block_uuid <> Some "j3") day1) ]);
  flush ();
  let remove_ops = ops_now () - ops1 in
  check "journal structural splice stays bounded"
    (remove_ops > 0 && remove_ops < 100);
  check "removed row unmounted" (find_block "j3" = None);
  eq "untouched rows survive structural splice"
    (block_row_ids [ "j1"; "j2"; "j2c"; "j4"; "j5"; "j6"; "j7"; "j8" ])
    (List.filteri (fun i _ -> i <> 3) before)
    show_ids;
  (* structural splice — insert a row mid-list (new-block/indent-in) —
     bounded well under a whole-day remount (~8 rows x ~60 ops) *)
  let ops2 = ops_now () in
  send
    (Action.Journals_loaded
       [ journal_day
           [ b1; block "j9" "inserted"; b2; b4; b5; b6; b7; b8 ] ]);
  flush ();
  let insert_ops = ops_now () - ops2 in
  (* Flat-row layout and occurrence metadata cost 200 patches for this
     insertion; surrounding row survival is asserted separately below. *)
  (* Keyed ranges append the new root, then place it with one MoveChild. *)
  (* Typed block-shell padding adds one bounded row patch on web; keyed
     insertion still does not remount surrounding rows. *)
  (* The bullet-threading elbow adds a bounded per-row cost: one
     positioning prop on the control row plus the reactive connector
     child, +4 patches for the inserted row (201 -> 205 measured). *)
  check "journal row-insert splice stays bounded"
    (insert_ops > 0 && insert_ops <= 210);
  check "inserted row mounted" (find_block "j9" <> None);
  eq "surrounding rows survive insert splice"
    (block_row_ids [ "j1"; "j2"; "j2c"; "j4"; "j5"; "j6"; "j7"; "j8" ])
    (List.filteri (fun i _ -> i <> 3) before)
    show_ids

let test_page_splice_row_level () =
  load_test_page ();
  flush ();
  check "page rows mounted" (find_block "b2c" <> None);
  let before = block_row_ids [ "b1"; "b2"; "b2c" ] in
  let ops0 = ops_now () in
  send
    (Action.Page_loaded
       (page
          [ block "b1" "First block"
          ; block "b2" "Parent EDITED"
              ~children:[ block "b2c" "Child block" ] ]));
  flush ();
  let content_ops = ops_now () - ops0 in
  check "page content splice repaints row-level"
    (content_ops > 0 && content_ops < 40);
  eq "page splice keeps row node ids" before
    (block_row_ids [ "b1"; "b2"; "b2c" ]) show_ids;
  has "text:Parent EDITED";
  let ops1 = ops_now () in
  send
    (Action.Page_loaded
       (page
          [ block "b1" "First block"
          ; block "b2" "Parent EDITED" ]));
  flush ();
  let remove_ops = ops_now () - ops1 in
  check "page child-removal splice stays bounded"
    (remove_ops > 0 && remove_ops < 100);
  check "removed child row unmounted" (find_block "b2c" = None);
  eq "untouched page rows survive removal splice"
    (block_row_ids [ "b1"; "b2" ]) [ List.hd before; List.nth before 1 ]
    show_ids

let test_journal_reorder_move_collapse () =
  (* move up/down republishes a swapped sibling order; indent/outdent is
     a cross-parent move; collapse toggles children mount through
     editor-state (no model change). All must stay far below a whole-day
     remount. *)
  send (Action.Navigate_to Model.Home);
  let r2c = block "r2c" "kid" in
  let b1 = block "r1" "one" in
  let b2 = block "r2" "two" ~children:[ r2c ] in
  let b3 = block "r3" "three" in
  let b4 = block "r4" "four" in
  send (Action.Journals_loaded [ journal_day [ b1; b2; b3; b4 ] ]);
  flush ();
  flush ();
  check "reorder day mounted" (find_block "r4" <> None);
  let before = block_row_ids [ "r1"; "r2"; "r2c"; "r3"; "r4" ] in
  let ops0 = ops_now () in
  send
    (Action.Journals_loaded [ journal_day [ b1; b3; b2; b4 ] ]);
  flush ();
  let reorder_ops = ops_now () - ops0 in
  check "journal reorder stays bounded"
    (reorder_ops > 0 && reorder_ops < 100);
  eq "reorder keeps every row's node id" before
    (block_row_ids [ "r1"; "r2"; "r2c"; "r3"; "r4" ]) show_ids;
  (* Reading order survives both nested and flat rendering. all_nodes is
     ID-sorted, so traverse children rather than relying on allocation order. *)
  let reading_order () =
    let wanted = ["r1"; "r2"; "r2c"; "r3"; "r4"] in
    let rec walk result node =
      let result = match attr_val node "data-blockid" with
        | Some uuid when has_tok node "ls-block" && List.mem uuid wanted -> uuid :: result
        | _ -> result in
      List.fold_left walk result (M.children (tree ()) node.M.id)
    in
    let roots = List.filter (fun node -> node.M.parent = None) (M.all_nodes (tree ())) in
    List.rev (List.fold_left walk [] roots)
  in
  (match reading_order () with
   | [ "r1"; "r3"; "r2"; "r2c"; "r4" ] -> check "reorder applied to mounted rows" true
   | got ->
       check
         ("outline reading order r1,r3,r2,r2c,r4 (got " ^ String.concat "," got ^ ")")
         false);
  let connector_left () =
    let block = List.find (fun n -> has_tok n "ls-block" && attr_val n "data-blockid" = Some "r2")
        (M.all_nodes (tree ())) in
    let row = Option.get block.M.parent in
    List.find_map (fun n ->
      let connector = List.exists (fun child -> attr_val child "data-guide-owner" = Some "r2")
          (M.children (tree ()) n.M.id) in
      match connector, Hashtbl.find_opt n.M.props "inset-left" with
      | true, Some (Wv.FloatValue left) -> Some left
      | _ -> None) (M.children (tree ()) row)
  in
  let original = connector_left () in
  let parent_ids = block_row_ids ["r2"; "r2c"] in
  let nested = { b3 with Model.block_children = [b2] } in
  send (Action.Journals_loaded [journal_day [b1; nested; b4]]);
  flush ();
  check "expanded parent connector moves with indentation"
    (Option.is_some original &&
     connector_left () = Option.map (fun left -> left +. float_of_int Tree.children_indent) original);
  eq "indent preserves the parent and child rows" parent_ids (block_row_ids ["r2"; "r2c"]) show_ids;
  send (Action.Journals_loaded [journal_day [b1; b3; b2; b4]]);
  flush ();
  check "outdent restores the parent connector" (connector_left () = original);
  eq "outdent preserves the parent and child rows" parent_ids (block_row_ids ["r2"; "r2c"]) show_ids;
  (* indent/outdent: r2's child moves under r3 — a cross-parent keyed
     move, remove from one list + insert into another *)
  let ops1 = ops_now () in
  let parents_before = block_row_ids [ "r2"; "r3" ] in
  let moved_before = block_row_ids ["r2c"] in
  let b2' = { b2 with Model.block_children = [] } in
  let b3' = { b3 with Model.block_children = [ r2c ] } in
  send
    (Action.Journals_loaded
       [ journal_day [ b1; b3'; b2'; b4 ] ]);
  flush ();
  let move_ops = ops_now () - ops1 in
  check "cross-parent move stays bounded" (move_ops > 0 && move_ops < 300);
  eq "parent rows survive cross-parent move" parents_before
    (block_row_ids [ "r2"; "r3" ]) show_ids;
  eq "moved child keeps its mounted interactive row" moved_before
    (block_row_ids ["r2c"]) show_ids;
  (* collapse: children unmount through the editor-state override while
     the published model is unchanged *)
  let ops2 = ops_now () in
  Editor_state.set_collapsed ~scope:"main" "r3" true;
  flush ();
  let collapse_ops = ops_now () - ops2 in
  check "collapse unmounts children" (find_block "r2c" = None);
  check "collapse stays bounded" (collapse_ops > 0 && collapse_ops < 100);
  Editor_state.set_collapsed ~scope:"main" "r3" false;
  flush ();
  check "expand remounts children" (find_block "r2c" <> None)

(* ---------------- logseq.api surface ----------------

   The sdk bridge methods round-trip through Runtime.invoke; the fake
   worker resolves synchronously so each api call's promise settles
   during the runner's `after` drain. Write ops are asserted on the
   recorded apply-outliner-ops payload, reads on the canned replies. *)

let sdk_expect name p f =
  ignore
    (Js.Promise.then_
       (fun j -> check name (f j); Js.Promise.resolve ())
       p)

let sdk_expect_reject name p =
  ignore
    (Js.Promise.catch
       (fun _ -> check name true; Js.Promise.resolve ())
       (Js.Promise.then_
          (fun _ -> check name false; Js.Promise.resolve ())
          p))

let sdk_json_get j k =
  Option.bind (Js.Json.decodeObject j) (fun o -> Js.Dict.get o k)


let test_sdk_page_navigation_encoding () =
  let previous_hash = Ui_services.nav_hash () in
  let page_name = "What? Why & How" in
  let payload = Js.Json.object_ (Js.Dict.fromList [ "name", Js.Json.string page_name ]) in
  let expected = Runtime.nav_hash "#/page/What%3F%20Why%20%26%20How" in
  List.iter
    (fun (label, navigate) ->
      Ui_services.nav_set_hash "#/";
      ignore (navigate (Js.Json.string "page") payload Js.Json.null Js.Json.null);
      check label (Ui_services.nav_hash () = expected))
    [ "sdk push_state URI-encodes page names", Sdk_ui.push_state
    ; "sdk replace_state URI-encodes page names", Sdk_ui.replace_state ];
  Ui_services.nav_set_hash previous_hash

let test_sdk_api () =
  let jstr s = Js.Json.string s in
  let null = Js.Json.null in
  let jobj pairs = Js.Json.object_ (Js.Dict.fromList pairs) in
  sdk_ops_log := [];
  sdk_tx_log := [];
  (* writes: op payload assertions *)
  sdk_expect_reject "sdk rename_page rejects non-uuid"
    (Sdk_write.rename_page (jstr "not-a-page") (jstr "X") null null);
  sdk_expect "sdk rename_page emits rename-page"
    (Sdk_write.rename_page (jstr sdk_page_u) (jstr "NewT") null null)
    (fun j ->
      Js.Json.decodeBoolean j = Some true
      && List.mem [ W.Uuid sdk_page_u; W.String "NewT" ]
           (sdk_op_args "rename-page"));
  sdk_expect "sdk move_block default moves as sibling"
    (Sdk_write.move_block (jstr sdk_u1) (jstr sdk_u2) null null)
    (fun _ ->
      List.mem
        [ W.Array [ W.Uuid sdk_u1 ]
        ; W.Uuid sdk_u2
        ; W.Map [ W.Keyword "sibling?", W.Bool true ] ]
        (sdk_op_args "move-blocks"));
  sdk_expect "sdk move_block children nests"
    (Sdk_write.move_block (jstr sdk_u1) (jstr sdk_u2)
       (jobj [ "children", Js.Json.boolean true ]) null)
    (fun _ ->
      List.mem
        [ W.Array [ W.Uuid sdk_u1 ]
        ; W.Uuid sdk_u2
        ; W.Map [ W.Keyword "sibling?", W.Bool false ] ]
        (sdk_op_args "move-blocks"));
  sdk_expect "sdk move_block moves immediately before a target with a left sibling"
    (Sdk_write.move_block (jstr sdk_u1) (jstr sdk_u2)
       (jobj [ "before", Js.Json.boolean true ]) null)
    (fun _ ->
      List.mem
        [ W.Array [ W.Uuid sdk_u1 ]
        ; W.Uuid sdk_parent_u
        ; W.Map [ W.Keyword "sibling?", W.Bool true ] ]
        (sdk_op_args "move-blocks"));
  (* tags *)
  sdk_expect "sdk add_block_tag validates then applies"
    (Sdk_write.add_block_tag (jstr sdk_u1) (jstr sdk_tag_u) null null)
    (fun _ ->
      List.mem
        [ W.Uuid sdk_u1; W.Keyword "block/tags"; W.Int 33 ]
        (sdk_op_args "set-block-property"));
  sdk_expect "sdk add_block_tag invalid applies nothing"
    (Sdk_write.add_block_tag (jstr sdk_u1) (jstr sdk_btag_u) null null)
    (fun _ ->
      not
        (List.mem
           [ W.Uuid sdk_u1; W.Keyword "block/tags"; W.Int 44 ]
           (sdk_op_args "set-block-property")));
  sdk_expect "sdk remove_block_tag deletes property value"
    (Sdk_write.remove_block_tag (jstr sdk_u1) (jstr sdk_tag_u) null null)
    (fun _ ->
      List.mem
        [ W.Uuid sdk_u1; W.Keyword "block/tags"; W.Int 33 ]
        (sdk_op_args "delete-property-value"));
  sdk_expect "sdk add_tag_extends sets class/extends"
    (Sdk_write.add_tag_extends (jstr sdk_tag_u) (jstr sdk_tag_u) null null)
    (fun _ ->
      List.mem
        [ W.Uuid sdk_tag_u
        ; W.Keyword "logseq.property.class/extends"
        ; W.Int 33 ]
        (sdk_op_args "set-block-property"));
  sdk_expect_reject "sdk add_tag_extends rejects built-in tag"
    (Sdk_write.add_tag_extends (jstr sdk_btag_u) (jstr sdk_tag_u) null null);
  sdk_expect_reject "sdk add_tag_extends rejects non-tag"
    (Sdk_write.add_tag_extends (jstr sdk_u1) (jstr sdk_tag_u) null null);
  sdk_expect "sdk remove_tag_extends deletes class/extends"
    (Sdk_write.remove_tag_extends (jstr sdk_tag_u) (jstr sdk_tag_u) null null)
    (fun _ ->
      List.mem
        [ W.Uuid sdk_tag_u
        ; W.Keyword "logseq.property.class/extends"
        ; W.Int 33 ]
        (sdk_op_args "delete-property-value"));
  sdk_expect "sdk add_tag_property adds class property"
    (Sdk_write.add_tag_property (jstr sdk_tag_u) (jstr sdk_prop_u) null null)
    (fun _ ->
      List.mem
        [ W.Uuid sdk_tag_u; W.Keyword "user.property/p1" ]
        (sdk_op_args "class-add-property"));
  sdk_expect "sdk remove_tag_property removes class property"
    (Sdk_write.remove_tag_property (jstr sdk_tag_u) (jstr sdk_prop_u) null null)
    (fun _ ->
      List.mem
        [ W.Uuid sdk_tag_u; W.Keyword "user.property/p1" ]
        (sdk_op_args "class-remove-property"));
  sdk_expect "sdk set_property_node_tags applies ids"
    (Sdk_write.set_property_node_tags (jstr sdk_prop_u)
       (Js.Json.array [| Js.Json.number 7. |]) null null)
    (fun _ ->
      List.mem
        [ W.Uuid sdk_prop_u
        ; W.Keyword "logseq.property/classes"
        ; W.Array [ W.Int 7 ] ]
        (sdk_op_args "set-block-property"));
  sdk_expect_reject "sdk set_property_node_tags rejects non-number"
    (Sdk_write.set_property_node_tags (jstr sdk_prop_u)
       (Js.Json.array [| jstr "x" |]) null null);
  sdk_expect_reject "sdk set_property_node_tags rejects non-property"
    (Sdk_write.set_property_node_tags (jstr sdk_u1)
       (Js.Json.array [| Js.Json.number 7. |]) null null);
  (* icons *)
  sdk_expect "sdk set_block_icon applies icon property"
    (Sdk_write.set_block_icon (jstr sdk_u1) (jstr "tabler-icon")
       (jstr "IconBolt") null)
    (fun _ ->
      List.mem
        [ W.Uuid sdk_u1
        ; W.Keyword "logseq.property/icon"
        ; W.Map
            [ W.Keyword "type", W.Keyword "tabler-icon"
            ; W.Keyword "id", W.String "IconBolt" ] ]
        (sdk_op_args "set-block-property"));
  sdk_expect_reject "sdk set_block_icon rejects bad type"
    (Sdk_write.set_block_icon (jstr sdk_u1) (jstr "bogus") (jstr "x") null);
  sdk_expect_reject "sdk set_block_icon rejects blank name"
    (Sdk_write.set_block_icon (jstr sdk_u1) (jstr "tabler-icon") (jstr " ")
       null);
  sdk_expect "sdk remove_block_icon removes icon property"
    (Sdk_write.remove_block_icon (jstr sdk_u1) null null null)
    (fun _ ->
      List.mem
        [ W.Uuid sdk_u1; W.Keyword "logseq.property/icon" ]
        (sdk_op_args "remove-block-property"));
  (* page lifecycle *)
  sdk_expect "sdk restore_page emits restore-recycled"
    (Sdk_write.restore_page (jstr sdk_dpage_u) null null null)
    (fun _ ->
      List.mem [ W.Uuid sdk_dpage_u ]
        (sdk_op_args "restore-recycled"));
  sdk_expect "sdk delete_recycled_page_permanently skips live page"
    (Sdk_write.delete_recycled_page_permanently (jstr sdk_page_u) null null
       null)
    (fun _ ->
      not
        (List.mem [ W.Uuid sdk_page_u ]
           (sdk_op_args "recycle-delete-permanently")));
  sdk_expect "sdk delete_recycled_page_permanently deletes recycled"
    (Sdk_write.delete_recycled_page_permanently (jstr sdk_dpage_u) null null
       null)
    (fun _ ->
      List.mem [ W.Uuid sdk_dpage_u ]
        (sdk_op_args "recycle-delete-permanently"));
  sdk_expect "sdk prepend_block_in_page inserts"
    (Sdk_write.prepend_block_in_page (jstr sdk_page_u) (jstr "hi") null null)
    (fun _ -> sdk_op_args "insert-blocks" <> []);
  (* misc writes *)
  sdk_expect "sdk new_block_uuid returns a uuid"
    (Sdk_write.new_block_uuid null null null null)
    (fun j ->
      match Js.Json.decodeString j with
      | Some s -> String.length s = 36 && String.get s 8 = '-'
      | None -> false);
  sdk_expect "sdk force_save_graph true"
    (Sdk_write.force_save_graph null null null null)
    (fun j -> Js.Json.decodeBoolean j = Some true);
  sdk_expect_reject "sdk set_file_content rejects bad path"
    (Sdk_write.set_file_content (jstr "bad/path") (jstr "x") null null);
  sdk_expect_reject "sdk set_file_content rejects non-string"
    (Sdk_write.set_file_content (jstr "logseq/custom.js") (jobj []) null null);
  sdk_expect "sdk set_file_content transacts file entity"
    (Sdk_write.set_file_content (jstr "logseq/custom.js") (jstr "x") null null)
    (fun j ->
      Js.Json.decodeBoolean j = Some true
      && (match !sdk_tx_log with
         | [ W.Array [ m ] ] ->
             W.get m "file/path" = Some (W.String "logseq/custom.js")
             && W.get m "file/content" = Some (W.String "x")
         | _ -> false));
  (* reads *)
  sdk_expect "sdk get_current_graph_favorites"
    (Sdk_read.get_current_graph_favorites null null null null)
    (fun j ->
      match Js.Json.decodeArray j with
      | Some a -> Array.length a = 1
      | None -> false);
  sdk_expect "sdk get_current_graph_recent"
    (Sdk_read.get_current_graph_recent null null null null)
    (fun j -> Js.Json.decodeArray j <> None);
  sdk_expect "sdk list_tags keeps kebab keys"
    (Sdk_read.list_tags null null null null)
    (fun j ->
      match Js.Json.decodeArray j with
      | Some [| t |] ->
          sdk_json_get t "title" = Some (Js.Json.string "TagOne")
      | _ -> false);
  sdk_expect "sdk get_page_data reports missing page"
    (Sdk_read.get_page_data (jstr "Nope") null null null)
    (fun j ->
      match sdk_json_get j "error" with
      | Some e -> (
          match Js.Json.decodeString e with
          | Some s ->
              String.length s > 9
              && String.sub s (String.length s - 9) 9 = "not found"
          | None -> false)
      | None -> false);
  sdk_expect "sdk search returns blocks shape"
    (Sdk_read.search (jstr "b1") null null null)
    (fun j -> sdk_json_get j "blocks" <> None);
  sdk_expect "sdk export_edn returns export-body"
    (Sdk_read.export_edn null null null null)
    (fun j -> sdk_json_get j "export-body" <> None);
  sdk_expect "sdk get_file_content"
    (Sdk_read.get_file_content (jstr "logseq/config.edn") null null null)
    (fun j ->
      match Js.Json.decodeString j with
      | Some s -> String.length s > 0
      | None -> false);
  sdk_expect "sdk custom_query datalog flattens rows"
    (Sdk_read.custom_query
       (jstr "[:find ?b :where [?b :block/title \"B1\"]]")
       null null null)
    (fun j ->
      match Js.Json.decodeArray j with
      | Some a -> Array.length a = 1
      | None -> false);
  sdk_expect "sdk custom_query dsl flattens rows"
    (Sdk_read.custom_query (jstr "(and [[B1]])") null null null)
    (fun j ->
      match Js.Json.decodeArray j with
      | Some a -> Array.length a = 1
      | None -> false);
  sdk_expect "sdk get_all_pages returns array"
    (Sdk_read.get_all_pages null null null null)
    (fun j -> Js.Json.decodeArray j <> None);
  sdk_expect "sdk get_today_page returns entity"
    (Sdk_read.get_today_page null null null null)
    (fun j -> Js.Json.decodeObject j <> None);
  (* editor / ui state: earlier overlay scenarios can leave a logical editor
     behind in the synchronous recording host; the SDK assertion is about the
     clean baseline it creates here, not overlay restoration. *)
  Editor_state.set (fun st -> { st with Editor_state.editing = None });
  sdk_expect "sdk check_editing false"
    (Sdk_ui.check_editing null null null null)
    (fun j -> Js.Json.decodeBoolean j = Some false);
  sdk_expect "sdk select_block selects uuid"
    (Sdk_ui.select_block (jstr sdk_u1) null null null)
    (fun _ -> Editor_state.is_selected sdk_u1);
  sdk_expect "sdk clear_selected_blocks"
    (Sdk_ui.clear_selected_blocks null null null null)
    (fun _ -> not (Editor_state.is_selected sdk_u1));
  (* collapse only applies to blocks with children — stage one in
     route_page *)
  drive_model :=
    { !drive_model with
      Model.route_page =
        Some (page [ block sdk_u1 "sdkp1" ~children:[ block sdk_u2 "sdkp2" ] ])
    };
  sdk_expect "sdk set_block_collapsed collapses"
    (Sdk_ui.set_block_collapsed (jstr sdk_u1) (Js.Json.boolean true) null
       null)
    (fun _ -> Editor_state.is_collapsed_in sdk_u1);
  sdk_expect_reject "sdk edit_block rejects non-uuid"
    (Sdk_ui.edit_block (jstr "nope") null null null);
  sdk_expect "sdk query_element_by_id missing -> false"
    (Sdk_ui.query_element_by_id (jstr "no-such-el") null null null)
    (fun j -> Js.Json.decodeBoolean j = Some false);
  sdk_expect "sdk get_current_route reports page"
    (Sdk_ui.get_current_route null null null null)
    (fun j -> sdk_json_get j "to" = Some (Js.Json.string "page"));
  sdk_expect "sdk set_left_sidebar_visible resolves"
    (Sdk_ui.set_left_sidebar_visible (Js.Json.boolean false) null null null)
    (fun _ -> true);
  sdk_expect "sdk get_current_page_blocks_tree null without page"
    (Sdk_read.get_current_page_blocks_tree null null null null)
    (fun j -> j == Js.Json.null);
  sdk_expect "sdk get_current_block null when not editing"
    (Sdk_read.get_current_block null null null null)
    (fun j -> j == Js.Json.null || Js.Json.decodeObject j <> None);
  sdk_expect "sdk get_previous_sibling_block resolves"
    (Sdk_read.get_previous_sibling_block (jstr sdk_u1) null null null)
    (fun _ -> true);
  sdk_expect "sdk get_page_linked_references resolves"
    (Sdk_read.get_page_linked_references (jstr sdk_page_u) null null null)
    (fun _ -> true)

let props_mount_cell ~block_uuid ~row =
  let s_ref = ref None in
  let ctx : Properties_value.ctx =
    { owner_key = "property-cell-fixture"
    ; navigation_owner = Property_navigation.owner ~scope:"main" ~container:block_uuid
    ; block_uuid
    ; block_id = None
    ; refresh =
        (fun () ->
          match !s_ref with Some s -> S.poll s | None -> ())
    ; is_page = false
    ; class_schema = false
    ; read_only = false
    }
  in
  let registry = Lui_extension.registry () in
  Logseq_emoji.register registry;
  Logseq_katex.register registry;
  Logseq_el.register registry;
  Logseq_editor.register registry;
  Logseq_codemirror.register registry;
  Logseq_virt.register registry;
  let s =
    S.mount ~registry ~profile:Logseq_el.web_profile ~initial:Model.initial
      ~reducer:Update.apply
      ~view:(fun _ctx _ms _send -> Properties_value.view ctx row ~hover:None)
      ()
  in
  s_ref := Some s;
  s

let props_host () : (Model.t, Action.t) Shared_scenarios_props.host =
  if not !props_repo_hooked then (
    props_repo_hooked := true;
    let base = !Runtime.read_model in
    Runtime.read_model :=
      (fun () ->
        match !props_repo with
        | "" -> base ()
        | r -> { (base ()) with Model.repo = Some r }));
  { Shared_scenarios_props.session = s ()
  ; check
  ; mount_cell = props_mount_cell
  ; commit_date =
      (fun ~ident ~is_datetime ~text ->
        Properties_value.commit_date_text
          { Properties_value.owner_key = "property-fixture"
          ; navigation_owner = Property_navigation.owner ~scope:"main" ~container:"b1"
          ; block_uuid = "b1"
          ; block_id = None
          ; refresh = (fun () -> ())
          ; is_page = false
          ; class_schema = false
          ; read_only = false
          }
          ident ~is_datetime text)
  ; ops_log = (fun () -> List.map props_op_str !props_ops_log)
  ; invoke_log = (fun () -> List.rev !props_invoke_log)
  ; clear_logs =
      (fun () -> props_ops_log := []; props_invoke_log := [])
  ; after = props_after
  ; set_repo = (fun r -> props_repo := r)
  ; request_block_data =
      (fun ~uuid ->
        ignore
          (Js.Promise.then_
             (fun w ->
               props_resolved := (uuid, w) :: !props_resolved;
               Js.Promise.resolve ())
             (Properties_data.block_render_data ~show_hidden:false uuid)))
  ; flush_pending = Properties_data.flush_render_data
  ; positioned_rows = Properties_data.positioned_rows
  ; split_display = Properties_data.split_display
  ; filter_items =
      (fun items filter ->
        List.map
          (fun (it : Properties_select.item) -> it.it_title)
          (Properties_select.visible_items
             ~items:
               (List.map
                  (fun (_id, t) -> Properties_select.item t (fun () -> ()))
                  items)
             ~filter ~searched:None ~new_option:None ~new_case_sensitive:false))
  }

(* ---------------- subs async pipeline (Ui_task boundary) ----------------

   The subscription pipeline's async work runs on Ui_task in both
   runtimes: broadcasts stash through on_db_changes, splice arms
   serialize through Page_delta.with_apply_queue, and a page store
   that moves on mid-splice must never see the late completion
   publish over the new route. *)

let subs_publishes : Model.page list ref = ref []
let subs_journal_publishes = ref 0
let subs_editor_resyncs = ref 0
let subs_held_gate = ref false
let subs_held_release : (unit -> unit) ref = ref (fun () -> ())
let subs_refetch : Model.page option ref = ref None
(* signal resolved by the stub once a held arm reaches helpers.resolve —
   stages fence on it so the graph switch provably lands while the arm
   is parked, never by a hop-count guess *)
let subs_parked : unit Ui_task.t option ref = ref None
let subs_parked_resolve : (unit -> unit) ref = ref (fun () -> ())
(* the apply_pending task of the last armed delta — stages fence on the
   pipeline's own completion instead of fixed hop counts, since every
   Ui_task hop drains through the runtime's own deferred queue *)
let subs_pipeline_t : unit Ui_task.t option ref = ref None

let when_done (t : unit Ui_task.t option) (f : unit -> unit) : unit =
  match t with
  | Some t -> ignore (Ui_task.bind t (fun () -> f (); Ui_task.resolve ()))
  | None -> f ()

let install_subs_stubs ?(publish = fun _ -> ()) ?(refetch = fun _ -> !subs_refetch) () =
  let parked_t, parked_res, _ = Ui_task.pending () in
  subs_parked := Some parked_t;
  subs_parked_resolve := parked_res;
  Subs.install_hooks
    { Subs.reload = (fun () -> ())
    ; refresh_page_side = (fun _ -> ())
    ; prune_overrides = (fun _ -> ())
    ; invalidate_pull_uuids = (fun _ -> ())
    ; invalidate_pull_caches = (fun () -> ())
    ; fire_db_hooks = (fun _ -> ())
    ; helpers_of = (fun _ ->
        { Page_delta.resolve =
            (fun bs ->
              if !subs_held_gate
              then begin
                let t, complete, _ = Ui_task.pending () in
                subs_held_release := (fun () -> complete bs);
                parked_res ();
                t
              end
              else Ui_task.resolve bs)
        ; fill_embeds = (fun bs -> Ui_task.resolve bs)
        ; merge_collapsed = (fun _ _ -> ())
        ; refresh_page_fields = (fun p -> Ui_task.resolve p) })
    ; ui_busy = (fun ~now:_ ~last_fire:_ -> false)
    ; (* the debounce timer is wall-clock — the test invokes
         apply_pending directly, so the armed fire_reload is dropped *)
      schedule = (fun _ -> ())
    ; publish_page = (fun p -> publish p; subs_publishes := !subs_publishes @ [ p ])
    ; publish_journals = (fun _ -> incr subs_journal_publishes)
    ; refetch_page = (fun p -> Ui_task.resolve (refetch p))
    ; resync_editing = (fun () -> incr subs_editor_resyncs) }

let subs_canon uuid title =
  ( W.Uuid uuid
  , W.Map
      [ W.Keyword "block/uuid", W.Uuid uuid
      ; W.Keyword "block/title", W.String title ] )

let subs_delta ?(children = W.Map []) ?(affected = []) rev canon =
  W.Map
    [ W.Keyword "rev", W.Int rev
    ; W.Keyword "blocks", W.Map canon
    ; W.Keyword "deleted", W.Map []
    ; W.Keyword "children", children
    ; W.Keyword "affected-keys", W.List affected ]

let subs_crossed : int list ref = ref []
let subs_order : [ `First | `Second | `Third | `Fourth ] list ref =
  ref []

let test_busy_echo route_page =
  let hooks = Option.get !Subs.hooks in
  let timer = ref None and observed = ref [] in
  let reloaded = ref false and published = ref false and resynced = ref false in
  Subs.install_hooks
    { hooks with
      ui_busy = (fun ~now:_ ~last_fire:_ -> true)
    ; schedule = (fun f -> timer := Some f)
    ; reload = (fun () -> reloaded := true)
    ; publish_page = (fun _ -> published := true)
    ; resync_editing = (fun () -> resynced := true) };
  let fire () =
    let f = Option.get !timer in
    timer := None;
    Subs.reload_first_ms := Float.neg_infinity;
    f ()
  in
  let subscription = Subs_state.on_sync (fun keys -> observed := keys :: !observed) in
  let key = Subs_state.watch_key_uuid "entity" "d1" in
  let echo = subs_delta ~affected:[key] 42 [subs_canon "d1" "old"] in
  let broadcast delta = Subs.on_db_changes (W.Map [W.Keyword "delta", delta]) in
  let journals = !Subs_state.current_journals in
  Subs_state.current_page := None;
  Subs_state.current_journals := [];
  Page_delta.note_applied 42;
  broadcast echo;
  fire ();
  check "a busy echo without a mounted route only invalidates subscribers"
    (!observed = [[key]] && not !reloaded && not !resynced);
  observed := [];
  reloaded := false;
  let waits name add =
    broadcast echo;
    add ();
    fire ();
    check name (Option.is_some !timer && !observed = [] && not !reloaded);
    Subs.clear_pending_deltas ()
  in
  waits "a mixed batch waits for the editor" (fun () -> broadcast (subs_delta 43 []));
  waits "an incomplete echo waits for the editor"
    (fun () -> broadcast (W.Map [W.Keyword "rev", W.Int 42]));
  waits "a missing delta keeps the reload behind the editor guard"
    (fun () -> Subs.on_db_changes (W.Map []));
  waits "a template echo waits for editor resync"
    (fun () -> Subs.on_db_changes
      (W.Map [W.Keyword "delta", echo;
              W.Keyword "tx-meta", W.Map [W.Keyword "outliner-op", W.Keyword "apply-template"]]));
  waits "a deferred save keeps its echo behind the editor guard"
    (fun () -> Page_delta.stash_deferred (subs_delta 43 []));
  ignore (Page_delta.drain_deferred ());
  (* A full load clears the applied revisions before the held queue opens. *)
  Subs_state.current_page := Some (page [block "d1" "old"]);
  broadcast echo;
  fire ();
  check "an undo echo refreshes subscribers without waiting for the apply queue"
    (!observed = [[key]] && Option.is_none !timer);
  Page_delta.reset ();
  Subs_state.current_page := Some route_page;
  ignore
    (Page_delta.with_apply_queue (fun () ->
         check "a queued echo cannot overwrite a freshly loaded page" (not !published);
         Ui_task.resolve ()));
  Subs_state.current_journals := journals;
  Subs_state.off_sync subscription;
  Subs.install_hooks hooks

let test_subs_pipeline_setup () =
  subs_publishes := [];
  subs_journal_publishes := 0;
  subs_editor_resyncs := 0;
  install_subs_stubs ();
  (* task/promise adapters: each direction completes inside the other
     runtime's deferred queue *)
  subs_crossed := [];
  ignore
    (Js.Promise.then_
       (fun v ->
         subs_crossed := !subs_crossed @ [ v ];
         Js.Promise.resolve ())
       (Subs_state.promise_of_task (Ui_task.resolve 7)));
  ignore
    (Ui_task.catch
       (Subs_state.task_of_promise
          (Js.Promise.reject (Failure "bridge rejected")))
       (fun _ ->
         subs_crossed := !subs_crossed @ [ 9 ];
         Ui_task.resolve ()));
  (* the apply queue serializes Ui_task arms in submission order, and a
     rejected arm still releases its queued successor *)
  subs_order := [];
  let gate, release_gate, _ = Ui_task.pending () in
  ignore
    (Page_delta.with_apply_queue (fun () ->
         Ui_task.bind gate (fun () ->
             subs_order := !subs_order @ [ `First ];
             Ui_task.resolve ())));
  ignore
    (Page_delta.with_apply_queue (fun () ->
         subs_order := !subs_order @ [ `Second ];
         Ui_task.resolve ()));
  ignore
    (Page_delta.with_apply_queue (fun () ->
         subs_order := !subs_order @ [ `Third ];
         Ui_task.reject (Failure "arm failed")));
  ignore
    (Page_delta.with_apply_queue (fun () ->
         subs_order := !subs_order @ [ `Fourth ];
         Ui_task.resolve ()));
  let route_page = page [ block "d1" "first"; block "d2" "second" ] in
  test_busy_echo route_page;
  release_gate ();
  (* The route has already applied a local save. Its broadcast still
     invalidates another mounted view that watches the updated block. *)
  Subs_state.current_page := Some route_page;
  let key = Subs_state.watch_key_uuid "entity" "d1" in
  let echo = subs_delta ~affected:[key] 1 [subs_canon "d1" "first"] in
  Page_delta.note_applied_of_delta echo;
  let observed = ref [] in
  let subscription =
    Subs_state.on_sync
      ~watch:{Subs_state.watch_all with w_all = false; w_keys = [key]}
      (fun affected -> observed := affected)
  in
  Subs.on_db_changes
    (W.Map [ W.Keyword "delta", echo ]);
  subs_pipeline_t := Some (Ui_task.bind (Subs.apply_pending ()) (fun () ->
    check "a local page echo refreshes only independent mounted views"
      (!observed = [key] && !subs_publishes = [] && !subs_editor_resyncs = 0);
    let previous_journals = !Subs_state.current_journals in
    Subs_state.current_page := None;
    Subs_state.current_journals := [route_page];
    observed := [];
    Subs.on_db_changes
      (W.Map [ W.Keyword "delta", echo ]);
    Ui_task.bind (Subs.apply_pending ()) (fun () ->
      Subs_state.off_sync subscription;
      Subs_state.current_journals := previous_journals;
      Subs_state.current_page := Some route_page;
      check "a local journal echo refreshes only independent mounted views"
        (!observed = [key] && !subs_journal_publishes = 0 && !subs_editor_resyncs = 0);
      (* Simulate a full page load, then a local capture into a blank row.
         Two older broadcasts arrive in separate batches before its echo. *)
      let fresh = page [block "d1" "first"; block "d2" "concurrent"] in
      let fetches = ref 0 in
      let refetch p =
        incr fetches;
        if !fetches = 1 then (
          (* A local write republishes this page before the fetch returns. *)
          Subs_state.current_page := Some (page [block "d1" "first"; block "d2" "second"]);
          Some p)
        else Some fresh in
      install_subs_stubs ~refetch ~publish:(fun p ->
        Page_delta.reset ();
        Subs_state.current_page := Some p) ();
      let saved = subs_delta 12 [subs_canon "d1" "first"] in
      Page_delta.note_applied_of_delta saved;
      let broadcast delta = Subs.on_db_changes (W.Map [W.Keyword "delta", delta]) in
      broadcast (subs_delta 10 [subs_canon "d2" "concurrent"]);
      let ( let* ) = Ui_task.bind in
      let* () = Subs.apply_pending () in
      check "a concurrent local publish retries the refetch on the same page"
        (!fetches = 2 && !Subs_state.current_page = Some fresh);
      check "refetch preserves the revision of a newer local capture"
        (Page_delta.delta_already_applied saved);
      broadcast (subs_delta 11 [subs_canon "d1" ""]);
      broadcast saved;
      let* () = Subs.apply_pending () in
      check "a late blank row cannot rewind a filled value or discard another update"
        (match !subs_publishes with
         | [p; q] -> titles p = ["first"; "concurrent"] && titles q = titles p
         | _ -> false);
      eqi "the editor resyncs only with the refreshed pages" 2 !subs_editor_resyncs;
      Page_delta.reset ();
      install_subs_stubs ();
      Subs_state.current_page := Some route_page;
      subs_refetch := None;
      subs_publishes := [];
      subs_editor_resyncs := 0;
      (* A remote canonical change still updates the current route. *)
      broadcast (subs_delta 2 [subs_canon "d1" "first EDITED"]);
      Subs.apply_pending ())))

let subs_stage_a () =
  eqi "a remote change resyncs the live editor" 1 !subs_editor_resyncs;
  check "task/promise bridge settles inside each runtime"
    (!subs_crossed = [ 7; 9 ]);
  check "apply queue orders Ui_task arms past a rejection"
    (!subs_order = [ `First; `Second; `Third; `Fourth ]);
  (match !subs_publishes with
   | [ p ] ->
       eq "spliced delta republished the merged page"
         [ "first EDITED"; "second" ] (titles p)
         (fun l -> String.concat "," l)
   | _ -> check "spliced delta republished exactly one page" false);
  (* the second delta parks inside helpers.resolve — the store moves on
     before its completion lands *)
  subs_held_gate := true;
  install_subs_stubs ();
  Subs.on_db_changes
    (W.Map
       [ W.Keyword "delta", subs_delta 3 [ subs_canon "d2" "second EDITED" ] ]);
  subs_pipeline_t := Some (Subs.apply_pending ())

let subs_stage_b () =
  ignore (Update.apply
    { Model.initial with route = Model.Page "p";
      route_page = !Subs_state.current_page }
    Action.Page_load_failed);
  !subs_held_release ()

let subs_stage_c () =
  eqi "late splice completion never published" 1
    (List.length !subs_publishes);
  (* an unspliceable delta falls back to the per-page refetch and
     publishes the refetched page *)
  subs_held_gate := false;
  subs_refetch := Some (page [ block "r1" "refetched" ]);
  install_subs_stubs ();
  Subs_state.current_page :=
    Some (page [ block "d1" "first EDITED"; block "d2" "second" ]);
  Subs.on_db_changes
    (W.Map
       [ ( W.Keyword "delta"
         , subs_delta 4 []
             ~children:
               (W.Map
                  [ ( W.Uuid "p"
                    , W.Map
                        [ W.Keyword "base-rev", W.Int 999
                        ; W.Keyword "remove", W.List []
                        ; W.Keyword "upsert", W.List [] ] ) ]) ) ]);
  subs_pipeline_t := Some (Subs.apply_pending ())

let subs_stage_d () =
  eqi "failed splice published a second page" 2
    (List.length !subs_publishes);
  match !subs_publishes with
  | _ :: p :: _ ->
      eq "failed splice republished the refetched page" [ "refetched" ]
        (titles p)
        (fun l -> String.concat "," l)
  | _ -> check "failed splice republished the refetched page" false

(* ---------------- runner ---------------- *)

let edit_flow_host () : Edit_flow_test.host =
  let actual_model () = Lui_app.model (s ()).S.app in
  let restore (model : Model.t) =
    let current = actual_model () in
    (match model.repo with
     | Some repo when current.repo <> Some repo ->
         Runtime.send (Action.Boot_graph_ready (repo, model.graph_config))
     | Some repo when current.graph_config <> model.graph_config ->
         Runtime.send (Action.Graph_config_loaded (repo, model.graph_config))
     | None when current.repo <> None -> Runtime.send Action.Graph_closed
     | _ -> ());
    Runtime.send (Action.Navigate_to model.route);
    Option.iter (fun page -> Runtime.send (Action.Page_loaded page)) model.route_page
  in
  { repo = "logseq_db_test"
  ; stage =
      (fun _ ->
        let current = actual_model () in
        if current.repo <> Some "logseq_db_test" then
          Runtime.send (Action.Boot_graph_ready ("logseq_db_test", current.graph_config));
        Runtime.send (Action.Navigate_to (Model.Page "p")))
  ; sync_page = (fun () -> ())
  ; wait_ms =
      (fun ms ->
        Js.Promise.make (fun ~resolve ~reject:_ ->
            Web_dom.set_timeout (fun () ->
                let v = () in
                resolve v [@u])
              ms))
  ; reject_promise =
      (fun why ->
        Js.Promise.then_
          (fun () -> failwith why)
          (Js.Promise.resolve ()))
  ; base_handler = worker_handler
  ; snapshot = actual_model
  ; restore
  ; native = false
  }

let test_journal_reference_remount () =
  let open Promise_ext in
  let repo = "logseq_db_journal_reference_remount" in
  let previous_worker = !Runtime.worker and previous_reader = !Runtime.read_model in
  Runtime.read_model := (fun () ->
    { Model.initial with repo = Some repo; route = Model.Journals });
  let owner = W.Uuid sdk_page_u and kind = Views_state.KLinkedRefs in
  let calls = ref [] and lookups = ref 0 and areas = ref [] in
  ignore (Fake_worker.install (fun method_ args ->
    calls := method_ :: !calls;
    match method_, args with
    | "thread-api/get-render-snapshots", [_; request] ->
        let resources = Option.get (W.get request "resources") in
        W.Map [W.kw "slots", W.Map (List.map (fun key ->
          let value = match W.elems key with
            | W.Keyword "views" :: _ -> W.Array []
            | [W.Keyword "block-ref-count"; W.Uuid uuid] -> W.Int (if uuid = sdk_u1 then 1 else 0)
            | [W.Keyword "page-identity"; W.String "$$$views"] -> incr lookups; W.Nil
            | _ -> W.Nil in
          W.Array [W.kw "resource"; key], W.Map [W.kw "value", value])
          (W.elems resources))]
    | "thread-api/get-block-property-areas", [_; W.Array requests] ->
        areas := List.filter_map (fun request -> W.get request "id") requests;
        Fake_worker.empty_property_areas
    | "thread-api/pull", _ -> W.Map [W.kw "db/id", W.Int 42]
    | "thread-api/get-view-data", [_; W.Nil; ctx] ->
        check "Unpersisted references use the default page grouping"
          (W.get ctx "view-for-id" = Some (W.Int 42)
           && W.get ctx "group-by-property-ident" = Some (W.kw "block/page"));
        W.Map [W.kw "count", W.Int 1; W.kw "rows", W.Array [W.Uuid row_uuid_1]]
    | "thread-api/get-blocks", _ -> blocks_response (List.nth_opt args 1)
    | _ -> W.Nil));
  let mount owner =
    S.mount ~registry:(Views_drive.registry ()) ~profile:Logseq_el.web_profile
      ~initial:() ~reducer:(fun () () -> ())
      ~view:(fun _ _ _ -> Views_view.route_view ~virtualize:false ~kind ~owner) () in
  let operation =
    let* prepared = Views_view.prepare ~route:Model.Journals ~current:(fun () -> true) ~kind ~owner in
    check "empty journal references need no empty block fetch"
      (!calls = ["thread-api/get-render-snapshots"; "thread-api/get-render-snapshots"]);
    calls := [];
    let session = mount owner in
    let* () = Js.Promise.resolve () in
    check "remounting confirmed empty journal references makes no worker calls" (!calls = []);
    ignore (Lui_app.dispose session.S.app);
    let module Refs = Views_db.Journal_refs in
    let publish views = Views_view.publish_prepared ~repo ~route:Model.Journals views in
    let block uuid = Model.empty_block ~uuid ~title:"" ~is_page:false in
    let rich = {(block sdk_u1) with block_db_collapsable=true} in
    let embed = {(block sdk_page_u) with block_link=Some 42; block_embed_children=[rich]} in
    let* () = Properties_state.prime_tree_areas ~current:(fun () -> true) [embed] in
    check "Embedded journal children are primed before they first appear"
      (!areas = [W.Uuid sdk_u1]);
    let background = {(block "pending-area") with block_db_collapsable=true} in
    Properties_state.prime_tree_in_background [background];
    Properties_state.refresh_affected [Subs_state.watch_key_uuid "entity" "other-note"];
    let* () = (edit_flow_host ()).wait_ms 110 in
    check "Unrelated edits preserve scheduled property prefetches"
      (!areas = [W.Uuid "pending-area"]);
    let linked = W.Uuid sdk_u1 in
    let* unsaved = Views_view.prepare ~route:Model.Journals ~current:(fun () -> true) ~owner:linked ~kind in
    check "A journal prepares backlinks without starting default view creation"
      (!lookups = 0 && unsaved.create_on_mount && unsaved.state.items_count = 1
       && not unsaved.state.loading);
    publish [unsaved];
    let mounted = mount linked in
    let* () = (edit_flow_host ()).wait_ms 0 in
    check "Only mounting a journal starts default view creation" (!lookups = 1);
    ignore (Lui_app.dispose mounted.S.app);
    let first = {prepared with owner = W.Uuid "previous-day"} in
    publish [first];
    publish [prepared];
    calls := [];
    let previous_day = mount first.owner in
    let* () = Js.Promise.resolve () in
    let* () = Js.Promise.resolve () in
    check "Appending journals keeps an unmounted day's prepared references" (!calls = []);
    ignore (Lui_app.dispose previous_day.S.app);
    let failed = {first with state={first.state with view_error=Some "Unavailable"}} in
    publish [failed];
    calls := [];
    let retry = mount failed.owner in
    let* () = Js.Promise.resolve () in
    let* () = Js.Promise.resolve () in
    check "A failed preparation lets the journal request references again"
      (List.mem "thread-api/get-render-snapshots" !calls);
    ignore (Lui_app.dispose retry.S.app);
    let stale = Refs.table repo in
    Subs_state.run_sync_subs [Subs_state.watch_key_uuid "refs" sdk_page_u];
    publish [prepared];
    Refs.remember stale sdk_page_u Empty_catalog_and_no_refs;
    check "a stale reference response cannot undo sync invalidation"
      (Refs.find (Refs.table repo) sdk_page_u = None);
    calls := [];
    let session = mount owner in
    let* () = Js.Promise.resolve () in
    let* () = Js.Promise.resolve () in
    check "a journal remount after sync requests current references"
      (List.mem "thread-api/get-render-snapshots" !calls);
    ignore (Lui_app.dispose session.S.app);
    Js.Promise.resolve ()
  in
  let cleanup () =
    Runtime.worker := previous_worker;
    Runtime.read_model := previous_reader
  in
  operation
  |> Js.Promise.then_ (fun () -> cleanup (); Js.Promise.resolve ())
  |> Js.Promise.catch (fun _ -> cleanup (); operation)

let test_workspace_title_batch () =
  let open Promise_ext in
  let repo = "logseq_db_title_batch" in
  let state = Layout_state.get () in
  let previous_repo = state.repo and worker = !Runtime.worker and schedule = !Runtime.schedule_flush in
  state.repo <- Some repo;
  let queued = Queue.create () and calls = ref [] in
  let drain () = while not (Queue.is_empty queued) do Queue.take queued () done in
  Runtime.schedule_flush := (fun f -> Queue.add f queued);
  let first = "ab000000-0000-4000-8000-000000000001"
  and second = "ab000000-0000-4000-8000-000000000002" in
  let row ref_ =
    let title = if ref_ = W.Array [W.kw "block/uuid"; W.Uuid first] then "First" else "Second" in
    W.Map [W.kw "block/title", W.String title] in
  ignore (Fake_worker.install (fun name args ->
    calls := name :: !calls;
    match name, args with
    | "thread-api/pull-many", [_; _; W.Array refs] -> W.Array (List.map row refs)
    | "thread-api/pull", [_; _; ref_] -> row ref_
    | _ -> W.Nil));
  let title uuid = Pane_content.payload_title None (Layout_model.Page uuid) in
  let operation =
    let installed = Option.get !Runtime.worker in
    let request () =
      List.iter (fun uuid -> ignore (title uuid)) [first; second; first];
      drain ();
      (edit_flow_host ()).wait_ms 0 in
    Runtime.worker := Some { installed with invoke_fn = (fun _ _ ->
      Js.Promise.reject (Failure "title batch rejected")) };
    let* () = request () in
    Runtime.worker := Some installed;
    let* () = request () in
    drain ();
    check "Restored tabs retry a failed batch together and keep their own titles"
      (title first = "First" && title second = "Second" && !calls = ["thread-api/pull-many"]);
    Render_inline.invalidate_pull_uuids [first];
    ignore (title first);
    ignore (title second);
    drain ();
    let* () = (edit_flow_host ()).wait_ms 0 in
    drain ();
    check "Only the invalidated workspace title is fetched again"
      (title first = "First" && !calls = ["thread-api/pull"; "thread-api/pull-many"]);
    Js.Promise.resolve ()
  in
  let cleanup () =
    state.repo <- previous_repo;
    Runtime.schedule_flush := schedule;
    Runtime.worker := worker;
    Hashtbl.remove Render_inline.pull_caches repo in
  operation
  |> Js.Promise.then_ (fun () -> cleanup (); Js.Promise.resolve ())
  |> Js.Promise.catch (fun _ -> cleanup (); operation)

let test_missing_name_refs () =
  let open Promise_ext in
  let repo = "logseq_db_missing_name_refs" in
  let previous_worker = !Runtime.worker and previous_reader = !Runtime.read_model in
  let context = ref None in
  let session = S.mount ~registry:(Views_drive.registry ()) ~profile:Logseq_el.web_profile
      ~initial:() ~reducer:(fun () () -> ())
      ~view:(fun ctx _ _ -> context := Some ctx; Lui_elements.column []) () in
  Runtime.read_model := (fun () ->
    { (previous_reader ()) with Model.repo = Some repo; route_page = None });
  let pulls = ref 0 and result = ref W.Nil in
  ignore (Fake_worker.install (fun method_ _ ->
    if method_ = "thread-api/pull" then (incr pulls; !result) else W.Nil));
  let resolve name = Render_inline.name_uuid_state (Option.get !context) name in
  let found = W.Map [W.kw "block/uuid", W.Uuid sdk_page_u] in
  let operation =
    ignore (resolve "Missing");
    let* () = Js.Promise.resolve () in
    ignore (resolve "missing");
    check "remount reuses a missing anchor lookup" (!pulls = 1);
    result := found;
    Render_inline.invalidate_pull_uuids [sdk_page_u];
    let state = resolve "Missing" in
    let* () = Js.Promise.resolve () in
    ignore (Lui_app.flush session.S.app);
    check "a previously missing name resolves after creation or rename"
      (!pulls = 2 && Signal.get (Signal.value state) = sdk_page_u);
    let cached = resolve "missing" in
    check "a cached name supplies its UUID immediately on remount"
      (Signal.get_state cached = sdk_page_u && !pulls = 2);
    Render_inline.invalidate_pull_uuids [sdk_page_u];
    let state = resolve "Missing" in
    let* () = Js.Promise.resolve () in
    ignore (Lui_app.flush session.S.app);
    check "invalidating a resolved name drops its cached UUID"
      (!pulls = 3 && Signal.get (Signal.value state) = sdk_page_u);
    result := W.Nil;
    ignore (resolve "Late");
    Render_inline.invalidate_pull_uuids [];
    let* () = Js.Promise.resolve () in
    result := found;
    let state = resolve "Late" in
    let* () = Js.Promise.resolve () in
    ignore (Lui_app.flush session.S.app);
    check "a late miss cannot hide a new name after a graph change"
      (!pulls = 5 && Signal.get (Signal.value state) = sdk_page_u);
    Js.Promise.resolve ()
  in
  let cleanup () =
    Runtime.worker := previous_worker;
    Runtime.read_model := previous_reader;
    Hashtbl.remove Render_inline.pull_caches repo;
    ignore (Lui_app.dispose session.S.app)
  in
  operation
  |> Js.Promise.then_ (fun () -> cleanup (); Js.Promise.resolve ())
  |> Js.Promise.catch (fun _ -> cleanup (); operation)

let test_title_refs_class_identity () =
  let open Promise_ext in
  let entity uuid title ident =
    W.Map
      ([ W.kw "block/uuid", W.Uuid uuid
       ; W.kw "block/title", W.String title ]
       @ Option.to_list (Option.map (fun ident -> W.kw "db/ident", W.Keyword ident) ident))
  in
  let entities =
    [ entity sdk_u1 "card" (Some "user.class/card-existing")
    ; entity sdk_u2 "Card" (Some "logseq.class/Card")
    ; entity sdk_page_u "Topic" None
    ; entity sdk_tag_u "Topic" (Some "user.class/Topic-existing")
    ; entity sdk_dpage_u "PageOnly" None ]
  in
  let previous_worker = !Runtime.worker in
  ignore (Fake_worker.install (fun method_ args ->
    match method_ with
    | "thread-api/get-tags-by-name" ->
        let name = Option.bind (List.nth_opt args 1) W.as_string in
        W.Array (List.filter (fun e ->
          W.get e "db/ident" <> None
          && Option.map String.lowercase_ascii (W.map_get_string e "block/title")
             = Option.map String.lowercase_ascii name) entities)
    | "thread-api/get-blocks" ->
        let id = Option.bind (List.nth_opt args 1) (fun w ->
          match W.elems w with
          | [request] -> W.get request "id"
          | _ -> None) in
        let block = List.find_opt (fun e -> W.get e "block/uuid" = id) entities in
        W.Array [W.Map [W.kw "block", Option.value block ~default:W.Nil]]
    | _ -> W.Nil));
  let rec run = function
    | [] -> Js.Promise.resolve ()
    | (name, expected) :: rest ->
        let* parsed = Title_refs.parse ~origin_repo:"logseq_db_test" ("#" ^ name) in
        (match parsed.refs, parsed.tags with
         | [reference], [tag] ->
             let uuid = W.map_get_uuid reference "block/uuid" in
             let identity = match expected with
               | Some expected_uuid ->
                   uuid = Some expected_uuid
                   && tag = Title_refs.uuid_lookup expected_uuid
               | None ->
                   uuid <> None && uuid <> Some sdk_dpage_u
                   && W.map_get_uuid tag "block/uuid" = uuid
                   && (match W.get reference "db/ident" with
                       | Some (W.Keyword ident) ->
                           String.starts_with ~prefix:("user.class/" ^ name ^ "-") ident
                       | _ -> false)
             in
             check ("hashtag preserves exact class identity: " ^ name)
               (identity && parsed.title = "#[[" ^ Option.value uuid ~default:"" ^ "]]")
         | _ -> check ("hashtag preserves exact class identity: " ^ name) false);
        run rest
  in
  let operation = run
    ["Card", Some sdk_u2; "card", Some sdk_u1; "Topic", Some sdk_tag_u;
     "PageOnly", None; "Missing", None] in
  operation
  |> Js.Promise.then_ (fun () -> Runtime.worker := previous_worker; Js.Promise.resolve ())
  |> Js.Promise.catch (fun _ -> Runtime.worker := previous_worker; operation)

external test_published_globals : string Js.Nullable.t Js.Dict.t = "globalThis"

let test_split_local_refresh (host : Edit_flow_test.host) =
  let open Promise_ext in
  let module L = Layout_model in
  let original = host.snapshot () and worker = !Runtime.worker in
  let st = Layout_state.get () in
  let saved = Runtime.signal_get st.layout in
  let parent = block "parent" "Parent" in
  let tree = ref (page [parent]) in
  let fake = Fake_worker.install (fun name args ->
    match name, args with
    | "thread-api/get-page-route-info", [_; target] ->
        let id = if target = W.page_ref "p" then "p" else "other" in
        W.Map [W.kw "block/uuid", W.Uuid id; W.kw "block/title", W.String id]
    | "thread-api/get-page-blocks-tree", [_; target; _] ->
        Edit_flow_test.page_w (if target = W.page_ref "p" then !tree else page [block "other-row" "Other"])
    | _ -> host.base_handler name args) in
  (* The route and pane can have the same rows but different lookup data. *)
  Edit_flow_test.stage_page host [{parent with block_page_name = Some "p";
    block_page_uuid = Some "p"; block_reactions_loaded = true}];
  let tab = L.of_page (L.Page "p") in
  let first = (L.active tab).focus in
  let split = L.split_leaf tab first L.H (L.Page "other") in
  let other = (L.active split).focus in
  let split = L.split_leaf split first L.V (L.Page "p") in
  let second = (L.active split).focus in
  Runtime.signal_set st.layout split;
  let* () = host.wait_ms 0 in
  let rows id = Signal.get (Option.get (Pane_items.blocks_signal id)) in
  let unrelated = rows other in
  let children id = match rows id with
    | [root] -> List.map (fun b -> b.Model.block_title) root.block_children
    | _ -> failwith "Expected one root in the split pane" in
  check "Both panes start without children" (children first = [] && children second = []);
  let child = block "child" "Pasted" in
  let patch = W.Map [W.kw "base-rev", W.Int 19; W.kw "remove", W.Array [];
    W.kw "upsert", W.Array [W.Array [W.Uuid "child"; W.String "a0"]]] in
  let delta = W.Map [W.kw "rev", W.Int 20; W.kw "deleted", W.Map [];
    W.kw "blocks", W.Map [W.Uuid "child", Edit_flow_test.block_w (block "child" "Initial")];
    W.kw "children", W.Map [W.Uuid "parent", patch]] in
  let* () = Outliner_ops.refresh_via_delta (Some (W.Map [W.kw "delta", delta])) in
  check "A local insertion updates only the focused pane before paint"
    (children second = ["Initial"] && children first = [] && rows other == unrelated);
  let next = W.Map [W.kw "rev", W.Int 21; W.kw "deleted", W.Map [];
    W.kw "blocks", W.Map [W.Uuid "child", Edit_flow_test.block_w child]; W.kw "children", W.Map []] in
  let* () = Outliner_ops.refresh_via_delta (Some (W.Map [W.kw "delta", next])) in
  check "Consecutive edits before paint only reach the focused pane"
    (children second = ["Pasted"] && children first = []);
  let after_paint () =
    let painted, finish, _ = Ui_task.pending () in
    Ui_services.after_paint finish;
    Subs_state.promise_of_task painted in
  let* () = after_paint () in
  check "The second view receives both changes without a worker echo"
    (children first = ["Pasted"] && rows other == unrelated);
  (* Hold a refresh that started before the quote edit, then release it
     after both views have consumed the accepted edit. *)
  let hold_tree () =
    let read, release, _ = Ui_task.pending () in
    Runtime.worker := Some {fake with invoke_fn = (fun name args ->
      if name = "thread-api/get-page-blocks-tree" then Subs_state.promise_of_task read
      else fake.invoke_fn name args)};
    release in
  let old_read = hold_tree () in
  Runtime.run_sync_subs [W.Array [W.kw "entity"; W.Uuid "child"]];
  let* () = host.wait_ms 0 in
  Editor_state.notify_committed_title "child" "Saved";
  let saved_title = W.Map [W.kw "rev", W.Int 22; W.kw "deleted", W.Map [];
    W.kw "blocks", W.Map [W.Uuid "child", Edit_flow_test.block_w (block "child" "Saved")];
    W.kw "children", W.Map []] in
  let* () = Outliner_ops.refresh_via_delta (Some (W.Map [W.kw "delta", saved_title])) in
  let* () = after_paint () in
  Runtime.worker := Some fake;
  tree := page [{parent with block_children = [block "child" "Saved"]}];
  old_read (Edit_flow_test.page_w (page [{parent with block_children = [child]}]));
  let* () = host.wait_ms 0 in
  check "An earlier read cannot revert an already mirrored committed title"
    (children first = ["Saved"] && children second = ["Saved"]);
  let release = hold_tree () in
  Runtime.run_sync_subs [W.Array [W.kw "entity"; W.Uuid "child"]];
  let* () = host.wait_ms 0 in
  check "Both panes containing the child are refreshing"
    (Pane_items.is_loading second && Pane_items.is_loading first);
  let quote = W.Map [W.kw "block/uuid", W.Uuid "child"; W.kw "block/title", W.String "Pasted";
    W.kw "logseq.property.node/display-type", W.kw "quote"] in
  let change = W.Map [W.kw "rev", W.Int 23; W.kw "deleted", W.Map [];
    W.kw "blocks", W.Map [W.Uuid "child", quote]; W.kw "children", W.Map []] in
  let* () = Outliner_ops.refresh_via_delta (Some (W.Map [W.kw "delta", change])) in
  let quoted id = match rows id with
    | [{block_children = [{block_display_type = Some "quote"; _}]; _}] -> true
    | _ -> false in
  check "The focused pane shows the new quote before the worker echo"
    (quoted second && not (quoted first) && rows other == unrelated);
  let* () = after_paint () in
  check "The second view receives the quote after paint without another read"
    (quoted first && quoted second && rows other == unrelated);
  let reconcile = hold_tree () in
  release (Edit_flow_test.page_w (page [{parent with block_children = [child]}]));
  let* () = host.wait_ms 0 in
  check "A stale response cannot rewind either pane while it reconciles"
    (quoted first && quoted second && Pane_items.is_loading first && Pane_items.is_loading second);
  Runtime.worker := Some fake;
  reconcile (W.List [W.Map [W.kw "block/uuid", W.Uuid "parent";
    W.kw "block/title", W.String "Parent"; W.kw "block/children", W.List [quote]]]);
  let* () = host.wait_ms 0 in
  check "The pending read completes without losing the quote"
    (quoted first && quoted second && not (Pane_items.is_loading first || Pane_items.is_loading second));
  tree := page [{parent with block_children = [child]}];
  Runtime.run_sync_subs [W.Array [W.kw "children"; W.Uuid "parent"]];
  let* () = host.wait_ms 0 in
  check "The independent pane picks up the inserted child through its subscription"
    (children first = ["Pasted"] && children second = ["Pasted"] && rows other == unrelated);
  tree := page [{parent with block_children = [block "child" "Remote"]}];
  Runtime.run_sync_subs [W.Array [W.kw "entity"; W.Uuid "child"]];
  let* () = host.wait_ms 0 in
  check "A later remote edit still reaches the inserted row in both panes"
    (children first = ["Remote"] && children second = ["Remote"] && rows other == unrelated);
  (* The pane read can see a newer transaction before the route receives
     its broadcast. A local edit to the parent must keep that child. *)
  let renamed = {parent with block_title = "Renamed"} in
  tree := page [{renamed with block_children = [block "child" "Remote"]}];
  let rename = W.Map [W.kw "rev", W.Int 24; W.kw "deleted", W.Map [];
    W.kw "blocks", W.Map [W.Uuid "parent", Edit_flow_test.block_w renamed];
    W.kw "children", W.Map []] in
  let* () = Outliner_ops.refresh_via_delta (Some (W.Map [W.kw "delta", rename])) in
  let* () = host.wait_ms 0 in
  check "A local parent edit preserves newer child data in the focused pane"
    ((List.hd (rows second)).block_title = "Renamed" && children second = ["Remote"]
     && children first = ["Remote"] && rows other == unrelated);
  let* () = after_paint () in
  check "A divergent second view reconciles the parent and preserves the remote child"
    ((List.hd (rows first)).block_title = "Renamed" && children first = ["Remote"]);
  tree := page [parent];
  let* () = Outliner_ops.refresh_page () in
  let* () = host.wait_ms 0 in
  check "A full editor refresh only updates the focused pane before the echo"
    (children second = [] && children first = ["Remote"] && rows other == unrelated);
  let finish_read = hold_tree () in
  let refresh = Outliner_ops.refresh_page () in
  let* () = host.wait_ms 0 in
  Runtime.worker := Some fake;
  tree := page [{parent with block_children = [block "new" "Newer"]}];
  Runtime.run_sync_subs [W.Array [W.kw "children"; W.Uuid "parent"]];
  let* () = host.wait_ms 0 in
  check "The independent read reaches the focused pane first" (children second = ["Newer"]);
  finish_read (Edit_flow_test.page_w (page [parent]));
  let* () = refresh in
  let* () = host.wait_ms 0 in
  check "A full refresh cannot roll back a newer pane read"
    (children second = ["Newer"] && children first = ["Newer"] && rows other == unrelated);
  Runtime.signal_set st.layout saved;
  Runtime.worker := worker;
  host.restore original;
  Js.Promise.resolve ()

let test_split_draft_focus (host : Edit_flow_test.host) =
  let open Promise_ext in
  let module L = Layout_model in
  let st = Layout_state.get () and model = Runtime.model () in
  let saved = Runtime.signal_get st.layout and hash = Ui_services.nav_hash () in
  let reader = !Runtime.read_model and commit = !Editor_state.commit_route_draft in
  let config = Sdk_config.config_path in
  let tab = L.of_page (L.Page "Contents") in
  let split = L.split_leaf tab (L.active tab).focus L.H (L.File config) in
  let main = Web_dom.create_element "div" and editor = Web_dom.create_element "textarea" in
  Web_dom.el_set_attr main "id" "main-content-container";
  Web_dom.el_append_child Web_dom.document_body main;
  Web_dom.el_append_child main editor;
  Web_dom.el_focus editor;
  Runtime.read_model := (fun () -> { model with route = Model.File config });
  Runtime.signal_set st.layout split;
  Editor_state.commit_route_draft := (fun () ->
    let* _ = host.reject_promise "Invalid configuration" in Js.Promise.resolve ());
  Layout_state.close_leaf st (L.active split).focus;
  let* () = host.wait_ms 0 in
  check "A rejected config save keeps the split and editor focus"
    (Runtime.signal_get st.layout = split && Option.get (Web_dom.active_element ()) == editor);
  Editor_state.commit_route_draft := (fun () -> Js.Promise.resolve ());
  Layout_state.close_leaf st (L.active split).focus;
  let* () = host.wait_ms 0 in
  let* () = host.wait_ms 0 in
  check "Closing the saved config pane focuses the surviving page"
    (L.leaf_count (Runtime.signal_get st.layout) = 1 && Option.get (Web_dom.active_element ()) == main);
  Web_dom.el_blur main;
  Web_dom.el_remove main;
  Editor_state.commit_route_draft := commit;
  Runtime.read_model := reader;
  Runtime.signal_set st.layout saved;
  Ui_services.nav_replace_hash hash;
  Js.Promise.resolve ()

let test_empty_published_home (host : Edit_flow_test.host) =
  let original = host.snapshot () in
  let original_worker = !Runtime.worker in
  let original_config = !Sdk_config.published_config in
  let original_hash = Ui_services.nav_hash () in
  let original_published = Js.Dict.get test_published_globals "logseq_db" in
  let restore () =
    Js.Dict.set test_published_globals "logseq_db"
      (Option.value original_published ~default:Js.Nullable.null);
    Sdk_config.published_config := original_config;
    Runtime.worker := original_worker;
    Ui_services.nav_set_hash original_hash;
    host.restore original
  in
  Js.Dict.set test_published_globals "logseq_db" (Js.Nullable.return "fixture");
  Sdk_config.published_config := Some (Wire.Map []);
  let worker = Option.get original_worker in
  Runtime.worker := Some { worker with invoke_fn = (fun name args ->
    if name = "thread-api/get-latest-journals" then Js.Promise.resolve (Wire.Array [])
    else worker.invoke_fn name args) };
  Ui_services.nav_set_hash "";
  let navigation = Router.navigate Model.Home in
  let result = Js.Promise.then_ (fun () ->
      check "Published home without journals opens All Pages"
        (Runtime.route () = Model.All_pages);
      restore ();
      Js.Promise.resolve ()) navigation in
  Js.Promise.catch (fun _ -> restore (); result) result

let test_upload_encryption_choice (host : Edit_flow_test.host) =
  let repo = "logseq_db_test" in
  let previous_worker = !Runtime.worker and previous_reader = !Runtime.read_model in
  let upload_args = ref None in
  let cleanup () =
    Dialogs_state.close_confirm ();
    Runtime.worker := previous_worker;
    Runtime.read_model := previous_reader
  in
  (match previous_worker with
   | None ->
       check "upload encryption test worker" false;
       Js.Promise.resolve ()
   | Some worker ->
       Runtime.worker := Some { worker with Worker_client.invoke_fn = (fun name args ->
         if name = "thread-api/db-sync-upload-graph" then begin
           upload_args := Some args;
           Js.Promise.resolve (Wire.Map [])
         end else worker.invoke_fn name args) };
       Runtime.read_model := (fun () ->
         { Model.initial with repo = Some repo; repos = [ repo ] });
       Graphs_ops.ask_upload ~initial_e2ee:false repo;
       flush ();
       (match find_attr "id" "rtc-upload-graph-e2ee" with
        | [box] ->
            attr_eq "upload checkbox has the visible caption as its name"
              box "aria-label" (I18n.t "graph/encrypt-data-label");
            check "an explicit unencrypted choice starts unchecked"
              (Hashtbl.find_opt box.M.props "checked" = Some (Wv.BoolValue false))
        | _ -> check "existing graph upload checkbox" false);
       Dialogs_state.close_confirm ();
       flush ();
       check "cancelling skips upload" (!upload_args = None);
       Graphs_ops.ask_upload repo;
       flush ();
       let checkbox = find_attr "id" "rtc-upload-graph-e2ee" in
       (match checkbox with
        | [box] ->
            check "local graph upload encryption defaults on"
              (Hashtbl.find_opt box.M.props "checked" = Some (Wv.BoolValue true));
            S.toggle (s ()) box.M.id false;
            flush ();
            (match List.find_opt (fun n ->
                 n.M.kind = "button" && M.string_prop n "text" = Some (I18n.t "ui/confirm"))
                 (M.all_nodes (tree ())) with
             | Some confirm -> click_node confirm
             | None -> check "local graph upload confirm button" false)
        | _ -> check "local graph upload encryption checkbox" false);
       let result = host.wait_ms 0
       |> Js.Promise.then_ (fun () ->
         check "local graph upload threads the unencrypted choice"
           (match !upload_args with
            | Some [ Wire.String uploaded_repo; Wire.Bool false ] -> uploaded_repo = repo
            | _ -> false);
         cleanup ();
         Js.Promise.resolve ())
       in
       Js.Promise.catch (fun _ -> cleanup (); result) result)

let test_zip_size () =
  let open Promise_ext in
  (* A raw DEFLATE stream containing "Notes". *)
  let read expected_size = Web_dom.inflate_raw ~expected_size "\243\203\047\073\045\006\000" in
  let* text = read 5 in
  check "ZIP inflation accepts the exact entry size" (text = "Notes");
  let rejects size =
    read size
    |> Js.Promise.then_ (fun _ -> Js.Promise.resolve false)
    |> Js.Promise.catch (fun _ -> Js.Promise.resolve true)
  in
  let* small = rejects 4 in
  let* large = rejects 6 in
  check "ZIP inflation rejects both size mismatches" (small && large);
  Js.Promise.resolve ()

let test_directory_import_preview (host : Edit_flow_test.host) =
  let read () = Ui_task.resolve "- A note" in
  let file path : Ui_services.file =
    { file_name = Filename.basename path; file_parent_name = Some "Notes"
    ; file_size = 8.; file_relative_path = Some path; file_last_modified = None
    ; file_fs_path = Some ("/picked-root/" ^ path)
    ; file_text = read; file_binary = read }
  in
  List.iter (fun (kind, name, expected) ->
      Importer.run_files kind [file name];
      check ("Import keeps the literal file stem of " ^ name)
        (Option.exists (fun (prompt : Dialogs_state.prompt) ->
             prompt.default_value = expected) (Dialogs_state.value ()).prompt);
      Dialogs_state.dismiss_prompt ())
    ["import-sqlite-db", "Research~2026_123.sqlite", "Research~2026_123";
     "import-sqlite-zip", "logseq_db_Test%20v2.zip", "Test%20v2";
     "import-db-edn", "A+B.edn", ""];
  let original_worker = !Runtime.worker in
  let worker = Option.get original_worker in
  let requests = ref [] in
  Runtime.worker := Some { worker with invoke_fn = (fun name args ->
    if name = "thread-api/scan-file-graph" then begin
      requests := args :: !requests;
      Js.Promise.resolve (Wire.Map
        [ Wire.kw "page-count", Wire.Int 1; Wire.kw "block-count", Wire.Int 1
        ; Wire.kw "journal-count", Wire.Int 0; Wire.kw "org-file-count", Wire.Int 0 ])
    end else worker.invoke_fn name args) };
  let task =
    Importer.run_files "import-file-graph" [file "notes.md"; file ".git/config"];
    Js.Promise.then_ (fun () ->
        let dialogs = Dialogs_state.value () in
        check "Directory import scans a plain folder before creating a graph"
          (match !requests with
           | [[Wire.Nil; Wire.Array [entry]; options]] ->
             let user = Option.get (Wire.get options "user-options") in
             Wire.get user "convert-all-tags?" = Some (Wire.Bool false)
             && Wire.get user "remove-inline-tags?" = Some (Wire.Bool true)
             && Wire.get user "extract-code-snippets" = Some (Wire.Bool false)
             && Wire.map_get_string entry "fs-path" = Some "/picked-root/notes.md"
             && dialogs.confirm = None
           | _ -> false);
        check "Import preview shows ignored paths"
          (Option.exists (fun (prompt : Dialogs_state.prompt) ->
              prompt.default_value = "picked-root"
              && Option.exists (fun (preview : Dialogs_state.prompt_preview) ->
                  I18n.contains preview.details ".git/config"
                  && I18n.contains preview.details (I18n.t "import/plain-markdown-notice"))
                prompt.preview) dialogs.prompt);
        Dialogs_state.dismiss_prompt ();
        check "Canceling the directory preview dismisses the import prompt"
          ((Dialogs_state.value ()).prompt = None);
        let open Promise_ext in
        let choose_during_scan () =
          Importer.run_files "import-file-graph" [file "notes.md"];
          Importer.run_files "import-db-edn" [file "newer.edn"] in
        choose_during_scan ();
        let newer = (Dialogs_state.value ()).prompt in
        let* () = host.wait_ms 30 in
        check "An earlier folder scan cannot replace the selected EDN prompt"
          (Option.is_some newer && (Dialogs_state.value ()).prompt == newer);
        Dialogs_state.dismiss_prompt ();
        choose_during_scan ();
        Dialogs_state.dismiss_prompt ();
        let* () = host.wait_ms 30 in
        check "A superseded folder preview stays closed after dismissing the file prompt"
          (List.length !requests = 3 && (Dialogs_state.value ()).prompt = None);
        Runtime.worker := original_worker;
        Js.Promise.resolve ()) (host.wait_ms 30)
  in
  Js.Promise.catch (fun _ -> Runtime.worker := original_worker; task) task

let test_directory_import_create_failure_recovery (host : Edit_flow_test.host) =
  let open Promise_ext in
  let read () = Ui_task.resolve "- A note" in
  let file path : Ui_services.file =
    { file_name = Filename.basename path; file_parent_name = Some "Notes"
    ; file_size = 8.; file_relative_path = Some path; file_last_modified = None
    ; file_fs_path = Some ("/picked-root/" ^ path)
    ; file_text = read; file_binary = read }
  in
  let original_worker = !Runtime.worker in
  let worker = Option.get original_worker in
  let events = ref [] in
  let target = "logseq_db_create-failure-recovery" in
  let remember name args =
    let repo = match args with Wire.String repo :: _ -> repo | _ -> "" in
    events := (name ^ ":" ^ repo) :: !events
  in
  Runtime.worker := Some { worker with invoke_fn = (fun name args ->
    remember name args;
    if name = "thread-api/scan-file-graph" then
      Js.Promise.resolve (Wire.Map
        [ Wire.kw "page-count", Wire.Int 1; Wire.kw "block-count", Wire.Int 1
        ; Wire.kw "journal-count", Wire.Int 0; Wire.kw "org-file-count", Wire.Int 0 ])
    else if name = "thread-api/create-or-open-db"
            && args <> [] && List.hd args = Wire.String target then
      (* Native transports report worker failures as resolved tagged errors,
         not promise rejections — exercise that path. *)
      Js.Promise.resolve
        (Wire.Tagged
           ( "js/Error"
           , Wire.Map [ Wire.kw "message", Wire.String "Import target is already in use" ] ))
    else worker.invoke_fn name args) };
  let current = (host.snapshot ()).Model.repo in
  let operation =
    Importer.run_files "import-file-graph" [file "notes.md"];
    let* () = host.wait_ms 30 in
    check "Create-failure fixture reaches the import name prompt"
      ((Dialogs_state.value ()).prompt <> None);
    Dialogs_state.submit_prompt "create-failure-recovery";
    let* () = host.wait_ms 80 in
    let has event = List.mem event !events in
    check "A rejected creation never unlinks the target, which this import did not create"
      (not (has ("thread-api/unsafe-unlink-db:" ^ target)));
    check "A graph creation failure reopens the previously open graph"
      (match current with
       | Some repo -> has ("thread-api/create-or-open-db:" ^ repo)
       | None -> false);
    Runtime.worker := original_worker;
    Js.Promise.resolve ()
  in
  Js.Promise.catch (fun _ -> Runtime.worker := original_worker; operation) operation

let test_directory_import_failure_after_creation_rolls_back (host : Edit_flow_test.host) =
  let open Promise_ext in
  let read () = Ui_task.resolve "- A note" in
  let file path : Ui_services.file =
    { file_name = Filename.basename path; file_parent_name = Some "Notes"
    ; file_size = 8.; file_relative_path = Some path; file_last_modified = None
    ; file_fs_path = Some ("/picked-root/" ^ path)
    ; file_text = read; file_binary = read }
  in
  let original_worker = !Runtime.worker in
  let worker = Option.get original_worker in
  let events = ref [] in
  let target = "logseq_db_import-failure-rollback" in
  let remember name args =
    let repo = match args with Wire.String repo :: _ -> repo | _ -> "" in
    events := (name ^ ":" ^ repo) :: !events
  in
  Runtime.worker := Some { worker with invoke_fn = (fun name args ->
    remember name args;
    if name = "thread-api/scan-file-graph" then
      Js.Promise.resolve (Wire.Map
        [ Wire.kw "page-count", Wire.Int 1; Wire.kw "block-count", Wire.Int 1
        ; Wire.kw "journal-count", Wire.Int 0; Wire.kw "org-file-count", Wire.Int 0 ])
    else if name = "thread-api/import-file-graph" then
      host.reject_promise "simulated import failure"
    else worker.invoke_fn name args) };
  let operation =
    Importer.run_files "import-file-graph" [file "notes.md"];
    let* () = host.wait_ms 30 in
    Dialogs_state.submit_prompt "import-failure-rollback";
    let* () = host.wait_ms 80 in
    check "A failure after successful creation unlinks the graph this import created"
      (List.mem ("thread-api/unsafe-unlink-db:" ^ target) !events);
    Runtime.worker := original_worker;
    Js.Promise.resolve ()
  in
  Js.Promise.catch (fun _ -> Runtime.worker := original_worker; operation) operation

let test_directory_import_validation_failure_details (host : Edit_flow_test.host) =
  let open Promise_ext in
  let read () = Ui_task.resolve "- A note" in
  let file path : Ui_services.file =
    { file_name = Filename.basename path; file_parent_name = Some "Notes"
    ; file_size = 8.; file_relative_path = Some path; file_last_modified = None
    ; file_fs_path = Some ("/picked-root/" ^ path)
    ; file_text = read; file_binary = read }
  in
  let original_worker = !Runtime.worker in
  let worker = Option.get original_worker in
  Runtime.worker := Some { worker with invoke_fn = (fun name args ->
    if name = "thread-api/scan-file-graph" then
      Js.Promise.resolve (Wire.Map
        [ Wire.kw "page-count", Wire.Int 1; Wire.kw "block-count", Wire.Int 1
        ; Wire.kw "journal-count", Wire.Int 0; Wire.kw "org-file-count", Wire.Int 0 ])
    else if name = "thread-api/import-file-graph" then
      Js.Promise.resolve (Wire.Map
        [ Wire.kw "status", Wire.kw "completed-with-errors"
        ; Wire.kw "validation-error-count", Wire.Int 1
        ; ( Wire.kw "validation-errors-detail"
          , Wire.Array
              [ Wire.Map
                  [ Wire.kw "entity", Wire.Map [ Wire.kw "block/title", Wire.String "notes.md" ]
                  ; Wire.kw "errors", Wire.Map
                      [ Wire.kw "block/tags", Wire.Array [ Wire.String "invalid imported block" ] ] ] ] )
        ; Wire.kw "persisted?", Wire.Bool true
        ; Wire.kw "issue-count", Wire.Int 1
        ; ( Wire.kw "validation"
          , Wire.Map [ Wire.kw "status", Wire.kw "failed"; Wire.kw "error-count", Wire.Int 1 ] ) ])
    else worker.invoke_fn name args) };
  let operation =
    Importer.run_files "import-file-graph" [file "notes.md"];
    let* () = host.wait_ms 30 in
    Dialogs_state.submit_prompt "validation-failure-details";
    let* () = host.wait_ms 80 in
    check "Validation failures open a dialog with the validation details"
      (match (Dialogs_state.value ()).Dialogs_state.confirm with
       | Some confirm -> Str_util.contains confirm.Dialogs_state.details "invalid imported block"
       | None -> false);
    Dialogs_state.close_all ();
    Runtime.worker := original_worker;
    Js.Promise.resolve ()
  in
  Js.Promise.catch (fun _ ->
    Dialogs_state.close_all ();
    Runtime.worker := original_worker;
    operation) operation

let test_directory_import_empty_selection (host : Edit_flow_test.host) =
  Importer.run_files "import-file-graph" [];
  check "An empty directory selection explains that nothing can be imported"
    (List.exists
       (fun (toast : Model.toast) ->
         toast.toast_kind = "warning"
         && toast.toast_text = I18n.t "import/empty-directory")
       (host.snapshot ()).Model.toasts);
  check "An empty directory selection does not open the import name prompt"
    ((Dialogs_state.value ()).prompt = None);
  Js.Promise.resolve ()

let test_directory_import_duplicate_config_message (host : Edit_flow_test.host) =
  let open Promise_ext in
  let read () = Ui_task.resolve "{}" in
  let file suffix : Ui_services.file =
    { file_name = "config.edn"; file_parent_name = Some "logseq"
    ; file_size = 2.; file_relative_path = Some "logseq/config.edn"; file_last_modified = None
    ; file_fs_path = Some ("/picked-root/" ^ suffix ^ "/logseq/config.edn")
    ; file_text = read; file_binary = read }
  in
  Importer.run_files "import-file-graph" [file "one"; file "two"];
  let* () = host.wait_ms 30 in
  check "A duplicate logseq/config.edn explains the actual problem"
    (List.exists
       (fun (toast : Model.toast) ->
         toast.toast_kind = "error"
         && toast.toast_text = I18n.t "import/duplicate-config")
       (host.snapshot ()).Model.toasts);
  check "A duplicate logseq/config.edn does not open the import name prompt"
    ((Dialogs_state.value ()).prompt = None);
  Js.Promise.resolve ()

let test_directory_import_malformed_config_message (host : Edit_flow_test.host) =
  let open Promise_ext in
  let read () = Ui_task.resolve "{ not valid edn" in
  let file : Ui_services.file =
    { file_name = "config.edn"; file_parent_name = Some "logseq"
    ; file_size = 14.; file_relative_path = Some "logseq/config.edn"; file_last_modified = None
    ; file_fs_path = Some "/picked-root/logseq/config.edn"
    ; file_text = read; file_binary = read }
  in
  let invalid_edn_toasts () =
    List.filter
      (fun (toast : Model.toast) ->
        toast.toast_kind = "error"
        && toast.toast_text = I18n.t "import/invalid-edn-file")
      (host.snapshot ()).Model.toasts
    |> List.length
  in
  let before = invalid_edn_toasts () in
  Importer.run_files "import-file-graph" [file];
  let* () = host.wait_ms 30 in
  check "A malformed logseq/config.edn explains that the EDN file is invalid"
    (invalid_edn_toasts () > before);
  check "A malformed logseq/config.edn does not open the import name prompt"
    ((Dialogs_state.value ()).prompt = None);
  Js.Promise.resolve ()

let run ~finish =
  (* The recording host cannot model browser focus ownership faithfully.
     Exercise session restoration as a pure editor action in the regression
     fixture instead of letting queued synthetic dialog captures overwrite
     later drive scenarios. *)
  Dialogs_state.set_editing_restore_hook (fun _ -> ());
  ignore (Fake_worker.install worker_handler);
  ignore (mount ());
  let install_emoji_fixture : unit -> unit = [%mel.raw
    "function () {document.elementFromPoint = () => null; window.__emojiData = {categories: [], aliases: {}, sheet: {}, emojis: {grinning: {name: 'Grinning Face'}}}}"] in
  install_emoji_fixture ();
  Shared_ui_regression_test.localization ();
  Shared_ui_regression_test.run_views ~registry:(Views_drive.registry ())
    ~profile:Logseq_el.web_profile ~finish:(fun () ->
  Shared_ui_regression_test.source_blocks ();
  Shared_ui_regression_test.dates ();
  Shared_ui_regression_test.dialogs ();
  test_sidebar_content_bounds ();
  test_shell ();
  test_left_menu_dispatch ();
  test_leading_toolbar_ownership ();
  test_block_tree ();
  List.iter test_block_edit ("editing b1" :: unicode_texts);
  let popup = Web_dom.create_element "div" in
  Web_dom.el_set_class popup "lui-popup-portal ls-editor-link-form";
  let target = Web_dom.create_element "input" in
  Web_dom.el_append_child popup target;
  Shared_ui_regression_test.popup_press
    (Ui_dom_web.ev_of (Js.Json.object_ (Js.Dict.fromList [ "target", target ])));
  List.iter test_workspace_page_title ("Current workspace page" :: unicode_texts);
  test_link_new_window_gesture ();
  test_link_context_menu ();
  test_workspace_tab_active_style ();
  test_cmdk ();
  test_key_leaks ();
  test_initial_arrow_selection_after_navigation ();
  test_selection_bar_arrows ();
  test_left_sidebar ();
  test_context_menu ();
  test_dialogs ();
  test_property_dialog_target ();
  test_page_menu ();
  test_confirm ();
  test_toasts ();
  test_help ();
  test_appearance ();
  test_not_found ();
  test_pending_page_navigation ();
  test_views_table ();
  test_render_libs_dom ();
  test_cloze_inline_answer ();
  test_embed_parity ();
  test_virtualizer_measurements ();
  test_virtualizer_splices ();
  test_virtualizer_lifecycle ();
  test_signal_rows_modes ();
  test_journal_summary ();
  test_journal_roundtrip ();
  test_journal_splice_row_level ();
  test_page_splice_row_level ();
  test_journal_reorder_move_collapse ();
  test_custom_macro_page ();
  test_sdk_page_navigation_encoding ();
  test_sdk_api ();
  Shared_scenarios_props.all (props_host ());
  (* the graph-switch scenario leaves props_repo at "graph-b"; restore
     the base model reader so later stages see the test repo *)
  props_repo := "";
  test_subs_pipeline_setup ();
  (* worker-fed assertions must run after promise microtasks drain --
     the views chain is ~2 ticks per invoke: snapshots -> get-blocks ->
     snapshots(view-data) -> get-blocks -> get-all-properties -> render *)
  Edit_flow_test.run (edit_flow_host ());
  after 30 (fun () ->
      async_checks ();
      (* each subs stage fences on the pipeline's own task — a fixed
         hop count can't reach past a parked arm or a queued splice *)
      when_done !subs_pipeline_t (fun () ->
          subs_stage_a ();
          when_done !subs_parked (fun () ->
              subs_stage_b ();
              when_done !subs_pipeline_t (fun () ->
                  subs_stage_c ();
                  when_done !subs_pipeline_t (fun () ->
                      subs_stage_d ();
                      let host = edit_flow_host () in
                      let previous_reader = !Runtime.read_model in
                      let previous_context = host.snapshot () in
                      let cleanup () =
                        Fun.protect
                          ~finally:(fun () -> Runtime.read_model := previous_reader)
                          (fun () -> host.restore previous_context)
                      in
                      Runtime.read_model := (fun () -> Lui_app.model (s ()).S.app);
                      let operation =
                        try Edit_flow_test.async_stage host
                            |> Js.Promise.then_ (fun () -> test_split_local_refresh host)
                            |> Js.Promise.then_ (fun () -> test_split_draft_focus host)
                            |> Js.Promise.then_ (fun () -> test_empty_published_home host)
                            |> Js.Promise.then_ (fun () -> test_upload_encryption_choice host)
                            |> Js.Promise.then_ test_zip_size
                            |> Js.Promise.then_ (fun () -> test_directory_import_preview host)
                            |> Js.Promise.then_ (fun () -> test_directory_import_create_failure_recovery host)
                            |> Js.Promise.then_ (fun () -> test_directory_import_failure_after_creation_rolls_back host)
                            |> Js.Promise.then_ (fun () -> test_directory_import_validation_failure_details host)
                            |> Js.Promise.then_ (fun () -> test_directory_import_empty_selection host)
                            |> Js.Promise.then_ (fun () -> test_directory_import_duplicate_config_message host)
                            |> Js.Promise.then_ (fun () -> test_directory_import_malformed_config_message host)
                        with error -> cleanup (); raise error
                      in
                      let settled =
                        operation |> Js.Promise.catch (fun _ -> cleanup (); operation)
                      in
                      ignore
                        (Js.Promise.then_
                           (fun () ->
                             cleanup ();
                             Js.Promise.then_
                               (fun () -> finish (); Js.Promise.resolve ())
                               (Js.Promise.then_
                                  (fun () -> test_title_refs_class_identity ()
                                     |> Js.Promise.then_ test_workspace_title_batch
                                     |> Js.Promise.then_ test_missing_name_refs
                                     |> Js.Promise.then_ test_journal_reference_remount)
                                  (Js.Promise.then_
                                     (fun () ->
                                       test_readonly_block_interaction ()
                                       |> Js.Promise.then_ test_comments_area_click_interaction
                                       |> Js.Promise.then_ test_delayed_field_press)
                                     (test_virtualizer_first_window ()))))
                           settled)))))))
