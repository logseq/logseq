(* logseq-editor extension — the web input conduit + measurement
   surface for the shared-OCaml rich-text editor
   (docs/editor-surface-extension.md).

   DOM side: a hidden <input> per block editor. It never holds
   committed text — the model owns the buffer; the input only collects
   keys, beforeinput intents, and IME composition. On every `caret`
   prop update the input is re-anchored to the caret rect so the IME
   candidate window tracks the real caret.

   Units: the conduit assumes the block's model was built with
   [Edit_model.create ~units:U16] — web db text is already a proper JS
   string, so model offsets ARE utf-16 code units and Range offsets
   map 1:1 (no byte conversion at this boundary).

   Events emitted (consumed by Edit_input.decode):
     key         {key, shift, alt, meta, ctrl, repeat}
     insert      {text}
     delete      {kind} — "backward" | "forward" | "word-backward"
                        | "word-forward" | "line-backward"
                        | "line-forward" | "selection"
     composition {state, text, range} — state "start" | "update" |
                 "end"; range = "0,<unit len>" of the marked text
                 relative to the composition start
     focus / blur
     pointer     {offset, extend} — offset already in model units

   Props consumed:
     block-id    registry key for [conduit]/[set_input_focus]
     source      exact display-model text shared by runs and caret
     caret       model-unit caret offset — re-anchors the hidden input
     composition "a,b" marked range (bookkeeping only)
     runs        "a,b,k;…" — one entry per .ed-r element in document
                 order: unit range + tag (p=plain d=delim
                 a=atomic-pill r=raw z=pad)

   Commands are plain OCaml calls — on web the OCaml->host channel is a
   direct melange call (no async bus): [conduit block_id] yields the
   Edit_input.conduit record. *)

open Lui_protocol
module W = Webapi.Dom

external el_json : W.Element.t -> Js.Json.t = "%identity"

let identifier = Editor_sink.identifier

let web_profile =
  { Lui_protocol.profile_os = WebOS; Lui_protocol.profile_host = WebHost }

(* --- schema ------------------------------------------------------------------ *)

let schema =
  Lui_extension.component identifier [ web_profile ]
    false (* standard_children *)
    []
    [ Lui_extension.property "block-id" Lui_extension.StringScalar true
        None
    ; Lui_extension.property "source" Lui_extension.StringScalar true None
    ; Lui_extension.property "caret" Lui_extension.IntScalar false None
    ; Lui_extension.property "composition" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "runs" Lui_extension.StringScalar false None
    ; (* same wire vocabulary as the native twin: the e2e/a11y hooks the
         web adapter materializes on the hidden textarea ride the
         extension node as props on native hosts (ignored here) *)
      Lui_extension.property "accessibility-identifier"
        Lui_extension.StringScalar false None
    ; Lui_extension.property "data-testid" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "style-class" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "attrs" Lui_extension.StringScalar false
        None
    ]
    [ Lui_extension.event "key"
        [ Lui_extension.event_field "key" Lui_extension.StringScalar true
        ; Lui_extension.event_field "shift" Lui_extension.BoolScalar false
        ; Lui_extension.event_field "alt" Lui_extension.BoolScalar false
        ; Lui_extension.event_field "meta" Lui_extension.BoolScalar false
        ; Lui_extension.event_field "ctrl" Lui_extension.BoolScalar false
        ; Lui_extension.event_field "repeat" Lui_extension.BoolScalar
            false
        ]
    ; Lui_extension.event "insert"
        [ Lui_extension.event_field "text" Lui_extension.StringScalar
            true
        ]
    ; Lui_extension.event "delete"
        [ Lui_extension.event_field "kind" Lui_extension.StringScalar
            true
        ]
    ; Lui_extension.event "composition"
        [ Lui_extension.event_field "state" Lui_extension.StringScalar
            true
        ; Lui_extension.event_field "text" Lui_extension.StringScalar
            false
        ; Lui_extension.event_field "range" Lui_extension.StringScalar
            false
        ]
    ; Lui_extension.event "focus" []
    ; Lui_extension.event "blur" []
    ; Lui_extension.event "pointer"
        [ Lui_extension.event_field "offset" Lui_extension.IntScalar true
        ; Lui_extension.event_field "extend" Lui_extension.BoolScalar
            false
        ]
    ; Lui_extension.event "dblclick"
        [ Lui_extension.event_field "offset" Lui_extension.IntScalar true
        ; Lui_extension.event_field "clicks" Lui_extension.IntScalar false ]
    ]

let register registry =
  Lui_extension.register_component registry schema

(* --- DOM externals ---------------------------------------------------------------
   Two typed views like web_ext_adapters: event-derived values stay
   [Js.Json.t], elements we created stay [W.Element.t] — no casts. *)

type range_t
type domrect
type rect_list
type animation

external animations : W.Element.t -> animation array = "getAnimations" [@@mel.send]
external animation_time : animation -> float -> unit = "currentTime" [@@mel.set]

external prop_undef : Js.Json.t -> string -> 'a Js.Undefined.t = ""
  [@@mel.get_index]

external create_element : W.Document.t -> string -> W.Element.t =
  "createElement" [@@mel.send]

external set_attr : W.Element.t -> string -> string -> unit =
  "setAttribute" [@@mel.send]

external set_class_name : W.Element.t -> string -> unit = "className"
  [@@mel.set]

external add_listener :
  W.Element.t -> string -> (Js.Json.t -> unit) -> unit =
  "addEventListener" [@@mel.send]

external add_doc_listener :
  W.Document.t -> string -> (Js.Json.t -> unit) -> unit =
  "addEventListener" [@@mel.send]

external remove_doc_listener :
  W.Document.t -> string -> (Js.Json.t -> unit) -> unit =
  "removeEventListener" [@@mel.send]

