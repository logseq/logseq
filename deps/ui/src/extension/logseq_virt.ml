(* logseq-virt extension — the virtualized-list scroll boundary on web.

   The web backend virtualizes with @tanstack/virtual-core (Virtualizer
   bound to an outer scroll element). This extension owns the DOM
   contract that machinery needs — the parts a kind cannot carry
   (absolute translateY row positioning, the signal-driven spacer
   height, and the attrs the [data_attrs] vocabulary does not cover).

   Roles (the "role" prop selects the contract the adapter stamps):
     list    — .ls-virt-list root: carries the list id and the caller's
               data-* hooks (data-viewport-type). [attach] binds the
               Virtualizer to it after mount.
     spacer  — .ls-virt-spacer: total-height sizer holding the
               absolutely positioned rows.
     row     — .ls-virt-row[data-index]: translateY position the
               Virtualizer measures through the MutationObserver.
     region  — eager-mode scaffold wrapper carrying the virtuoso-era
               attrs (data-virtuoso-scroller, data-index,
               data-item-index, data-testid) plus the inline styles
               [data_attrs] cannot express (position:relative,
               overflow-anchor, box-sizing).

   The virtualizer machinery (instance registry, scroll_to_*, the
   MutationObserver measure path) and the IntersectionObserver row
   visibility contract live here because they are behaviors of the
   scroll boundary itself, not of any single view site. Native hosts
   keep their own twins (native/) and ignore this file's adapter. *)

open Lui_protocol
open Lui_web_types
module W = Webapi.Dom
module V = Virtualizer
module D = Web_dom

let identifier = "logseq-virt"

let web_profile =
  { Lui_protocol.profile_os = WebOS; Lui_protocol.profile_host = WebHost }

let schema =
  Lui_extension.component identifier [ web_profile ]
    true (* rows carry arbitrary view children *)
    (* logseq-virt nodes nest (region > list > spacer > row) and row
       interiors emit logseq-<tag>/editor/codemirror widgets *)
    (identifier :: Logseq_el.child_identifiers
     @ [ Logseq_editor.identifier ])
    [ Lui_extension.property "role" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "index" Lui_extension.IntScalar false None
    ; Lui_extension.property "offset" Lui_extension.FloatScalar false
        None
    ; Lui_extension.property "height" Lui_extension.FloatScalar false
        None
    ; Lui_extension.property "style" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "data-attrs" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "style-class" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "accessibility-identifier"
        Lui_extension.StringScalar false None
    ]
    []

let register registry =
  Lui_extension.register_component registry schema

(* -- emit -- *)

let emit ?key ~role ~props ~signal_props children : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  let node = Lui_ui.extension context identifier in
  Option.iter (Lui_ui.key context node) key;
  Lui_ui.extension_property context node "role" (StringValue role);
  List.iter
    (fun (name, value) ->
      Lui_ui.extension_property context node name value)
    props;
  List.iter
    (fun (name, s) ->
      Lui_ui.extension_property_signal context node name
        (Logseq_el.own context s))
    signal_props;
  (match parent with
   | Some p -> Lui_ui.append context p node
   | None -> ());
  Lui_elements.mount_children context node children;
  node)

let data_attr_props attrs =
  if attrs = [] then []
  else [ ("data-attrs", StringValue (data_attrs_encode attrs)) ]

(* generic scaffold wrapper — attrs + the inline style [data_attrs]
   cannot carry *)
let region ?key ?(style_class = "") ?(data_attrs = []) ?(style = "")
    (children : Lui_elements.t list) : Lui_elements.t =
  emit ?key ~role:"region"
    ~props:
      (data_attr_props data_attrs
       @ (if style = "" then [] else [ ("style", StringValue style) ])
       @
       if style_class = "" then []
       else [ ("style-class", StringValue style_class) ])
    ~signal_props:[] children

(* the virtualizer boundary element (.ls-virt-list); [attach] resolves
   it by id once the node lands in the document *)
let container ?key ~id ?(style_class = "ls-virt-list")
    ?(data_attrs = []) (children : Lui_elements.t list) : Lui_elements.t
    =
  emit ?key ~role:"list"
    ~props:
      ([ ("accessibility-identifier", StringValue id)
       ; ("style-class", StringValue style_class) ]
       @ data_attr_props data_attrs)
    ~signal_props:[] children

(* total-height sizer; [height_s] is a FloatValue px signal *)
let spacer ?key ~(height_s : wire_value Signal.signal)
    (children : Lui_elements.t list) : Lui_elements.t =
  emit ?key ~role:"spacer" ~props:[] ~signal_props:[ ("height", height_s) ]
    children

(* positioned row; [index_s] is IntValue, [offset_s] FloatValue px *)
let row ?key ~(index_s : wire_value Signal.signal)
    ~(offset_s : wire_value Signal.signal)
    (children : Lui_elements.t list) : Lui_elements.t =
  emit ?key ~role:"row" ~props:[]
    ~signal_props:[ ("index", index_s); ("offset", offset_s) ]
    children

(* -- virtualizer machinery (moved from virt_list) -- *)

type element = V.element

external get_by_id : string -> element option = "getElementById"
  [@@mel.scope "document"] [@@mel.return nullable]

external query_selector_all : element -> string -> Js.Json.t
  = "querySelectorAll" [@@mel.send]

external nl_to_array : Js.Json.t -> element array = "from"
  [@@mel.scope "Array"]

external bounding_rect : element -> Js.Json.t = "getBoundingClientRect"
  [@@mel.send]

external rect_top : Js.Json.t -> float = "top" [@@mel.get]

external rect_height : Js.Json.t -> float = "height" [@@mel.get]

external rect_width : Js.Json.t -> float = "width" [@@mel.get]

external get_attr : element -> string -> string option = "getAttribute"
  [@@mel.send] [@@mel.return nullable]

external query_selector : element -> string -> element option = "querySelector"
  [@@mel.send] [@@mel.return nullable]

external node_type : element -> int = "nodeType" [@@mel.get]

