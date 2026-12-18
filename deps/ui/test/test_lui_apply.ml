(* Lui_web apply layer: deterministic + property tests.

   Regression shape this guards: retained children without a DOM presence
   (portal-mounted kinds, same-batch dropped nodes, never-mounted dynamic
   segments, detached platform nodes (post-swap placeholders)
   to a Text node by the document observer) used to corrupt the DOM
   insertion index, so apply raised "DOM child index is out of bounds"
   and popups never mounted.

   Drives the real backend pipeline — Store.apply_batch_with_extensions +
   Lui_web_apply.apply_dom_batch via Lui_web.backend — over Stub_dom and
   asserts after every batch:
   - every retained child whose platform node is attached to a container
     is a DOM child of exactly that container;
   - element platform nodes attached to a container appear in its
     `children` in retained order (the array insertBefore indexes);
   - the DOM-visible retained count never exceeds the container's
     element-child capacity (the insertion-index bound);
   - no foreign platform node lands inside a container;
   - apply never raises.

   The property pass synthesizes random legal op batches — legality is
   checked against the live store (attach state, index bounds, kind
   support, cycle freedom) — under fixed seeds so failures reproduce. *)

open Test_check
module Wv = Lui_protocol
module Store = Lui_web_store
module T = Lui_web_types

external as_node : Js.Json.t -> 'a = "%identity"
external of_json : 'a -> Js.Json.t = "%identity"

(* -- stub-dom views -- *)

let node_type el : int = Stub_dom.get_field el "nodeType"
let is_element el = node_type el = 1

let parent_element el =
  let p : Js.Json.t = Stub_dom.get_field el "parentElement" in
  if Js.testAny p then None else Some p

let collection el name =
  let kids : Js.Json.t = Stub_dom.get_field el name in
  let n = Stub_dom.arr_len kids in
  let rec go i acc =
    if i = n then List.rev acc else go (i + 1) (Stub_dom.arr_at kids i :: acc)
  in
  go 0 []

let dom_children el = collection el "children"
let dom_child_nodes el = collection el "childNodes"

let rec phys_eq_list a b =
  match a, b with
  | [], [] -> true
  | x :: xs, y :: ys -> x == y && phys_eq_list xs ys
  | _ -> false
let detach el =
  match parent_element el with
  | Some _ -> Stub_dom.detach el
  | None -> ()

(* -- renderer over stub dom, real logseq-* adapters -- *)

let make_renderer () =
  Stub_dom.install ();
  let host = Stub_dom.make_element "div" in
  Stub_dom.set_field host "ownerDocument" (Stub_dom.document ());
  let registry = Lui_extension.registry () in
  Logseq_emoji.register registry;
  Logseq_katex.register registry;
  Logseq_el.register registry;
  Logseq_editor.register registry;
  Logseq_codemirror.register registry;
  Logseq_virt.register registry;
  Lui_web.create_with_extensions (as_node host) Wv.String_map.empty
    registry Web_ext_adapters.adapters

let apply renderer gen ops =
  (Lui_web.backend renderer).Wv.apply_batch { Wv.generation = gen; ops }

let ext_fp registry ident =
  match Lui_extension.schema registry ident with
  | Some sch -> Lui_extension.fingerprint sch
  | None -> invalid_arg ("no extension schema " ^ ident)

(* -- retained <-> DOM invariants -- *)

let platform node = Lazy.force node.T.platform_node

let container_of node =
  match Store.standard_kind node with
  | Some kind ->
      of_json
        (Lui_web_util.content_container kind (platform node))
  | None -> of_json (platform node)

let id_of_platform store p =
  T.Node_table.fold
    (fun id n acc ->
      match acc with
      | Some _ -> acc
      | None -> if of_json (platform n) == p then Some id else None)
    store.T.retained_nodes None