external prevent_default : Js.Json.t -> unit = "preventDefault"
  [@@mel.send]

external ev_cancelable : Js.Json.t -> bool = "cancelable" [@@mel.get]

external focus_with_options : W.Element.t -> Js.Json.t -> unit = "focus" [@@mel.send]

(* The scratch input starts at the block origin. Focusing it must not
   move the viewport before the pointer is mapped to a source offset.
   position_input reveals the measured caret instead. *)
let focus_options = Js.Json.parseExn {|{"preventScroll":true}|}
let focus el = focus_with_options el focus_options

external blur : W.Element.t -> unit = "blur" [@@mel.send]
external set_value : W.Element.t -> string -> unit = "value" [@@mel.set]

external parent_element : W.Element.t -> W.Element.t Js.Nullable.t =
  "parentElement" [@@mel.get]

external closest_el : W.Element.t -> string -> W.Element.t Js.Nullable.t =
  "closest" [@@mel.send]

external j_contains : W.Element.t -> Js.Json.t -> bool = "contains"
  [@@mel.send]

external j_node_type : Js.Json.t -> int = "nodeType" [@@mel.get]
external j_text_content : Js.Json.t -> string = "textContent" [@@mel.get]

external j_parent_element : Js.Json.t -> Js.Json.t = "parentElement"
  [@@mel.get]

external j_closest : Js.Json.t -> string -> Js.Json.t = "closest"
  [@@mel.send]

external j_child_nodes : Js.Json.t -> Js.Json.t = "childNodes"
  [@@mel.get]

external nl_length : Js.Json.t -> int = "length" [@@mel.get]
external nl_at : Js.Json.t -> int -> Js.Json.t = "" [@@mel.get_index]

external qsa_json : W.Element.t -> string -> Js.Json.t =
  "querySelectorAll" [@@mel.send]

external arr_from : Js.Json.t -> Js.Json.t array = "from"
  [@@mel.scope "Array"]

type run_index
external make_run_index : unit -> run_index = "WeakMap" [@@mel.new]
external index_set : run_index -> Js.Json.t -> int -> unit = "set" [@@mel.send]
external index_get : run_index -> Js.Json.t -> int Js.Undefined.t = "get" [@@mel.send]
external j_is_connected : Js.Json.t -> bool = "isConnected" [@@mel.get]

external el_rect : W.Element.t -> domrect = "getBoundingClientRect"
  [@@mel.send]

external el_rects : Js.Json.t -> rect_list = "getClientRects"
  [@@mel.send]

external rl_len : rect_list -> int = "length" [@@mel.get]
external rl_at : rect_list -> int -> domrect = "" [@@mel.get_index]
external rect_left : domrect -> float = "left" [@@mel.get]
external rect_top : domrect -> float = "top" [@@mel.get]
external rect_right : domrect -> float = "right" [@@mel.get]
external rect_height : domrect -> float = "height" [@@mel.get]

external create_range : unit -> range_t = "createRange"
  [@@mel.scope "document"]

external range_set_start : range_t -> Js.Json.t -> int -> unit =
  "setStart" [@@mel.send]

external range_set_end : range_t -> Js.Json.t -> int -> unit =
  "setEnd" [@@mel.send]

external range_rects : range_t -> rect_list = "getClientRects"
  [@@mel.send]

external range_select_contents : range_t -> Js.Json.t -> unit =
  "selectNodeContents" [@@mel.send]

external range_set_start_before : range_t -> Js.Json.t -> unit =
  "setStartBefore" [@@mel.send]

external range_set_start_after : range_t -> Js.Json.t -> unit =
  "setStartAfter" [@@mel.send]

external range_set_end_before : range_t -> Js.Json.t -> unit =
  "setEndBefore" [@@mel.send]

external range_set_end_after : range_t -> Js.Json.t -> unit =
  "setEndAfter" [@@mel.send]

external w_get_selection : unit -> Js.Json.t = "getSelection"
  [@@mel.scope "window"]

external sel_remove_all : Js.Json.t -> unit = "removeAllRanges"
  [@@mel.send]

external sel_add_range : Js.Json.t -> range_t -> unit = "addRange"
  [@@mel.send]

external sel_range_count : Js.Json.t -> int = "rangeCount" [@@mel.get]

external sel_is_collapsed : Js.Json.t -> bool = "isCollapsed" [@@mel.get]

external sel_anchor_node : Js.Json.t -> Js.Json.t = "anchorNode"
  [@@mel.get]

external caret_from_point : float -> float -> Js.Json.t =
  "caretRangeFromPoint" [@@mel.scope "document"]

external range_container : Js.Json.t -> Js.Json.t = "startContainer"
  [@@mel.get]

external range_offset : Js.Json.t -> int = "startOffset" [@@mel.get]

external cd_data : Js.Json.t -> Js.Json.t = "clipboardData" [@@mel.get]
external cd_get : Js.Json.t -> string -> string = "getData" [@@mel.send]

external j_first_child : Js.Json.t -> Js.Json.t = "firstChild"
  [@@mel.get]

external j_brect : Js.Json.t -> domrect = "getBoundingClientRect"
  [@@mel.send]

external owner_document : W.Element.t -> W.Document.t =
  "ownerDocument" [@@mel.get]

(* --- json field helpers --------------------------------------------------------- *)

let jstr ev k =
  match Js.Undefined.toOption (prop_undef ev k) with
  | Some v -> Js.Json.decodeString v
  | None -> None

let jbool ev k =
  match Js.Undefined.toOption (prop_undef ev k) with
  | Some v -> Option.value (Js.Json.decodeBoolean v) ~default:false
  | None -> false

let jnum ev k =
  match Js.Undefined.toOption (prop_undef ev k) with
  | Some v -> Option.value (Js.Json.decodeNumber v) ~default:0.
  | None -> 0.