external scroll_top : element -> float = "scrollTop" [@@mel.get]

type mutation_observer
type observe_opts
type mutation_record
type resize_observer
type resize_entry

external new_observer_records :
  (mutation_record array -> unit) -> mutation_observer
  = "MutationObserver" [@@mel.new]

external rec_added : mutation_record -> Js.Json.t = "addedNodes"
  [@@mel.get]

external rec_removed : mutation_record -> Js.Json.t = "removedNodes"
  [@@mel.get]

external observe_opts : childList:bool -> subtree:bool -> observe_opts
  = "" [@@mel.obj]

external observe :
  mutation_observer -> element -> observe_opts -> unit = "observe"
  [@@mel.send]

external disconnect : mutation_observer -> unit = "disconnect"
  [@@mel.send]

external new_resize_observer : (resize_entry array -> unit) -> resize_observer
  = "ResizeObserver" [@@mel.new]

external entry_target : resize_entry -> element = "target" [@@mel.get]

external resize_observe : resize_observer -> element -> unit = "observe"
  [@@mel.send]

external resize_unobserve : resize_observer -> element -> unit = "unobserve"
  [@@mel.send]

external resize_disconnect : resize_observer -> unit = "disconnect"
  [@@mel.send]

external new_event : string -> D.ev = "Event" [@@mel.new]
external wheel_delta_mode : D.ev -> int = "deltaMode" [@@mel.get]

type touch
type touches
type listener_options
external event_touches : D.ev -> touches = "touches" [@@mel.get]
external touch_count : touches -> int = "length" [@@mel.get]
external touch_at : touches -> int -> touch = "item" [@@mel.send]
external touch_y : touch -> float = "clientY" [@@mel.get]
external listener_options : passive:bool -> listener_options = "" [@@mel.obj]
external listen_with_options : element -> string -> (D.ev -> unit) -> listener_options -> unit
  = "addEventListener" [@@mel.send]
external remove_listener_capture : element -> string -> (D.ev -> unit) -> bool -> unit
  = "removeEventListener" [@@mel.send]

let wheel_scroll viewport event =
  let unit_size = match wheel_delta_mode event with
    | 1 -> 16.
    | 2 -> viewport
    | _ -> 1. in
  unit_size *. D.ev_delta_y event

let mount_scrollbar ?request ~label list_el scroll_el =
  let owner = Option.get (D.el_parent scroll_el) in
  let scrollbar = D.create_element "input" in
  let marker = "data-virtual-scrollbar" in
  D.el_set_type scrollbar "range";
  D.el_set_attr scrollbar "class" "ls-virt-scrollbar";
  D.el_set_attr scrollbar "aria-label" label;
  D.el_set_attr scrollbar "aria-orientation" "vertical";
  D.el_set_attr scrollbar "aria-controls" (D.el_id scroll_el);
  D.el_set_attr scrollbar "min" "0";
  D.el_set_attr scrollbar "step" "1";
  D.el_set_attr scrollbar "hidden" "";
  D.el_set_attr scroll_el marker "";
  D.el_set_attr owner marker "";
  D.el_insert_adjacent scroll_el "afterend" scrollbar;
  let requested_offset () =
    match request with
    | Some (offset, _) -> offset ()
    | None -> scroll_top scroll_el
  in
  let update_value () =
    D.el_set_value scrollbar
      (string_of_int (int_of_float (Float.round (requested_offset ()))))
  in
  let set_offset offset =
    match request with
    | Some (_, set) -> set offset
    | None ->
        D.el_set_scroll_top scroll_el offset;
        (* Notify the virtualizer before this task yields. *)
        D.el_dispatch scroll_el (new_event "scroll")
  in
  D.el_on scrollbar "input" (fun _ ->
    set_offset (float_of_string (D.el_value scrollbar)));
  D.el_on scrollbar "wheel" (fun event ->
    D.ev_prevent_default event;
    set_offset (requested_offset () +. wheel_scroll (D.el_client_height scroll_el) event));
  let on_scroll _ = update_value () in
  D.el_on scroll_el "scroll" on_scroll;
  let resize = new_resize_observer (fun _ ->
    let viewport = D.el_client_height scroll_el in
    let extent = D.el_scroll_height scroll_el in
    if extent > viewport && viewport > 0. then begin
      D.el_remove_attr scrollbar "hidden";
      D.el_set_attr scrollbar "max" (string_of_int (int_of_float (extent -. viewport)));
      D.el_style_set_property scrollbar "--ls-virt-thumb-height"
        (Printf.sprintf "%.2fpx" (Float.min viewport (Float.max 24. (viewport *. viewport /. extent))));
      update_value ()
    end else
      D.el_set_attr scrollbar "hidden" "")
  in
  resize_observe resize list_el;
  resize_observe resize scroll_el;
  fun () ->
    resize_disconnect resize;
    D.el_remove_listener scroll_el "scroll" on_scroll;
    D.el_remove scrollbar;
    D.el_remove_attr scroll_el marker;
    D.el_remove_attr owner marker

external set_timeout_id : (unit -> unit) -> int -> int = "setTimeout"
  [@@mel.scope "window"]

external clear_timeout : int -> unit = "clearTimeout"
  [@@mel.scope "window"]

type vrow = { v_index : int; v_key : string; v_start : float; v_preview : float option }

type vstate = { v_rows : vrow list; v_total : float }

(* live virtualizer instances keyed by their list element id — callers
   can drive scroll_to_index/scroll_to_key (e.g. editor
   scroll-to-block) *)
let instances : (string, V.t) Hashtbl.t = Hashtbl.create 8

(* item-key -> scroll-into-view closures, one per mounted list — lets a
   caller scroll to a row it only knows by key (e.g. a block uuid that
   fell outside the rendered window) without tracking list ids *)
let key_scrollers : (string, string -> bool) Hashtbl.t = Hashtbl.create 8

let instance_of list_id = Hashtbl.find_opt instances list_id