let check_dom_invariants renderer tag =
  let store = renderer.T.web_store in
  let all_platforms =
    T.Node_table.fold
      (fun _ n acc -> of_json (platform n) :: acc)
      store.T.retained_nodes []
  in
  T.Node_table.iter
    (fun id node ->
      let container = container_of node in
      let kids = dom_children container in
      let slots = dom_child_nodes container in
      let attached =
        List.filter_map
          (fun cid ->
            match Store.node store cid with
            | Some c -> (
                match parent_element (of_json (platform c)) with
                | Some p when p == container ->
                    Some (cid, of_json (platform c))
                | _ -> None)
            | None -> None)
          (Lui_sequence.to_list node.T.retained_children)
      in
      List.iter
        (fun (cid, platform) ->
          check
            (Printf.sprintf "%s: %d child %d in childNodes" tag id cid)
            (List.exists (fun k -> k == platform) slots);
          check
            (Printf.sprintf "%s: %d child %d in children" tag id cid)
            (not (is_element platform)
            || List.exists (fun k -> k == platform) kids))
        attached;
      let counted = List.length attached in
      check
        (Printf.sprintf "%s: %d bound %d <= children %d" tag id counted
           (List.length kids))
        (counted <= List.length kids);
      let retained_elements =
        List.filter_map
          (fun (_cid, p) -> if is_element p then Some p else None)
          attached
      in
      let dom_platforms =
        List.filter (fun k -> List.exists (fun r -> r == k) retained_elements)
          kids
      in
      let show xs =
        Printf.sprintf "[%s]"
          (String.concat ";"
             (List.map
                (fun k ->
                  match id_of_platform store k with
                  | Some i -> string_of_int i
                  | None -> "?")
                xs))
      in
      if not (phys_eq_list dom_platforms retained_elements) then
        Js.log
          (Printf.sprintf "ORDER node %d dom=%s retained=%s" id
             (show dom_platforms) (show retained_elements));
      check (Printf.sprintf "%s: %d children order" tag id)
        (phys_eq_list dom_platforms retained_elements);
      let foreign =
        List.filter
          (fun k ->
            List.exists (fun p -> p == k) all_platforms
            && not
                 (List.exists (fun (_cid, p) -> p == k) attached))
          kids
      in
      check
        (Printf.sprintf "%s: %d no foreign platform children" tag id)
        (phys_eq_list foreign []))
    store.T.retained_nodes

(* -- deterministic cases -- *)

let test_deterministic () =
  let renderer = make_renderer () in
  let counter = ref 0 in
  let fresh () =
    incr counter;
    !counter
  in
  let gen = ref 0 in
  let run ops =
    incr gen;
    check "apply ok" (apply renderer !gen ops)
  in
  let store = renderer.T.web_store in
  let supported parent child =
    match Store.node store parent, Store.node store child with
    | Some pn, Some cn ->
        Store.retained_child_supported renderer.T.web_extension_registry
          store.T.retained_nodes pn cn
    | _ -> false
  in
  let root = fresh () in
  run [ Wv.CreateNode (root, Wv.Box) ];

  (* overlays shape: container retains an element, a detached platform
     node (post-MO-swap placeholder) and a second element; the insert
     index counts retained children, so the detached slot must be
     skipped — the a4ae9b6 regression shape *)
  let a = fresh () and ext = fresh () and b = fresh () and c = fresh () in
  run
    [ Wv.CreateNode (a, Wv.Box)
    ; Wv.CreateExtension
        ( ext, Logseq_el.identifier "div"
        , ext_fp renderer.T.web_extension_registry
            (Logseq_el.identifier "div") )
    ; Wv.CreateNode (b, Wv.Box) ];
  if supported root ext then (
    run
      [ Wv.InsertChild (root, a, 0); Wv.InsertChild (root, ext, 1)
      ; Wv.InsertChild (root, b, 2) ];
    (* MutationObserver swap: the placeholder's platform element leaves
       the DOM while the node stays retained *)
    (match Store.node store ext with
     | Some e -> detach (of_json (platform e))
     | None -> ());
    run [ Wv.CreateNode (c, Wv.Box); Wv.InsertChild (root, c, 3) ];
    check_dom_invariants renderer "det:detached-child")
  else check "extension child supported" false;

  (* portal-mounted retained children do not advance the DOM index *)
  let menu = fresh () and e = fresh () in
  run [ Wv.CreateNode (menu, Wv.DropdownMenu); Wv.CreateNode (e, Wv.Box) ];
  if supported root menu then (
    run [ Wv.InsertChild (root, menu, 0); Wv.InsertChild (root, e, 1) ];
    check_dom_invariants renderer "det:portal")
  else
    Js.log "note: DropdownMenu under Box unsupported — skipping portal case";

  (* move + remove + drop keep DOM order aligned *)
  run [ Wv.MoveChild (root, b, 0) ];
  check_dom_invariants renderer "det:move";
  run [ Wv.RemoveChild (root, a); Wv.DropNode a ];
  check_dom_invariants renderer "det:drop";
  renderer