(* null or undefined *)
let js_nullish (v : Js.Json.t) = Js.testAny v

(* --- per-element state + block registry ---------------------------------------- *)

(* one entry per .ed-r element, in document order *)
type run_span = int * int * string (* unit lo, unit hi, tag *)

type ed_state =
  { mutable block_id : string
  ; mutable runs : run_span array
  ; mutable caret_off : int
  ; mutable caret_upstream : bool
  ; mutable composing : bool
  ; mutable on_mousedown : (Js.Json.t -> unit) option
  ; mutable dragging : bool
  ; mutable on_mousemove : (Js.Json.t -> unit) option
  ; mutable on_mouseup : (Js.Json.t -> unit) option
  ; mutable on_dblclick : (Js.Json.t -> unit) option
  ; mutable drag_off : int
  ; mutable input_rect : Edit_input.rect option
  ; mutable run_snapshot : (Js.Json.t array * run_index) option
  ; mutable caret_animations : (W.Element.t * animation array) option
  }

external state_get : W.Element.t -> ed_state Js.Undefined.t = "__lsEd"
  [@@mel.get]

external state_set : W.Element.t -> ed_state -> unit = "__lsEd"
  [@@mel.set]

let state_of el =
  match Js.Undefined.toOption (state_get el) with
  | Some s -> s
  | None ->
      { block_id = ""; runs = [||]; caret_off = 0; caret_upstream = false; composing = false
      ; on_mousedown = None; dragging = false; on_mousemove = None
      ; on_mouseup = None; on_dblclick = None; drag_off = -1
      ; input_rect = None; run_snapshot = None
      ; caret_animations = None
      }

(* block-id -> input element; commands resolve through this *)
let by_block : (string, W.Element.t) Hashtbl.t = Hashtbl.create 8

let unregister_input block_id el =
  match Hashtbl.find_opt by_block block_id with
  | Some current when current == el -> Hashtbl.remove by_block block_id
  | _ -> ()

let container_of el : W.Element.t option =
  match Js.Nullable.toOption (closest_el el ".block-editor") with
  | Some c -> Some c
  | None -> Js.Nullable.toOption (parent_element el)

(* .ed-r elements in document order — the i-th entry zips with
   st.runs.(i) *)
let run_snapshot el =
  let st = state_of el in
  match st.run_snapshot with
  (* The runs property invalidates this snapshot whenever keyed fragments
     change. Sink replacement creates a new state; movement can borrow it. *)
  | Some snapshot -> snapshot
  | _ ->
      let els = match container_of el with
        | Some c -> arr_from (qsa_json c ".ed-r")
        | None -> [||] in
      let index = make_run_index () in
      Array.iteri (fun i node -> index_set index node i) els;
      st.run_snapshot <- Some (els, index);
      els, index

let run_els el = fst (run_snapshot el)

let parse_runs (s : string) : run_span array =
  s
  |> Js.String.split ~sep:";"
  |> Array.to_list
  |> List.filter_map (fun p ->
      match Js.String.split ~sep:"," p with
      | [| a; b; k |] -> Some (int_of_string a, int_of_string b, k)
      | _ -> None)
  |> Array.of_list

(* --- emit --------------------------------------------------------------------- *)

let emit_now el name fields =
  match Js.Undefined.toOption (Web_ext_adapters.emit_get el) with
  | Some emit -> emit name fields
  | None -> ()

let emit_str el name k v =
  emit_now el name (String_map.singleton k (StringValue v))

(* --- measurement ------------------------------------------------------------------
   All offsets are model units (utf-16 on web — equal to DOM code-unit
   offsets); px are VIEWPORT coords inside these helpers, converted to
   block-editor-relative in [conduit]. *)

(* every frag whose unit span covers [off], document order *)
let frags_at runs off =
  (* Source spans are ordered and only meet at their boundaries. Locate
     the first possible fragment without scanning a long block. *)
  let rec lower lo hi =
    if lo >= hi then lo
    else
      let mid = lo + ((hi - lo) / 2) in
      let _, ending, _ = runs.(mid) in
      if ending < off then lower (mid + 1) hi else lower lo mid
  in
  let rec collect i acc =
    if i >= Array.length runs then List.rev acc
    else
      let starting, ending, _ = runs.(i) in
      if starting > off then List.rev acc
      else collect (i + 1) (if off <= ending then i :: acc else acc)
  in
  collect (lower 0 (Array.length runs)) []

(* float rect: caret spot in viewport px — domrect is opaque, so pick
   the edge that matters *)
type frect = { fx : float; fy : float; fh : float }

(* rect of [fel]'s first text child at unit offset [u16]; [u16] = model
   offset - frag lo, already a DOM code-unit offset *)