let scroll_to_key key =
  ignore
    (Hashtbl.fold
       (fun _ f acc -> if f key then true else acc)
       key_scrollers false)

(* editor_actions pulls the editing row back into view through this hook
   (a direct reference would close a module cycle via Block_selection) *)
let () = Editor_state.scroll_key_into_view := scroll_to_key

let scroll_to_index list_id index ?align () =
  match instance_of list_id with
  | Some v -> V.scroll_to_index v index (V.scroll_to_options ?align ())
  | None -> ()

let scroll_to_offset list_id offset =
  match instance_of list_id with
  | Some v -> V.scroll_to_offset v offset
  | None -> ()

let id_counter = ref 0

let fresh_id () =
  incr id_counter;
  "ls-virt-" ^ string_of_int !id_counter

let flush_now () = Runtime.flush_now ()

(* ?virtualized=true forces windowing — both the Virt_list gate and the
   visibility sync key off it (cljs use-virtual-list-opts) *)
let force_virtualized () =
  Ui_services.nav_query_param "virtualized" = Some "true"

(* -- row visibility contract (moved from pages/virtual_scroll.ml) --

   cljs ports block/page lists through react-virtuoso: a
   [data-virtuoso-scroller] wrapper, [data-index] rows, and unmounting
   of off-viewport rows. The OCaml UI keeps every row mounted and lets
   an IntersectionObserver toggle `visibility` instead — the layout box
   is preserved (stable scrollHeight, scrollIntoView still works) while
   off-viewport rows report as hidden, matching the observable contract
   without a real unmounting virtualizer.

   While a pointer is held down (block range selection), the same
   intersection callback plays the role of cljs virtuoso's
   items-rendered: the selection extends to each newly visible row's
   block. *)

type io
type io_opts

external io_opts : rootMargin:string -> io_opts = "" [@@mel.obj]

external new_io : (Js.Json.t array -> unit) -> io_opts -> io
  = "IntersectionObserver" [@@mel.new]

external io_observe : io -> Js.Json.t -> unit = "observe" [@@mel.send]

external entry_get : Js.Json.t -> string -> Js.Json.t = ""
  [@@mel.get_index]

external entry_bool : Js.Json.t -> string -> bool = "" [@@mel.get_index]

let set_visibility entry =
  let target = entry_get entry "target" in
  let visibility =
    if entry_bool entry "isIntersecting" then "" else "hidden"
  in
  Web_dom.js_set (Web_dom.js_get target "style") "visibility"
    (Js.Json.string visibility)

let io = ref None

let observer () =
  match !io with
  | Some o -> o
  | None ->
      let o =
        new_io
          (fun entries -> Array.iter set_visibility entries)
          (* cljs virtuoso mounts rows up to 254px beyond the viewport
             (increase-viewport-by / overscan 254) *)
          (io_opts ~rootMargin:"254px")
      in
      io := Some o;
      o

(* virt_list's onChange calls this with the rendered window's edge row
   in the scroll direction — cljs virtuoso items-rendered boundary.
   Unlike a per-entry intersection walk it can't regress the range when
   a stale row fires its observer late *)
let extend_drag uuid =
  if Block_selection.is_down () then Block_selection.extend_to uuid

(* observe every [data-index] row under a [data-virtuoso-scroller] once;
   rows LUI rebuilds lose the marker and get re-observed *)
let sync () =
  if force_virtualized () then
    let o = observer () in
    Array.iter
      (fun row ->
        match Web_dom.el_get_attr row "data-vs" with
        | Some _ -> ()
        | None ->
            Web_dom.el_set_attr row "data-vs" "1";
            io_observe o row)
      (Web_dom.query_selector_all_arr
         "[data-virtuoso-scroller] [data-index]")

(* measure every mounted [data-index] row, then prune dropped nodes *)
let measure_rows ~journals ~measure list_el (v : V.t) =
  (* Nested table windows own their own row indices. *)
  let selector = if journals then ":scope > * > [data-index]" else "[data-index]" in
  let items = nl_to_array (query_selector_all list_el selector) in
  Array.iter
    (fun el -> V.measure_element v (Js.Nullable.return el))
    items;
  V.measure_element v Js.Nullable.null;
  (* During user scrolling measureElement only registers the observer.
     Batch geometry reads before resizeItem can republish the window. *)
  if journals && V.is_scrolling v then begin
    let sizes = Array.map (fun el ->
      let index = int_of_string (Option.get (get_attr el "data-index")) in
      index, measure el) items in
    Array.iter (fun (index, size) ->
      if size > 0. then V.resize_item v index size) sizes
  end;
  (* freshly mounted rows need IntersectionObserver registration for
     pointer-down range selection (cljs virtuoso items-rendered) *)
  sync ()

let projection_row_selector = "[data-projection-key][data-projection-section]"

let projection_row element =
  match get_attr element "data-projection-key" with
  | Some _ -> Some element
  | None -> query_selector element projection_row_selector

let measure_projection_row on_measure element height =
  match projection_row element with
  | None -> ()
  | Some row ->
      (match get_attr row "data-projection-key",
             get_attr row "data-projection-section" with
       | Some key, Some section ->
           let kind =
             if String.length key >= 7 && String.sub key 0 7 = "header:" then "header"
             else if String.length key >= 7 && String.sub key 0 7 = "footer:" then "footer"
             else "block"
           in
           let spacer_height =
             if kind <> "footer" then 0. else
             Array.fold_left (fun total spacer -> total +. rect_height (bounding_rect spacer)) 0.
               (nl_to_array (query_selector_all row "[data-projection-spacer]"))
           in
           on_measure key section kind (Float.max 0. (height -. spacer_height))
       | _ -> ())