(* -- property pass: random legal op sequences.

   Legality is tracked in a shadow of the store's attach state — ops in
   one batch see each other's effects (a node created+inserted in the
   same batch, a child dropped after removal). A legal op that raises is
   a finding; generation resyncs to the store's accepted generation. *)

let kind_pool =
  [ Wv.Box; Wv.Row; Wv.Column; Wv.Stack; Wv.Card; Wv.Scroll; Wv.Text
  ; Wv.Heading; Wv.DropdownMenu; Wv.Overlay ]

let pick xs = List.nth xs (Random.int (List.length xs))

type shadow =
  { mutable s_parent : int option
  ; mutable s_children : int list
  ; s_ext : bool
  ; s_kind : Wv.node_kind option
  ; mutable s_dead : bool }

let gen_ops renderer fresh n =
  let store = renderer.T.web_store in
  let shadow = Hashtbl.create 32 in
  let created = ref [] in
  let pull id =
    match Hashtbl.find_opt shadow id with
    | Some s -> s
    | None -> (
        match Store.node store id with
        | Some n ->
            let s =
              { s_parent = n.T.retained_parent
              ; s_children = Lui_sequence.to_list n.T.retained_children
              ; s_ext = Store.standard_kind n = None
              ; s_kind = Store.standard_kind n
              ; s_dead = false }
            in
            Hashtbl.replace shadow id s;
            s
        | None ->
            { s_parent = None; s_children = []; s_ext = false
            ; s_kind = None; s_dead = true })
  in
  let live id = not (pull id).s_dead in
  let all_ids () =
    T.Node_table.fold
      (fun id _ acc -> if live id then id :: acc else acc)
      store.T.retained_nodes !created
  in
  (* is parent a descendant of child (insert would cycle) *)
  let rec would_cycle child parent =
    child = parent
    || match (pull parent).s_parent with
       | Some p -> would_cycle child p
       | None -> false
  in
  let child_ok parent child =
    let ps = pull parent in
    match ps.s_kind with
    | Some pk -> (
        let cs = pull child in
        if cs.s_ext then Lui_extension.standard_container_supported pk
        else
          match cs.s_kind with
          | Some ck ->
              Wv.can_contain_children pk && Wv.child_kind_supported pk ck
          | None -> false)
    | None -> false
  in
  let insert_shadow parent child index =
    let ps = pull parent in
    let rec ins i acc = function
      | [] -> List.rev (child :: acc)
      | xs when i = 0 -> List.rev_append acc (child :: xs)
      | x :: xs -> ins (i - 1) (x :: acc) xs
    in
    ps.s_children <- ins index [] ps.s_children;
    (pull child).s_parent <- Some parent
  in
  let remove_shadow parent child =
    let ps = pull parent in
    ps.s_children <- List.filter (fun c -> c <> child) ps.s_children;
    (pull child).s_parent <- None
  in
  (* store move_at: remove then reinsert at index *)
  let move_shadow parent child index =
    let ps = pull parent in
    let without = List.filter (fun c -> c <> child) ps.s_children in
    let rec ins i acc = function
      | [] -> List.rev (child :: acc)
      | xs when i = 0 -> List.rev_append acc (child :: xs)
      | x :: xs -> ins (i - 1) (x :: acc) xs
    in
    ps.s_children <- ins index [] without
  in
  let gen_one () =
    let ids = all_ids () in
    let unattached =
      List.filter (fun id -> live id && (pull id).s_parent = None) ids
    in
    let droppable =
      List.filter
        (fun id ->
          live id && (pull id).s_parent = None && (pull id).s_children = [])
        ids
    in
    let attached_pairs =
      List.filter_map
        (fun id ->
          if live id then Option.map (fun p -> (p, id)) (pull id).s_parent
          else None)
        ids
    in
    let parents =
      List.filter
        (fun id ->
          live id
          && (match (pull id).s_kind with
             | Some k -> Wv.can_contain_children k
             | None -> false))
        ids
    in
    match Random.int 100 with
    | x when x < 26 ->
        let id = fresh () in
        let kind = pick kind_pool in
        Hashtbl.replace shadow id
          { s_parent = None; s_children = []; s_ext = false
          ; s_kind = Some kind; s_dead = false };
        created := id :: !created;
        Some (Wv.CreateNode (id, kind))
    | x when x < 30 ->
        let id = fresh () in
        let ident =
          if Random.int 2 = 0 then Logseq_el.identifier "span"
          else Logseq_el.identifier "div"
        in
        Hashtbl.replace shadow id
          { s_parent = None; s_children = []; s_ext = true
          ; s_kind = None; s_dead = false };
        created := id :: !created;
        Some
          (Wv.CreateExtension
             (id, ident, ext_fp renderer.T.web_extension_registry ident))
    | x when x < 34 -> (
        (* DOM drift: an external agent (a MutationObserver swap,
           manual DOM surgery) detaches a platform node while the
           node stays retained — apply must keep indexes sane *)
        let attached_platforms =
          List.filter
            (fun id ->
              match Store.node store id with
              | Some n ->
                  parent_element (of_json (platform n)) <> None
              | None -> false)
            ids
        in
        match attached_platforms with
        | [] -> None
        | _ ->
            let id = pick attached_platforms in
            (match Store.node store id with
             | Some n -> detach (of_json (platform n))
             | None -> ());
            None)
    | x when x < 62 && unattached <> [] && parents <> [] -> (
        let child = pick unattached in
        let parent = pick parents in
        if child_ok parent child && not (would_cycle child parent) then (
          let index = Random.int (List.length (pull parent).s_children + 1) in
          insert_shadow parent child index;
          Some (Wv.InsertChild (parent, child, index)))
        else None)
    | x when x < 78 && attached_pairs <> [] ->
        let parent, child = pick attached_pairs in
        remove_shadow parent child;
        Some (Wv.RemoveChild (parent, child))
    | x when x < 88 -> (
        let movable =
          List.filter
            (fun (p, _c) -> List.length (pull p).s_children > 1)
            attached_pairs
        in
        match movable with
        | [] -> None
        | _ ->
            let parent, child = pick movable in
            let len = List.length (pull parent).s_children in
            let index = Random.int len in
            move_shadow parent child index;
            Some (Wv.MoveChild (parent, child, index)))
    | x when x < 94 && droppable <> [] ->
        let id = pick droppable in
        (pull id).s_dead <- true;
        Some (Wv.DropNode id)
    | _ -> (
        let texty =
          List.filter
            (fun id ->
              live id
              && (match (pull id).s_kind with
                 | Some k -> k = Wv.Text || k = Wv.Heading
                 | None -> false))
            ids
        in
        match texty with
        | [] -> None
        | _ ->
            let id = pick texty in
            if Random.int 2 = 0 then
              Some (Wv.SetProp (id, Wv.TextValue, Wv.StringValue "x"))
            else Some (Wv.RemoveProp (id, Wv.TextValue)))
  in
  let rec go retries acc =
    if List.length acc >= n then acc
    else if retries <= 0 then acc
    else
      match gen_one () with
      | Some op -> go retries (op :: acc)
      | None -> go (retries - 1) acc
  in
  List.rev (go (n * 6) [])

