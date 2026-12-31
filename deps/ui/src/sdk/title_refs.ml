(* cljs wrap-parse-block (frontend.handler.db-based.editor) reduced to a
   textual scan — mldoc is not linked into deps/ui. Extracts [[page]],
   #tag and #[[page]] from a title: every ref lands in block/refs,
   #[[..]]-refs and bare #tags land in block/tags as well (a bare #name
   is the same inline tag, verified against the cljs reference — the
   block is tagged and the stored title becomes `#name` -> `#[[uuid]]`),
   and the stored title is rewritten to [[uuid]] / #[[uuid]] form
   (cljs title-ref->id-ref) so outliner_core.resolve_page_refs can swap
   minted uuids for resolved ones. New pages carry block/tags
   [logseq.class/Page] (what new_page_ref looks for); new tags carry
   db/ident user.class/<x>-<rand> + block/tags [logseq.class/Tag] so the
   map itself creates the class. *)

open Promise_ext
let is_name_end c =
  match c with
  | ' ' | '\t' | '\n' | '\r' | '#' | '[' | ']' | '(' | ')' | '{' | '}'
  | '<' | '>' | '"' | '\'' | '`' | ',' | ';' | '|' | '^' ->
      true
  | _ -> false

let find_close = Str_util.page_ref_close

(* Literal source does not contribute links or tags to block metadata. *)
let literal_ranges ~inline title =
  let n = String.length title in
  let rec inline_code i stop ranges =
    if i >= stop then ranges
    else if Str_util.starts_at title i "[[" then
      match find_close title (i + 2) with
      | Some j when j < stop -> inline_code (j + 2) stop ranges
      | _ -> ranges
    else if title.[i] <> '`' then inline_code (i + 1) stop ranges
    else
      match String.index_from_opt title (i + 1) '`' with
      | Some j when j < stop && j > i + 1 ->
          inline_code (j + 1) stop ((i, j + 1) :: ranges)
      | Some j when j = i + 1 -> inline_code j stop ranges
      | _ -> ranges
  in
  let has_code = inline && String.contains title '`' in
  let rec go i ranges =
    if i >= n then List.rev ranges
    else
      match Str_util.source_fence_at title i with
      | Some fence -> go fence.stop ((i, fence.stop) :: ranges)
      | None ->
          let stop = Option.value (String.index_from_opt title i '\n') ~default:n in
          go (stop + 1) (if has_code then inline_code i stop ranges else ranges)
  in
  let fences = go 0 [] in
  (* A Markdown link owns its label and destination. In particular, issue
     numbers in link labels must survive both scanning and rewriting. *)
  let rec links i opening ranges =
    if i >= n then ranges
    else match title.[i] with
      | '[' -> links (i + 1) (Some i) ranges
      | ']' when Str_util.starts_at title i "](https://"
                 || Str_util.starts_at title i "](http://" ->
          (match opening, Str_util.markdown_destination title (i + 2) with
           | Some start, Some (_, stop) -> links (stop + 1) None ((start, stop + 1) :: ranges)
           | _ -> links (i + 1) None ranges)
      | ']' | '\n' -> links (i + 1) None ranges
      | _ -> links (i + 1) opening ranges
  in
  if String.contains title '#' then links 0 None fences else fences

(* Markdown consumers such as Chats own their inline delimiter rules. *)
let source_ranges = literal_ranges ~inline:false
let title_ranges = literal_ranges ~inline:true

(* DSL strings and comments are literal, even when they contain the same
   text as a page reference elsewhere in the query. Drafts may be incomplete. *)