let observe_projection_rows (ctx : Lui_ui.ui_context) ~root_id ~on_measure ~on_width_change =
  let active = ref true in
  let attach_timer = ref (-1) and sync_timer = ref (-1) in
  let cleanup = ref (fun () -> ()) in
  let attach () =
    match get_by_id root_id with
    | None -> ()
    | Some root ->
        let observed : (string, element) Hashtbl.t = Hashtbl.create 64 in
        let last_width = ref None in
        let measure element =
          measure_projection_row on_measure element
            (rect_height (bounding_rect element))
        in
        let notify_width () =
          let width = rect_width (bounding_rect root) in
          match !last_width with
          | Some previous when Float.abs (width -. previous) <= 0.5 -> false
          | _ ->
              last_width := Some width;
              on_width_change width;
              true
        in
        let resize =
          new_resize_observer (fun entries ->
            let width_changed = ref false in
            Array.iter
              (fun entry ->
                if entry_target entry == root then
                  width_changed := notify_width () || !width_changed)
              entries;
            if !width_changed then Hashtbl.iter (fun _ row -> measure row) observed;
            Array.iter
              (fun entry ->
                let target = entry_target entry in
                if target != root then measure target)
              entries)
        in
        let sync_rows () =
          if !active then begin
            let present = Hashtbl.create 64 in
            let rows = nl_to_array (query_selector_all root projection_row_selector) in
            Array.iter
              (fun row ->
                match get_attr row "data-projection-key" with
                | None -> ()
                | Some key ->
                    Hashtbl.replace present key ();
                    (match Hashtbl.find_opt observed key with
                     | Some previous when previous == row -> ()
                     | Some previous ->
                         resize_unobserve resize previous;
                         resize_observe resize row;
                         Hashtbl.replace observed key row;
                         measure row
                     | None ->
                         resize_observe resize row;
                         Hashtbl.replace observed key row;
                         measure row))
              rows;
            let stale =
              Hashtbl.fold
                (fun key _ stale ->
                  if Hashtbl.mem present key then stale else key :: stale)
                observed []
            in
            List.iter
              (fun key ->
                match Hashtbl.find_opt observed key with
                | None -> ()
                | Some row ->
                    resize_unobserve resize row;
                    Hashtbl.remove observed key)
              stale
          end
        in
        let schedule_sync () =
          if !sync_timer < 0 then
            sync_timer := set_timeout_id
              (fun () -> sync_timer := -1; sync_rows ()) 0
        in
        let contains_projection_row node =
          node_type node = 1
          && (get_attr node "data-projection-key" <> None
              || Array.length
                   (nl_to_array (query_selector_all node projection_row_selector)) > 0)
        in
        let mutations =
          new_observer_records (fun records ->
            let relevant =
              Array.exists
                (fun record ->
                  let nodes =
                    Array.append (nl_to_array (rec_added record))
                      (nl_to_array (rec_removed record))
                  in
                  Array.exists contains_projection_row nodes)
                records
            in
            if relevant then schedule_sync ())
        in
        observe mutations root (observe_opts ~childList:true ~subtree:true);
        resize_observe resize root;
        sync_rows ();
        cleanup := (fun () ->
          resize_disconnect resize;
          disconnect mutations;
          Hashtbl.clear observed)
  in
  attach_timer := set_timeout_id attach 0;
  Signal.on_dispose ctx.ui_scope (fun () ->
    active := false;
    if !attach_timer >= 0 then clear_timeout !attach_timer;
    if !sync_timer >= 0 then clear_timeout !sync_timer;
    !cleanup ())

(* Measuring a tall row can shrink the forward window several times within
   one frame. Keep its already mounted trailing rows while scrolling down,
   bounded by one window. Read their updated offsets from the virtualizer. *)
let rows_of last_mounted (v : V.t) =
  let items = V.get_virtual_items v in
  let count = Array.length items in
  if count = 0 then (last_mounted := -1; [])
  else
    let last = V.item_index items.(count - 1) in
    let stop =
      if !last_mounted > last && V.is_scrolling v
         && Js.Nullable.toOption (V.scroll_direction v) = Some "forward"
         && !last_mounted < Array.length (V.measurements_cache v)
      then min !last_mounted (last + count)
      else last
    in
    last_mounted := stop;
    let prepend it rest =
      { v_index = V.item_index it; v_key = V.item_key it; v_start = V.item_start it; v_preview = None } :: rest
    in
    let rec trailing i acc =
      if i <= last then acc
      else trailing (i - 1) (prepend (V.measurements_cache v).(i) acc)
    in
    Array.fold_right prepend items (trailing stop [])

(* Appending a page needs no key table. Only a splice that moves keys
   needs to match the remaining items against their previous positions. *)
let update_versions versions ~key_of ~same_item old items =
  let n = Array.length old and m = Array.length items in
  let dirty = ref (n <> m) in
  let update key before after =
    if not (same_item before after) then begin
      dirty := true;
      let version = Option.value (Hashtbl.find_opt versions key) ~default:0 in
      Hashtbl.replace versions key (version + 1)
    end
  in
  let rec prefix i =
    if i = n || i = m then i
    else if old.(i) == items.(i) then prefix (i + 1)
    else
      let key = key_of items.(i) in
      if key <> key_of old.(i) then i
      else begin
        update key old.(i) items.(i);
        prefix (i + 1)
      end
  in
  let first = prefix 0 in
  if first = m then begin
    for i = first to n - 1 do
      Hashtbl.remove versions (key_of old.(i))
    done
  end else if first < n then begin
    dirty := true;
    let previous = Hashtbl.create (n - first) in
    for i = first to n - 1 do
      Hashtbl.add previous (key_of old.(i)) old.(i)
    done;
    for i = first to m - 1 do
      let key = key_of items.(i) in
      match Hashtbl.find_opt previous key with
      | None -> ()
      | Some before ->
          Hashtbl.remove previous key;
          update key before items.(i)
    done;
    Hashtbl.iter (fun key _ -> Hashtbl.remove versions key) previous
  end;
  !dirty

