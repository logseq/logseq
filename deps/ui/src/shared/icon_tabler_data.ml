(* Tabler icon children — {name: [[tag, {attr: value}], ...]}.

   The table itself is platform-provided: the web reads the
   window.__tablerChildren global (kept out of main.js by
   resources/js/icon-data.js), native compiles the bundled
   tabler-children.json into constants during the build, and tests install a
   fixed table. Each adapter hands the shared renderer decoded, immutable
   children. *)

type children = (string * (string * string) list) list

type source = {
  get : string -> children option;
  keys : unit -> string array;
}

let installed : source option ref = ref None

let install s =
  match !installed with
  | Some _ -> invalid_arg "Icon_tabler_data source already installed"
  | None -> installed := Some s

let decode_attrs kvs : (string * string) list =
  List.filter_map
    (fun (k, v) -> Option.map (fun s -> (k, s)) (Json.as_string v))
    kvs

let decode_children (v : Json.t) : children =
  match Json.as_array v with
  | None -> []
  | Some arr ->
      Array.to_list arr
      |> List.filter_map (fun pair ->
             match Json.as_array pair with
             | Some [| tag_j; attrs_j |] -> (
                 match (Json.as_string tag_j, Json.as_object attrs_j) with
                 | Some tag, Some attrs -> Some (tag, decode_attrs attrs)
                 | _ -> None)
             | _ -> None)

(* Horizontal-mirror vocabulary: the chrome contribution contract can
   ask for a flipped icon (original plugins mirrored assets with CSS
   transforms). "<name>-flip-h" resolves to the same icon with every
   top-level shape horizontally mirrored across the 24-unit view box.
   SVG applies transform lists outermost-first, so the mirror wraps any
   transform a shape already carries. *)
let flip_h_suffix = "-flip-h"

let flip_children_h (children : children) : children =
  let mirror = "matrix(-1 0 0 1 24 0)" in
  List.map
    (fun (tag, attrs) ->
      match List.assoc_opt "transform" attrs with
      | None -> (tag, attrs @ [ ("transform", mirror) ])
      | Some existing ->
          ( tag
          , List.remove_assoc "transform" attrs
            @ [ ("transform", mirror ^ " " ^ existing) ] ))
    children

(* A missing source or icon has no children. *)
let tabler_children name : children =
  let base, flip =
    if String.ends_with ~suffix:flip_h_suffix name then
      ( String.sub name 0 (String.length name - String.length flip_h_suffix)
      , true )
    else (name, false)
  in
  match !installed with
  | None -> []
  | Some s -> (
      match s.get base with
      | None -> []
      | Some children ->
          if flip then flip_children_h children else children)

let tabler_names () : string list =
  match !installed with
  | None -> []
  | Some s -> Array.to_list (s.keys ())