let query_ranges title =
  let n = String.length title in
  let rec string_end i =
    if i >= n then n
    else match title.[i] with
      | '\\' -> string_end (i + 2)
      | '"' -> i + 1
      | _ -> string_end (i + 1)
  in
  let rec scan i acc =
    if i >= n then acc
    else match title.[i] with
      | '"' ->
          let stop = string_end (i + 1) in
          scan stop ((i, stop) :: acc)
      | ';' ->
          let stop = Option.value ~default:n (String.index_from_opt title i '\n') in
          scan stop ((i, stop) :: acc)
      | '[' when Str_util.starts_at title i "[[" ->
          (match find_close title (i + 2) with
           | Some j -> scan (j + 2) acc
           | None -> acc)
      | _ -> scan (i + 1) acc
  in
  scan 0 []

let rec source_end_containing_scan i = function
  | [] -> None
  | (start, finish) :: _ when i >= start && i < finish -> Some finish
  | _ :: rest -> source_end_containing_scan i rest

let source_end_containing ranges i = source_end_containing_scan i ranges

let in_source ranges i = source_end_containing ranges i <> None

(* Collect ref, tag and hash names in reverse order and whether the title ends in a bare tag.
   `#name` lands in `hash` and `tags`: a bare hashtag creates the
   tag-class entity, joins block/refs AND block/tags, and the stored
   title is rewritten to `#[[uuid]]` — identical to `#[[name]]`
   (verified against the cljs reference: appending `x with #tag`
   yields one Tag-class entity, a tagged block, and a `#[[uuid]]`
   title). *)
let scan_tokens ~ranges (title : string) =
  let n = String.length title in
  let protected = ranges title in
  let rec go i refs tags hash =
    if i >= n then (refs, tags, hash, false)
    else
      match source_end_containing protected i with
      | Some finish -> go finish refs tags hash
      | None ->
      if i + 1 < n && title.[i] = '[' && title.[i + 1] = '[' then
        match find_close title (i + 2) with
        | Some j ->
            let name = String.trim (String.sub title (i + 2) (j - i - 2)) in
            go (j + 2)
              (if name = "" then refs else name :: refs)
              tags hash
        | None -> go n refs tags hash
      else if title.[i] = '#' && i + 1 < n
              && (i = 0
                  || (title.[i - 1] <> '#' && is_name_end title.[i - 1]))
      then
        if i + 2 < n && title.[i + 1] = '[' && title.[i + 2] = '[' then
          match find_close title (i + 3) with
          | Some j ->
              let name = String.trim (String.sub title (i + 3) (j - i - 3)) in
              go (j + 2)
                (if name = "" then refs else name :: refs)
                (if name = "" then tags else name :: tags)
                hash
          | None -> go n refs tags hash
        else
          let j = ref (i + 1) in
          while !j < n && not (is_name_end title.[!j]) do
            incr j
          done;
          let name = String.sub title (i + 1) (!j - i - 1) in
          if name = "" then go !j refs tags hash
          else if !j = n then (name :: refs, name :: tags, name :: hash, true)
          else go !j (name :: refs) (name :: tags) (name :: hash)
      else go (i + 1) refs tags hash
  in
  go 0 [] [] []

let ends_in_bare_tag title =
  let _, _, _, trailing = scan_tokens ~ranges:title_ranges title in
  trailing

let scan_title ?(ranges = title_ranges) title =
  let dedupe xs =
    List.rev (List.fold_left (fun a x -> if List.mem x a then a else x :: a)
                [] xs)
  in
  let refs, tags, hash, _ = scan_tokens ~ranges title in
  (dedupe refs, dedupe tags, dedupe hash)

let lc name = String.lowercase_ascii (String.trim name)

(* db-ident/normalize-ident-name-part *)
let normalize_ident_name_part name =
  let name =
    if String.length name > 0 && name.[0] >= '0' && name.[0] <= '9' then
      "NUM-" ^ name
    else name
  in
  String.to_seq name
  |> Seq.filter (fun c ->
         (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z')
         || (c >= 'A' && c <= 'Z')
         || String.contains "=*+!_'?<>=-" c)
  |> String.of_seq

(* db-ident/create-user-class-ident-from-name — suffix is one letter +
   nano_id(7); uuid hex chars are a subset of the nano_id alphabet *)
let user_class_ident name =
  let hex =
    String.concat "" (String.split_on_char '-' (Ui_services.env_random_uuid ()))
  in
  let first =
    match
      String.to_seq hex
      |> Seq.find_map (fun c ->
             if c >= 'a' && c <= 'f' then Some c else None)
    with
    | Some c -> String.make 1 c
    | None -> "a"
  in
  "user.class/" ^ normalize_ident_name_part name ^ "-" ^ first
  ^ String.sub hex 0 7

let uuid_lookup u =
  Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid u ]