(* The horizontal table scroller captures CSS sticky positioning. Follow the
   virtualizer's vertical viewport without creating a second scroll region. *)
let attach_table_header ctx list_el scroll_el =
  match D.el_closest list_el ".ls-table-rows" with
  | None -> ()
  | Some table ->
      Option.iter (fun header ->
        let update () =
          let top = rect_top (bounding_rect scroll_el) -. rect_top (bounding_rect table) in
          let offset = Float.max 0. (Float.min top (D.el_client_height list_el)) in
          D.el_style_set_property header "translate" (Printf.sprintf "0 %.2fpx" offset)
        in
        let on_scroll _ = update () in
        let on_focus event =
          Option.iter (fun el ->
            if D.is_element el && D.el_get_attr el "data-table-keyboard-nav" = Some "true" then begin
              let top = rect_top (bounding_rect scroll_el) +. rect_height (bounding_rect header) in
              let delta = rect_top (bounding_rect el) -. top in
              if delta < 0. then D.el_set_scroll_top scroll_el (scroll_top scroll_el +. delta)
            end) (D.ev_target event) in
        let resize = new_resize_observer (fun _ -> update ()) in
        resize_observe resize table;
        D.el_on table "focusin" on_focus;
        D.el_on scroll_el "scroll" on_scroll;
        Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
          resize_disconnect resize;
          D.el_remove_listener table "focusin" on_focus;
          D.el_remove_listener scroll_el "scroll" on_scroll;
          D.el_style_set_property header "translate" ""))
        (query_selector table ".ls-table-header")

(* Attach after the host commits the list element, before the browser paints
   the first window. The list scope owns cleanup. *)
(* Resolve the scroll owner from the mounted list. The active pane's ID
   moves on focus, but an existing virtualizer stays with its own pane. *)
let list_with_scroll list_id parent_id =
  Option.bind (get_by_id list_id) (fun list ->
    let local =
      if parent_id = "main-content-container" then D.el_closest list ".ls-pane-scroll"
      else None in
    let parent = match local with Some _ -> local | None -> get_by_id parent_id in
    Option.map (fun scroll -> list, scroll) parent)

