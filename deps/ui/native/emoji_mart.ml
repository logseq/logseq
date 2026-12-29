(* Native twin of icon/emoji_mart.ml — emoji dataset + search over a
   generated table from the same @emoji-mart/data source the web bundle
   ships (resources/js/emoji-data.js). Stored {type:emoji,id} values keep
   the emoji-mart ids so graphs stay web-compatible. *)

let install () = ()

(* GENERATED module: Emoji_mart_data.table is produced at build time by
   tools/emoji_gen.exe from resources/js/emoji-data.js (@emoji-mart/data
   native set) — (id, display name, native char, search keywords)
   mirroring the web picker dataset so stored {type:emoji,id} values
   stay mart-compatible. *)
let table = Emoji_mart_data.table

let entries_by_id = lazy (
  let entries = Hashtbl.create (Array.length table) in
  Array.iter (fun ((eid, _, _, _) as entry) -> Hashtbl.replace entries eid entry) table;
  entries)

let emoji_id_valid (id : string) : bool =
  Hashtbl.mem (Lazy.force entries_by_id) id

let aliases_by_id = lazy (
  let entries = Hashtbl.create (Array.length Emoji_mart_data.aliases) in
  Array.iter (fun (alias, canonical) -> Hashtbl.replace entries alias canonical)
    Emoji_mart_data.aliases;
  entries)

(* Inline shortcodes accept canonical mart ids plus emoji-mart aliases;
   resolve aliases so both web and native render the same glyph. *)
let emoji_shortcode_id (id : string) : string option =
  if emoji_id_valid id then Some id
  else match Hashtbl.find_opt (Lazy.force aliases_by_id) id with
    | Some canonical when emoji_id_valid canonical -> Some canonical
    | _ -> None

let emoji_char (id : string) : string option =
  match Hashtbl.find_opt (Lazy.force entries_by_id) id with
  | Some (_, _, ch, _) -> Some ch
  | None -> None

let all_entries = lazy (
  Array.to_list (Array.map (fun (eid, name, _ch, _kw) -> (eid, name)) table))

let all_emojis () : (string * string) list = Lazy.force all_entries

let entries_by_name = lazy (
  (* first match wins, mirroring the web lookup — replace would keep the
     last of several entries that share a display name *)
  let entries = Hashtbl.create (Array.length table) in
  Array.iter
    (fun ((eid, name, _, _) as entry) ->
       if not (Hashtbl.mem entries name) then Hashtbl.add entries name entry)
    table;
  entries)

(* name -> emoji id, matching the web lookup over the same generated table;
   an exact id also resolves so callers can pass either form *)
let emoji_id_of_name name =
  if emoji_id_valid name then Some name
  else match Hashtbl.find_opt (Lazy.force entries_by_name) name with
    | Some (eid, _, _, _) -> Some eid
    | None -> None

let emoji_count () = Array.length table

let search_entries = lazy (
  Array.map
    (fun (eid, name, _ch, kw) ->
       ( eid, name, String.lowercase_ascii eid
       , String.lowercase_ascii name, String.lowercase_ascii kw ))
    table)

(* sync variant of the mart SearchIndex lookup: substring match on id,
   name, and keywords; ordered by id-then-name match quality *)
let search (q : string) (f : (string * string) list -> unit) =
  let q = String.lowercase_ascii (String.trim q) in
  if q = "" then f []
  else begin
    let contains hay needle =
      let n = String.length needle and m = String.length hay in
      let rec go i =
        if i + n > m then false
        else if String.sub hay i n = needle then true
        else go (i + 1)
      in
      go 0
    in
    let hits =
      Array.to_list (Lazy.force search_entries)
      |> List.filter (fun (_eid, _name, id_lc, name_lc, kw_lc) ->
             contains id_lc q || contains name_lc q || contains kw_lc q)
      |> List.stable_sort (fun (_a, _, a_lc, _, _) (_b, _, b_lc, _, _) ->
             let ap = String.starts_with ~prefix:q a_lc in
             let bp = String.starts_with ~prefix:q b_lc in
             compare bp ap)
    in
    let rec take n xs =
      match n, xs with
      | 0, _ | _, [] -> []
      | n, x :: tl -> x :: take (n - 1) tl
    in
    f (List.map (fun (eid, name, _, _, _) -> (eid, name)) (take 100 hits))
  end