let test_property ?(verbose = false) seed =
  Random.init seed;
  let renderer = make_renderer () in
  let counter = ref 0 in
  let fresh () =
    incr counter;
    !counter
  in
  let root = fresh () in
  let gen = ref 1 in
  let ok = ref (apply renderer !gen [ Wv.CreateNode (root, Wv.Box) ]) in
  if !ok then incr gen;
  let batch = ref 0 in
  while !ok && !batch < 40 do
    incr batch;
    let ops = gen_ops renderer fresh (1 + Random.int 8) in
    if verbose then
      List.iter
        (fun op ->
          Js.log (Printf.sprintf "gen %d op %s" !gen (Lui_wire.encode_op op)))
        ops;
    if ops <> [] then (
      (try
         if apply renderer !gen ops then incr gen
         else (
           check
             (Printf.sprintf "seed %d batch %d apply returned false" seed
                !gen)
             false;
           ok := false)
       with exn ->
         check
           (Printf.sprintf "seed %d batch %d raised: %s" seed !gen
              (Printexc.to_string exn))
           false;
         ok := false);
      if !ok then (
        let before = !failures in
        check_dom_invariants renderer (Printf.sprintf "seed %d" seed);
        if !failures > before then (
          ok := false;
          List.iter
            (fun op -> Js.log ("  op: " ^ Lui_wire.encode_op op))
            ops;
          T.Node_table.iter
            (fun id n ->
              let container = container_of n in
              let kids =
                List.map
                  (fun k ->
                    match id_of_platform renderer.T.web_store k with
                    | Some i -> string_of_int i
                    | None -> "?")
                  (dom_children container)
              in
              Js.log
                (Printf.sprintf
                   "  node %d kind=%s retained=[%s] dom_children=[%s]" id
                   (match Store.standard_kind n with
                    | Some _ -> "std"
                    | None -> "ext")
                   (String.concat ";"
                      (List.map string_of_int (Lui_sequence.to_list n.T.retained_children)))
                   (String.concat ";" kids)))
            renderer.T.web_store.T.retained_nodes)))
  done

