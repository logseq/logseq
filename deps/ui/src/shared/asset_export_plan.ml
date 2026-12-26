(* Which files belong to selected table rows, and the names they are
   exported under. Assets are stored as <uuid>.<ext>; exports use the title. *)
type file = { stored : string; stem : string; suffix : string }

let safe_name name =
  String.map (function
    | '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|' | '\000' .. '\031' | '\127' -> '_'
    | c -> c) name
  |> String.trim

let make ~uuid ~title ~ext =
  let stored = uuid ^ "." ^ ext in
  let name = safe_name title in
  let suffix = "." ^ safe_name ext in
  let length = String.length name - String.length suffix in
  if length > 0
     && Filename.check_suffix (String.lowercase_ascii name) (String.lowercase_ascii suffix)
  then { stored; stem = String.sub name 0 length
       ; suffix = String.sub name length (String.length suffix) }
  else { stored; stem = (if name = "" then uuid else name); suffix }

(* An asset with an external URL has no file in the graph. *)
let local_file entity =
  match Wire.map_get_uuid entity "block/uuid",
        Wire.map_get_string entity "logseq.property.asset/type",
        Wire.get entity "logseq.property.asset/external-url" with
  | Some uuid, Some ext, (None | Some Wire.Nil | Some (Wire.String "")) when ext <> "" ->
      let title = Option.value (Wire.map_get_string entity "block/title") ~default:"" in
      Some (make ~uuid ~title ~ext)
  | _ -> None

(* Files attached through the user's own properties. Structural references,
   such as the PDF behind an annotation, are not attachments of the row. *)
let attached_files = function
  | Wire.Map fields ->
      List.concat_map (fun (key, value) ->
        match key with
        | Wire.Keyword ident when String.starts_with ~prefix:"user.property/" ident ->
            let values = match value with
              | Wire.Map _ -> [value]
              | _ -> Wire.elems value in
            List.filter_map local_file values
        | _ -> []) fields
  | _ -> []

let row_files entity =
  if Wire.get entity "logseq.property.asset/type" <> None then
    Option.to_list (local_file entity)
  else attached_files entity

let files entities =
  let seen = Hashtbl.create 16 in
  List.concat_map row_files entities
  |> List.filter (fun file ->
    if Hashtbl.mem seen file.stored then false
    else (Hashtbl.add seen file.stored (); true))

let file_name file n =
  if n = 1 then file.stem ^ file.suffix
  else Printf.sprintf "%s (%d)%s" file.stem n file.suffix
