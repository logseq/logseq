(* Native twin of popups/dom_ext.ml.

   Elements are opaque refs (Json snapshots the host pushes with events);
   event accessors decode the Json event payload; DOM mutations go to the
   native host via Host.dom_op. Element *queries* (closest, query_selector)
   return None — the native renderer owns layout. *)

type element = Js.Json.t
type event = Js.Json.t
type rect = Js.Json.t

let rec find_prop name = function
  | [] -> Js.Json.JNull
  | (key,value) :: rest -> if key = name then value else find_prop name rest

let prop name (j : Js.Json.t) : Js.Json.t =
  match j with
  | Js.Json.JObject kvs -> find_prop name kvs
  | _ -> Js.Json.JNull

let str_prop name j = Js.Json.decodeString (prop name j)
let num_prop name j = Js.Json.decodeNumber (prop name j)

(* ---------- events ---------- *)

let document_el : element =
  Js.Json.JObject [ ("#ref", Js.Json.JNumber 0.) ]

let add_document_listener (name : string) (f : event -> unit)
    (capture : bool) : unit =
  Platform.add_event_listener ~capture name (fun j -> f j)

let key_ (ev : event) : string option = str_prop "key" ev

let target (ev : event) : element option =
  match prop "target" ev with
  | Js.Json.JObject _ as el -> Some el
  | _ -> None

let prevent_default (_ : event) : unit = Platform.request_prevent ()
let stop_propagation (_ : event) : unit = Platform.request_stop ()
let ancestors_of (el : element) : element list =
  match el with
  | Js.Json.JObject kvs -> (
      match List.assoc_opt "ancestors" kvs with
      | Some (Js.Json.JArray a) -> Array.to_list a
      | _ -> [])
  | _ -> []

let tag_name (el : element) : string =
  Option.value (str_prop "tag" el) ~default:""

(* forward refs — the overlay table is defined below; installed there *)
let overlay_attr_fn : (element -> string -> string option option) ref =
  ref (fun _ _ -> None)

let overlay_class_fn : (element -> string option) ref =
  ref (fun _ -> None)

let el_id_attr (el : element) : string =
  match !overlay_attr_fn el "id" with
  | Some v -> Option.value v ~default:""
  | None -> Option.value (str_prop "id" el) ~default:""

(* duplicate of get_attribute below — the query section sits before it *)
let el_attr (el : element) (name : string) : string option =
  match !overlay_attr_fn el name with
  | Some verdict -> verdict
  | None -> (
      match prop "attrs" el with
      | Js.Json.JObject kvs -> (
          match
            Option.bind (List.assoc_opt name kvs) Js.Json.decodeString
          with
          | Some _ as v -> v
          | None ->
              if name = "id" then str_prop "id" el
              else str_prop ("attr-" ^ name) el)
      | _ ->
          if name = "id" then str_prop "id" el
          else str_prop ("attr-" ^ name) el)

(* the snapshot "class" prop mirrors style-class; elements that declare
   their class inside attrs keep it there instead — DOM semantics treat
   both as the same class list; dom-op mutations live in the overlay *)
let class_string (el : element) =
    match !overlay_class_fn el with
    | Some c -> c
    | None -> (
        match prop "class" el with
        | Js.Json.JString s when s <> "" -> s
        | _ -> (
            match el_attr el "class" with
            | Some s -> s
            | None -> ""))

let class_list el =
  List.filter (fun c -> c <> "") (String.split_on_char ' ' (class_string el))

let has_class el cls =
  let words = class_string el in
  let length = String.length words and target = String.length cls in
  let index = ref 0 and matched = ref false in
  while !index < length && not !matched do
    if words.[!index]=' ' then incr index
    else begin
      let start = !index in
      while !index < length && words.[!index]<>' ' do incr index done;
      if !index-start=target then begin
        let offset = ref 0 in
        while !offset < target && words.[start + !offset]=cls.[!offset] do incr offset done;
        matched := !offset=target
      end
    end
  done;
  !matched

let rec has_classes el = function
  | [] -> true
  | cls::rest -> has_class el cls && has_classes el rest

let has_attr (el : element) (name : string) : bool =
  el_attr el name <> None || (name = "class" && class_list el <> [])

type attr_op = Aeq | Aprefix | Asuffix | Acontains | Apresent

type compound =
  { c_tag : string option
  ; c_classes : string list
  ; c_id : string option
  ; c_attrs : (string * attr_op * string) list
  ; c_nots : compound list }