let attach (ctx : Lui_ui.ui_context) st margin list_id scroll_parent_id
    data versions key_of overscan estimate_size pin_key pin_sig data_sig
    ?can_preview ?on_projection_measure ?on_projection_width same_item on_end =
  match list_with_scroll list_id scroll_parent_id with
  | Some (list_el, scroll_el) ->
      (* The sidebar's inner list owns vertical scrolling. Measure rows,
         position the header and reveal keyboard focus in the same pane. *)
      let scroll_el =
        if scroll_parent_id = "main-content-container"
           && Option.is_some (D.el_closest list_el ".ls-table-rows") then
          Option.value (D.el_closest list_el ".sidebar-item-list") ~default:scroll_el
        else scroll_el in
      attach_table_header ctx list_el scroll_el;
      let scrollbar_label = get_attr list_el "data-scrollbar-label" in
      let fixed_rows = Option.is_some scrollbar_label in
      let cleanup_scrollbar =
        Option.map (fun label -> mount_scrollbar ~label list_el scroll_el)
          scrollbar_label
      in
      margin :=
        rect_top (bounding_rect list_el)
        -. rect_top (bounding_rect scroll_el)
        +. scroll_top scroll_el;
      let index_of_key key =
        let rec idx i =
          if i >= Array.length !data then -1
          else if key_of !data.(i) = key then i
          else idx (i + 1)
        in
        idx 0
      in
      let last_scroll = ref (scroll_top scroll_el) in
      let last_width = ref None in
      let width_measure_timer = ref (-1) in
      let phase=ref `Starting in
      let last_mounted = ref (-1) in
      let sample_list_width () =
        match on_projection_width with
        | None -> `Unchanged
        | Some on_width ->
            let width = rect_width (bounding_rect list_el) in
            (match !last_width with
             | Some previous when Float.abs (width -. previous) <= 0.5 ->
                 `Unchanged
             | previous ->
                 last_width := Some width;
                 on_width width;
                 if Option.is_some previous then `Changed else `Initial)
      in
      let measure el =
        let height = rect_height (bounding_rect el) in
        Option.iter (fun on_measure -> measure_projection_row on_measure el height)
          on_projection_measure;
        height in
      let measure_mounted = measure_rows ~journals:(Option.is_some can_preview) ~measure list_el in
      let notify_list_width v =
        match sample_list_width () with
        | `Changed when !width_measure_timer < 0 ->
            width_measure_timer := set_timeout_id
              (fun () ->
                width_measure_timer := -1;
                if !phase = `Active then measure_mounted v)
              0
        | _ -> ()
      in
      let motion = ref Outline_motion.Steady in
      let last_move = ref 0. in
      let frame_pending = ref false in
      let rec publish ?(sync_scroll = false) v = match !phase with
      | `Starting | `Disposed -> ()
      | `Active ->
        notify_list_width v;
        let rows = rows_of last_mounted v in
        let rows =
          match pin_key () with
          | Some key
            when not (List.exists (fun r -> r.v_key = key) rows) -> (
              (* keep the pinned row mounted even when it is off-window
                 (e.g. the focused editor's block after a scroll jump or
                 an insert just below the rendered edge) *)
              match index_of_key key with
              | -1 -> rows
              | i when i >= Array.length (V.measurements_cache v) -> rows
              | i ->
                  let r =
                    { v_index = i
                    ; v_key = key
                    ; v_preview = None
                    ; v_start = V.item_start (V.measurements_cache v).(i)
                    }
                  in
                  let rec insert = function
                    | x :: rest when x.v_start <= r.v_start ->
                        x :: insert rest
                    | l -> r :: l
                  in
                  insert rows)
          | _ -> rows
        in
        let rows =
          match can_preview with
          | None -> rows
          | Some eligible -> begin
            let open Outline_motion in
            let offset = scroll_top scroll_el in
            if Block_selection.is_down () then motion := Steady
            else if sync_scroll && offset <> !last_scroll then begin
              (* TanStack coalesces scroll events. Normalize movement to a frame. *)
              let now = Js.Date.now () in
              let elapsed = Float.min 64. (Float.max 16. (now -. !last_move)) in
              last_move := now;
              let distance = Float.abs (offset -. !last_scroll) *. 16. /. elapsed in
              let height = D.el_client_height scroll_el in
              let clipped = offset +. height >= D.el_scroll_height scroll_el -. 1. in
              let fast = fast_step ~distance ~height ~clipped ~previous:(!motion = Fling) in
              motion := advance !motion ~fast ~pending:true
            end else if not (V.is_scrolling v) then
              motion := advance !motion ~fast:false ~pending:true;
            if !motion = Steady then rows else begin
              let previous = (Signal.sample (Signal.value st)).v_rows in
              let mounted = Hashtbl.create (List.length previous) in
              List.iter (fun row -> if row.v_preview = None then
                Hashtbl.add mounted row.v_key ()) previous;
              Option.iter (fun key -> Hashtbl.replace mounted key ()) (pin_key ());
              (* Measurements can publish repeatedly within one frame. *)
              let budget = ref (if !frame_pending then 0 else mount_limit !motion) in
              let pending = ref false in
              let rows = List.map (fun row ->
                let fresh = not (Hashtbl.mem mounted row.v_key)
                  && eligible !data.(row.v_index) in
                if defer_row !motion budget ~fresh then begin
                  pending := true;
                  let height = V.item_size (V.measurements_cache v).(row.v_index) in
                  {row with v_preview = Some height}
                end else row) rows in
              if !motion = Settling then begin
                if not !pending then motion := Steady
                else if not !frame_pending then begin
                  frame_pending := true;
                  D.request_animation_frame (fun () ->
                    frame_pending := false;
                    if !phase = `Active && !motion = Settling then publish v)
                end
              end;
              rows
            end
          end
        in
        if Option.is_some can_preview then
          Outline_viewport_state.set_fling ctx (!motion = Outline_motion.Fling);
        Signal.set st { v_rows = rows; v_total = V.get_total_size v };
        (* scroll-driven republishes must commit inside this task — the
           deferred flush leaves the freshly scrolled viewport empty for
           whole frames (white gaps); flush_now is re-entrancy-guarded
           so a publish fired mid-flush just marks the pass dirty *)
        Runtime.flush_now ();
        if fixed_rows then sync ();
        (* the last data row rendered — ask the owner for the next page
           (journals scroll-back pagination; a no-op hook on fixed-size
           lists) *)
        (if !phase=`Active then match List.rev rows with
         | r :: _ when r.v_index >= Array.length !data - 1 -> on_end ()
         | _ -> ());
        (* cljs virtuoso items-rendered: while a block-range drag is in
           progress the selection extends to the boundary row in the
           scroll direction — a stale mid-range row must never shrink
           it. Direction follows the scroll offset, not the rendered
           start — an overscan row appearing at the edge is not a
           scroll *)
        if !phase=`Active then begin
          let cur_scroll = scroll_top scroll_el in
          let dir =
            if cur_scroll > !last_scroll then Some `Down
            else if cur_scroll < !last_scroll then Some `Up
            else None
          in
          last_scroll := cur_scroll;
          match dir, rows with
          | Some `Down, _ :: _ ->
              (match List.nth_opt rows (List.length rows - 1) with
               | Some r when r.v_index < Array.length !data ->
                   extend_drag (key_of !data.(r.v_index))
               | _ -> ())
          | Some `Up, first :: _ ->
              if first.v_index < Array.length !data then
                extend_drag (key_of !data.(first.v_index))
          | _ -> ()
        end
      in
      (* adaptive estimation: unmeasured rows start at the caller's
         static estimate, but once real measurements arrive the estimate
         follows their exponential moving average. Fixed 32px guesses
         undershoot real journal rows (~75px) so hard that fast
         scrolling overshoots the estimated document end — the window
         then covers pure gap and every row unmounts (white frames) *)
      (* The virtualizer may revisit every unmeasured row on each resize.
         Retain estimates only while their source rows are unchanged. *)
      let estimates = ref [||] in
      let update_estimates old items =
        if Option.is_some can_preview then
          estimates := Array.mapi (fun i item ->
            if i < Array.length old && item == old.(i) then !estimates.(i)
            else estimate_size i) items
      in
      let measured_avg = ref 0. in
      let estimate_adaptive i =
        (* Re-estimating skipped days from the last measured row moves the
           entire viewport when a preview becomes an interactive row. *)
        if Option.is_some can_preview then !estimates.(i)
        else if !measured_avg = 0. then estimate_size i else !measured_avg
      in
      let note_measurement height =
        if height > 0. then
          measured_avg :=
            if !measured_avg = 0. then height
            else (!measured_avg *. 0.8) +. (height *. 0.2)
      in
      let options () =
        V.options ~count:(Array.length !data)
          ~getScrollElement:(fun () -> Js.Nullable.return scroll_el)
          ~estimateSize:estimate_adaptive ~scrollToFn:V.element_scroll
          ~observeElementRect:V.observe_element_rect
          ~observeElementOffset:V.observe_element_offset
          ~onChange:(fun inst sync_scroll -> publish ~sync_scroll inst)
          ~getItemKey:(fun i -> key_of !data.(i))
          ~overscan ~scrollMargin:!margin ~initialOffset:(scroll_top scroll_el)
          ~useAnimationFrameWithResizeObserver:true
          (* the default measurement is offsetHeight (integer) —
             fractional row heights (headings, code blocks) get
             truncated and the next row then overlaps the remainder; a
             border-box rect keeps sub-pixel heights *)
          ~measureElement:(fun el _entry _inst ->
            let height = measure el in
            note_measurement height;
            height)
          ()
      in
      (* seed the item array with the items signal's current value before
         the virtualizer's first window is computed — the subscription
         below only delivers later emissions, so anything the signal
         already holds (a splice that landed between mount and this
         deferred attach, or an already-loaded page) would otherwise
         leave count=0 and the spacer blank until the next publish *)
      (match data_sig with
       | Some s -> data := Signal.sample s
       | None -> ());
      update_estimates [||] !data;
      let v = V.make (options ()) in
      let list_resize =
        match on_projection_width with
        | None -> None
        | Some _ ->
            let resize =
              new_resize_observer (fun entries ->
                if Array.exists
                     (fun entry -> entry_target entry == list_el)
                     entries
                then notify_list_width v)
            in
            resize_observe resize list_el;
            Some resize
      in
      Hashtbl.replace instances list_id v;
      Hashtbl.replace key_scrollers list_id (fun key ->
          match index_of_key key with
          | -1 -> false
          | i ->
              if !motion <> Outline_motion.Steady then begin
                motion := Outline_motion.Steady;
                publish v
              end;
              let it = V.get_virtual_items v in
              let rendered =
                Array.exists (fun r -> V.item_index r = i) it
              in
              (* scrolling an already-rendered row is a no-op — skip it
                 so focus retries don't churn the virtualizer
                 mid-mount *)
              if not rendered then
                V.scroll_to_index v i
                  (V.scroll_to_options ~align:"auto" ());
              true);
      let cleanup = V.did_mount v in
      (* the pin target can change without a virtualizer onChange
         (editing moved to an off-window row — an insert below the
         rendered edge) — republish so its row mounts immediately *)
      let pin_sub =
        match pin_sig () with
        | Some s ->
            (* only republish when the pin target itself changed —
               keystrokes bump the same state signal but don't move the
               pin *)
            let last_pin = ref (pin_key ()) in
            Some
              (Signal.subscribe ~emit_initial:false s (fun _ ->
                   let k = pin_key () in
                   if k <> !last_pin then (
                     last_pin := k;
                     publish v)))
        | None -> None
      in
      (* spliced page snapshots push a fresh items array — swap it in
         and republish so only the touched rows re-render instead of a
         whole-list remount *)
      let data_sub =
        match data_sig with
        | Some s ->
            Some
              (Signal.subscribe ~emit_initial:false s (fun arr ->
                   (* rows are keyed mounts — swap in the new items and
                      bump the reload key only for uuids whose item
                      actually changed, so untouched rows (and their DOM
                      state) survive the splice *)
                   let old = !data in
                   data := arr;
                   update_estimates old arr;
                   if update_versions versions ~key_of ~same_item old arr then begin
                     last_mounted := -1;
                     V.set_options v (options ());
                     publish v
                   end))
        | None -> None
      in
      (* Batches that add nodes (row mounts) must
         measure in this microtask — a debounce starves under scroll
         churn and rows stay at estimate height, overlapping. Pure
         subtree churn (typing inside a mounted row) is debounced to one
         remeasure per burst *)
      let measure_timer = ref (-1) in
      let obs =
        if fixed_rows then None
        else
          let obs = new_observer_records (fun recs ->
            let has_add =
              Array.exists
                (fun r -> Array.length (nl_to_array (rec_added r)) > 0)
                recs
            in
            if has_add then measure_mounted v
            else (
              if !measure_timer >= 0 then clear_timeout !measure_timer;
              measure_timer :=
                set_timeout_id (fun () -> measure_mounted v) 50)) in
          observe obs list_el (observe_opts ~childList:true ~subtree:true);
          Some obs
      in
      Signal.on_dispose ctx.ui_scope (fun () ->
          phase:=`Disposed;
          if Option.is_some can_preview then Outline_viewport_state.set_fling ctx false;
          if !width_measure_timer >= 0 then clear_timeout !width_measure_timer;
          if !measure_timer >= 0 then clear_timeout !measure_timer;
          Hashtbl.remove instances list_id;
          Hashtbl.remove key_scrollers list_id;
          Option.iter disconnect obs;
          Option.iter (fun dispose -> dispose ()) cleanup_scrollbar;
          Option.iter resize_disconnect list_resize;
          Option.iter Signal.dispose_subscription pin_sub;
          Option.iter Signal.dispose_subscription data_sub;
          cleanup ());
      (* Initial observer notifications are synchronous. Complete ownership
         before publication can flush and dispose this list reentrantly. *)
      V.will_update v;
      if not fixed_rows then measure_mounted v;
      phase:=`Active;
      publish v
  | _ -> ()

(* Only publish a physical scroll position after its rows are mounted.
   The thumb tracks the requested position while the worker loads it. *)
let attach_window ctx ~list_id ~label ~entry_href ~row_height ~request ~on_viewport =
  match list_with_scroll list_id "main-content-container" with
  | Some (list_el, scroll_el) ->
      attach_table_header ctx list_el scroll_el;
      let marker = "data-windowed-scroll" in
      D.el_set_attr scroll_el marker "";
      let origin () =
        rect_top (bounding_rect list_el) -. rect_top (bounding_rect scroll_el)
        +. scroll_top scroll_el in
      let viewport () = D.el_client_height scroll_el in
      let target = ref 0. and displayed = ref 0. in
      let commit offset =
        D.el_set_scroll_top scroll_el offset;
        displayed := scroll_top scroll_el
      in
      let refresh () = on_viewport (origin ()) (viewport ()) commit in
      let move offset =
        let max_offset = Float.max 0. (D.el_scroll_height scroll_el -. viewport ()) in
        target := Float.max 0. (Float.min max_offset offset);
        request !target
      in
      let dispose_bar =
        mount_scrollbar ~request:((fun () -> !target), move) ~label list_el scroll_el in
      let wheel event =
        let delta = wheel_scroll (viewport ()) event in
        if delta <> 0. && not (D.ev_shift event || D.ev_ctrl event) then begin
          D.ev_prevent_default event;
          move (!target +. delta)
        end
      in
      let last_touch = ref None in
      let single_touch event =
        let touches = event_touches event in
        if touch_count touches = 1 then Some (touch_y (touch_at touches 0)) else None
      in
      let touch_start event = last_touch := single_touch event in
      let touch_move event =
        let next = single_touch event in
        (match !last_touch, next with
         | Some previous, Some y when y <> previous ->
             D.ev_prevent_default event;
             move (!target +. previous -. y)
         | _ -> ());
        last_touch := next
      in
      let keydown event =
        let source = D.ev_target event in
        let key = D.ev_key event in
        let scroll_key_target el =
          el == D.document_body || el == D.document_element || D.el_contains scroll_el el
          || ((key = "Home" || key = "End") && D.is_element el
              && D.el_get_attr el "href" = Some entry_href) in
        if Option.exists scroll_key_target source
           && not ((key = "ArrowUp" || key = "ArrowDown")
              && Option.exists (fun el -> D.is_element el
                && D.el_get_attr el "data-table-keyboard-nav" = Some "true") source)
           && not (D.ev_default_prevented event || D.is_editable_target source
                || D.ev_alt event || D.ev_meta event || D.ev_ctrl event)
        then
          let next = match key with
            | "Home" -> Some 0.
            | "End" -> Some (D.el_scroll_height scroll_el)
            | "PageUp" -> Some (!target -. viewport ())
            | "PageDown" -> Some (!target +. viewport ())
            | "ArrowUp" -> Some (!target -. row_height)
            | "ArrowDown" -> Some (!target +. row_height)
            | _ -> None in
          Option.iter (fun offset ->
            D.ev_prevent_default event;
            D.ev_stop_propagation event;
            move offset) next
      in
      let on_scroll _ =
        let offset = scroll_top scroll_el in
        if Float.abs (offset -. !displayed) > 1. then begin
          D.el_set_scroll_top scroll_el !displayed;
          move offset
        end
      in
      let resize = new_resize_observer (fun _ -> refresh ()) in
      resize_observe resize scroll_el;
      D.el_on scroll_el "wheel" wheel;
      D.el_on scroll_el "scroll" on_scroll;
      D.el_on scroll_el "touchstart" touch_start;
      listen_with_options scroll_el "touchmove" touch_move (listener_options ~passive:false);
      (* Table cells register their own bubbling navigation handlers. *)
      D.el_listen D.document_element "keydown" keydown true;
      Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
        resize_disconnect resize;
        dispose_bar ();
        D.el_remove_listener scroll_el "wheel" wheel;
        D.el_remove_listener scroll_el "scroll" on_scroll;
        D.el_remove_listener scroll_el "touchstart" touch_start;
        D.el_remove_listener scroll_el "touchmove" touch_move;
        remove_listener_capture D.document_element "keydown" keydown true;
        D.el_remove_attr scroll_el marker);
      refresh ()
  | _ -> ()

(* -- web adapter --

   Applies the role contract as props land: rows get data-index +
   absolute translateY, the spacer gets its height sizer style, regions
   pass data-attrs/style through verbatim. No listeners or foreign DOM —
   cleanup has nothing to release. *)

type virt_state =
  { mutable role : string
  ; mutable index : int
  ; mutable offset : float
  ; mutable height : float
  ; mutable style : string
  ; mutable attr_names : string list
  }

external virt_state_get : W.Element.t -> virt_state Js.Undefined.t =
  "__lsVirt" [@@mel.get]

external virt_state_set : W.Element.t -> virt_state -> unit = "__lsVirt"
  [@@mel.set]

let state_of el =
  match Js.Undefined.toOption (virt_state_get el) with
  | Some st -> st
  | None -> invalid_arg "logseq-virt: element missing __lsVirt state"

let set_class el s = W.Element.setClassName el s

let apply_data_attrs el st payload =
  let next = data_attrs_decode payload in
  List.iter
    (fun name ->
      if not (List.mem_assoc name next) then
        W.Element.removeAttribute name el)
    st.attr_names;
  List.iter
    (fun (name, value) -> W.Element.setAttribute name value el)
    next;
  st.attr_names <- List.map fst next

(* the fixed scaffold styles are applied together — a role's style is
   rewritten wholesale whenever one of its inputs moves *)
let apply_style el st =
  match st.role with
  | "row" ->
      W.Element.setAttribute "style"
        (Printf.sprintf
           "position:absolute;top:0;left:0;width:100%%;transform:translateY(%.4fpx)"
           st.offset)
        el
  | "spacer" ->
      W.Element.setAttribute "style"
        (Printf.sprintf "height:%.4fpx;position:relative;width:100%%"
           st.height)
        el
  | _ ->
      if st.style = "" then W.Element.removeAttribute "style" el
      else W.Element.setAttribute "style" st.style el

let set_property el prop value =
  let st = state_of el in
  match prop, value with
  | "role", StringValue v ->
      st.role <- v;
      apply_style el st
  | "index", IntValue v ->
      st.index <- v;
      W.Element.setAttribute "data-index" (string_of_int v) el
  | "offset", FloatValue v ->
      st.offset <- v;
      apply_style el st
  | "height", FloatValue v ->
      st.height <- v;
      apply_style el st
  | "style", StringValue v ->
      st.style <- v;
      apply_style el st
  | "data-attrs", StringValue payload -> apply_data_attrs el st payload
  | "style-class", StringValue v -> set_class el v
  | "accessibility-identifier", StringValue v ->
      W.Element.setAttribute "id" v el
  | _ -> ()

let remove_property el prop =
  let st = state_of el in
  match prop with
  | "index" -> W.Element.removeAttribute "data-index" el
  | "offset" | "height" ->
      apply_style el st
  | "style" ->
      st.style <- "";
      apply_style el st
  | "data-attrs" ->
      List.iter
        (fun name -> W.Element.removeAttribute name el)
        st.attr_names;
      st.attr_names <- []
  | "style-class" -> set_class el ""
  | "accessibility-identifier" -> W.Element.removeAttribute "id" el
  | _ -> ()

let adapter : web_extension_adapter =
  { web_extension_create =
      (fun _node document _emit ->
        let el = W.Document.createElement "div" document in
        virt_state_set el
          { role = "region"
          ; index = 0
          ; offset = 0.
          ; height = 0.
          ; style = ""
          ; attr_names = []
          };
        el)
  ; web_extension_set_property = set_property
  ; web_extension_remove_property = remove_property
  ; web_extension_cleanup = (fun _ -> ())
  }
