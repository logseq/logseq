(* Renders a validated plugin UI tree as host-owned LUI widgets. The tree
   is data decoded through Plugin_ui; events are opaque callback slots
   routed back to the owning plugin runtime by the dispatch function the
   host injects here. The plugin cannot reach pixels, the DOM, or host
   components beyond this closed vocabulary.

   Update model: panels mount once per structural fingerprint. Props that
   the platform can update in place (text content, input value, checkbox
   state, progress) are lensed into the surface signal as reactive props,
   so a plugin re-render that only changes values never remounts nodes —
   in particular a focused input keeps focus while typing. Changes to any
   static prop (styles, layout, labels without signal variants) or to the
   tree shape change the fingerprint and remount the panel. *)

open Lui_elements

type dispatch = slot:int -> args:Json.t -> unit

let json_string key value = Json.Object [key, Json.String value]
let json_bool key value = Json.Object [key, Json.Bool value]

(* structural identity: node kinds, child counts, and every prop that
   cannot be updated in place. Lensed props (text content/foreground,
   button text, input text/placeholder, checkbox text/checked state,
   progress value) are excluded — they flow through signals instead. *)
let rec fingerprint node buffer =
  let open Plugin_ui in
  let str s = Buffer.add_string buffer s in
  let chr c = Buffer.add_char buffer c in
  let num n = str (string_of_int n) in
  let opt f = function None -> chr '-' | Some v -> f v in
  let flt v = str (string_of_float v) in
  let color c = str c in
  match node with
  | Text { style; _ } ->
      chr 'T';
      opt flt style.size; chr ',';
      opt num style.weight; chr ',';
      opt color style.color; chr ',';
      str (if style.mono then "1" else "0")
  | Button { primary; _ } -> chr 'B'; str (if primary then "1" else "0")
  | Text_input _ -> chr 'I'
  | Checkbox { label; _ } -> chr 'C'; str label
  | Link { label; url_target } -> chr 'L'; str label; chr ','; str url_target
  | Column { gap; padding; children } ->
      chr 'M'; num gap; chr ','; num padding; chr ',';
      num (Array.length children);
      Array.iter (fun child -> chr ';'; fingerprint child buffer) children
  | Row { gap; padding; children } ->
      chr 'R'; num gap; chr ','; num padding; chr ',';
      num (Array.length children);
      Array.iter (fun child -> chr ';'; fingerprint child buffer) children
  | Scroll { child } -> chr 'S'; fingerprint child buffer
  | Divider -> chr 'D'
  | Spacer { size } -> (
      chr 's';
      match size with
      | Px n -> num n
      | Fraction f -> flt f
      | Hug -> chr 'h')
  | Progress _ -> chr 'P'

let fingerprint_string node =
  let buffer = Buffer.create 256 in
  fingerprint node buffer;
  Buffer.contents buffer

let rec at_path root path =
  let open Plugin_ui in
  match path with
  | [] -> Some root
  | index :: rest -> (
      match root with
      | Column column when index >= 0 && index < Array.length column.children ->
          at_path column.children.(index) rest
      | Row row when index >= 0 && index < Array.length row.children ->
          at_path row.children.(index) rest
      | Scroll scroll when index = 0 -> at_path scroll.child rest
      | _ -> None)

(* [render_signaled dispatch tree_s path node] renders [node] — the shape
   at mount time — binding lensed props reactively into [tree_s]. Paths
   are child indexes from the root; a lens falls back to the mount-time
   value if the shape ever mismatches (a fingerprint change remounts
   first, so this is only a transient-delivery guard). *)
