(* logseq-editor extension — native twin of
   src/extension/logseq_editor.ml: adds the native profiles so the
   sink node registers on the native backends.

   The OCaml half of the conduit is identical to web: the shared
   src/editor/edit_view.ml sink emits the `logseq-editor` node with
   `block-id`/`source`/`caret`/`composition`/`runs` props and decodes
   key/insert/delete/composition/focus/blur/pointer events through
   Edit_input.decode. What differs is the adapter: the run views are
   host-rendered, so there is no hidden <input> element and no DOM
   Range to measure against — both channels are host services over
   the existing wires.

   Host contract (implemented per native host — the OCaml host
   implements it in ocaml_host/host_requests.ml):

   Events (host -> OCaml, via context.emit on the sink node):
     key         {key, code?, key-char?, shift, alt, meta, ctrl, repeat}
     insert      {text}
     delete      {kind} — "backward" | "forward" | "word-backward" |
                          "word-forward" | "line-backward" |
                          "line-forward" | "selection"
     composition {state, text, range} — IME marked text
     focus / blur
     pointer     {offset, extend} — offset hit-tested host-side, in
                 model units. Native units are Bytes (Edit_model.Bytes):
                 NSString is UTF-16, so the host converts its UTF-16
                 offsets to UTF-8 byte offsets before emitting.
     dblclick    {offset, clicks?} — select the source word at the hit position
     A hidden UIKeyInput (iOS) / NSTextInputClient (macOS) responder
     attached to the block editor supplies these; hardware-keyboard
     and IME marked text route to it while the block is edited.

   Commands (OCaml -> host via Host.dom_op; measurement replies come
   back through the platform-event channel under the same name):
     caret-rect      {block-id, source, offset, upstream?}
                     -> {block-id, offset, upstream?, x, y, h, ox, oy}
                     x/y/h relative to .block-editor; ox/oy its
                     window-space origin (popup anchors add them)
     selection-rects {block-id, source, first, last} -> {block-id, first, last, rects}
     offset-at       {block-id, source, x, y} -> {block-id, x, y, offset}
     line-ranges     {block-id, source} -> {block-id, ranges} — "lo,hi;…"
     scroll-height   {block-id, source} -> {block-id, height}
     set-input-focus {block-id, focused} — one-way, no reply

   Measurement is the host's job over the rendered .ed-r text views:
   NSTextLayoutManager/NSLayoutManager (or the LUI renderer's own
   text layout) over the composed run strings — the `runs` prop zips
   each .ed-r view against its unit span exactly as
   Range.getClientRects zips DOM text nodes on web. All rects are logical pixels
   relative to the block-editor container; all offsets are model
   units (UTF-8 bytes on native — the host translates its UTF-16
   layout offsets at this boundary; see the units note in
   docs/editor-surface-extension.md).

   Replies are asynchronous: a query issued before the host answers
   gets the no-data response (None / []) and the next
   Edit_input.measure pass sees the fresh value — the same
   stale-then-fresh contract as Dom_ext.bounding_rect. *)

open Lui_protocol

let identifier = "logseq-editor"

let web_profile =
  { Lui_protocol.profile_os = WebOS; Lui_protocol.profile_host = WebHost }


let native_profile =
  { Lui_protocol.profile_os = MacOS; Lui_protocol.profile_host = GenericHost }

let native_profiles =
  [ native_profile
  ; { Lui_protocol.profile_os = LinuxOS; Lui_protocol.profile_host = GenericHost }
  ; { Lui_protocol.profile_os = WindowsOS
    ; Lui_protocol.profile_host = GenericHost
    }
  ]

(* --- schema — same event vocabulary, with native key metadata --------- *)