(* cljs use-cached-refs swaps a parsed ref for the cached entity's
   ref-summary map ({:db/id :block/uuid :block/title :block/name
   :db/ident :block/tags}). A bare [:block/uuid u] carries no
   block/name, so remove-orphaned-page-refs cannot keep the still
   referenced page alive — it gets retracted mid-tx and the lookup
   then throws "Nothing found for entity id". *)
let existing_ref_map w =
  let keep =
    [ "db/id"; "block/uuid"; "block/title"; "block/name"; "db/ident"
    ; "block/tags" ]
  in
  Wire.Map
    (List.filter_map
       (fun k -> Option.map (fun v -> (Wire.String k, v)) (Wire.get w k))
       keep)

let new_page_map name uuid =
  Wire.Map
    [ (Wire.String "block/name", Wire.String (lc name))
    ; (Wire.String "block/title", Wire.String name)
    ; (Wire.String "block/uuid", Wire.Uuid uuid)
    ; ( Wire.String "block/tags"
      , Wire.Array [ Wire.Keyword "logseq.class/Page" ] )
    ]

(* cljs sqlite-util/build-new-class: the map transacts raw (db/ident
   present -> not a new-page-ref), so it must carry the full class
   entity: keyword ident, Tag tag, Root extends, timestamps *)
let new_tag_map name uuid =
  let now = Dates.date_now () in
  Wire.Map
    [ (Wire.String "block/name", Wire.String (lc name))
    ; (Wire.String "block/title", Wire.String name)
    ; (Wire.String "block/uuid", Wire.Uuid uuid)
    ; (Wire.String "db/ident", Wire.Keyword (user_class_ident name))
    ; ( Wire.String "block/tags"
      , Wire.Array [ Wire.Keyword "logseq.class/Tag" ] )
    ; ( Wire.String "logseq.property.class/extends"
      , Wire.Keyword "logseq.class/Root" )
    ; (Wire.String "block/created-at", Wire.Int64 (Int64.of_float now))
    ; (Wire.String "block/updated-at", Wire.Int64 (Int64.of_float now))
    ]

type resolved =
  { name : string; uuid : string; is_tag : bool; is_hash : bool
  ; fresh : bool; entity : Wire.t }

(* Class titles are case-sensitive; the name index also returns differently
   cased titles. Reuse exact matches, including built-in classes. *)
let tag_class_by_name ~origin_repo name =
  let* w =
    Runtime.invoke "thread-api/get-tags-by-name"
      [ Wire.String origin_repo; Wire.String name ]
  in
  (* get-tags-by-name emits entity_map_wire (stub refs); a hit is
     re-fetched through get-blocks by uuid so the wire carries the sdk
     entity shape, same as get_entity *)
  match
    Wire.elems w
    |> List.filter (fun t -> Wire.map_get_string t "block/title" = Some name)
    |> List.filter_map (fun t -> Wire.map_get_uuid t "block/uuid")
  with
  | uuid :: _ -> Sdk_util.get_by_id_for_repo origin_repo (Wire.Uuid uuid)
  | [] -> Js.Promise.resolve Wire.Nil