(* parse one compound selector: [tag][.cls]*[#id]*[[attr[=v]]]*[:not(inner)]* *)
let rec parse_compound (s : string) : compound =
  let len = String.length s in
  let rec take_ident i =
    let j = ref i in
    while
      !j < len
      &&
      (let c = s.[!j] in
       (c >= 'a' && c <= 'z')
       || (c >= 'A' && c <= 'Z')
       || (c >= '0' && c <= '9')
       || c = '-' || c = '_' || c = '*' || c = '!')
    do
      incr j
    done;
    (String.sub s i (!j - i), !j)
  in
  (* balanced ')' — inner may itself contain :not(...) *)
  let take_bracket i open_c close_c =
    let depth = ref 1 in
    let j = ref (i + 1) in
    while !j < len && !depth > 0 do
      if s.[!j] = open_c then incr depth;
      if s.[!j] = close_c then decr depth;
      incr j
    done;
    (String.sub s (i + 1) (!j - i - 2), !j - 1)
  in
  let rec go i tag classes id attrs nots =
    if i >= len then
      { c_tag = tag
      ; c_classes = List.rev classes
      ; c_id = id
      ; c_attrs = List.rev attrs
      ; c_nots = List.rev nots }
    else
      match s.[i] with
      | '.' ->
          let name, j = take_ident (i + 1) in
          go j tag (name :: classes) id attrs nots
      | '#' ->
          let name, j = take_ident (i + 1) in
          go j tag classes (Some name) attrs nots
      | '[' ->
          let inner, j = take_bracket i '[' ']' in
          let name, op, value =
            match String.index_opt inner '=' with
            | Some eq ->
                let op_suffix, name_len =
                  if eq > 0 then
                    match inner.[eq - 1] with
                    | '^' -> (Aprefix, eq - 1)
                    | '$' -> (Asuffix, eq - 1)
                    | '*' -> (Acontains, eq - 1)
                    | _ -> (Aeq, eq)
                  else (Aeq, eq)
                in
                let raw =
                  String.sub inner (eq + 1) (String.length inner - eq - 1)
                in
                let rlen = String.length raw in
                let unquoted =
                  if rlen >= 2
                     && (raw.[0] = '\'' || raw.[0] = '"')
                     && raw.[rlen - 1] = raw.[0]
                  then String.sub raw 1 (rlen - 2)
                  else raw
                in
                (String.sub inner 0 name_len, op_suffix, unquoted)
            | None -> (inner, Apresent, "")
          in
          go j tag classes id ((name, op, value) :: attrs) nots
      | ':'
        when i + 4 < len && String.sub s i 4 = ":not"
             && s.[i + 4] = '(' ->
          let inner, j = take_bracket (i + 4) '(' ')' in
          go j tag classes id attrs (parse_compound inner :: nots)
      | c
        when (c >= 'a' && c <= 'z')
             || (c >= 'A' && c <= 'Z')
             || c = '*' ->
          let name, j = take_ident i in
          go j (Some (String.lowercase_ascii name)) classes id attrs
            nots
      | _ -> go (i + 1) tag classes id attrs nots
  in
  go 0 None [] None [] []

let rec match_compound (el : element) (c : compound) : bool =
  (match c.c_tag with
   | Some t -> String.equal t (String.lowercase_ascii (tag_name el))
   | None -> true)
  && has_classes el c.c_classes
  && (match c.c_id with
      | Some i -> String.equal i (el_id_attr el)
      | None -> true)
  && List.for_all
       (fun (name, op, value) ->
         match op with
         | Apresent -> has_attr el name
         | _ -> (
             match el_attr el name with
             | Some actual -> (
                 match op with
                 | Aeq -> String.equal actual value
                 | Aprefix -> String.starts_with ~prefix:value actual
                 | Asuffix -> String.ends_with ~suffix:value actual
                 | Acontains -> Str_util.contains actual value
                 | Apresent -> true)
             | None -> false))
       c.c_attrs
  && List.for_all (fun n -> not (match_compound el n)) c.c_nots

(* descendant chain: last compound matches the candidate, preceding ones
   must each match some ancestor, scanning outward in order *)
let match_chain (comps : compound list) (el : element)
    (ancestors : element list) : bool =
  match comps with
  | [] -> false
  | last :: rest -> (
      if not (match_compound el last) then false
      else
        let rec seek comps ancestors =
          match comps with
          | [] -> true
          | c :: cs -> (
              match ancestors with
              | [] -> false
              | a :: tail ->
                  if match_compound a c then seek cs tail
                  else seek (c :: cs) tail)
        in
        seek rest ancestors)

let parse_selector (sel : string) =
  sel
  |> String.split_on_char ','
  |> List.map (fun alt ->
       alt |> String.split_on_char ' ' |> List.filter (fun c -> c <> "")
       |> List.rev_map parse_compound)

let compiled_matches selectors el ancestors =
  List.exists (fun comps -> match_chain comps el ancestors) selectors

let closest (el : element) (sel : string) : element option =
  let selectors = parse_selector sel in
  let rec walk candidates =
    match candidates with
    | [] -> None
    | c :: rest ->
        if compiled_matches selectors c rest then
          match c with
          | Js.Json.JObject fields ->
              Some (Js.Json.JObject
                (("ancestors", Js.Json.JArray (Array.of_list rest))
                 :: List.remove_assoc "ancestors" fields))
          | _ -> invalid_arg "native DOM element is not an object"
        else walk rest
  in
  walk (el :: ancestors_of el)

(* ---------- scoped / child-combinator selectors ----------

   Element identity for :scope anchoring and `>` parent checks: prefer the
   runtime node-id, fall back to the DOM ref. *)
let el_key (el : element) : string =
  match num_prop "node-id" el with
  | Some n -> "n" ^ string_of_int (int_of_float n)
  | None -> (
      match str_prop "#ref" el with
      | Some r -> "r" ^ r
      | None -> (
          match str_prop "ref-id" el with
          | Some r -> "r" ^ r
          | None -> ""))

(* ---------- view-mutation overlay ----------

   dom-ops (set-attr/set-class/set-text) mutate the rendered native tree
   but not runtime node props, so snapshot providers never see them.
   Matching and attribute reads merge this overlay, keyed by node-id;
   attr values are string option — None is a removal tombstone. *)
type overlay =
  { o_attrs : (string, string option) Hashtbl.t
  ; mutable o_class : string option
  ; mutable o_text : string option }

let overlays : (int, overlay) Hashtbl.t = Hashtbl.create 16

let node_id_of (el : element) : int option =
  match num_prop "node-id" el with
  | Some n -> Some (int_of_float n)
  | None -> None

let overlay_find (node : int) : overlay option =
  Hashtbl.find_opt overlays node

let overlay_get (node : int) : overlay =
  match overlay_find node with
  | Some o -> o
  | None ->
      let o =
        { o_attrs = Hashtbl.create 8; o_class = None; o_text = None }
      in
      Hashtbl.replace overlays node o;
      o

let overlay_set_attr (node : int) (k : string) (v : string) : unit =
  Hashtbl.replace (overlay_get node).o_attrs k (Some v)

let overlay_attr_node (node : int) (name : string)
    : string option option =
  match Hashtbl.find overlays node with
  | o -> Hashtbl.find_opt o.o_attrs name
  | exception Not_found -> None

let overlay_attr (el : element) (name : string) : string option option =
  if Hashtbl.length overlays=0 then None else
  match prop "node-id" el with
  | Js.Json.JNumber n -> overlay_attr_node (int_of_float n) name
  | _ -> None

let overlay_class_of (el : element) : string option =
  if Hashtbl.length overlays=0 then None else
  match prop "node-id" el with
  | Js.Json.JNumber n -> (
      match Hashtbl.find overlays (int_of_float n) with
      | o -> o.o_class
      | exception Not_found -> None)
  | _ -> None

let () =
  overlay_attr_fn := overlay_attr;
  overlay_class_fn := overlay_class_of

type sstep =
  { s_comb : [ `Desc | `Child ]
  ; s_comp : compound option (* None = :scope *) }

let is_scope_token t = t = ":scope"

(* split a single selector alternative into (combinator, compound) steps *)
let parse_steps (alt : string) : sstep list =
  alt
  |> String.split_on_char ' '
  |> List.filter (fun t -> t <> "")
  |> List.fold_left
       (fun (acc, next_comb) tok ->
         if tok = ">" then (acc, `Child)
         else if is_scope_token tok then
           ({ s_comb = next_comb; s_comp = None } :: acc, `Desc)
         else
           ({ s_comb = next_comb; s_comp = Some (parse_compound tok) }
              :: acc
           , `Desc))
       ([], `Desc)
  |> fst

let step_matches ~scope (el : element) (step : sstep) : bool =
  match step.s_comp with
  | None -> el_key el = el_key scope && el_key scope <> ""
  | Some c -> match_compound el c

(* match a step chain against (el, ancestors); ancestors nearest-first *)
let match_steps ~scope (steps : sstep list) (el : element) : bool =
  match steps with
  | [] -> false
  | [step] -> step_matches ~scope el step
  | last :: rest -> (
      if not (step_matches ~scope el last) then false
      else
        let rec seek combinator steps ancestors =
          match steps with
          | [] -> true
          | st :: ss -> (
              match ancestors with
              | [] -> false
              | a :: tail -> (
                  match combinator with
                  | `Child ->
                      if step_matches ~scope a st then seek st.s_comb ss tail
                      else false
                  | `Desc ->
                      if step_matches ~scope a st then seek st.s_comb ss tail
                      else seek combinator (st :: ss) tail))
        in
        seek last.s_comb rest (ancestors_of el))

let parse_scoped_selector (sel : string) =
  sel
  |> String.split_on_char ','
  |> List.map parse_steps

let scoped_matches ~scope selectors el =
  match selectors with
  | [steps] -> match_steps ~scope steps el
  | selectors -> List.exists (fun steps -> match_steps ~scope steps el) selectors

let query_selector_all_scoped ~(scope : element) ~(els : element list)
    (sel : string) : element list =
  let selectors = parse_scoped_selector sel in
  List.filter
    (fun el -> scoped_matches ~scope selectors el)
    els

(* The native "DOM" is the LUI extension tree — native_embed installs
   providers returning element snapshots (same shape the Swift
   LogseqDOMSnapshot emits: tag/class/id/attrs/node-id + ancestors) so the
   selector engine works unchanged. *)
(* Injected by the native host at startup: materialize the target rows,
   render the page/block subtree offscreen, and complete with
   (png bytes, width, height) after the host leaves the UI input critical
   section. *)
type export_target =
  [ `Page
  | `Page_uuid of string
  | `Block of string
  | `Blocks of string list ]

let request_png_export
    : (export_target -> transparent:bool -> current:(unit -> bool)
        -> complete:(((string * int * int) option, exn) result -> unit) -> unit) ref =
  ref (fun _ ~transparent:_ ~current:_ ~complete -> complete (Ok None))

type export_pdf_page_size = A4_pdf | Letter_pdf

(* The PDF bytes are paired with a PNG rendering of their first page when
   the platform can rasterize PDFs. The preview is proof that the exact
   output bytes are readable, not a separately generated approximation. *)
let request_pdf_export
    : (export_target -> page_size:export_pdf_page_size -> current:(unit -> bool)
        -> complete:(((string * string option) option, exn) result -> unit) -> unit) ref =
  ref (fun _ ~page_size:_ ~current:_ ~complete -> complete (Ok None))

let doc_elements_provider : (unit -> Js.Json.t list) ref =
  ref (fun () -> [])
let subtree_elements_provider : (int -> Js.Json.t list) ref =
  ref (fun _ -> [])
let node_by_id_provider :
  ((unit -> Js.Json.t list) * (string -> Js.Json.t option)) option ref =
  ref None
let simple_selector_provider :
  ((unit -> Js.Json.t list) * (string list -> string list -> all:bool -> Js.Json.t list)) option ref =
  ref None
(* Mountedness is host/runtime state, not a property of the immutable
   event snapshot. The embedding app installs the authoritative predicate. *)
let node_alive_provider : (int -> bool) ref = ref (fun _ -> false)

let node_snapshot_provider : (int -> Js.Json.t option) ref = ref (fun _ -> None)

let is_simple_ident (s : string) (start : int) : bool =
  let len = String.length s in
  if start >= len then false
  else
    let rec ok i =
      if i = len then true
      else
        match s.[i] with
        | ' ' | '\t' | '\n' | '\r' | '.' | '#' | '[' | ']' | ':' | '>' | ',' | '+' | '~' | '*' -> false
        | _ -> ok (i + 1)
    in
    ok start

let plain_id_selector (sel : string) : string option =
  if String.length sel > 1 && sel.[0] = '#' && is_simple_ident sel 1 then
    Some (String.sub sel 1 (String.length sel - 1))
  else None

let parse_simple_selector_list (sel : string) : (string list * string list) option =
  let parts = String.split_on_char ',' sel in
  let rec loop ids classes = function
    | [] ->
        if ids = [] && classes = [] then None
        else Some (List.rev ids, List.rev classes)
    | raw :: rest ->
        let part = String.trim raw in
        let len = String.length part in
        if len > 1 && part.[0] = '#' && is_simple_ident part 1 then
          loop (String.sub part 1 (len - 1) :: ids) classes rest
        else if len > 1 && part.[0] = '.' && is_simple_ident part 1 then
          loop ids (String.sub part 1 (len - 1) :: classes) rest
        else None
  in
  loop [] [] parts

let lookup_by_id_fast (id : string) : element option option =
  match !node_by_id_provider with
  | Some (owner, finder) when !doc_elements_provider == owner -> Some (finder id)
  | _ -> None

let lookup_simple_fast ~all (ids : string list) (classes : string list) : element list option =
  match !simple_selector_provider with
  | Some (owner, finder) when !doc_elements_provider == owner ->
      Some (finder ids classes ~all)
  | _ -> None

let query_selector (el : element) (sel : string) : element option =
  match num_prop "node-id" el with
  | Some id ->
      let els = !subtree_elements_provider (int_of_float id) in
      let selectors = parse_scoped_selector sel in
      List.find_opt
        (fun e -> scoped_matches ~scope:el selectors e)
        els
  | None -> None

let query_selector_all (el : element) (sel : string) : element list =
  match num_prop "node-id" el with
  | Some id ->
      let els = !subtree_elements_provider (int_of_float id) in
      query_selector_all_scoped ~scope:el ~els sel
  | None -> []

let doc_query_selector (sel : string) : element option =
  let trimmed = String.trim sel in
  match plain_id_selector trimmed with
  | Some id -> (
      match lookup_by_id_fast id with
      | Some result -> result
      | None ->
          let selectors = parse_scoped_selector sel in
          List.find_opt
            (fun el -> scoped_matches ~scope:document_el selectors el)
            (!doc_elements_provider ()))
  | None -> (
      match parse_simple_selector_list trimmed with
      | Some (ids, classes) -> (
          match lookup_simple_fast ~all:false ids classes with
          | Some (first :: _) -> Some first
          | Some [] -> None
          | None ->
              let selectors = parse_scoped_selector sel in
              List.find_opt
                (fun el -> scoped_matches ~scope:document_el selectors el)
                (!doc_elements_provider ()))
      | None ->
          let selectors = parse_scoped_selector sel in
          List.find_opt
            (fun el -> scoped_matches ~scope:document_el selectors el)
            (!doc_elements_provider ()))

let doc_query_selector_all (sel : string) : element list =
  match parse_simple_selector_list (String.trim sel) with
  | Some (ids, classes) -> (
      match lookup_simple_fast ~all:true ids classes with
      | Some result -> result
      | None ->
          query_selector_all_scoped ~scope:document_el
            ~els:(!doc_elements_provider ()) sel)
  | None ->
      query_selector_all_scoped ~scope:document_el
        ~els:(!doc_elements_provider ()) sel

(* ---------- element state ---------- *)

(* live (value, selectionStart, selectionEnd) per retained element — element
   snapshots carry event-time values, but a browser's el.value tracks
   typing. Platform's pre_dispatch_hook refreshes these from event
   payloads; readers fall back to the snapshot prop when no live field
   is recorded (e.g. a snapshot stored across later keystrokes). *)
let live_fields : (string, string * int * int) Hashtbl.t =
  Hashtbl.create 16

let reference_owners : (string, int) Hashtbl.t = Hashtbl.create 16

let note_reference_owner el key =
  Option.iter (fun id -> Hashtbl.replace reference_owners key id) (node_id_of el)

let dom_id_of (el : element) : string option =
  match str_prop "id" el with
  | Some id when id <> "" -> Some id
  | _ -> str_prop "ref-id" el

let input_field_key el =
  let key = el_key el in
  if key = "" then None else Some key

let live_field (el : element) : (string * int * int) option =
  match input_field_key el with
  | Some id -> Hashtbl.find_opt live_fields id
  | None -> None

let note_input_event payload =
  match str_prop "value" payload, target payload with
  | Some value, Some el ->
      Option.iter
        (fun key ->
          note_reference_owner el key;
          let _, first, last =
            Option.value (Hashtbl.find_opt live_fields key)
              ~default:(value, 0, 0)
          in
          let offset name previous =
            match num_prop name payload with
            | Some n -> int_of_float n
            | None -> previous
          in
          Hashtbl.replace live_fields key
            (value, offset "selectionStart" first, offset "selectionEnd" last))
        (input_field_key el)
  | _ -> ()

let get_attribute_raw (el : element) (name : string) : string option =
  if name = "id" then
    match str_prop "id" el with
    | Some identifier when identifier <> "" -> Some identifier
    | _ -> None
  else match prop "attrs" el with
  | Js.Json.JObject kvs ->
      Option.bind (List.assoc_opt name kvs) Js.Json.decodeString
  | _ -> str_prop ("attr-" ^ name) el

let get_attribute (el : element) (name : string) : string option =
  match overlay_attr el name with
  | Some verdict -> verdict
  | None -> get_attribute_raw el name

let default_event ~open_link name payload =
  if name = "click" && Option.value (num_prop "button" payload) ~default:0. = 0.
  then
    Option.iter
      (fun el ->
        Option.iter
          (fun anchor ->
            match get_attribute anchor "href" with
            | Some href when href <> "" ->
                if String.starts_with ~prefix:"#" href then
                  Platform.set_location_hash href
                else open_link ~shift:(prop "shiftKey" payload = Js.Json.boolean true) href
            | _ -> ())
          (closest el "a[href]"))
      (target payload)

let value (el : element) : string =
  match live_field el with
  | Some (v, _, _) -> v
  | None -> Option.value (str_prop "value" el) ~default:""

let set_value (el : element) (v : string) : unit =
  (match input_field_key el with
   | Some id -> (
       note_reference_owner el id;
       match Hashtbl.find_opt live_fields id with
       | Some (_, s, e) -> Hashtbl.replace live_fields id (v, s, e)
       | None -> Hashtbl.replace live_fields id (v, 0, 0))
   | None -> ());
  Host.dom_op "set-value" (Js.Json.stringify (Js.Json.JObject [("ref", el); ("value", Js.Json.JString v)]))

let set_selection_range (el : element) (s : int) (e : int) : unit =
  (match input_field_key el with
   | Some id -> (
       note_reference_owner el id;
       match Hashtbl.find_opt live_fields id with
       | Some (v, _, _) -> Hashtbl.replace live_fields id (v, s, e)
       | None -> Hashtbl.replace live_fields id ("", s, e))
   | None -> ());
  Host.dom_op "set-selection-range"
    (Js.Json.stringify
       (Js.Json.JObject [("ref", el); ("start", Js.Json.JNumber (Float.of_int s)); ("end", Js.Json.JNumber (Float.of_int e))]))

let set_text_content (el : element) (v : string) : unit =
  Host.dom_op "set-text-content"
    (Js.Json.stringify (Js.Json.JObject [("ref", el); ("text", Js.Json.JString v)]))

let focus (el : element) : unit =
  Host.dom_op "focus" (Js.Json.stringify (Js.Json.JObject [("ref", el)]))

(* ---------- segmenter (unused path) ---------- *)

type segmenter = int

let rect_store : (int, Js.Json.t) Hashtbl.t = Hashtbl.create 32

(* measured rects keyed by the "#ref"/"ref-id" handle a measure-node
   request carried — the host resolves those to a node id but echoes the
   sent ref back, so bare ref-handle elements (live_ids lookups return
   just {#ref, ref-id}) resolve their rect here *)
let ref_rect_store : (string, Js.Json.t) Hashtbl.t = Hashtbl.create 32

let ref_key_of (el : element) : string option =
  match str_prop "#ref" el with
  | Some _ as k -> k
  | None -> str_prop "ref-id" el

type rect_request = {
  resolve_rect : (float * float * float * float) -> unit;
  reject_rect : exn -> unit;
}
let rect_requests : (int, rect_request) Hashtbl.t = Hashtbl.create 4

type rect_measurement = {
  mutable rect_pending_flag : bool;
  mutable rect_completed : int;
  mutable rect_consumed : int;
}

let node_rect_measurements : (int, rect_measurement) Hashtbl.t =
  Hashtbl.create 32
let ref_rect_measurements : (string, rect_measurement) Hashtbl.t =
  Hashtbl.create 32

let measurement_in table key =
  match Hashtbl.find_opt table key with
  | Some measurement -> measurement
  | None ->
      let measurement =
        { rect_pending_flag = false; rect_completed = 0; rect_consumed = 0 }
      in
      Hashtbl.replace table key measurement;
      measurement

let note_measurement table key =
  let measurement = measurement_in table key in
  measurement.rect_pending_flag <- false;
  measurement.rect_completed <- measurement.rect_completed + 1

let next_rect_request = ref 0

let measure_rect target =
  let reference = match target with
    | `Id identifier -> "#ref", Js.Json.string identifier
    | `Element el -> "node-id", prop "node-id" el in
  incr next_rect_request;
  let id = !next_rect_request in
  Ui_task.create ~cancel:(fun () -> Hashtbl.remove rect_requests id)
    (fun ~resolve ~reject ->
      Hashtbl.add rect_requests id {resolve_rect=resolve; reject_rect=reject};
      Host.dom_op "measure-node" (Js.Json.stringify (Js.Json.JObject
        [("ref", Js.Json.JObject [reference; ("measurement-id", Js.Json.number (float_of_int id))])])) )

let note_node_rect (j : Js.Json.t) : bool =
  Option.iter
    (fun id -> note_measurement node_rect_measurements (int_of_float id))
    (num_prop "nodeId" j);
  (match prop "ref" j with
   | Js.Json.JObject _ as ref_ ->
       Option.iter (note_measurement ref_rect_measurements) (ref_key_of ref_)
   | _ -> ());
  (match num_prop "measurement-id" (prop "ref" j) with
   | None -> ()
   | Some number ->
       let id = int_of_float number in
       (match Hashtbl.find_opt rect_requests id with
        | None -> ()
        | Some request ->
            Hashtbl.remove rect_requests id;
            let rect = prop "rect" j in
            match num_prop "left" rect, num_prop "top" rect,
                  num_prop "width" rect, num_prop "height" rect with
            | Some x, Some y, Some width, Some height ->
                request.resolve_rect (x, y, width, height)
            | _ -> request.reject_rect (Invalid_argument "Native measurement target is unavailable")));
  let store_rect table key =
    let previous = Hashtbl.find_opt table key in
    match prop "rect" j with
    | Js.Json.JObject _ as rect ->
        Hashtbl.replace table key rect;
        previous <> Some rect
    | _ ->
        Hashtbl.remove table key;
        Option.is_some previous
  in
  let node_changed =
    match Option.map int_of_float (num_prop "nodeId" j) with
    | Some id -> store_rect rect_store id
    | None -> false
  in
  let ref_changed =
    match prop "ref" j with
    | Js.Json.JObject _ as ref_ -> (
        match ref_key_of ref_ with
        | Some key ->
            Option.iter (fun id -> Hashtbl.replace reference_owners key id)
              (Option.map int_of_float (num_prop "nodeId" j));
            store_rect ref_rect_store key
        | None -> false)
    | _ -> false
  in
  node_changed || ref_changed

let request_measure (el : element) : unit =
  let should_send =
    match num_prop "node-id" el, ref_key_of el with
    | Some id, _ ->
        let measurement =
          measurement_in node_rect_measurements (int_of_float id)
        in
        if measurement.rect_pending_flag then false
        else (
          measurement.rect_pending_flag <- true;
          true)
    | None, Some key ->
        let measurement = measurement_in ref_rect_measurements key in
        if measurement.rect_pending_flag then false
        else (
          measurement.rect_pending_flag <- true;
          true)
    | None, None -> false
  in
  if should_send then
    Host.dom_op "measure-node"
      (Js.Json.stringify (Js.Json.JObject [("ref", el)]))

let bounding_rect (el : element) : rect =
  match prop "rect" el with
  | Js.Json.JObject _ as r -> r
  | _ -> (
      match Option.map int_of_float (num_prop "node-id" el) with
      | Some id ->
          let measurement = measurement_in node_rect_measurements id in
          if (not measurement.rect_pending_flag)
             && measurement.rect_completed = measurement.rect_consumed
          then request_measure el;
          let result =
            match Hashtbl.find_opt rect_store id with
            | Some r -> r
            | None -> Js.Json.JObject []
          in
          if (not measurement.rect_pending_flag)
             && measurement.rect_completed > measurement.rect_consumed
          then measurement.rect_consumed <- measurement.rect_completed;
          result
      | None -> (
          match ref_key_of el with
          | Some k ->
              let measurement = measurement_in ref_rect_measurements k in
              if (not measurement.rect_pending_flag)
                 && measurement.rect_completed = measurement.rect_consumed
              then request_measure el;
              let result =
                Option.value (Hashtbl.find_opt ref_rect_store k)
                  ~default:(Js.Json.JObject [])
              in
              if (not measurement.rect_pending_flag)
                 && measurement.rect_completed > measurement.rect_consumed
              then measurement.rect_consumed <- measurement.rect_completed;
              result
          | None -> Js.Json.JObject []))

(* A resolvable element (node-id or "#ref"/"ref-id" handle) is pending
   while a fresh measurement request is in flight. Once a response is
   consumed by [bounding_rect], the next polling cycle starts another
   measurement so a cached pre-scroll rect cannot satisfy a later query.
   Elements the host can't resolve never go pending: an empty rect from
   them is a real zero, not "unmeasured". *)
let rect_pending (el : element) : bool =
  match prop "rect" el with
  | Js.Json.JObject (_ :: _) -> false
  | _ -> (
      match num_prop "node-id" el, ref_key_of el with
      | None, None -> false
      | Some id, _ ->
          let measurement =
            measurement_in node_rect_measurements (int_of_float id)
          in
          if measurement.rect_pending_flag then true
          else if measurement.rect_completed > measurement.rect_consumed
          then false
          else (
            request_measure el;
            true)
      | None, Some key ->
          let measurement = measurement_in ref_rect_measurements key in
          if measurement.rect_pending_flag then true
          else if measurement.rect_completed > measurement.rect_consumed
          then false
          else (
            request_measure el;
            true))

(* <img> natural size — same fire-and-poll convention as rects: the
   "natural-size" dom-op makes the host measure the decoded image and
   reply with a "node-natural-size" event; callers read the pushed
   value on their next attempt. *)
let natural_store : (int, Js.Json.t) Hashtbl.t = Hashtbl.create 8
let natural_size_observers : (unit -> unit) list ref = ref []
let add_natural_size_observer f =
  natural_size_observers := f :: !natural_size_observers

let prune_nodes alive =
  let keep id value = if alive id then Some value else None in
  Hashtbl.filter_map_inplace keep overlays;
  Hashtbl.filter_map_inplace keep rect_store;
  Hashtbl.filter_map_inplace keep node_rect_measurements;
  Hashtbl.filter_map_inplace keep natural_store;
  Hashtbl.filter_map_inplace (fun key id ->
    if alive id then Some id
    else begin
      Hashtbl.remove live_fields key;
      Hashtbl.remove ref_rect_store key;
      Hashtbl.remove ref_rect_measurements key;
      None
    end) reference_owners

let note_node_natural_size (j : Js.Json.t) : unit =
  match Option.map int_of_float (num_prop "nodeId" j) with
  | Some id ->
    Hashtbl.replace natural_store id j;
    List.iter (fun f -> f ()) !natural_size_observers
  | None -> ()

let natural_size_fetch ?url (el : element) (name : string) : float =
  let cached =
    match Option.map int_of_float (num_prop "node-id" el) with
    | Some id -> (
        match Hashtbl.find_opt natural_store id with
        | Some j ->
          let matches_url =
            match url, str_prop "url" j with
            | Some expected, Some actual -> expected = actual
            | Some _, None -> false
            | None, _ -> true
          in
          if matches_url then num_prop name j
          else begin
            Host.dom_op "natural-size"
              (Js.Json.stringify (Js.Json.JObject [ ("ref", el) ]));
            None
          end
        | None ->
            Host.dom_op "natural-size"
              (Js.Json.stringify (Js.Json.JObject [ ("ref", el) ]));
            None)
    | None -> None
  in
  Option.value cached ~default:0.

let rect_left (r : rect) : float =
  Option.value (num_prop "left" r) ~default:0.

let rect_top (r : rect) : float =
  Option.value (num_prop "top" r) ~default:0.

let rect_right (r : rect) : float =
  Option.value (num_prop "right" r) ~default:0.

let rect_bottom (r : rect) : float =
  Option.value (num_prop "bottom" r) ~default:0.

let rect_height (r : rect) : float =
  Option.value (num_prop "height" r) ~default:0.

(* ---------- timers ---------- *)

let set_timeout (f : unit -> unit) (ms : int) : unit =
  ignore (Host.set_timeout f ms)

let clear_timeout (id : int) : unit = Host.clear_timeout id

(* ---------- misc ---------- *)

let dispatch_custom name detail = Platform.dispatch name detail

let element (j : Js.Json.t) : element = j
let event (j : Js.Json.t) : event = j

let style_set_property (el : element) (name : string) (v : string) : unit =
  Host.dom_op "style-set-property"
    (Js.Json.stringify
       (Js.Json.JObject
          [("ref", el); ("property", Js.Json.JString name); ("value", Js.Json.JString v)]))

(* The host owns layout — ask its ScrollView to bring the row into view
   (the web twin computes the minimal scroll delta itself). *)
let scroll_row_into_view ~scroller ~row =
  Host.dom_op "scroll-row-into-view"
    (Js.Json.stringify
       (Js.Json.JObject [("scroller", scroller); ("row", row)]))

let el_remove_attr (el : element) (name : string) : unit =
  Host.dom_op "remove-attr"
    (Js.Json.stringify
       (Js.Json.JObject [("ref", el); ("name", Js.Json.JString name)]))

let rect_width (r : rect) : float =
  Option.value (num_prop "width" r) ~default:0.

let bool_prop (name : string) (j : Js.Json.t) : bool option =
  match j with
  | Js.Json.JObject kvs ->
      Option.bind (List.assoc_opt name kvs) Js.Json.decodeBoolean
  | _ -> None


let payload_num (p : string) (name : string) : float option =
  match (try Some (Js.Json.parseExn p) with _ -> None) with
  | Some (Js.Json.JObject kvs) ->
      Option.bind (List.assoc_opt name kvs) Js.Json.decodeNumber
  | _ -> None

let movement_x (e : Js.Json.t) : float =
  Option.value (num_prop "movementX" e) ~default:0.

let movement_y (e : Js.Json.t) : float =
  Option.value (num_prop "movementY" e) ~default:0.

let button (e : Js.Json.t) : int =
  Option.value (Option.map int_of_float (num_prop "button" e)) ~default:0

(* ---------- typed-boundary element ops ---------- *)

(* The dom-op payload contract of the removed imperative path: {ref,
   name, value} / {ref, class} / {ref}. Overlays keep subsequent
   snapshot reads (get_attribute/closest/class_list) converged. *)
let el_set_attr (el : element) (name : string) (v : string) : unit =
  (match node_id_of el with
   | Some node -> overlay_set_attr node name v
   | None -> ());
  Host.dom_op "set-attr"
    (Js.Json.stringify
       (Js.Json.JObject
          [ ("ref", el); ("name", Js.Json.JString name)
          ; ("value", Js.Json.JString v) ]))

let el_class_add (el : element) (c : string) : unit =
  (match node_id_of el with
   | Some node ->
       let cur = String.concat " " (class_list el) in
       overlay_set_attr node "class" (String.trim (cur ^ " " ^ c))
   | None -> ());
  Host.dom_op "class-add"
    (Js.Json.stringify
       (Js.Json.JObject [ ("ref", el); ("class", Js.Json.JString c) ]))

let el_class_remove (el : element) (c : string) : unit =
  (match node_id_of el with
   | Some node ->
       class_list el
       |> List.filter (fun k -> k <> c)
       |> String.concat " "
       |> overlay_set_attr node "class"
   | None -> ());
  Host.dom_op "class-remove"
    (Js.Json.stringify
       (Js.Json.JObject [ ("ref", el); ("class", Js.Json.JString c) ]))

let el_scroll_into_view ?edge (el : element) : unit =
  let fields = match edge with
    | None -> []
    | Some side -> ["edge", Js.Json.JString (match side with `Start -> "start" | `End -> "end")] in
  Host.dom_op "scroll-into-view"
    (Js.Json.stringify (Js.Json.JObject (("ref", el) :: fields)))

let el_scroll_by (el : element) (dx : float) (dy : float) : unit =
  Host.dom_op "scroll-by"
    (Js.Json.stringify
       (Js.Json.JObject
          [ ("ref", el); ("dx", Js.Json.JNumber dx); ("dy", Js.Json.JNumber dy) ]))

let el_set_scroll_top ?(clamp = true) (el : element) (v : float) : unit =
  Host.dom_op "set-scroll-top"
    (Js.Json.stringify
       (Js.Json.JObject
          [ ("ref", el); ("top", Js.Json.JNumber v); ("clamp", Js.Json.JBoolean clamp) ]))

let el_click (el : element) : unit =
  Host.dom_op "click"
    (Js.Json.stringify (Js.Json.JObject [ ("ref", el) ]))

let el_select_text (el : element) : unit =
  Host.dom_op "select"
    (Js.Json.stringify (Js.Json.JObject [ ("ref", el) ]))

let el_set_checked (el : element) (v : bool) : unit =
  Host.dom_op "set-checked"
    (Js.Json.stringify
       (Js.Json.JObject [ ("ref", el); ("checked", Js.Json.JBoolean v) ]))

(* b inside a: the snapshot ancestors chain carries a when nested *)
let el_contains (a : element) (b : element) : bool =
  let ka = el_key a in
  ka <> ""
  && (ka = el_key b || List.exists (fun anc -> el_key anc = ka) (ancestors_of b))


let connected (el : element) : bool =
  if el == document_el then true
  else
    match node_id_of el with
    | Some id -> !node_alive_provider id
    | None -> (
        (* Bare ref handles cannot prove mountedness until the host resolves
           their owner; keep them optimistically connected like a browser
           element object. *)
        match ref_key_of el with
        | Some key -> (
            match Hashtbl.find_opt reference_owners key with
            | Some id -> !node_alive_provider id
            | None -> true)
        | None -> false)

let el_id (el : element) : string =
  Option.value (dom_id_of el) ~default:""

let el_editable (el : element) : bool =
  let t = tag_name el in
  t = "textarea" || t = "input" || t = "select"
  || get_attribute el "contenteditable" = Some "true"

let el_checked (el : element) : bool =
  Option.value (bool_prop "checked" el) ~default:false

(* Snapshot props — present when the host measured; 0 otherwise *)
let el_scroll_top (el : element) : float =
  (* the host resolves the dom/accessibility id against its store index and
     reads the live scroll machine — snapshot elements never carry scroll
     state, and pscroll lookup often yields a bare ref handle anyway *)
  match dom_id_of el with
  | Some id when id <> "" -> (
      match !Platform.scroll_top_of id with
      | Some top -> top
      | None -> Option.value (num_prop "scrollTop" el) ~default:0.)
  | _ -> Option.value (num_prop "scrollTop" el) ~default:0.

let el_scroll_height (el : element) : float =
  Option.value (num_prop "scrollHeight" el) ~default:0.

let el_client_height (el : element) : float =
  Option.value (num_prop "clientHeight" el) ~default:0.

let el_offset_width (el : element) : float =
  let r = bounding_rect el in
  rect_width r

(* Native snapshots do not ship scrollWidth; answering the visible width
   keeps the portable truncation test false instead of lying. *)
let el_scroll_width (el : element) : float =
  match num_prop "scrollWidth" el with
  | Some w -> w
  | None -> el_offset_width el


(* get_element_by_id keeps the ref-handle element shape live_ids used:
   {#ref, ref-id} resolves through the same dom-op/measure paths. When the
   id is already in the live snapshot tree the snapshot itself is richer —
   it carries the ancestors closest/query walks need, which the bare
   handle lacks. *)
let by_id (id : string) : element option =
  let found =
    match lookup_by_id_fast id with
    | Some result -> result
    | None ->
        let els = !doc_elements_provider () in
        List.find_opt (fun el -> dom_id_of el = Some id) els
  in
  match found with
  | Some el -> Some el
  | None ->
      if id <> "" then
        Some
          (Js.Json.JObject
             [ ("#ref", Js.Json.JString id); ("ref-id", Js.Json.JString id) ])
      else
        None

(* document.activeElement — the SDL host owns focus as a retained node
   id rather than emitting DOM focus/blur events. Host code reports every
   LUI focus transition here so callers can restore the exact mounted
   node later. *)
let active_node : int option ref = ref None

let note_active_node id =
  active_node := (if id = 0 then None else Some id)

let active_element () : element option =
  match !active_node with
  | Some id when !node_alive_provider id -> (
      match !node_snapshot_provider id with
      | Some _ as element -> element
      | None ->
          Some
            (Js.Json.JObject
               [ ("node-id", Js.Json.JNumber (Float.of_int id)) ]))
  | _ -> None