let schema =
  Lui_extension.component identifier
    (web_profile :: native_profiles)
    false (* standard_children *)
    []
    [ Lui_extension.property "block-id" Lui_extension.StringScalar true
        None
    ; Lui_extension.property "source" Lui_extension.StringScalar true None
    ; Lui_extension.property "caret" Lui_extension.IntScalar false None
    ; Lui_extension.property "caret-upstream" Lui_extension.BoolScalar false None
    ; Lui_extension.property "composition" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "runs" Lui_extension.StringScalar false None
    ; (* e2e/a11y hooks: the web adapter materializes
         textarea#edit-block-<uuid>[data-testid='block editor'] inside
         the extension; native hosts render the surface themselves, so
         the same identifiers ride the extension node as props *)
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
        ; Lui_extension.event_field "code" Lui_extension.StringScalar false
        ; Lui_extension.event_field "key-char" Lui_extension.StringScalar false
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
        ; Lui_extension.event_field "upstream" Lui_extension.BoolScalar false
        ; Lui_extension.event_field "extend" Lui_extension.BoolScalar
            false
        ]
    ; Lui_extension.event "dblclick"
        [ Lui_extension.event_field "offset" Lui_extension.IntScalar true
        ; Lui_extension.event_field "clicks" Lui_extension.IntScalar false ]
        (* hosts carry document-level events (keydown feeding popups and
           global chords) through the focused node as dom-event — the
           sink's on_event fans them out to Platform.emit_event *)
    ; Lui_extension.event "dom-event"
        [ Lui_extension.event_field "name" Lui_extension.StringScalar true
        ; Lui_extension.event_field "payload" Lui_extension.StringScalar
            false
        ]
    ]

let register registry =
  Lui_extension.register_component registry schema

(* --- measurement reply store ---------------------------------------------
   Replies to the measurement dom-ops above arrive as platform events
   routed here by Native_embed.platform_event. Entries are keyed by the
   full query (block-id + args) so a stale reply can never answer a
   different query. *)