let resolve_names ?staged ~origin_repo ~resolve_page names tags hash =
  let* a =
    names
    |> List.map (fun name ->
           let is_tag = List.mem name tags in
           let is_hash = is_tag || List.mem name hash in
           let* w =
             if List.mem name hash then tag_class_by_name ~origin_repo name
             else if is_tag then Sdk_util.get_entity_for_repo origin_repo name
             else resolve_page name
           in
           Js.Promise.resolve
             (match Wire.map_get_uuid w "block/uuid" with
              | Some uuid ->
                  { name; uuid; is_tag; is_hash; fresh = false; entity = w }
              | None ->
                  let create () =
                    let uuid = Ui_services.env_random_uuid () in
                    uuid, (if is_hash then new_tag_map name uuid else new_page_map name uuid) in
                  let uuid, entity = match staged with
                    | None -> create ()
                    | Some staged ->
                        let key = is_hash, name in
                        match Hashtbl.find_opt staged key with
                        | Some definition -> definition
                        | None ->
                            let definition = create () in
                            Hashtbl.add staged key definition;
                            definition in
                  { name; uuid; is_tag; is_hash; fresh = true; entity }))
    |> Array.of_list |> Js.Promise.all
  in
  Js.Promise.resolve (Array.to_list a)

let replace_all = Str_util.replace_all
(* longest tag name matching at i followed by a boundary *)
let tag_name_at (s : string) i resolved =
  let n = String.length s in
  List.fold_left
    (fun best r ->
      let m = String.length r.name in
      if m > 0 && i + m <= n && String.sub s i m = r.name
         && (i + m = n || is_name_end s.[i + m])
      then
        match best with
        | Some b when String.length b.name >= m -> best
        | _ -> Some r
      else best)
    None resolved

