(* Declarative UI tree contract for portable plugin rendering regions.

   Plugins never touch pixels or the host component tree: they produce a
   typed tree of host-owned widgets as data, with events referenced by
   opaque callback identities routed back through the broker. The host
   renders the same tree natively on every platform (LUI on native/mobile,
   canvas-mapped LUI on web). Validation is total and closed: anything
   outside the vocabulary is a decode error, never a partial render. *)

type length =
  | Px of int
  | Fraction of float
  | Hug

type color = string (* semantic token name or #rrggbb/#rrggbbaa literal *)

type text_style = {
  size : float option;
  weight : int option; (* 100..900 *)
  color : color option;
  mono : bool;
}

type node =
  | Text of { content : string; style : text_style }
  | Button of { label : string; on_press : Plugin_protocol.callback_id; primary : bool }
  | Text_input of {
      value : string;
      placeholder : string;
      on_change : Plugin_protocol.callback_id;
      on_submit : Plugin_protocol.callback_id option;
    }
  | Checkbox of { checked : bool; label : string; on_toggle : Plugin_protocol.callback_id }
  | Link of { label : string; url_target : string }
  | Column of { gap : int; padding : int; children : node array }
  | Row of { gap : int; padding : int; children : node array }
  | Scroll of { child : node }
  | Divider
  | Spacer of { size : length }
  | Progress of { value : float } (* 0..1 *)

(* Later vocabulary, added with the reference plugins that need it:
   list/table selection models, image, and the canvas drawing surface
   (lines/rects/paths) for calendars, mind maps and heatmaps. *)

type error =
  | Not_an_object
  | Unknown_node_type of string
  | Unknown_keys of string list
  | Invalid_field of string
  | Invalid_callback
  | Invalid_color of string
  | Invalid_length
  | Invalid_url
  | Resource_limit

let error_name = function
  | Not_an_object -> "ui:not-an-object"
  | Unknown_node_type _ -> "ui:unknown-node-type"
  | Unknown_keys _ -> "ui:unknown-keys"
  | Invalid_field f -> "ui:invalid-" ^ f
  | Invalid_callback -> "ui:invalid-callback"
  | Invalid_color _ -> "ui:invalid-color"
  | Invalid_length -> "ui:invalid-length"
  | Invalid_url -> "ui:invalid-url"
  | Resource_limit -> "ui:resource-limit"

(* depth/size caps match the bridge message budgets: trees are userland
   data and a hostile plugin must not be able to stall the renderer *)
let max_depth = 64
let max_nodes = 4096
let max_string = 64 * 1024
let max_children = 512

let valid_color s =
  let n = String.length s in
  if n = 0 then false
  else if s.[0] = '#' then
    (n = 7 || n = 9) &&
    String.for_all (fun c ->
      (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))
      (String.sub s 1 (n - 1))
  else
    (* semantic token names: lowercase letters, digits, '-', must start alpha *)
    n <= 64 && s.[0] >= 'a' && s.[0] <= 'z' &&
    String.for_all (fun c -> (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '-') s

let valid_url s =
  (String.starts_with ~prefix:"https://" s || String.starts_with ~prefix:"http://" s)
  && String.length s <= 2048 && not (String.exists (fun c -> c = ' ' || Char.code c < 32) s)

let keys obj = List.map fst obj

let unknown_keys allowed obj =
  List.filter_map (fun (k, _) -> if List.mem k allowed then None else Some k) obj

let get_string key obj =
  match List.assoc_opt key obj with
  | Some (Json.String s) when String.length s <= max_string -> Some s
  | _ -> None

let get_callback key obj =
  match List.assoc_opt key obj with
  | None -> Ok None
  | Some (Json.Object _ as value) -> (
      (* callback identities cross the bridge as {owner, slot} objects;
         both fields bounded positive ints *)
      match Json.get "owner" value, Json.get "slot" value with
      | Some (Json.Number owner), Some (Json.Number slot)
        when owner >= 0. && owner < 1e15 -> (
          match Plugin_protocol.command_callback_id ~owner:(int_of_float owner) ~slot:(int_of_float slot) with
          | Ok callback -> Ok (Some callback)
          | Error _ -> Error Invalid_callback)
      | _ -> Error Invalid_callback)
  | Some _ -> Error Invalid_callback

let decode_length = function
  | Json.Number n when n >= 0. && n <= 100000. -> Ok (Px (int_of_float n))
  | Json.Object obj -> (
      match Json.get "fraction" (Json.Object obj) with
      | Some (Json.Number f) when f > 0. && f <= 64. -> Ok (Fraction f)
      | _ -> (
          match Json.get "hug" (Json.Object obj) with
          | Some (Json.Bool true) -> Ok Hug
          | _ -> Error Invalid_length))
  | Json.Null -> Ok Hug
  | _ -> Error Invalid_length

(* [with_budget] counts nodes against a shared budget reference so deeply
   nested or wide trees fail closed instead of consuming renderer memory *)
let rec decode_node budget depth json =
  if depth > max_depth then Error Resource_limit
  else if !budget <= 0 then Error Resource_limit
  else
    match json with
    | Json.Object obj -> (
        budget := !budget - 1;
        match Json.get "type" json with
        | Some (Json.String kind) -> decode_kind budget depth kind obj
        | _ -> Error (Invalid_field "type"))
    | _ -> Error Not_an_object

and decode_children budget depth obj =
  match List.assoc_opt "children" obj with
  | Some (Json.Array items) ->
      if Array.length items > max_children then Error Resource_limit
      else
        let out = ref (Ok [||]) in
        let acc = ref [] in
        Array.iter
          (fun child ->
            match !out with
            | Error _ -> ()
            | Ok _ -> (
                match decode_node budget (depth + 1) child with
                | Ok node -> acc := node :: !acc
                | Error error -> out := Error error))
          items;
        ignore out;
        (match !out with
         | Error error -> Error error
         | Ok _ -> Ok (Array.of_list (List.rev !acc)))
  | _ -> Error (Invalid_field "children")

and decode_kind budget depth kind obj =
  let finish allowed node_result =
    match unknown_keys ("type" :: allowed) obj with
    | [] -> node_result
    | extra -> Error (Unknown_keys extra)
  in
  match kind with
  | "text" ->
      finish [ "content"; "size"; "weight"; "color"; "mono" ]
        (match get_string "content" obj with
         | None -> Error (Invalid_field "content")
         | Some content ->
             let style =
               {
                 size = (match List.assoc_opt "size" obj with Some (Json.Number n) -> Some n | _ -> None);
                 weight = (match List.assoc_opt "weight" obj with Some (Json.Number n) -> Some (int_of_float n) | _ -> None);
                 color = (match List.assoc_opt "color" obj with Some (Json.String c) -> Some c | _ -> None);
                 mono = (match List.assoc_opt "mono" obj with Some (Json.Bool b) -> b | _ -> false);
               }
             in
             (match style.color with
              | Some c when not (valid_color c) -> Error (Invalid_color c)
              | _ -> Ok (Text { content; style })))
  | "button" ->
      finish [ "label"; "onPress"; "primary" ]
        (match get_string "label" obj, get_callback "onPress" obj with
         | Some label, Ok (Some on_press) ->
             Ok (Button { label; on_press; primary = (match List.assoc_opt "primary" obj with Some (Json.Bool b) -> b | _ -> false) })
         | Some _, Ok None -> Error (Invalid_field "onPress")
         | Some _, Error error -> Error error
         | None, _ -> Error (Invalid_field "label"))
  | "column" | "row" ->
      finish [ "gap"; "padding"; "children" ]
        (match decode_children budget depth obj with
         | Error error -> Error error
         | Ok children ->
             let gap = (match List.assoc_opt "gap" obj with Some (Json.Number n) -> int_of_float n | _ -> 0) in
             let padding = (match List.assoc_opt "padding" obj with Some (Json.Number n) -> int_of_float n | _ -> 0) in
             if kind = "column" then Ok (Column { gap; padding; children })
             else Ok (Row { gap; padding; children }))
  | "divider" -> finish [] (Ok Divider)
  | "spacer" ->
      finish [ "size" ]
        (match List.assoc_opt "size" obj with
         | Some v -> (
             match decode_length v with
             | Ok size -> Ok (Spacer { size })
             | Error error -> Error error)
         | None -> Ok (Spacer { size = Hug }))
  | "scroll" ->
      finish [ "child" ]
        (match List.assoc_opt "child" obj with
         | Some child -> (
             match decode_node budget (depth + 1) child with
             | Ok node -> Ok (Scroll { child = node })
             | Error error -> Error error)
         | None -> Error (Invalid_field "child"))
  | "text-input" ->
      finish [ "value"; "placeholder"; "onChange"; "onSubmit" ]
        (match get_callback "onChange" obj, get_callback "onSubmit" obj with
         | Ok (Some on_change), Ok on_submit ->
             Ok (Text_input {
               value = (match get_string "value" obj with Some v -> v | None -> "");
               placeholder = (match get_string "placeholder" obj with Some v -> v | None -> "");
               on_change; on_submit })
         | Ok None, _ -> Error (Invalid_field "onChange")
         | Error error, _ | _, Error error -> Error error)
  | "checkbox" ->
      finish [ "checked"; "label"; "onToggle" ]
        (match get_string "label" obj, get_callback "onToggle" obj with
         | Some label, Ok (Some on_toggle) ->
             Ok (Checkbox {
               checked = (match List.assoc_opt "checked" obj with Some (Json.Bool b) -> b | _ -> false);
               label; on_toggle })
         | Some _, Ok None -> Error (Invalid_field "onToggle")
         | Some _, Error error -> Error error
         | None, _ -> Error (Invalid_field "label"))
  | "link" ->
      finish [ "label"; "url" ]
        (match get_string "label" obj, get_string "url" obj with
         | Some label, Some url_target ->
             if valid_url url_target then Ok (Link { label; url_target })
             else Error Invalid_url
         | Some _, None -> Error (Invalid_field "url")
         | None, _ -> Error (Invalid_field "label"))
  | "progress" ->
      finish [ "value" ]
        (match List.assoc_opt "value" obj with
         | Some (Json.Number v) when v >= 0. && v <= 1. -> Ok (Progress { value = v })
         | _ -> Error (Invalid_field "value"))
  | _ -> Error (Unknown_node_type kind)

let decode json = decode_node (ref max_nodes) 0 json