(* x/y/h are .block-editor-container relative (the overlay frame
   draws in container space); ox/oy are the container's window-space
   origin — popup anchors add them to land in viewport px like the
   web twin's caretPopupPos contract *)
type caret_rect_reply =
  { cx : int; cy : int; ch : int; ox : int; oy : int }

let caret_rects : (string * int * bool, caret_rect_reply * int) Hashtbl.t =
  Hashtbl.create 64

let caret_arg off upstream = Printf.sprintf "%d,%b" off upstream

let selection_rects : (string * int * int, Edit_input.rect list * int) Hashtbl.t =
  Hashtbl.create 64

let offset_ats : (string * int * int, int * int) Hashtbl.t = Hashtbl.create 64

let line_ranges_store : (string, (int * int) list * int) Hashtbl.t =
  Hashtbl.create 8

let scroll_heights : (string, int * int) Hashtbl.t = Hashtbl.create 8

(* measurement replies are bound to the block's text epoch: an edit,
   remount or disposal bumps it; a pending request remembers the epoch
   it was issued under and a reply only lands when that epoch still
   holds — stored replies older than the current epoch are likewise
   stale and never answer a query issued after the change *)
let epochs : (string, int) Hashtbl.t = Hashtbl.create 8

let epoch_of block_id =
  Option.value (Hashtbl.find_opt epochs block_id) ~default:0

(* cached replies for a block whose epoch just bumped can never answer
   again — the epoch equality check rejects them on every future query.
   Drop them here so the tables stay bounded by live editing state
   instead of relying on the wholesale 512-entry reset. Pending request
   entries are deliberately kept: a reply for a pre-edit in-flight
   request must stay recognizable as stale rather than looking like an
   unsolicited push. *)
let prune_block key_block tbl block_id =
  let dead =
    Hashtbl.fold
      (fun key _ acc -> if key_block key = block_id then key :: acc else acc)
      tbl []
  in
  List.iter (fun key -> Hashtbl.remove tbl key) dead

let triple_block (block_id, _, _) = block_id

let invalidate block_id =
  Hashtbl.replace epochs block_id (epoch_of block_id + 1);
  prune_block triple_block caret_rects block_id;
  prune_block triple_block selection_rects block_id;
  prune_block triple_block offset_ats block_id;
  Hashtbl.remove line_ranges_store block_id;
  Hashtbl.remove scroll_heights block_id

(* request keys issued through the conduit and awaiting their host
   reply, tagged with the epoch they were issued under *)
let pending : (string * string, int) Hashtbl.t = Hashtbl.create 64

let issue block_id name arg =
  Hashtbl.replace pending (block_id, name ^ "|" ^ arg) (epoch_of block_id)

(* duplicate-suppression count per in-flight request key. The host
   silently drops a measurement request when the editor sink is not
   mounted yet (`ed_ctx` miss), and a dropped request never gets a
   reply that would clear `pending` — so suppression of duplicate
   issues must be bounded or the retry-until-mount loop would stall.
   Replies normally land within a frame or two; eight suppressed
   duplicates cover the reply-driven measure-pass amplification while
   guaranteeing a re-issue after a handful of unanswered passes. *)
let suppression_limit = 8

let suppressed : (string * string, int) Hashtbl.t = Hashtbl.create 64

let clear_pending key =
  Hashtbl.remove pending key;
  Hashtbl.remove suppressed key

(* a reply only lands when a request for it is still live at the
   current epoch — unsolicited pushes are always fresh *)
let reply_fresh block_id name arg =
  match Hashtbl.find_opt pending (block_id, name ^ "|" ^ arg) with
  | Some ep when ep <> epoch_of block_id -> false
  | _ -> true

(* replies are ephemeral: reset rather than grow unboundedly — a dropped
   entry just means the next query re-requests *)
let cap tbl = if Hashtbl.length tbl > 512 then Hashtbl.reset tbl

let parse_ranges (s : string) : (int * int) list =
  s
  |> String.split_on_char ';'
  |> List.filter_map (fun p ->
      match String.split_on_char ',' p with
      | [ a; b ] -> Some (int_of_string a, int_of_string b)
      | _ -> None)

(* event payloads are Json snapshots the host pushes — decode them
   locally rather than routing through the DOM facade *)
let jprop (name : string) (j : Js.Json.t) : Js.Json.t =
  match j with
  | Js.Json.JObject kvs -> (
      match List.assoc_opt name kvs with
      | Some v -> v
      | None -> Js.Json.JNull)
  | _ -> Js.Json.JNull

let jstr (name : string) (j : Js.Json.t) : string option =
  Js.Json.decodeString (jprop name j)

let jnum (name : string) (j : Js.Json.t) : float option =
  Js.Json.decodeNumber (jprop name j)

(* Measurement replies arrive outside the application entry. Publish
   changed geometry through its mailbox, then measure the CURRENT model:
   an old in-flight offset must never restore a superseded caret. Equal
   replies do not schedule another refresh, so the conduit's follow-up
   query terminates instead of creating a request/reply loop. *)
let store_measurement block_id tbl key value =
  if Hashtbl.find_opt tbl key <> Some value then begin
    Hashtbl.replace tbl key value;
    Host.enqueue (fun () ->
        match Edit_view.standalone_for_block block_id with
        | Some editor -> editor.refresh_frame ()
        | None -> ignore (Editor_actions.refresh_overlay block_id))
  end

let note_measurement name (j : Js.Json.t) : unit =
  match jstr "block-id" j with
  | None -> ()
  | Some block_id -> (
      let ep = epoch_of block_id in
      match name with
      | "caret-rect" -> (
          match (jnum "offset" j, jnum "x" j, jnum "y" j, jnum "h" j) with
          | Some off, Some x, Some y, Some h ->
              let off = int_of_float off in
              let upstream = Js.Json.decodeBoolean (jprop "upstream" j) = Some true in
              let arg = caret_arg off upstream in
              if reply_fresh block_id name arg then begin
                clear_pending (block_id, name ^ "|" ^ arg);
                cap caret_rects;
                store_measurement block_id caret_rects (block_id, off, upstream)
                  ( { cx = int_of_float x
                    ; cy = int_of_float y
                    ; ch = int_of_float h
                    ; ox = Option.value ~default:0 (Option.map int_of_float (jnum "ox" j))
                    ; oy = Option.value ~default:0 (Option.map int_of_float (jnum "oy" j))
                    }
                  , ep )
              end
          | _ -> ())
      | "offset-at" -> (
          match (jnum "x" j, jnum "y" j, jnum "offset" j) with
          | Some x, Some y, Some off ->
              let arg = Printf.sprintf "%d,%d" (int_of_float x) (int_of_float y) in
              if reply_fresh block_id name arg then begin
                clear_pending (block_id, name ^ "|" ^ arg);
                cap offset_ats;
                store_measurement block_id offset_ats
                  (block_id, int_of_float x, int_of_float y)
                  (int_of_float off, ep)
              end
          | _ -> ())
      | "selection-rects" -> (
          match jnum "first" j,jnum "last" j,Js.Json.decodeArray (jprop "rects" j) with
          | Some first,Some last,Some values ->
            let first,last=int_of_float first,int_of_float last in
            let arg=Printf.sprintf "%d,%d" first last in
            if reply_fresh block_id name arg then begin
              clear_pending (block_id,name ^ "|" ^ arg);
              let rects=Array.to_list values |> List.map (fun value ->
                let x=Option.get (jnum "x" value) and y=Option.get (jnum "y" value)
                and w=Option.get (jnum "w" value) and h=Option.get (jnum "h" value) in
                let round value=int_of_float (Float.round value) in
                {Edit_input.x=round x;y=round y;w=round (x+.w)-round x;h=round (y+.h)-round y}) in
              (* An empty reply can mean the host measured before the
                 editor surfaces were laid out. Do not cache it as a
                 terminal result; the next overlay retry must issue the
                 same query again after layout catches up. *)
              if rects <> [] then begin
                cap selection_rects;
                store_measurement block_id selection_rects (block_id,first,last) (rects,ep)
              end
            end
          | _ -> ())
      | "line-ranges" -> (
          match jstr "ranges" j with
          | Some s ->
              if reply_fresh block_id name "" then begin
                clear_pending (block_id, name ^ "|");
                store_measurement block_id line_ranges_store block_id
                  (parse_ranges s, ep)
              end
          | None -> ())
      | "scroll-height" -> (
          match jnum "height" j with
          | Some h ->
              if reply_fresh block_id name "" then begin
                clear_pending (block_id, name ^ "|");
                store_measurement block_id scroll_heights block_id (int_of_float h, ep)
              end
          | None -> ())
      | _ -> ())

(* --- commands ---------------------------------------------------------- *)

let request block_id name fields =
  Host.dom_op name
    (Js.Json.stringify
       (Js.Json.JObject
          (("block-id", Js.Json.JString block_id) :: fields)))

let jnum_v n = Js.Json.JNumber (Float.of_int n)

let request_geometry block_id name arg fields =
  let model =
    match Edit_view.standalone_for_block block_id with
    | Some editor -> Some (editor.read_model ())
    | None -> Editor_actions.edit_model block_id
  in
  match model with
  | Some model ->
      let model = Edit_model.display_model model in
      (* An identical request already in flight measures host state no
         older than a duplicate issued now would — the host consumes
         dom-ops in order, so the first reply reflects at least every
         patch a second request could see. Re-issuing only doubles the
         host measurement and the reply traffic, so duplicates are
         suppressed — but only up to suppression_limit unanswered
         passes, because the host silently drops requests issued before
         the sink mounts and suppression must not stall the retry loop.
         The pending entry is epoch-tagged, so a stale in-flight
         request never suppresses a fresh one. *)
      let key = (block_id, name ^ "|" ^ arg) in
      let reissue () =
        issue block_id name arg;
        request block_id name (("source", Js.Json.JString model.source) :: fields)
      in
      (match Hashtbl.find_opt pending key with
       | Some ep when ep = epoch_of block_id ->
           let n = Option.value (Hashtbl.find_opt suppressed key) ~default:0 in
           if n < suppression_limit then Hashtbl.replace suppressed key (n + 1)
           else begin
             Hashtbl.remove suppressed key;
             reissue ()
           end
       | _ -> reissue ());
      true
  | None -> false

let query_caret_rect block_id ~upstream off =
  let fields = [ ("offset", jnum_v off) ] in
  let fields = if upstream then ("upstream", Js.Json.JBoolean true) :: fields else fields in
  if not (request_geometry block_id "caret-rect" (caret_arg off upstream) fields)
  then None
  else match Hashtbl.find_opt caret_rects (block_id, off, upstream) with
  | Some (r, ep) when ep = epoch_of block_id && r.ch > 0 -> Some r
  | _ -> None

(* Unlike the web adapter there is no per-element create callback on the
   native backends, so mountedness is a host fact — the conduit is always
   constructible and each op degrades to the no-data answer (None / [])
   until the host starts replying. The option keeps call-site parity with
   the web conduit. *)
let conduit block_id : Edit_input.conduit option =
  Some
    { Edit_input.caret_rect =
        (fun ?(upstream = false) off ->
          Option.map (fun r -> { Edit_input.x = r.cx; y = r.cy; w = 0; h = r.ch })
            (query_caret_rect block_id ~upstream off))
    ; async_measurement = true
    ; selection_rects =
        (fun (first,last) ->
          if not (request_geometry block_id "selection-rects"
                    (Printf.sprintf "%d,%d" first last)
                    ["first",jnum_v first;"last",jnum_v last]) then []
          else
          match Hashtbl.find_opt selection_rects (block_id,first,last) with
          | Some (rects,ep) when ep=epoch_of block_id -> rects
          | _ -> [])
    ; offset_at =
        (fun ~x ~y ->
          if not (request_geometry block_id "offset-at"
                    (Printf.sprintf "%d,%d" x y)
                    [ ("x", jnum_v x); ("y", jnum_v y) ]) then None
          else
          match Hashtbl.find_opt offset_ats (block_id, x, y) with
          | Some (o, ep) when ep = epoch_of block_id -> Some o
          | _ -> None)
    ; line_ranges =
        (fun () ->
          if not (request_geometry block_id "line-ranges" "" []) then []
          else
          match Hashtbl.find_opt line_ranges_store block_id with
          | Some (rs, ep) when ep = epoch_of block_id -> rs
          | _ -> [])
    ; set_input_focus =
        (fun focused ->
          request block_id "set-input-focus"
            [ ("focused", Js.Json.JBoolean focused) ])
    }

(* host-side content height of the block editor's scrollable text —
   same request/reply pattern as the conduit ops *)
let scroll_height block_id : int option =
  if not (request_geometry block_id "scroll-height" "" []) then None
  else
  match Hashtbl.find_opt scroll_heights block_id with
  | Some (h, ep) when ep = epoch_of block_id -> Some h
  | _ -> None

let caret_geometry block_id off =
  match Editor_state.editing () with
  | Some e when e.Editor_state.uuid = block_id ->
      let model = Edit_model.display_model e.Editor_state.model in
      let upstream = off = model.caret && model.caret_upstream in
      Option.map (fun r ->
        (float_of_int (r.cx + r.ox), float_of_int (r.cy + r.oy), float_of_int r.ch))
        (query_caret_rect block_id ~upstream off)
  | _ -> None

(* bounding rect of the .block-editor container — popup clamp anchor.
   Same (left, top, right, bottom) contract as the web twin; the
   measure-node reply lands in Dom_ext.rect_store, so early calls can
   still answer zeros until the host replies *)
let container_rect block_id : (float * float * float * float) option =
  match Dom_ext.by_id ("edit-block-" ^ block_id) with
  | Some el -> (
      match Dom_ext.closest el ".block-editor" with
      | Some c ->
          let r = Dom_ext.bounding_rect c in
          Some
            ( Dom_ext.rect_left r
            , Dom_ext.rect_top r
            , Dom_ext.rect_right r
            , Dom_ext.rect_bottom r )
      | None -> None)
  | None -> None

(* the shared editor machinery resolves Editor_sink — no-ops until a
   surface registers an impl. The conduit above answers the host
   measurement ops; focus goes through set-input-focus and is_focused
   reads the conduit "focus"/"blur" events that route.focused folds
   into Editor_state.focused_block — the web profile's
   document.activeElement tracker has no native equivalent. *)
let () =
  Editor_sink.register
    { Editor_sink.conduit
    ; focus_input =
        (fun block_id ->
          request block_id "set-input-focus"
            [ ("focused", Js.Json.JBoolean true) ])
    ; is_focused =
        (fun block_id -> !Editor_state.focused_block = Some block_id)
    ; (* the native host queues set-input-focus for a sink that mounts
         late — an emit never lands in the void *)
      can_focus = (fun _ -> true)
    ; caret_geometry
    ; container_rect
    ; invalidate
    ; (* the native surface mirrors the model selection itself — there is
         no DOM selection to write, and its context menu is the LUI
         menu rather than an OS menu *)
      select_range = (fun _ _ _ -> ())
    }