let rewrite_page_refs ?(ranges = title_ranges) title refs =
  if refs = [] then title else
  let protected = ranges title in
  let n = String.length title in
  let buf = Buffer.create n in
  (* Resolve whole tokens in the original text. A sibling reference can
     also occur inside another page's name. *)
  let rec go i =
    if i < n then
      match source_end_containing protected i with
      | Some finish ->
          Buffer.add_substring buf title i (finish - i);
          go finish
      | None when Str_util.starts_at title i "[[" ->
          (match find_close title (i + 2) with
           | None -> Buffer.add_substring buf title i (n - i)
           | Some j ->
               let name = Js.String.slice ~start:(i + 2) ~end_:j title in
               (match List.assoc_opt name refs with
                | Some target -> Buffer.add_string buf ("[[" ^ target ^ "]]")
                | None -> Buffer.add_substring buf title i (j + 2 - i));
               go (j + 2))
      | None ->
          Buffer.add_char buf title.[i];
          go (i + 1)
  in
  go 0;
  Buffer.contents buf

let breadcrumb_display ?(ranges = source_ranges) ~refs =
  let titles = match refs with
    | Some (Wire.Map entries) ->
        List.filter_map (function
          | Wire.Uuid id, Wire.String name -> Some (id, name)
          | _ -> None) entries
    | _ -> [] in
  (* The worker returns an unordered, transitive map. Expand at the point
     of use so that siblings can share a target and cycles stay literal. *)
  let display title =
    if titles = [] || not (String.contains title '[') then title else
    let out = Buffer.create (String.length title) in
    let rec expand path text =
      let ranges = ranges text in
      let rec loop i =
        if i < String.length text then
          match source_end_containing ranges i with
          | Some stop -> Buffer.add_substring out text i (stop - i); loop stop
          | None ->
              let next () = Buffer.add_char out text.[i]; loop (i + 1) in
              (* Bound expansion of heavily shared reference trees. *)
              if Buffer.length out < 4096 && i + 40 <= String.length text
                 && Str_util.starts_at text i "[[" && Str_util.starts_at text (i + 38) "]]" then
                let id = String.sub text (i + 2) 36 in
                match List.assoc_opt id titles with
                | Some name when not (List.mem id path) ->
                    Buffer.add_string out "[[";
                    expand (id :: path) name;
                    Buffer.add_string out "]]";
                    loop (i + 40)
                | _ -> next ()
              else next ()
      in loop 0
    in
    expand [] title;
    Buffer.contents out in
  display

let breadcrumb_titles ~refs ancestors =
  let display = breadcrumb_display ~refs in
  Wire.elems ancestors |> List.filter_map (fun ancestor ->
    let title = match Wire.map_get_string ancestor "block/title" with
      | Some _ as title -> title
      | None -> Wire.map_get_string ancestor "block/name" in
    Option.map display title)

let rewrite_title ?(ranges = title_ranges) title resolved =
  (* [[name]] -> [[uuid]] first — also fixes #[[name]] -> #[[uuid]] *)
  let title = rewrite_page_refs ~ranges title (List.map (fun r -> r.name, r.uuid) resolved) in
  let protected = ranges title in
  (* #[[name]] -> #[[uuid]] via the pass above; a bare #name at a
     boundary rewrites to #[[uuid]] the same way (cljs
     title-ref->id-ref stores id-refs for inline tags) *)
  let tagged = List.filter (fun r -> r.is_tag) resolved in
  let n = String.length title in
  let buf = Buffer.create n in
  let rec go i =
    if i < n then
      if title.[i] = '#' && i + 1 < n && title.[i + 1] <> '['
         && not (in_source protected i)
         && (i = 0
             || (title.[i - 1] <> '#' && is_name_end title.[i - 1]))
      then
        match tag_name_at title (i + 1) tagged with
        | Some r ->
            Buffer.add_string buf ("#[[" ^ r.uuid ^ "]]");
            go (i + 1 + String.length r.name)
        | None ->
            Buffer.add_char buf title.[i];
            go (i + 1)
      else (
        Buffer.add_char buf title.[i];
        go (i + 1))
  in
  go 0;
  Buffer.contents buf

type parsed = { title : string; refs : Wire.t list; tags : Wire.t list }

let parse ?(query = false) ?staged ?(origin_repo = Sdk_util.repo ())
    ?(resolve_page = Sdk_util.get_entity_for_repo origin_repo) title =
  let ranges = if query then query_ranges else title_ranges in
  let cache_context_revision =
    let entry_model = Runtime.model () in
    if entry_model.Model.repo = Some origin_repo then
      Some entry_model.Model.context_revision
    else None
  in
  let names, tags, hash = scan_title ~ranges title in
  let* resolved = resolve_names ?staged ~origin_repo ~resolve_page names tags hash in
  let fresh_model = Runtime.model () in
  (* seed the render pull caches with the resolved metas: a remounted
     [[uuid]] anchor then paints its title immediately instead of
     waiting on a worker pull *)
  if fresh_model.Model.repo = Some origin_repo
     && cache_context_revision = Some fresh_model.Model.context_revision
  then
    List.iter
      (fun r ->
        if r.fresh then Render_inline.prime_ref_metas [ (r.name, r.uuid) ]
        else
          match Wire.map_get_string r.entity "block/title" with
          | Some _ ->
              Render_inline.prime_pull_meta ~name:r.name ~uuid:r.uuid
                ~entity:r.entity
          | None -> ())
      resolved;
  let ref_of r =
    if r.fresh then r.entity
    else existing_ref_map r.entity
  in
  let tag_of r =
    if r.fresh then r.entity else uuid_lookup r.uuid
  in
  Js.Promise.resolve
    { title = rewrite_title ~ranges title resolved
    ; refs = List.map ref_of resolved
    ; tags = List.filter_map
               (fun r -> if r.is_tag then Some (tag_of r) else None)
               resolved
    }

let parser ~origin_repo () =
  parse ~origin_repo ~staged:(Hashtbl.create 32) ?resolve_page:None

(* block map kvs for block/refs + block/tags — omitted when empty so
   save-block merges do not clobber existing values *)
let kvs_of_parsed (p : parsed) =
  (match p.refs with
   | [] -> []
   | rs -> [ (Wire.String "block/refs", Wire.List rs) ])
  @ (match p.tags with
     | [] -> []
     | ts -> [ (Wire.String "block/tags", Wire.List ts) ])