let rec render_signaled dispatch tree_s path node =
  let open Plugin_ui in
  match node with
  | Text { content; style } ->
      let font_size = Option.map (fun n -> string_of_int (int_of_float n) ^ "px") style.size in
      let font_family = if style.mono then Some "monospace" else None in
      text
        ~value:(reactive (fun tree -> match at_path tree path with
          | Some (Text text) -> text.content | _ -> content) tree_s)
        ?font_size ?font_weight:style.weight ?foreground:style.color ?font_family
        []
  | Button { label; on_press; primary } ->
      button
        ~text:(reactive (fun tree -> match at_path tree path with
          | Some (Button button) -> button.label | _ -> label) tree_s)
        ~variant:(if primary then `primary else `default)
        ~on_press:(fun () -> dispatch ~slot:on_press ~args:Json.Null)
        []
  | Text_input { value; placeholder; on_change; on_submit } ->
      input
        ~text:(reactive (fun tree -> match at_path tree path with
          | Some (Text_input input) -> input.value | _ -> value) tree_s)
        ~placeholder:(reactive (fun tree -> match at_path tree path with
          | Some (Text_input input) -> input.placeholder | _ -> placeholder) tree_s)
        ~on_input:(fun value -> dispatch ~slot:on_change ~args:(json_string "value" value))
        ?on_submit:(match on_submit with
          | Some slot -> Some (fun () -> dispatch ~slot ~args:Json.Null)
          | None -> None)
        []
  | Checkbox { checked; label; on_toggle } ->
      checkbox
        ~label
        ~checked:(reactive (fun tree -> match at_path tree path with
          | Some (Checkbox checkbox) -> checkbox.checked | _ -> checked) tree_s)
        ~on_toggle:(fun checked -> dispatch ~slot:on_toggle ~args:(json_bool "checked" checked))
        []
  | Link { label; url_target } -> link ~url:url_target ~text:label []
  | Column { gap; padding; children } ->
      column ~gap ~padding
        (List.mapi (fun index child -> render_signaled dispatch tree_s (path @ [index]) child)
           (Array.to_list children))
  | Row { gap; padding; children } ->
      row ~gap ~padding
        (List.mapi (fun index child -> render_signaled dispatch tree_s (path @ [index]) child)
           (Array.to_list children))
  | Scroll { child } -> scroll [render_signaled dispatch tree_s (path @ [0]) child]
  | Divider -> divider []
  | Spacer { size } -> (
      match size with
      | Px n -> spacer ~width:n ~height:n []
      | Fraction f -> spacer ~grow:f []
      | Hug -> spacer [])
  | Progress { value } ->
      progress
        ~value:(reactive (fun tree -> match at_path tree path with
          | Some (Progress progress) -> progress.value | _ -> value) tree_s)
        []

(* static one-shot render for hosts without a signal channel *)
let render dispatch node =
  let rec static node =
    let open Plugin_ui in
    match node with
    | Text { content; style } ->
        let font_size = Option.map (fun n -> string_of_int (int_of_float n) ^ "px") style.size in
        let font_family = if style.mono then Some "monospace" else None in
        text ~value:content ?font_size ?font_weight:style.weight
          ?foreground:style.color ?font_family []
    | Button { label; on_press; primary } ->
        button ~text:label
          ~variant:(if primary then `primary else `default)
          ~on_press:(fun () -> dispatch ~slot:on_press ~args:Json.Null)
          []
    | Text_input { value; placeholder; on_change; on_submit } ->
        input ~text:value ~placeholder
          ~on_input:(fun value -> dispatch ~slot:on_change ~args:(json_string "value" value))
          ?on_submit:(match on_submit with
            | Some slot -> Some (fun () -> dispatch ~slot ~args:Json.Null)
            | None -> None)
          []
    | Checkbox { checked; label; on_toggle } ->
        checkbox ~label ~checked
          ~on_toggle:(fun checked -> dispatch ~slot:on_toggle ~args:(json_bool "checked" checked))
          []
    | Link { label; url_target } -> link ~url:url_target ~text:label []
    | Column { gap; padding; children } ->
        column ~gap ~padding (List.map static (Array.to_list children))
    | Row { gap; padding; children } ->
        row ~gap ~padding (List.map static (Array.to_list children))
    | Scroll { child } -> scroll [static child]
    | Divider -> divider []
    | Spacer { size } -> (
        match size with
        | Px n -> spacer ~width:n ~height:n []
        | Fraction f -> spacer ~grow:f []
        | Hug -> spacer [])
    | Progress { value } -> progress ~value []
  in
  static node