let test_internal_link_targets () =
  let renderer = make_renderer () in
  let app = Lui_app.create (Lui_web.backend renderer) "#/all-pages"
      (fun _ url -> url)
      (fun context urls _ -> Lui_elements.column
        [ Left_sidebar_view.nav_route ~sched:context.Lui_ui.ui_scheduler
            ~class_:"all-pages-nav" ~active:false ~title:"Pages"
            ~icon_name:"files" "#/all-pages"
        ; Lui_elements.link ~accessibility_identifier:"updated-route" ~url_signal:urls ~target:`self_ []
        ; Lui_elements.link ~key:"default-target" ~url_signal:urls [] ]) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    let links = T.Node_table.fold (fun id node links ->
      if Store.standard_kind node = Some Wv.Link then (id, node) :: links else links)
        renderer.T.web_store.T.retained_nodes [] in
    let explicit = List.filter (fun (id, _) ->
      Store.property renderer.T.web_store id Wv.TargetValue = Some (Wv.StringValue "_self")) links in
    check "The Pages route and internal links render same-tab DOM targets"
      (List.length explicit = 2 && List.for_all (fun (_, node) ->
        Stub_dom.attr_value (of_json (platform node)) "target" = Some "_self") explicit);
    let updated = List.find (fun (id, _) ->
      Store.property renderer.T.web_store id Wv.AccessibilityIdentifier = Some (Wv.StringValue "updated-route")) links in
    let default = List.find (fun (id, _) ->
      Store.property renderer.T.web_store id Wv.TargetValue = None) links in
    List.iter (fun url ->
      ignore (Lui_app.send app url);
      ignore (Lui_app.flush app);
      List.iter (fun ((id, node), target) ->
        check "URL changes retain the actual DOM anchor and its navigation target"
          (of_json (platform (Option.get (Store.node renderer.T.web_store id))) == of_json (platform node)
           && Stub_dom.attr_value (of_json (platform node)) "href" = Some url
           && Stub_dom.attr_value (of_json (platform node)) "target" = Some target))
        [updated, "_self"; default, "_blank"])
      ["#/all-pages?graph-id=fixture"; ""; "#/page/updated"])

let test_menu_document_keyboard () =
  let renderer = make_renderer () in
  let captured = ref [] and renamed = ref 0 in
  Ui_services.dom_on_document_event ~capture:true "keydown" (fun event ->
    if not (Editor_keys.control_target event) then
      captured := Option.value event.Ui_services.key ~default:"" :: !captured;
    Editor_keys.on_global_key event);
  Ui_services.dom_on_document_event ~capture:true "keydown" Editor_keys.on_keydown;
  ignore (Lui_web.set_event_handler renderer (fun event ->
    (match event with Wv.Press 4 -> incr renamed | _ -> ()); true));
  let ops = Wv.[create_node_op 1 Column; create_node_op 2 Popover;
    set_prop_op 2 RoleValue (StringValue "menu");
    set_prop_op 2 PopupX (FloatValue 64.); set_prop_op 2 PopupY (FloatValue 96.);
    insert_child_op 1 2 0; create_node_op 3 Column; insert_child_op 2 3 0;
    create_node_op 4 MenuItem; set_prop_op 4 PressEnabled (BoolValue true);
    set_prop_op 4 AccessibilityLabel (StringValue "Name"); insert_child_op 3 4 0;
    create_node_op 5 Text; set_prop_op 5 TextValue (StringValue "Name");
    insert_child_op 4 5 0] in
  check "The document keyboard fixture mounts an actual role-menu popover" (apply renderer 1 ops);
  let popup_node = platform (Option.get (Store.node renderer.T.web_store 2)) in
  let popup = Lui_web_util.child_element popup_node 0 in
  Lui_web_util.focus_element_without_scroll popup;
  let send key = Stub_dom.fire_on ~fields:["key", Js.Json.string key]
    (Stub_dom.get_field (Stub_dom.document ()) "activeElement") "keydown" in
  send "ArrowDown";
  let name = platform (Option.get (Store.node renderer.T.web_store 4)) in
  check "Document ArrowDown reaches the menu before block-selection shortcuts"
    (!captured = [] && Stub_dom.get_field (Stub_dom.document ()) "activeElement" == of_json name);
  send "Enter";
  check "Document Enter activates the menu's Name row rather than block editing"
    (!renamed = 1 && !captured = []);
  ignore (apply renderer 2 [Wv.set_prop_op 4 Wv.Enabled (Wv.BoolValue false)]);
  Lui_web_util.focus_element_without_scroll popup;
  send "ArrowDown"; send "Enter";
  check "A disabled Name row does not activate or expose the underlying editor"
    (!renamed = 1 && !captured = []);
  ignore (apply renderer 3 [Wv.detach_subtree_op 4]);
  send "ArrowDown"; send "Enter";
  check "An empty menu keeps navigation out of the underlying editor"
    (!renamed = 1 && !captured = []);
  ignore (apply renderer 4 [Wv.detach_subtree_op 1])

let test_icon_palette_search_lifecycle () =
  let renderer = make_renderer () in
  let () = [%mel.raw "window.__emojiData = require('@emoji-mart/data')"] in
  let previous_schedule = !Runtime.schedule_flush
  and previous_flush = !Runtime.app_flush
  and previous_pending = !Runtime.flush_pending
  and previous_preset = Ui_services.storage_get "ls-icon-color-preset" in
  let window_obj : Js.Json.t = Stub_dom.get_field Stub_dom.global "window" in
  let previous_timeout : Js.Json.t = Stub_dom.get_field window_obj "setTimeout" in
  let timers = Queue.create () in
  Stub_dom.set_field window_obj "setTimeout" (fun callback _ ->
    Queue.add callback timers; Queue.length timers);
  (* Validate every runtime operation with the real Web retained store;
     DOM event synthesis is covered by the browser acceptance flow. *)
  let backend = { (Lui_web.backend renderer) with Wv.apply_batch = (fun batch ->
    Store.apply_batch_with_extensions renderer.T.web_store
      (Lui_web_nodes.platform_node renderer)
      (Lui_web_extensions.extension_platform_node renderer)
      renderer.T.web_extension_registry (fun _ -> true) batch) } in
  let app = Lui_app.create_with_extensions backend
      renderer.T.web_extension_registry () (fun () () -> ())
      (fun _ _ _ -> Icon_picker.picker_view ~del:true ~emoji_only:false
        ~on_chosen:(fun _ -> ()) ~close:(fun () -> ())) in
  Runtime.schedule_flush := (fun _ -> ());
  Runtime.app_flush := (fun () -> ignore (Lui_app.flush app));
  Runtime.flush_pending := false;
  let cleanup () =
    Stub_dom.set_field window_obj "setTimeout" previous_timeout;
    ignore (Lui_app.dispose app);
    Runtime.schedule_flush := previous_schedule;
    Runtime.app_flush := previous_flush;
    Runtime.flush_pending := previous_pending;
    (match previous_preset with
     | Some color -> Ui_services.storage_set "ls-icon-color-preset" color
     | None -> Ui_services.storage_remove "ls-icon-color-preset") in
  let exercise () =
    ignore (Lui_app.start app);ignore (Lui_app.flush app);
    let prop id name = Store.property renderer.T.web_store id name in
    let find predicate = T.Node_table.fold (fun id node found ->
      match found with Some _ -> found | None -> if predicate id node then Some id else None)
      renderer.T.web_store.T.retained_nodes None |> Option.get in
    let window first last =
      let windows = T.Node_table.fold (fun id node acc ->
        if Store.standard_kind node = Some Wv.VirtualList then
          match prop id Wv.VirtualGeneration with
          | Some (Wv.IntValue epoch) -> (id, epoch) :: acc
          | _ -> acc
        else acc) renderer.T.web_store.T.retained_nodes [] in
      List.iter (fun (id, epoch) ->
        ignore (Lui_app.dispatch_event app (Wv.VirtualWindow (id, epoch, first, last, [])))) windows;
      ignore (Lui_app.flush app) in
    let send event =
      ignore (Lui_app.dispatch_event app event);
      ignore (Lui_app.flush app);
      window 0 12;
      Runtime.flush_pending := false in
    let flush_timers () =
      while not (Queue.is_empty timers) do Queue.take timers () done;
      ignore (Lui_app.flush app);
      window 0 12;
      Runtime.flush_pending := false in
    let trigger () = find (fun id _ ->
      match prop id Wv.StyleClass with
      | Some (Wv.StringValue value) -> List.mem "color-picker" (String.split_on_char ' ' value)
      | _ -> false) in
    let rec button_owner id =
      let node = Option.get (Store.node renderer.T.web_store id) in
      if List.mem (Store.standard_kind node) [Some Wv.Button;Some Wv.ToggleButton] then id
      else button_owner (Option.get node.T.retained_parent) in
    let icons_tab = find (fun id _ -> prop id Wv.TextValue = Some (Wv.StringValue "Icons")) in
    let icons_tab = button_owner icons_tab in
    send (Wv.Press icons_tab);
    let count () = T.Node_table.length renderer.T.web_store.T.retained_nodes in
    let first_window_count = count () in
    window 500 512;
    check "scrolling the full icon catalog releases earlier row scopes"
      (count () <= first_window_count + 30
       && not (T.Node_table.fold (fun id _ found -> found ||
         prop id Wv.AccessibilityLabel = Some (Wv.StringValue "123"))
         renderer.T.web_store.T.retained_nodes false));
    window 0 12;
    for _ = 1 to 3 do
      send (Wv.Press (trigger ()));
      let preset = find (fun id _ -> prop id Wv.BackgroundValue = Some (Wv.StringValue "#5e69d2")) in
      send (Wv.Press preset);
      let search = find (fun _ node -> Store.standard_kind node = Some Wv.SearchField) in
      send (Wv.TextChanged (search, "star"));
      flush_timers ();
      check "real web icon search survives closing its color palette"
        (T.Node_table.fold (fun id _ found -> found || prop id Wv.AccessibilityLabel = Some (Wv.StringValue "Star"))
          renderer.T.web_store.T.retained_nodes false);
      let clear = find (fun id _ -> prop id Wv.AccessibilityLabel =
        Some (Wv.StringValue (I18n.t "icon/clear-search"))) in
      send (Wv.Press clear);
      check "clearing icon search preserves its input and empties its query"
        (prop search Wv.TextValue = Some (Wv.StringValue ""))
    done in
  match exercise () with
  | () -> cleanup ()
  | exception error -> Js.log2 "icon palette lifecycle failure" error; cleanup (); raise error

let test_quick_add_retained_store () =
  let renderer = make_renderer () in
  let previous_schedule = !Runtime.schedule_flush
  and previous_flush = !Runtime.app_flush
  and previous_pending = !Runtime.flush_pending
  and previous_quick_add = !Quick_add_state.st
  and previous_quick_value = !Quick_add_state.latest
  and previous_editor = !Editor_state.st
  and previous_fields = !Editor_state.field_sigs_opt
  and previous_settings = !Settings_state.st in
  Quick_add_state.st := None;
  Quick_add_state.latest := Quick_add_state.empty;
  Editor_state.st := None;
  let backend = { (Lui_web.backend renderer) with Wv.apply_batch = (fun batch ->
    Store.apply_batch_with_extensions renderer.T.web_store
      (Lui_web_nodes.platform_node renderer)
      (Lui_web_extensions.extension_platform_node renderer)
      renderer.T.web_extension_registry (fun _ -> true) batch) } in
  let app = Lui_app.create_with_extensions backend renderer.T.web_extension_registry
    { Model.initial with repo = Some "logseq_db_First graph" }
    (fun model repo -> { model with repo = Some repo })
    (fun _ctx ms _send -> Dialogs_view.dialog_view "quick-add" ms) in
  Runtime.schedule_flush := (fun _ -> ());
  Runtime.app_flush := (fun () -> ignore (Lui_app.flush app));
  Runtime.flush_pending := false;
  let cleanup () =
    ignore (Lui_app.dispose app);
    Runtime.schedule_flush := previous_schedule;
    Runtime.app_flush := previous_flush;
    Runtime.flush_pending := previous_pending;
    Quick_add_state.st := previous_quick_add;
    Quick_add_state.latest := previous_quick_value;
    Editor_state.st := previous_editor;
    Editor_state.field_sigs_opt := previous_fields;
    Settings_state.st := previous_settings in
  let exercise () =
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    let contains_text text = T.Node_table.fold (fun id _ found -> found ||
      Store.property renderer.T.web_store id Wv.TextValue =
        Some (Wv.StringValue text))
      renderer.T.web_store.T.retained_nodes false in
    let contains_title () = contains_text (I18n.t "editor.quick-add/title") in
    check "empty Quick Add dialog mounts in the real web retained store" (contains_title ());
    check "Quick Add displays the active graph without its storage prefix"
      (contains_text "First graph");
    check "empty Quick Add dialog has no note" (not (contains_text "Note"));
    Quick_add_state.set (fun _ -> {Quick_add_state.page_uuid = Some "quick-page";
      blocks = [Test_check.block "quick-note" "Note"]});
    ignore (Lui_app.flush app);
    check "populated Quick Add dialog mounts in the real web retained store" (contains_title ());
    check "populated Quick Add dialog renders its note" (contains_text "Note");
    ignore (Lui_app.send app "logseq_db_Another graph");
    ignore (Lui_app.flush app);
    check "Quick Add updates its graph label without removing the note"
      (contains_text "Another graph" && not (contains_text "First graph")
       && contains_text "Note");
    Quick_add_state.set (fun state -> {state with Quick_add_state.blocks = []});
    ignore (Lui_app.flush app);
    check "clearing Quick Add removes the note without unmounting its dialog"
      (contains_title () && not (contains_text "Note")) in
  match exercise () with
  | () -> cleanup ()
  | exception error -> Js.log2 "Quick Add retained-store failure" error; cleanup (); raise error

let run () =
  test_icon_palette_search_lifecycle ();
  ignore (test_deterministic ());
  if Array.exists (fun a -> a = "verbose") Sys.argv then
    test_property ~verbose:true 7
  else
    List.iter test_property
      [ 17; 23; 42; 99; 7; 3; 11; 13; 19; 29; 31; 37; 41; 43; 47 ]
;;