let frag_rect ?(upstream = false) fel u16 =
  let tn = j_first_child fel in
  if js_nullish tn then None
  else (
    let rng = create_range () in
    range_set_start rng tn u16;
    range_set_end rng tn u16;
    let rl = range_rects rng in
    (* A collapsed range on an empty line has no rect in Chromium.
       Its following newline still carries that line's font box. *)
    let rl =
      if rl_len rl = 0 && u16 < String.length (j_text_content fel) then begin
        range_set_end rng tn (u16 + 1);
        range_rects rng
      end else rl
    in
    if rl_len rl > 0 then
      (* At a soft wrap Chromium returns both the previous row's end
         and the next row's start. Forward affinity lands on the row
         whose first character follows this offset. *)
      let r = rl_at rl (if upstream then 0 else rl_len rl - 1) in
      Some { fx = rect_left r; fy = rect_top r; fh = rect_height r }
    else None)

let caret_rect_el ?(upstream = false) el (off : int) : frect option =
  let st = state_of el in
  let els = run_els el in
  let try_idx i =
    if i >= Array.length els || i >= Array.length st.runs then None
    else
      let a, b, tag = st.runs.(i) in
      let fel = els.(i) in
      if tag = "a" then
        (* Inline references can wrap; each boundary uses its own row. *)
        let range = create_range () in
        range_select_contents range fel;
        let rects = range_rects range in
        let r =
          if rl_len rects = 0 then j_brect fel
          else rl_at rects (if off >= b then rl_len rects - 1 else 0)
        in
        Some
          { fx = (if off >= b then rect_right r else rect_left r)
          ; fy = rect_top r
          ; fh = rect_height r
          }
      else
        (* pad ("z") covers [e, e): u16 = 0 lands on its ZWSP;
           text frags clamp to their content length *)
        let u16 =
          if tag = "z" then 0
          else min (off - a) (String.length (j_text_content fel))
        in
        match frag_rect ~upstream fel u16 with
        | None when tag = "z" ->
            (* The final landing pad also measures an empty buffer or
               trailing newline without using a multiline span's box. *)
            let r = j_brect fel in
            Some { fx = rect_left r; fy = rect_top r; fh = rect_height r }
        | rect -> rect
  in
  let rec first_ok = function
    | [] -> None
    | i :: tl -> (
        match try_idx i with Some r -> Some r | None -> first_ok tl)
  in
  first_ok (frags_at st.runs off)

(* Map source endpoints into one DOM range, shared by selection geometry
   and the browser context menu. Atomic references snap to element edges;
   text offsets use DOM code units and zero-width pads remain collapsed. *)
let source_range_el el lo hi =
  if lo >= hi then None else
  let st = state_of el in
  let els = run_els el in
  let rng = create_range () in
  let place ~start off =
    (* prefer real content runs over zero-width pads: an offset shared
       by a pad and a text frag must land on the text, or the range
       collapses onto the ZWSP *)
    let rec pick = function
      | [] -> None
      | i :: tl -> (
          if i >= Array.length els || i >= Array.length st.runs then
            pick tl
          else
            match st.runs.(i) with
            | _, _, "z" -> (match pick tl with None -> Some i | some -> some)
            | _ -> Some i)
    in
    match pick (frags_at st.runs off) with
    | Some i -> (
        let a, b, tag = st.runs.(i) in
        let fel = els.(i) in
        match tag with
        | "a" ->
            if start then (
              if off <= a then range_set_start_before rng fel
              else range_set_start_after rng fel)
            else if off >= b then range_set_end_after rng fel
            else range_set_end_before rng fel;
            true
        | _ -> (
            let tn = j_first_child fel in
            if js_nullish tn then false
            else (
              let u16 =
                if tag = "z" then 0
                else min (off - a) (String.length (j_text_content fel))
              in
              if start then range_set_start rng tn u16
              else range_set_end rng tn u16;
              true)))
    | _ -> false
  in
  if place ~start:true lo && place ~start:false hi then Some rng else None

let select_range_el el lo hi : bool =
  let st = state_of el in
  if lo = hi then (
    (* Preserve the native input's collapsed insertion selection, including
       during IME preview. Collapsed moves need no fragment discovery. *)
    let s = w_get_selection () in
    (if sel_range_count s > 0 && not (sel_is_collapsed s) then
       let a = sel_anchor_node s in
       if not (js_nullish a) then
         let ael = if j_node_type a = 3 then j_parent_element a else a in
         if not (js_nullish ael)
         && not (js_nullish (j_closest ael ".block-editor"))
         then (
           sel_remove_all s;
           match Web_dom.active_element () with
           | Some active when active == el_json el && not st.composing ->
               Web_dom.el_set_selection_range active 0 0
           | _ -> ()));
    true)
  else
    match source_range_el el lo hi with
    | Some rng ->
      let selection = w_get_selection () in
      sel_remove_all selection;
      sel_add_range selection rng;
      true
    | None -> false

(* Inline elements already expose one rectangle per visual fragment.
   The union can put a short closing line entirely in the left half. *)
let atomic_ref_boundary rel hit x y lo hi =
  let bracket = j_closest hit ".bracket" in
  match if js_nullish bracket then "" else j_text_content bracket with
  | "[[" -> lo
  | "]]" -> hi
  | _ ->
      let rects = el_rects rel in
      let distance r =
        let top = rect_top r in
        max 0. (max (top -. y) (y -. top -. rect_height r)) in
      let rec closest i best =
        if i = rl_len rects || distance best = 0. then best
        else
          let r = rl_at rects i in
          closest (i + 1) (if distance r < distance best then r else best) in
      let rect = if rl_len rects = 0 then j_brect rel else closest 1 (rl_at rects 0) in
      if 2. *. x < rect_left rect +. rect_right rect then lo else hi

(* px -> model unit offset: caretRangeFromPoint hits a text node inside
   an .ed-r element (frag lo + DOM offset) or an element boundary (the
   frag before the hit index ends there). Pads hit their [e]. *)
let offset_at_el ?index ?(word = false) el ~x ~y : int option =
  let st = state_of el in
  let r = caret_from_point x y in
  if js_nullish r then None
  else
    let cont = range_container r and off = range_offset r in
    let frag_el, u16 =
      if j_node_type cont = 3 then
        (* text node: its parent is the .ed-r element *)
        (cont, off)
      else
        (* element position: offset indexes childNodes — use the node
           before the boundary at its end *)
        let cn = j_child_nodes cont in
        let i = min (off - 1) (nl_length cn - 1) in
        if i >= 0 then
          let c = nl_at cn i in
          (c, String.length (j_text_content c))
        else (cont, 0)
    in
    let frag_el =
      if j_node_type frag_el = 3 then j_parent_element frag_el
      else frag_el
    in
    let rel = j_closest frag_el ".ed-r" in
    if js_nullish rel then None
    else
      let index = match index with Some index -> index | None -> snd (run_snapshot el) in
      let idx = Option.value (Js.Undefined.toOption (index_get index rel)) ~default:(-1) in
      if idx < 0 || idx >= Array.length st.runs then None
      else
        let a, b, tag = st.runs.(idx) in
        if tag = "z" then Some a (* pads hit the line-end offset *)
        else if word && tag = "a" && not (js_nullish (j_closest rel ".ed-block-ref")) then
          Some (a + 2) (* select the UUID word, which snaps to the entire reference *)
        else if tag = "a" && not (js_nullish (j_closest rel ".ed-tag-ref, .ed-block-ref")) then
          Some (atomic_ref_boundary rel frag_el x y a b)
        else if tag = "a" then Some (a + 1) (* pill interior expands *)
        else if word && u16 > 0 && j_node_type cont = 3 then begin
          (* A caret hit on the trailing half of a glyph is already at
             the next boundary. Double click selects the glyph itself. *)
          let previous = Edit_model.prev_caret_off U16 (j_text_content cont) u16 in
          let range = create_range () in
          range_set_start range cont previous;
          range_set_end range cont u16;
          let rects = range_rects range in
          let rec inside i =
            if i = rl_len rects then false else
            let r = rl_at rects i in
            (rect_left r <= x && x < rect_right r
             && rect_top r <= y && y < rect_top r +. rect_height r)
            || inside (i + 1) in
          Some (a + if inside 0 then previous else u16)
        end else Some (a + u16)

(* visual lines as [lo, hi) unit ranges: group every .ed-r element's
   client rects by row top, then hit-test each row's left/right edge *)
let line_ranges_el el : (int * int) list =
  let els, index = run_snapshot el in
  (* collect every run rect, then cluster by row: a pad's line box can
     sit a couple px off the text run's, so exact-top grouping splits
     one visual row into a text row and a pad-only row — the pad row
     then hit-tests to a degenerate [e,e) range that corrupts the
     model's line table *)
  let rects = ref [] in
  Array.iter
    (fun fel ->
      let rl = el_rects fel in
      for i = 0 to rl_len rl - 1 do
        rects := rl_at rl i :: !rects
      done)
    els;
  let sorted =
    List.sort
      (fun a b -> Float.compare (rect_top a) (rect_top b))
      !rects
  in
  (* walk top-sorted rects into row clusters: a rect joins the open
     cluster while its top is within half the tallest member's height;
     a wrap's next row starts a full line height lower *)
  let clusters =
    List.fold_left
      (fun acc r ->
        match acc with
        | (top0, maxh, rs) :: tl when rect_top r <= top0 +. (maxh *. 0.5)
          ->
            (top0, Float.max maxh (rect_height r), r :: rs) :: tl
        | _ -> (rect_top r, rect_height r, [ r ]) :: acc)
      [] sorted
  in
  let ranges = List.rev clusters
  |> List.filter_map (fun (_, _, rects) ->
      let left =
        List.fold_left
          (fun m r -> Float.min m (rect_left r))
          Float.max_float rects
      and right =
        List.fold_left
          (fun m r -> Float.max m (rect_right r))
          Float.min_float rects
      and mid =
        match rects with
        | r :: _ -> rect_top r +. (rect_height r /. 2.)
        | [] -> 0.
      in
      match
        ( offset_at_el ~index el ~x:(left +. 0.5) ~y:mid
        , offset_at_el ~index el ~x:(right -. 0.5) ~y:mid )
      with
      | Some lo, Some hi -> Some (lo, hi)
      | _ -> None)
  in
  let st = state_of el in
  let is_separator off =
    Array.exists (fun (i, (a, b, tag)) ->
      if a <= off && off < b && tag <> "a" && i < Array.length els then
        let text = j_text_content els.(i) in
        off - a < String.length text
        && List.mem text.[off - a] [ ' '; '\n'; '\t'; '\r' ]
      else false)
      (Array.mapi (fun i run -> (i, run)) st.runs)
  in
  let rec trim = function
    | (lo, hi) :: ((next, _) :: _ as rest) ->
        let hi = if hi = next && hi > lo && is_separator (hi - 1) then hi - 1 else hi in
        (lo, hi) :: trim rest
    | last -> last
  in
  trim ranges

(* keep the hidden input parked at the caret so the IME candidate
   window opens at the right spot — px are relative to the block editor *)
let base_style =
  "position:absolute;left:0;top:0;width:1px;height:1em;opacity:0;pointer-events:none;scroll-margin:48px"

let nearest_scroll = Js.Json.parseExn {|{"block":"nearest","inline":"nearest"}|}

let position_input block_id (r : Edit_input.rect) =
  match Hashtbl.find_opt by_block block_id with
  | Some el ->
      let st = state_of el in
      let previous = st.input_rect in
      if st.input_rect <> Some r then begin
        st.input_rect <- Some r;
        set_attr el "style"
          (Printf.sprintf "%s;transform:translate(%dpx,%dpx);height:%dpx"
             base_style r.x r.y (max r.h 1));
        (* The native input normally scrolls its caret into view. Its
           scratch value cannot do that for the source model, so use
           the measured anchor while this editor owns focus. *)
        match Web_dom.active_element () with
        | Some active when active == el_json el
            && (match previous with None -> true | Some old -> old.y <> r.y) ->
            Web_dom.el_scroll_into_view_opts active nearest_scroll
        | _ -> ()
      end
  | None -> ()

(* --- listeners ---------------------------------------------------------------- *)

(* keys the input layer treats as commands — preventDefault keeps the
   scratch input's own caret/value frozen; printable keys fall through
   to beforeinput so text arrives via "insert" *)
let command_keys =
  [ "Enter"; "Tab"; "Escape"; "Backspace"; "Delete"; "ArrowLeft"
  ; "ArrowRight"; "ArrowUp"; "ArrowDown"; "Home"; "End" ]

let restart_caret_blink el =
  let st = state_of el in
  let current = match st.caret_animations with
    | Some (caret, current) when j_is_connected (el_json caret) -> Some current
    | _ ->
        st.caret_animations <- None;
        (match container_of el with
         | Some container ->
             (match W.Element.querySelector ".ed-caret" container with
              | Some caret ->
                  let current = animations caret in
                  st.caret_animations <- Some (caret, current);
                  Some current
              | None -> None)
         | None -> None)
  in
  (* getAnimations forces style resolution; the mounted bar keeps the same
     animation until selection or surface teardown replaces it. *)
  match current with
  | Some current -> Array.iter (fun a -> animation_time a 0.) current
  | None -> ()

external key_target : Js.Json.t -> W.Element.t option = "target"
  [@@mel.get] [@@mel.return nullable]

(* Document shortcuts consume arrows and deletion before they reach the
   textarea. Observe the target in capture, without dispatching the key. *)
let restart_caret_on_keydown ev =
  match key_target ev with
  | Some el ->
      (match Js.Undefined.toOption (state_get el) with
       | Some st when not (st.composing || Web_dom.ev_composing ev) ->
           let key = Web_dom.ev_key ev in
           if List.mem key command_keys
              || (Web_dom.ev_ctrl ev && not (Web_dom.ev_meta ev)
                  && List.mem (String.lowercase_ascii key)
                       [ "a"; "b"; "d"; "e"; "f"; "h"; "k"; "n"; "p"; "t"; "u"; "w" ])
           then restart_caret_blink el
       | _ -> ())
  | None -> ()

let on_keydown el ev =
  let st = state_of el in
  let key = Option.value (jstr ev "key") ~default:"" in
  let meta = jbool ev "metaKey" and ctrl = jbool ev "ctrlKey" in
  (* Option can turn I into a dead key on macOS. Leave the physical
     DevTools shortcut to the browser before dispatching editor commands. *)
  if meta && jbool ev "altKey" && not (ctrl || jbool ev "shiftKey")
     && (jstr ev "code" = Some "KeyI" || String.lowercase_ascii key = "i")
  then () else
  let passthrough = not (meta || ctrl || jbool ev "altKey")
    && !(Editor_sink.key_passthrough) st.block_id key in
  if not (st.composing || jbool ev "isComposing") then emit_now el "key"
    (String_map.empty
    |> String_map.add "key" (StringValue key)
    |> String_map.add "shift" (BoolValue (jbool ev "shiftKey"))
    |> String_map.add "alt" (BoolValue (jbool ev "altKey"))
    |> String_map.add "meta" (BoolValue meta)
    |> String_map.add "ctrl" (BoolValue ctrl)
    |> String_map.add "repeat" (BoolValue (jbool ev "repeat")));
  (* while a composition is live the IME owns the keys *)
  let clipboard_key =
    (meta || ctrl) && List.mem (String.lowercase_ascii key) [ "c"; "x"; "v" ]
  in
  let consumed =
    not (st.composing || jbool ev "isComposing")
    && !(Editor_sink.key_prevent_default)
      { Edit_model.key; shift = jbool ev "shiftKey"; alt = jbool ev "altKey"
      ; meta; ctrl; synthetic = false }
  in
  (* The model retains the selected source range. Return browser input to
     the scratch textarea before its default text/IME action; a live DOM
     range over display runs otherwise suppresses beforeinput. *)
  if not st.composing && not (meta || ctrl)
     && (String.length key = 1 || List.mem key [ "Dead"; "Process"; "Unidentified" ])
  then ignore (select_range_el el 0 0);
  if consumed
     || ((not st.composing) && not clipboard_key && not passthrough
         && (List.mem key command_keys || meta || ctrl))
  then prevent_default ev

let on_beforeinput el ev =
  let st = state_of el in
  let kind = Option.value (jstr ev "inputType") ~default:"" in
  if st.composing
     || kind = "insertCompositionText"
     || kind = "deleteCompositionText"
  then
    (* IME owns the scratch buffer while composing — composition events
       carry the text *)
    ()
  else (
    restart_caret_blink el;
    (match kind with
     | "insertText" | "insertReplacementText" -> (
         match jstr ev "data" with
         | Some text -> emit_str el "insert" "text" text
         | None -> ())
     | "insertFromPaste" | "insertFromDrop" -> (
         (* the paste listener usually gets there first; cover the
            data-carrying path for browsers that skip it *)
         match jstr ev "data" with
         | Some text when text <> "" ->
             emit_str el "insert" "text" text
         | _ -> ())
     | "insertParagraph" | "insertLineBreak" ->
         () (* Enter already went through the key event *)
     | "deleteContentBackward" ->
         emit_str el "delete" "kind" "backward"
     | "deleteContentForward" ->
         emit_str el "delete" "kind" "forward"
     | "deleteWordBackward" ->
         emit_str el "delete" "kind" "word-backward"
     | "deleteWordForward" ->
         emit_str el "delete" "kind" "word-forward"
     | "deleteSoftLineBackward" | "deleteHardLineBackward" ->
         emit_str el "delete" "kind" "line-backward"
     | "deleteSoftLineForward" | "deleteHardLineForward" ->
         emit_str el "delete" "kind" "line-forward"
     | "deleteByCut" | "deleteByDrag" ->
         emit_str el "delete" "kind" "selection"
     | _ -> ());
    (* the scratch input's buffer never mutates for non-IME input *)
    if ev_cancelable ev then prevent_default ev)

let on_paste el ev =
  prevent_default ev;
  let cd = cd_data ev in
  if not (js_nullish cd) then
    let text = cd_get cd "text" in
    if text <> "" then emit_str el "insert" "text" text

let on_composition state_name el ev =
  let st = state_of el in
  let text = Option.value (jstr ev "data") ~default:"" in
  if state_name = "start" then st.composing <- true;
  emit_now el "composition"
    (String_map.empty
    |> String_map.add "state" (StringValue state_name)
    |> String_map.add "text" (StringValue text)
    |> String_map.add "range"
         (StringValue ("0," ^ string_of_int (String.length text))));
  if state_name = "end" then (
    st.composing <- false;
    set_value el "" (* scratch: committed text went to the model *))

(* click hit-testing lives on the container (the input is invisible);
   the document-level listener works regardless of attach order *)
let on_mousedown el ev =
  (* primary button only: a right-click mousedown must not collapse the
     model selection (the native context menu acts on it) *)
  match int_of_float (jnum ev "button") with
  | 0 -> (
  match Js.Undefined.toOption (prop_undef ev "target") with
  | Some target -> (
      match container_of el with
      | Some c when j_contains c target -> (
          match
            offset_at_el el ~x:(jnum ev "clientX") ~y:(jnum ev "clientY")
          with
          | Some off ->
              prevent_default ev;
              focus el;
              let st = state_of el in
              st.dragging <- true;
              st.drag_off <- off;
              emit_now el "pointer"
                (String_map.empty
                |> String_map.add "offset" (IntValue off)
                |> String_map.add "extend" (BoolValue (jbool ev "shiftKey")))
          | None -> ())
      | _ -> ())
  | None -> ())
  | _ -> ()

(* press-drag inside the editor = text selection (native textarea
   parity): each move re-hit-tests and extends the model selection
   from the mousedown offset *)
let on_mousemove el ev =
  let st = state_of el in
  if st.dragging && int_of_float (jnum ev "buttons") land 1 = 1 then
    match
      offset_at_el el ~x:(jnum ev "clientX") ~y:(jnum ev "clientY")
    with
    | Some off when off <> st.drag_off ->
        st.drag_off <- off;
        emit_now el "pointer"
          (String_map.empty
          |> String_map.add "offset" (IntValue off)
          |> String_map.add "extend" (BoolValue true))
    | _ -> ()

let on_mouseup el _ev =
  let st = state_of el in
  st.dragging <- false

(* double-click inside the editor = select the word under the point *)
let on_dblclick el ev =
  match Js.Undefined.toOption (prop_undef ev "target") with
  | Some target -> (
      match container_of el with
      | Some c when j_contains c target -> (
          match
            offset_at_el ~word:true el ~x:(jnum ev "clientX") ~y:(jnum ev "clientY")
          with
          | Some off ->
              prevent_default ev;
              emit_now el "dblclick"
                (String_map.empty
                |> String_map.add "offset" (IntValue off)
                |> String_map.add "clicks"
                     (IntValue (max 2 (int_of_float (jnum ev "detail")))))
          | None -> ())
      | _ -> ())
  | None -> ()

(* --- adapter + conduit --------------------------------------------------------- *)

let create _id document emit =
  (* e2e contract: the block editor's input element is a
     textarea#edit-block-<uuid>[data-testid='block editor'] inside
     .editor-wrapper (`.editor-wrapper textarea` is the e2e editor
     handle). Enter/beforeinput are all preventDefault'd so a
     multi-line-capable element behaves like the old <input>. *)
  let el = create_element document "textarea" in
  set_attr el "autocapitalize" "off";
  set_attr el "autocomplete" "off";
  set_attr el "autocorrect" "off";
  set_attr el "spellcheck" "false";
  set_attr el "data-testid" "block editor";
  set_attr el "style" base_style;
  set_class_name el "ed-input";
  Web_ext_adapters.emit_set el emit;
  let on_md ev = on_mousedown el ev in
  let on_mm ev = on_mousemove el ev in
  let on_mu ev = on_mouseup el ev in
  let on_dc ev = on_dblclick el ev in
  let st = state_of el in
  st.on_mousedown <- Some on_md;
  st.on_mousemove <- Some on_mm;
  st.on_mouseup <- Some on_mu;
  st.on_dblclick <- Some on_dc;
  state_set el st;
  add_doc_listener document "mousedown" on_md;
  add_doc_listener document "mousemove" on_mm;
  add_doc_listener document "mouseup" on_mu;
  add_doc_listener document "dblclick" on_dc;
  add_listener el "keydown" (on_keydown el);
  add_listener el "beforeinput" (on_beforeinput el);
  add_listener el "paste" (on_paste el);
  add_listener el "compositionstart" (on_composition "start" el);
  add_listener el "compositionupdate" (on_composition "update" el);
  add_listener el "compositionend" (on_composition "end" el);
  add_listener el "focus" (fun _ ->
      (state_of el).input_rect <- None;
      emit_now el "focus" String_map.empty);
  add_listener el "blur" (fun _ ->
      (state_of el).composing <- false;
      emit_now el "blur" String_map.empty);
  el

let set_property el name v =
  let st = state_of el in
  match name, v with
  | "block-id", StringValue s ->
      if st.block_id <> "" then unregister_input st.block_id el;
      st.block_id <- s;
      Hashtbl.replace by_block s el;
      (* mirrored as a DOM attr so document-level dispatch
         (editor_keys) can resolve a target's block without reaching
         into this module's state; the id is the e2e block-editor hook *)
      set_attr el "data-block-id" s;
      set_attr el "id" ("edit-block-" ^ s)
  | "caret", IntValue n ->
      st.caret_off <- n
  | "caret-upstream", BoolValue upstream ->
      st.caret_upstream <- upstream
  | "runs", StringValue s ->
      st.runs <- parse_runs s;
      st.run_snapshot <- None
  | _ -> ()

let remove_property el name =
  let st = state_of el in
  match name with
  | "block-id" ->
      if st.block_id <> "" then unregister_input st.block_id el;
      st.block_id <- "";
      set_attr el "data-block-id" ""
  | _ -> ()

let cleanup el =
  let st = state_of el in
  if st.block_id <> "" then unregister_input st.block_id el;
  let doc = owner_document el in
  (match st.on_mousedown with
   | Some f -> remove_doc_listener doc "mousedown" f
   | None -> ());
  (match st.on_mousemove with
   | Some f -> remove_doc_listener doc "mousemove" f
   | None -> ());
  (match st.on_mouseup with
  | Some f -> remove_doc_listener doc "mouseup" f
  | None -> ());
  match st.on_dblclick with
  | Some f -> remove_doc_listener doc "dblclick" f
  | None -> ()

let adapter : Lui_web_types.web_extension_adapter =
  { web_extension_create = create
  ; web_extension_set_property = set_property
  ; web_extension_remove_property = remove_property
  ; web_extension_cleanup = cleanup
  }

(* OCaml->host command channel: direct calls, block-editor-relative px
   out, viewport px in *)
let conduit block_id : Edit_input.conduit option =
  match Hashtbl.find_opt by_block block_id with
  | None -> None
  | Some el ->
      let origin () =
        match container_of el with
        | Some c ->
            let r = el_rect c in
            (int_of_float (rect_left r), int_of_float (rect_top r))
        | None -> (0, 0)
      in
      Some
        { Edit_input.caret_rect =
            (fun ?(upstream = false) off ->
              Option.map
                (fun r ->
                  let ox, oy = origin () in
                  { Edit_input.x = int_of_float r.fx - ox
                  ; y = int_of_float r.fy - oy
                  ; w = 0
                  ; h = int_of_float r.fh
                  })
                (caret_rect_el ~upstream el off))
        ; selection_rects =
            (fun (first,last) ->
              match source_range_el el first last with
              | None -> []
              | Some range ->
                let rects=range_rects range and ox,oy=origin () in
                let round value=int_of_float (Float.round value) in
                List.init (rl_len rects) (fun index -> rl_at rects index)
                |> List.filter_map (fun rect ->
                  let left=rect_left rect and right=rect_right rect
                  and top=rect_top rect and height=rect_height rect in
                  if right<=left || height<=0. then None else
                  Some {Edit_input.x=round left-ox;y=round top-oy;
                    w=round right-round left;h=round (top+.height)-round top}))
        ; offset_at =
            (fun ~x ~y ->
              let ox, oy = origin () in
              offset_at_el el ~x:(float x +. float ox)
                ~y:(float y +. float oy))
        ; line_ranges = (fun () -> line_ranges_el el)
        ; async_measurement = false
        ; set_input_focus = (fun b -> if b then focus el else blur el)
        }

(* --- imperative accessors for the editing layer -------------------------
   The editor machinery (pending focus, popup anchors, document key
   dispatch) resolves blocks through by_block — the hidden input is the
   focus target; the .block-editor container anchors popup placement. *)

let input_el block_id = Hashtbl.find_opt by_block block_id

let focus_input block_id =
  match input_el block_id with
  | Some el -> focus el
  | None -> ()

let is_focused block_id =
  match (input_el block_id, Web_dom.active_element ()) with
  | Some el, Some ae -> ae == el_json el
  | _ -> false

(* the pending-focus emit must wait for the conduit input to be
   registered AND attached — el.focus() on a detached element silently
   does nothing, and the emit dedup would swallow the retry *)
external el_is_connected : W.Element.t -> bool = "isConnected" [@@mel.get]

let can_focus block_id =
  match input_el block_id with
  | Some el -> el_is_connected el
  | None -> false


let caret_geometry block_id off : (float * float * float) option =
  match input_el block_id with
  | None -> None
  | Some el ->
      let st = state_of el in
      let upstream = off = st.caret_off && st.caret_upstream in
      Option.map
        (fun r -> (r.fx, r.fy, r.fh))
        (caret_rect_el ~upstream el off)

(* bounding rect of the block-editor container — popup clamp anchor.
   Returns (left, top, right, bottom) viewport px *)
let container_rect block_id : (float * float * float * float) option =
  match input_el block_id with
  | Some el -> (
      match container_of el with
      | Some c ->
          let r = el_rect c in
          Some
            ( rect_left r
            , rect_top r
            , rect_right r
            , rect_top r +. rect_height r )
      | None -> None)
  | None -> None

(* install this surface's implementation for shared editor code; module
   load order guarantees it is set before any mounted editor produces
   events (Editor_sink defaults make early calls no-ops anyway) *)
type segmenter
type segments
type segment
external make_segmenter : string -> Js.Json.t -> segmenter = "Segmenter"
  [@@mel.new] [@@mel.scope "Intl"]
external segment_text : segmenter -> string -> segments = "segment" [@@mel.send]
external containing : segments -> int -> segment = "containing" [@@mel.send]
external segment_index : segment -> int = "index" [@@mel.get]
external segment_value : segment -> string = "segment" [@@mel.get]

let dictionary = lazy (make_segmenter "zh" (Js.Json.parseExn {|{"granularity":"word"}|}))
let word_segment text offset =
  let word = containing (segment_text (Lazy.force dictionary) text) offset in
  let first = segment_index word in
  first, first + String.length (segment_value word)

let () =
  Edit_input.word_segmenter := Some word_segment;
  Editor_sink.register
    { Editor_sink.conduit
    ; focus_input
    ; is_focused
    ; can_focus
    ; caret_geometry
    ; container_rect
    ; (* the DOM answers synchronously — a reply can never arrive after
         its text changed *)
      invalidate = (fun _ -> ())
    ; select_range =
        (fun block_id lo hi ->
          match input_el block_id with
          | Some el -> ignore (select_range_el el lo hi)
          | None -> ())
    }
