(* Raw-element escape — the renamed `dom` (component-residuals.md:
   "D.el/dom stays as the *documented* raw-element escape for user
   markup; rename if dom must die"). Native twin.

   Keeps the `logseq-<tag>` identifier family — the Apple host registers
   these identifiers and the native renderer prefixes on "logseq-"; the
   web twin emits the upstream `lui-dom-<tag>` family instead. Both twins
   expose the same API.

   Only user-authored markup (`@@html` fragments, `:view` hiccup) and
   elements that genuinely need verbatim attrs may use [el]; typed
   Lui_elements kinds cover everything else.

   `logseq-dom` is a dedicated carrier identifier mounted once at the
   root: the native host forwards window-level document events (keydown /
   mousedown / click / contextmenu) to the nearest `logseq-*` extension
   ancestor, so a single invisible carrier at the root keeps document
   listeners and the emit_event bubble working after the generic element
   sites move to typed kinds. *)

open Lui_protocol

let web_profile =
  { Lui_protocol.profile_os = WebOS; Lui_protocol.profile_host = WebHost }

let native_profile =
  { Lui_protocol.profile_os = MacOS; Lui_protocol.profile_host = GenericHost }

(* the native host runs on all three desktop OSes — extension schemas
   must list each (os, native) pair it can present or init rejects
   them *)
let native_profiles =
  [ native_profile
  ; { Lui_protocol.profile_os = LinuxOS; Lui_protocol.profile_host = GenericHost }
  ; { Lui_protocol.profile_os = WindowsOS
    ; Lui_protocol.profile_host = GenericHost
    }
  ]

(* tags the UI emits; each becomes a "logseq-<tag>" extension component *)
let tags =
  [ "div"; "span"; "a"; "button"; "textarea"; "input"; "img"; "main"
  ; "header"; "h1"; "h2"; "h3"; "h4"; "h5"; "h6"; "p"; "ul"; "li"; "nav"
  ; "section"; "strong"; "em"; "code"; "pre"; "label"; "form"; "select"
  ; "option"; "video"; "audio"; "iframe"; "small"; "kbd"; "table"
  ; "thead"; "tbody"; "tr"; "td"; "th"; "br"; "hr"; "canvas"; "article"
  ; "aside"; "footer"; "details"; "summary"; "u"; "mark"; "b"; "i"
  ; "del"; "ins"; "sub"; "blockquote"
    (* SVG (tabler icons render circle/rect/line/polyline/polygon/g/…
       alongside svg/path) *)
  ; "svg"; "path"; "circle"; "rect"; "line"; "polyline"; "polygon"; "g"
  ; "defs"; "use"; "ellipse"; "tspan"; "sup"
    (* native widget tags emitted as family nodes on native hosts — no
       dedicated schema is registered for them *)
  ; "em-emoji"; "pdf" ]

let identifier tag = "logseq-" ^ tag

(* Text phrasing tags and their style carriers stay in the surrounding
   text flow; outside a paragraph they can still contain layout. *)
let inline_text_tags =
  [ "span"; "a"; "b"; "i"; "em"; "strong"; "code"; "small"; "kbd"; "u"
  ; "mark"; "del"; "ins"; "sub"; "sup"; "tspan"; "label"
  ; "em-emoji" ]

let inline_tags = inline_text_tags @ [ "img" ]

let rec in_text_flow context node =
  let application = context.Lui_ui.ui_application in
  match Lui_runtime.extension_identifier application node with
  | Some extension when
      List.exists (fun tag -> identifier tag = extension) inline_text_tags ->
    (match Lui_runtime.recorded_parent application node with
     | Some parent -> in_text_flow context parent
     | None -> false)
  | Some _ -> false
  | None ->
    (match Lui_ui.node_kind context node with
     | Text | Paragraph | Heading | Label | Kbd | Link | TableCell
     | StatusBar | Step | ListSectionHeader | ListSectionFooter -> true
     | _ -> false)

(* dedicated widget extensions (logseq-codemirror) nest inside
   logseq-<tag> parents the same way tags nest in each other *)
let child_identifiers =
  List.map identifier tags @ [ Logseq_codemirror.identifier; "logseq-katex" ]

let video_fullscreen_event = "toggle-fullscreen"

let schema_of tag =
  let dom_event =
    Lui_extension.event "dom-event"
      [ Lui_extension.event_field "name" Lui_extension.StringScalar true
      ; Lui_extension.event_field "payload" Lui_extension.StringScalar false
      ]
  in
  let events =
    if tag = "video" then [dom_event; Lui_extension.event video_fullscreen_event []]
    else [dom_event]
  in
  Lui_extension.component (identifier tag)
    (web_profile :: native_profiles)
    true (* standard_children *)
    child_identifiers (* raw elements nest freely *)
    [ Lui_extension.property "attrs" Lui_extension.StringScalar false None
    ; Lui_extension.property "src" Lui_extension.StringScalar false None
    ; Lui_extension.property "http-webm-audio" Lui_extension.BoolScalar false None
    ; Lui_extension.property "plugin-media" Lui_extension.BoolScalar false None
    ; Lui_extension.property "mute-control" Lui_extension.BoolScalar false None
    ; Lui_extension.property "fullscreen-control" Lui_extension.BoolScalar false None
    ; Lui_extension.property "speed-control" Lui_extension.BoolScalar false None
    ; Lui_extension.property "volume-slider" Lui_extension.BoolScalar false None
    ; Lui_extension.property "volume-slider-in-bar" Lui_extension.BoolScalar false None
    ; Lui_extension.property "presentation-source-id" Lui_extension.IntScalar false None
    ; Lui_extension.property "presentation-source" Lui_extension.StringScalar false None
    ; Lui_extension.property "width-viewport" Lui_extension.FloatScalar false None
    ; Lui_extension.property "height-viewport" Lui_extension.FloatScalar false None
    ; Lui_extension.property "http-video-fallback" Lui_extension.StringScalar false None
    ; Lui_extension.property "local-video-fallback" Lui_extension.StringScalar false None
    ; Lui_extension.property "events" Lui_extension.StringScalar false None
    ; Lui_extension.property "text" Lui_extension.StringScalar false None
    ; Lui_extension.property "style-class" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "data-attrs" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "accessibility-identifier"
        Lui_extension.StringScalar false None
    ; (* Inline-axis hints for native hosts. Text phrasing tags still
         require text hosts, not layout rows, inside a paragraph. *)
      Lui_extension.property "orientation" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "flex-wrap" Lui_extension.StringScalar false
        None
    ; (* typed layout/paint props a callsite may set alongside the
         attrs style string — the native layout/paint pipelines read
         these names; the web twin lowers recognized static values into
         inline CSS and ignores native-only property signals *)
      Lui_extension.property "font-size" Lui_extension.FloatScalar false
        None
    ; Lui_extension.property "font-weight" Lui_extension.IntScalar false
        None
    ; Lui_extension.property "font-weight-bolder" Lui_extension.BoolScalar false
        None
    ; Lui_extension.property "line-height" Lui_extension.FloatScalar false
        None
    ; Lui_extension.property "letter-spacing" Lui_extension.FloatScalar
        false None
    ; Lui_extension.property "opacity" Lui_extension.FloatScalar false None
    ; Lui_extension.property "grow" Lui_extension.FloatScalar false None
    ; Lui_extension.property "corner-radius" Lui_extension.FloatScalar
        false None
    ; Lui_extension.property "padding" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "padding-top" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "padding-right" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "padding-bottom" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "padding-left" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "padding-horizontal"
        Lui_extension.StringScalar false None
    ; Lui_extension.property "padding-vertical"
        Lui_extension.StringScalar false None
    ; Lui_extension.property "margin" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "margin-top" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "margin-right" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "margin-bottom" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "margin-left" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "margin-horizontal"
        Lui_extension.StringScalar false None
    ; Lui_extension.property "margin-vertical" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "width" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "height" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "min-width" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "min-height" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "max-width" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "max-height" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "gap" Lui_extension.StringScalar false None
    ; Lui_extension.property "row-gap" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "column-gap" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "background" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "shadow" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "display" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "main" Lui_extension.StringScalar false
        None
    ; Lui_extension.property "cross" Lui_extension.StringScalar false
        None
    ]
    events

(* The invisible document-event carrier: standard_children off so it
   takes no real children — one node mounted at the tree root. *)
let carrier_identifier = "logseq-dom"

let carrier_schema =
  Lui_extension.component carrier_identifier
    (web_profile :: native_profiles) false []
    []
    [ Lui_extension.event "dom-event"
        [ Lui_extension.event_field "name" Lui_extension.StringScalar true
        ; Lui_extension.event_field "payload" Lui_extension.StringScalar
            false
        ]
    ]

(* the tag schemas are registered by [register_all]; this entry
   registers only the invisible document-event carrier *)
let register registry =
  Lui_extension.register_component registry carrier_schema

(* full registration for the post-teardown registry: the tag schemas
   plus the carrier (keep both branches of the handoff in one place) *)
let register_all registry =
  List.iter
    (fun tag ->
      Lui_extension.register_component registry (schema_of tag))
    tags;
  register registry

let esc s =
  let b = Buffer.create (String.length s + 2) in
  String.iter
    (fun c ->
      match c with
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\t' -> Buffer.add_string b "\\t"
      | _ -> Buffer.add_char b c)
    s;
  Buffer.contents b

let attrs_json attrs =
  "{"
  ^ String.concat ","
      (List.map (fun (k, v) -> "\"" ^ esc k ^ "\":\"" ^ esc v ^ "\"") attrs)
  ^ "}"

let string_of_wire = function StringValue s -> s | _ -> ""

let class_signal (source : 'a Signal.signal) (f : 'a -> string) =
  Signal.map (fun v -> StringValue (f v)) source

let attrs_signal source (f : 'a -> (string * string) list) =
  Signal.map (fun v -> StringValue (attrs_json (f v))) source

(* `reactive f s`-ordered variants (ppx arg order) for call sites
   migrated off lui_ppx *)
let reactive_class f source = class_signal source f

let reactive_attrs f source = attrs_signal source f

let reactive_text f source = Signal.map (fun v -> StringValue (f v)) source

(* A derived signal (Signal.map/cutoff over another signal) keeps its
   upstream subscription alive until the derived signal itself is disposed —
   an unowned map leaks a subscriber that re-runs its transform on every
   source publish forever. Every derived signal handed to an extension
   prop or if_/keyed is therefore tied to the node's scope; shared state
   signals (Signal.value/state_signal) carry no upstream links and are
   left alone so they survive the unmount. *)
let own context (source : 'a Signal.signal) =
  if (Signal.has_upstream_subscriptions source) then
    Signal.own_signal context.Lui_ui.ui_scope source
  else
    source

(* every dom-event delivered to a logseq-* node fans out to the
   document-level listeners and, for events carrying a nodeId, bubbles
   up the extension tree — Platform.emit_event invokes each ancestor's
   registered handler, so on_dom_event behaves like a DOM listener. The
   payload carries "target" — an element snapshot with an ancestor
   chain — so closest()/scope resolution work natively. *)
let dispatch_raw raw =
  match raw with
  | ExtensionEvent (_, ident, "dom-event", values)
    when String.length ident > 7 && String.sub ident 0 7 = "logseq-" ->
      let field name =
        Option.map string_of_wire (String_map.find_opt name values)
      in
      let name = Option.value (field "name") ~default:"" in
      let payload = field "payload" in
      (match payload with
       | Some p -> (
           try Platform.emit_event name (Js.Json.parseExn p)
           with _ -> Platform.emit_event name Js.Json.null)
       | None -> Platform.emit_event name Js.Json.null)
  | _ -> ()

(* [el ?key ?tag ?attrs ?events ?style_class ?id ?text ?on_dom_event
   children] — the raw-element escape.
   - attrs: (name, value) pairs emitted as one JSON "attrs" prop
   - events: space-separated DOM names ("keydown click input")
   - on_dom_event: (event_name, payload_json option) -> unit *)
(* fallback for tags not yet in [tags]: emit the nearest registered
   tag plus a data-tag attr recording the intended one (the runtime
   raises on unregistered identifiers) *)
let registered_tag tag = List.mem tag tags

let fallback_tag = function _ -> "span"

(* The [style] attr is a web DOM contract that native hosts
   parse-ignore; decode the declarations the typed props cover into
   extension props so emphasis/code/mark read the same on native. *)
let px_of (s : string) =
  let n = String.length s in
  let stop =
    let rec find i =
      if i >= n then n
      else
        match String.unsafe_get s i with
        | '0' .. '9' | '.' | '-' | '+' -> find (i + 1)
        | _ -> i
    in
    find 0
  in
  if stop = 0 then None
  else
    try Some (int_of_float (float_of_string (String.sub s 0 stop)))
    with _ -> None

(* The [style] attr is a web DOM contract that native hosts
   parse-ignore; decode the declarations the typed props cover into
   property setters. Extension nodes admit no typed props themselves
   (common_property_supported whitelists standard kinds only), so [el]
   mounts the declared style on a text carrier within inline text flow
   or a row for layout: styling inherits through it to the children. *)
let style_setters ~element attrs =
  let weight v context _ =
    Lui_ui.extension_property context element "font-weight-bolder" (BoolValue false);
    Lui_ui.extension_property context element "font-weight" (IntValue v)
  in
  (* [data-style] is the native-only styling channel: the web DOM
     treats it as inert data, so call sites use it for presentation the
     web twin already gets from stylesheet rules. Merge it with [style]
     so both feed the same setters. *)
  let declared =
    match List.assoc_opt "style" attrs, List.assoc_opt "data-style" attrs with
    | None, None -> None
    | Some s, None | None, Some s -> Some s
    | Some a, Some b -> Some (a ^ ";" ^ b)
  in
  match declared with
  | None -> []
  | Some style ->
    String.split_on_char ';' style
    |> List.filter_map (fun d ->
         match String.index_opt d ':' with
         | None -> None
         | Some i ->
           let name = String.trim (String.sub d 0 i) in
           let value =
             String.trim (String.sub d (i + 1) (String.length d - i - 1))
           in
           (match name with
            | "font-weight" ->
              (match value with
               | "bolder" ->
                 Some (fun c _ ->
                   Lui_ui.extension_property c element "font-weight-bolder"
                     (BoolValue true))
               | "bold" -> Some (weight 700)
               | "normal" -> Some (weight 400)
               | s -> Option.map weight (int_of_string_opt s))
            | "text-decoration" ->
              Some
                (fun c n ->
                  Lui_ui.string_property c n TextDecoration value)
            | "color" ->
              Some
                (fun c n ->
                  Lui_ui.string_property c n ForegroundValue value)
            | "background" | "background-color" ->
              Some
                (fun c n ->
                  Lui_ui.string_property c n BackgroundValue value)
            | "font-family" ->
              Some
                (fun c n ->
                  Lui_ui.string_property c n FontFamily value)
            | "font-style" ->
              Some
                (fun c n ->
                  Lui_ui.string_property c n FontStyle value)
            | "font-size" ->
              Some
                (fun c n ->
                  Lui_ui.string_property c n FontSize value)
            | "line-height" ->
              Some
                (fun c n ->
                  Lui_ui.string_property c n LineHeight value)
            | "padding" ->
              let toks =
                String.split_on_char ' ' value
                |> List.filter (fun t -> String.trim t <> "")
                |> List.filter_map px_of
              in
              (match toks with
               | [ v ] ->
                 Some
                   (fun c n ->
                     Lui_ui.int_property c n PaddingVertical v;
                     Lui_ui.int_property c n PaddingHorizontal v)
               | [ v; h ] ->
                 Some
                   (fun c n ->
                     Lui_ui.int_property c n PaddingVertical v;
                     Lui_ui.int_property c n PaddingHorizontal h)
               | _ -> None)
            | "border-radius" -> (
              match px_of value with
              | Some px ->
                Some
                  (fun c n -> Lui_ui.int_property c n CornerRadius px)
              | None -> None)
            | "border" | "border-width" ->
              (* border shorthand: <width>px <style> <color> — only the
                 uniform solid form maps to native borders *)
              let toks =
                String.split_on_char ' ' value
                |> List.filter (fun t -> String.trim t <> "")
              in
              let width = match toks with
                | t :: _ -> px_of t
                | [] -> None
              in
              let color =
                if name = "border" then
                  match List.rev toks with
                  | c :: _ when String.length c > 0
                      && not (String.for_all (fun ch -> ch >= '0' && ch <= '9') c) -> Some c
                  | _ -> None
                else None
              in
              (match width with
               | Some px ->
                 Some
                   (fun c n ->
                     Lui_ui.int_property c n BorderWidth px;
                     (match color with
                      | Some col -> Lui_ui.string_property c n BorderColorValue col
                      | None -> ()))
               | None -> None)
            | "flex" ->
              (* flex:<grow> single-number form — table columns share the
                 row width through it *)
              let v = String.trim value in
              let v = if String.length v > 0 && v.[String.length v - 1] = ';' then String.sub v 0 (String.length v - 1) else v in
              (match float_of_string_opt v with
               | Some g ->
                 Some (fun c _ -> Lui_ui.extension_property c element "grow" (FloatValue g))
               | None -> None)
            | "margin" ->
              let toks =
                String.split_on_char ' ' value
                |> List.filter (fun t -> String.trim t <> "")
                |> List.filter_map px_of
              in
              (match toks with
               | [ v ] ->
                 Some
                   (fun c n ->
                     Lui_ui.int_property c n MarginVertical v;
                     Lui_ui.int_property c n MarginHorizontal v)
               | [ v; h ] ->
                 Some
                   (fun c n ->
                     Lui_ui.int_property c n MarginVertical v;
                     Lui_ui.int_property c n MarginHorizontal h)
               | _ -> None)
            | _ -> None))

let el ?key ?(tag = "div") ?(attrs = []) ?(events = "")
    ?(style_class = "")
    ?(style_class_signal : Lui_protocol.wire_value Signal.signal option)
    ?(attrs_signal_v : Lui_protocol.wire_value Signal.signal option)
    ?(text_signal : Lui_protocol.wire_value Signal.signal option)
    ?(id_signal : Lui_protocol.wire_value Signal.signal option)
    ?(ext_props : (string * Lui_protocol.wire_value) list = [])
    ?(ext_prop_signals :
       (string * Lui_protocol.wire_value Signal.signal) list =
       [])
    ?(id = "") ?(text = "") ?on_dom_event
    (children : Lui_elements.t list) : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  let tag, attrs =
    if registered_tag tag then (tag, attrs)
    else (fallback_tag tag, attrs @ [ ("data-tag", tag) ])
  in
  let node = Lui_ui.extension context (identifier tag) in
  Option.iter (Lui_ui.key context node) key;
  if List.mem tag inline_tags then (
    Lui_ui.extension_property context node "orientation"
      (StringValue "horizontal");
    Lui_ui.extension_property context node "flex-wrap"
      (StringValue "wrap"));
  (* table rows lay their cells out horizontally — the web DOM gets this
     from the tr display type, which extension nodes do not carry *)
  if tag = "tr" then
    Lui_ui.extension_property context node "orientation"
      (StringValue "horizontal");
  (* table cells are table-cell boxes on the web: their phrasing content
     flows inline and wraps *)
  if (tag = "td" || tag = "th")
     && List.assoc_opt "data-cell-flow" attrs = Some "inline" then begin
    (* markdown pipe-table cells carry phrasing content — flow it inline
       like web table-cell text. HTML table cells mount block children
       (paragraphs) and keep the default vertical stack. *)
    Lui_ui.extension_property context node "orientation"
      (StringValue "horizontal");
    Lui_ui.extension_property context node "flex-wrap"
      (StringValue "wrap")
  end;
  if attrs <> [] then
    Lui_ui.extension_property context node "attrs"
      (StringValue (attrs_json attrs));
  let children =
    match style_setters ~element:node attrs with
    | [] -> children
    | setters ->
      [ (Lui_elements.custom (fun context parent ->
           let styled =
             if List.mem tag inline_text_tags
                && (match parent with
                    | Some node -> in_text_flow context node
                    | None -> false)
             then Lui_elements.text children
             else Lui_elements.row ~cross:`center children
           in
           let n = Lui_elements.mount context ?parent styled in
           List.iter (fun set -> set context n) setters;
           n)) ]
  in
  (* typed layout/paint props the callsite wants on the native node.
     The web twin lowers recognized static ext_props into inline CSS;
     ext_prop_signals stay native-only. *)
  List.iter
    (fun (n, v) -> Lui_ui.extension_property context node n v)
    ext_props;
  List.iter
    (fun (n, s) ->
       Lui_ui.extension_property_signal context node n (own context s))
    ext_prop_signals;
  (* delegated document click/contextmenu handlers (block edit, page-ref,
     bullet zoom, block context menu) need every raw element to emit
     those dom-events — the native host only emits for names the
     element opted
     into, so opt in here. The apple host's mouse monitors emit click
     for every hit already; emit_event's 60ms coalescing window drops
     the duplicate. On web these bubble to document listeners; on
     native hosts emit_event fans out to window_listeners the same
     way. *)
  let events =
    let toks = List.filter (( <> ) "") (String.split_on_char ' ' events) in
    let toks =
      (if List.mem "click" toks then [] else [ "click" ])
      @ (if List.mem "contextmenu" toks then [] else [ "contextmenu" ])
      @ toks
    in
    String.concat " " toks
  in
  Lui_ui.extension_property context node "events" (StringValue events);
  if style_class <> "" then
    Lui_ui.extension_property context node "style-class"
      (StringValue style_class);
  let bind prop s =
    Lui_ui.extension_property_signal context node prop (own context s)
  in
  Option.iter (bind "style-class") style_class_signal;
  Option.iter (bind "attrs") attrs_signal_v;
  Option.iter (bind "text") text_signal;
  Option.iter (bind "accessibility-identifier") id_signal;
  if id <> "" then
    Lui_ui.extension_property context node "accessibility-identifier"
      (StringValue id);
  if text <> "" then
    Lui_ui.extension_property context node "text" (StringValue text);
  Option.iter
    (fun handler ->
      Platform.register_dom_handler node ~events handler;
      Signal.on_dispose context.Lui_ui.ui_scope (fun () -> Platform.unregister_dom_handlers node))
    on_dom_event;
  Lui_ui.on_event context node dispatch_raw;
  (match parent with
   | Some parent -> Lui_ui.append context parent node
   | None -> ());
  Lui_elements.mount_children context node children;
  node)


(* the invisible carrier — mount once at the native root so the
   host's window observers always find a logseq-* extension ancestor to
   forward document keydown/mousedown/click/contextmenu through *)
let carrier : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  let node = Lui_ui.extension context carrier_identifier in
  Lui_ui.on_event context node dispatch_raw;
  (match parent with
   | Some parent -> Lui_ui.append context parent node
   | None -> ());
  node)

(* Renders nothing visible: a `display:contents` box — a real anchor node
   for dyn/if_/keyed positions that yields zero layout (cljs's nil). *)
let nothing : Lui_elements.t = Lui_elements.box ~display:`contents []

(* Mounts children directly into the parent with no wrapper element —
   only valid in static child lists where parent is always Some. *)
let fragment (children : Lui_elements.t list) : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  match parent with
  | Some p ->
      Lui_elements.mount_children context p children;
      p
  | None -> invalid_arg "fragment requires a parent node")

(* Plain text run — a `text` kind (span.lui-text on web). cljs hiccup
   emits raw strings interleaved with elements; the kind keeps the run
   as an inline element so it renders on native hosts too *)
let txt (s : string) : Lui_elements.t = Lui_elements.text ~value:s []

let text_of_class_signal source f =
  Signal.map (fun v -> Lui_protocol.StringValue (f v)) source
