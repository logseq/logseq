(* logseq.db.frontend.content (subset) — id-ref -> title/page-ref
   rewriting for heading routes. *)

open Datascript

(* [[uuid]] *)
let id_ref_re =
  Regexp.compile
    "\\[\\[([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\\]\\]"

(* page-ref/page-ref-without-nested-re *)
let page_ref_without_nested_re = Regexp.compile "\\[\\[([^\\[\\]]+)\\]\\]"

(* page-ref/page-ref-without-nested-re as a linear ASCII scan. Brackets are
   single-byte ASCII, so scanning UTF-8 bytes cannot split a scalar. *)
let contains_page_ref_without_nested s =
  let n = String.length s in
  let rec find_open i =
    if i + 5 > n then false
    else
      match String.index_from_opt s i '[' with
      | None -> false
      | Some open_pos ->
          if open_pos + 1 < n && s.[open_pos + 1] = '[' then
            scan_content open_pos (open_pos + 2)
          else find_open (open_pos + 1)
  and scan_content open_pos pos =
    if pos >= n then false
    else
      match s.[pos] with
      | '[' -> find_open (pos - 1)
      | ']' ->
          if pos > open_pos + 2 && pos + 1 < n && s.[pos + 1] = ']' then true
          else find_open (pos + 1)
      | _ -> scan_content open_pos (pos + 1)
  in
  find_open 0

let page_ref s = "[[" ^ s ^ "]]"

let lowercase_hex_digit c = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')

let rec uuid_body_chars_at s start i =
  i = 36
  ||
  let c = s.[start + i] in
  (match i with
   | 8 | 13 | 18 | 23 -> c = '-'
   | _ -> lowercase_hex_digit c)
  && uuid_body_chars_at s start (i + 1)

let uuid_body_at s start =
  start + 36 <= String.length s && uuid_body_chars_at s start 0

let exact_uuid s = String.length s = 36 && uuid_body_at s 0

let id_ref_width = 40

let id_ref_at s start =
  start + id_ref_width <= String.length s
  && s.[start] = '['
  && s.[start + 1] = '['
  && uuid_body_at s (start + 2)
  && s.[start + 38] = ']'
  && s.[start + 39] = ']'

let find_id_ref s pos =
  let n = String.length s in
  let rec loop i =
    match String.index_from_opt s i '[' with
    | None -> None
    | Some open_pos ->
        if open_pos + id_ref_width > n then None
        else if id_ref_at s open_pos then Some (open_pos, open_pos + id_ref_width)
        else loop (open_pos + 1)
  in
  if pos >= n then None else loop pos

(* cljs get-matched-ids — distinct uuids captured by id-ref-pattern. *)
let get_matched_ids (content : string) : string list =
  let seen = Hashtbl.create 8 in
  let rec loop pos acc =
    match find_id_ref content pos with
    | None -> List.rev acc
    | Some (start, stop) ->
        let uuid = String.sub content (start + 2) 36 in
        if Hashtbl.mem seen uuid then loop stop acc
        else begin
          Hashtbl.add seen uuid ();
          loop stop (uuid :: acc)
        end
  in
  loop 0 []

(* Match the editor's Title_refs.is_name_end. A display title can be
   edited again, so shortening #[[tag]]next would change the tag. *)
let tag_ends_at s stop =
  stop = String.length s ||
  match s.[stop] with
  | ' ' | '\t' | '\n' | '\r' | '#' | '[' | ']' | '(' | ')' | '{' | '}'
  | '<' | '>' | '"' | '\'' | '`' | ',' | ';' | '|' | '^' -> true
  | _ -> false

(* Literal replacement. Display titles can leave tagged occurrences intact.
   KMP keeps long adversarial titles linear; the previous substring-equality
   scan allocated a copy of the pattern at every byte position. *)
let replace_all ?(skip_tagged = false) ?(require_tag_end = false) s ~pattern ~replacement =
  let n = String.length s and m = String.length pattern in
  if m = 0 || m > n then s
  else
    let failure = Array.make m 0 in
    let rec build i len =
      if i < m then
        if pattern.[i] = pattern.[len] then begin
          failure.(i) <- len + 1;
          build (i + 1) (len + 1)
        end
        else if len = 0 then build (i + 1) 0
        else build i failure.(len - 1)
    in
    build 1 0;
    let output = ref None in
    let copied_from = ref 0 in
    let accepted start =
      (not require_tag_end || tag_ends_at s (start + m))
      && not (skip_tagged && start > 0 && s.[start - 1] = '#')
    in
    let pos = ref 0 and matched = ref 0 in
    while !pos < n do
      while !matched > 0 && pattern.[!matched] <> s.[!pos] do
        matched := failure.(!matched - 1)
      done;
      if pattern.[!matched] = s.[!pos] then incr matched;
      if !matched = m then begin
        let start = !pos + 1 - m in
        if accepted start then begin
          let b =
            match !output with
            | Some b -> b
            | None ->
                let b = Buffer.create n in
                output := Some b;
                b
          in
          Buffer.add_substring b s !copied_from (start - !copied_from);
          Buffer.add_string b replacement;
          copied_from := start + m;
          pos := start + m;
          matched := 0
        end
        else begin
          matched := failure.(m - 1);
          incr pos
        end
      end
      else incr pos
    done;
    match !output with
    | None -> s
    | Some b ->
        Buffer.add_substring b s !copied_from (n - !copied_from);
        Buffer.contents b

(* sort-refs — "nested pages first": descending by
   [(title-contains-page-ref?), title]. *)
let title_ref_sort_key title =
  match title with
  | None -> (0, "")
  | Some t -> ((if contains_page_ref_without_nested t then 1 else 0), t)

let compare_title_ref_keys (n1, t1) (n2, t2) =
  if n1 <> n2 then compare n2 n1 else compare t2 t1

let sort_decorated_refs refs =
  List.sort
    (fun (key1, _) (key2, _) -> compare_title_ref_keys key1 key2)
    refs

let sort_refs (refs : entity list) : entity list =
  refs
  |> List.map (fun e -> (title_ref_sort_key (Ldb.string_value e "block/title"), e))
  |> sort_decorated_refs
  |> List.map snd

let contains_space s = String.contains s ' '

let title_of (e : entity) = Ldb.string_value e "block/title"
let uuid_of (e : entity) =
  match Ldb.value e "block/uuid" with Some (Uuid u) -> Some u | _ -> None

(* content-id-ref->page — replace [[uuid]] with the ref's title. *)
let content_id_ref_to_page (content : string) (refs : entity list) : string =
  List.fold_left
    (fun c (r : entity) ->
      match title_of r, uuid_of r with
      | Some title, Some u -> replace_all c ~pattern:(page_ref u) ~replacement:title
      | _ -> c)
    content refs

type title_ref_rewrite =
  { tr_title : string
  ; tr_uuid : string
  ; tr_keep_tag : bool
  ; tr_tagged : string
  ; tr_untagged : string
  }

let simple_title_rewrite (rewrite : title_ref_rewrite) =
  (* Replacement markup can create new references, and adjacent references can
     change each other's tag boundaries. In those cases keep the upstream
     rewrite order exactly; plain separated references are independent and can
     be applied in one scan. *)
  not (String.contains rewrite.tr_title '[')
  && not (String.contains rewrite.tr_title ']')
  && not (exact_uuid rewrite.tr_title)

let adjacent_id_refs content =
  let rec loop pos previous_stop =
    match find_id_ref content pos with
    | None -> false
    | Some (start, stop) ->
        start = previous_stop || loop stop stop
  in
  loop 0 (-1)

let rewrite_title_refs_sequential ~preserve_bracketed_tags content entries =
  List.fold_left
    (fun c (rewrite : title_ref_rewrite) ->
      let c =
        if not rewrite.tr_keep_tag && not (contains_space rewrite.tr_title) then
          replace_all ~require_tag_end:preserve_bracketed_tags c
            ~pattern:("#" ^ page_ref rewrite.tr_uuid)
            ~replacement:rewrite.tr_tagged
        else c
      in
      replace_all ~skip_tagged:rewrite.tr_keep_tag c
        ~pattern:(page_ref rewrite.tr_uuid)
        ~replacement:rewrite.tr_untagged)
    content entries

let rewrite_title_refs_direct ~preserve_bracketed_tags content entries =
  let table = Hashtbl.create 31 in
  List.iter
    (fun (rewrite : title_ref_rewrite) ->
      if not (Hashtbl.mem table rewrite.tr_uuid) then
        Hashtbl.add table rewrite.tr_uuid rewrite)
    entries;
  let n = String.length content in
  let output = ref None in
  let copied_from = ref 0 in
  let pos = ref 0 in
  while !pos < n do
    match find_id_ref content !pos with
    | None -> pos := n
    | Some (start, stop) ->
        let uuid = String.sub content (start + 2) 36 in
        (match Hashtbl.find_opt table uuid with
         | None -> ()
         | Some rewrite ->
             let tagged = start > 0 && content.[start - 1] = '#' in
             let replacement =
               if tagged then
                 if rewrite.tr_keep_tag then None
                 else if not (contains_space rewrite.tr_title)
                         && ((not preserve_bracketed_tags) || tag_ends_at content stop)
                 then Some (rewrite.tr_tagged, true)
                 else Some (rewrite.tr_untagged, false)
               else Some (rewrite.tr_untagged, false)
             in
             (match replacement with
              | None -> ()
              | Some (replacement, consume_hash) ->
                  let b =
                    match !output with
                    | Some b -> b
                    | None ->
                        let b = Buffer.create n in
                        output := Some b;
                        b
                  in
                  let replacement_start = if consume_hash then start - 1 else start in
                  Buffer.add_substring b content !copied_from
                    (replacement_start - !copied_from);
                  Buffer.add_string b replacement;
                  copied_from := stop));
        pos := stop
  done;
  match !output with
  | None -> content
  | Some b ->
      Buffer.add_substring b content !copied_from (n - !copied_from);
      Buffer.contents b

(* id-ref->title-ref — [[uuid]] -> [[title]] (and #[[uuid]] -> #title
   for single-word titles). Only page refs participate. *)
let id_ref_to_title_ref ?(preserve_bracketed_tags = false)
    ?(page_title = fun _entity raw_title -> raw_title)
    (content : string) (refs : entity list) : string =
  if find_id_ref content 0 = None then content
  else
    (* Most title references share the same class tag entities. Memoize the
       class check for this rewrite instead of re-reading db/ident for every
       referenced page. *)
    let page_tag_cache = Hashtbl.create 7 in
    let page_tag db id =
      match Hashtbl.find_opt page_tag_cache id with
      | Some result -> result
      | None ->
          let result =
            datoms db Eavt ~e:id ~a:"db/ident" ()
            |> Seq.exists (fun (d : datom) ->
                 match d.v with
                 | Keyword ident ->
                     List.mem ident
                       [ "logseq.class/Page"; "logseq.class/Journal"
                       ; "logseq.class/Tag"; "logseq.class/Property" ]
                 | _ -> false)
          in
          Hashtbl.replace page_tag_cache id result;
          result
    in
    let is_page_ref (e : entity) =
      Ldb.values e "block/tags"
      |> List.exists (fun v ->
           match v with
           | Ref id -> page_tag e.db id
           | Keyword ident ->
               List.mem ident
                 [ "logseq.class/Page"; "logseq.class/Journal"
                 ; "logseq.class/Tag"; "logseq.class/Property" ]
           | _ -> false)
    in
    let page_refs = List.filter is_page_ref refs in
    let sorted_refs =
      page_refs
      |> List.filter_map
           (fun (r : entity) ->
             match title_of r with
             | Some raw_title -> Some (title_ref_sort_key (Some raw_title), r, Some raw_title)
             | None -> None)
      |> List.sort
           (fun (key1, _, _) (key2, _, _) -> compare_title_ref_keys key1 key2)
    in
    let entries =
      List.filter_map
        (fun (_, (r : entity), raw_title) ->
          match page_title r raw_title, uuid_of r with
          | Some title, Some uuid ->
              Some
                { tr_title = title
                ; tr_uuid = uuid
                ; tr_keep_tag =
                    preserve_bracketed_tags
                    && (String.contains title '[' || String.contains title ']')
                ; tr_tagged = "#" ^ title
                ; tr_untagged = page_ref title
                }
          | _ -> None)
        sorted_refs
    in
    if List.for_all simple_title_rewrite entries && not (adjacent_id_refs content) then
      rewrite_title_refs_direct ~preserve_bracketed_tags content entries
    else
      rewrite_title_refs_sequential ~preserve_bracketed_tags content entries

let renderer_title_refs content refs =
  let page_title page raw_title =
    if Ldb.internal_page page && not (Ldb.is_namespace_root page) then
      Entity_view.get_title_with_parents (Entity_view.of_entity page)
    else raw_title
  in
  id_ref_to_title_ref ~preserve_bracketed_tags:true ~page_title content refs

(* heading-content->route-name — first line of a heading title after
   leading '#'s and whitespace, lowercased. *)
let heading_content_to_route_name (s : string) : string option =
  let n = String.length s in
  let is_ws c =
    c = ' ' || c = '\t' || c = '\n' || c = '\r' || c = '\011' || c = '\012'
  in
  let i = ref 0 in
  while !i < n && s.[!i] = '#' do incr i done;
  while !i < n && is_ws s.[!i] do incr i done;
  let j = ref !i in
  while !j < n && s.[!j] <> '\n' do incr j done;
  Some (Unicode.lowercase (String.sub s !i (!j - !i)))

(* handler/page.cljs heading-route-name — title with id refs resolved
   to title refs, then to plain page names, then route-normalized. *)
let heading_route_name (block : entity) : string option =
  match title_of block with
  | None -> None
  | Some title ->
      let seen = Hashtbl.create 16 in
      let uniq xs =
        List.filter
          (fun (e : entity) ->
            if Hashtbl.mem seen e.id then false
            else (Hashtbl.replace seen e.id (); true))
          xs
      in
      let ref_tags =
        uniq (Ldb.ref_ents block "block/tags" @ Ldb.ref_ents block "block/refs")
      in
      let content = id_ref_to_title_ref title ref_tags in
      let content = content_id_ref_to_page content ref_tags in
      heading_content_to_route_name content

(* heading-route-candidates — heading blocks of the page. *)
let heading_route_candidates db (page_id : entity_id) : entity list =
  Ds_timed.q_string ~caller:__FUNCTION__ db
    ~inputs:[ Arg_scalar (Result_entity page_id) ]
    "[:find [?block ...]
      :in $ ?page-id
      :where
      [?block :block/page ?page-id]
      [?block :logseq.property/heading]
      [?block :block/title]]"
  |> List.filter_map (function
       | [ Result_entity id ] -> Ldb.ent_of_id db id
       | _ -> None)

type block_route =
  { page : entity
  ; candidates : entity list
  ; block : entity option
  }

(* handler/page.cljs block-route-resolution *)
let block_route_resolution db (ref_v : value) (route_name : string)
    : block_route option =
  match Ldb.get_page db ref_v with
  | None -> None
  | Some page ->
      let candidates = heading_route_candidates db page.id in
      let normalized = Unicode.lowercase route_name in
      let block =
        List.find_opt
          (fun b -> heading_route_name b = Some normalized)
          candidates
      in
      Some { page; candidates; block }

(* --- recur-replace-uuid-in-block-title (content.cljs) --- *)

(* Keep only resolved edits. They are already in the order needed to
   write backwards, without rescanning the title or repeating lookups. *)
type title_edits =
  | No_edits
  | Edit of { start : int; title : string; bracketed : bool; previous : title_edits }

let rec write_title_edits content out src dst = function
  | No_edits -> Bytes.blit_string content 0 out 0 src
  | Edit { start; title; bracketed; previous } ->
      let stop = start + id_ref_width in
      let gap = src - stop in
      let finish = dst - gap in
      Bytes.blit_string content stop out finish gap;
      let title_len = String.length title in
      let padding = if bracketed then 2 else 0 in
      let offset = finish - padding - title_len in
      Bytes.blit_string title 0 out offset title_len;
      if bracketed then begin
        Bytes.blit_string "[[" 0 out (offset - 2) 2;
        Bytes.blit_string "]]" 0 out (finish - 2) 2
      end;
      write_title_edits content out start (offset - padding) previous

(* On Melange, String.sub copies the entire input to a numeric array.
   Use JS slices with the UTF-16 offsets returned by find_id_ref. *)
let rec join_title_edits content src suffix = function
  | No_edits -> Unicode.js_sub content 0 src ^ suffix
  | Edit { start; title; bracketed; previous } ->
      let replacement = if bracketed then "[[" ^ title ^ "]]" else title in
      join_title_edits content start
        (replacement ^ Unicode.js_sub content (start + id_ref_width) src ^ suffix) previous

let replace_title_refs_once content lookup_title =
  let n = String.length content in
  let melange = Sys.backend_type = Other "Melange" in
  let rec scan pos len edits =
    match find_id_ref content pos with
    | None ->
        (match edits with
         | No_edits -> content
         | _ when melange -> join_title_edits content n "" edits
         | _ ->
             let out = Bytes.create len in
             write_title_edits content out n len edits;
             Bytes.unsafe_to_string out)
    | Some (start, stop) ->
        (* A missing match still consumes the reference. Keep the leading
           hash in the untouched span for both forms of tag. *)
        let id = if melange then Unicode.js_sub content (start + 2) (stop - 2)
          else String.sub content (start + 2) 36 in
        (match lookup_title id with
         | None -> scan stop len edits
         | Some title ->
             let bracketed =
               start = 0 || content.[start - 1] <> '#' || String.contains title ' ' in
             let size = String.length title + if bracketed then 4 else 0 in
             scan stop (len + size - (stop - start))
               (Edit { start; title; bracketed; previous = edits }))
  in
  scan 0 n No_edits

let ref_to_title_entry replace_block_refs (ref_ : entity) =
  match Ldb.value ref_ "block/uuid", Ldb.string_value ref_ "block/title" with
  | Some (Uuid u), Some t when replace_block_refs || Ldb.is_page ref_ ->
      Some (u, t)
  | _ -> None

(* cljs db-content/title-has-id-ref? *)
let title_has_id_ref (title : string option) : bool =
  match title with
  | Some t -> String.contains t '[' && Regexp.test id_ref_re t
  | None -> false

(* db-content/recur-replace-uuid-in-block-title *)
let recur_replace_uuid_in_block_title ?(max_depth = 10)
    ?(replace_block_refs = true) ?(resolved : (string, string option) Hashtbl.t option)
    ?(title : string option) (ent : entity) :
    string option =
  (* cljs callers may (assoc block :block/title t) first — `title` stands in
     for that override. *)
  let title =
    match title with
    | Some _ -> title
    | None -> Ldb.string_value ent "block/title"
  in
  match title with
  | Some title when String.contains title '[' && Regexp.test id_ref_re title ->
      let resolved =
        match resolved with Some tbl -> tbl | None -> Hashtbl.create 8
      in
      let lookup_title id =
        match Hashtbl.find_opt resolved id with
        | Some hit -> hit
        | None ->
            let value =
              match Datascript.entity ent.db (Lookup_ref ("block/uuid", Uuid id)) with
              | Some ref_ -> Option.map snd (ref_to_title_entry replace_block_refs ref_)
              | None -> None
            in
            Hashtbl.replace resolved id value;
            value
      in
      let rec loop result depth =
        if depth >= max_depth
           || not (String.contains result '[' && Regexp.test id_ref_re result)
        then result
        else begin
          let next = replace_title_refs_once result lookup_title in
          if next = result then result else loop next (depth + 1)
        end
      in
      Some (loop title 0)
  | other -> other

(* common-util/escape-chars specials (utils) — regex-escape a literal *)
let regex_escape_specials = "\\[]{}().+*?|$^"

let regex_escape (s : string) : string =
  let buf = Buffer.create (String.length s * 2) in
  String.iter
    (fun c ->
      if String.contains regex_escape_specials c then begin
        Buffer.add_char buf '\\';
        Buffer.add_char buf c
      end else
        Buffer.add_char buf c)
    s;
  Buffer.contents buf

(* common-util/replace-ignore-case — literal match, replace all.
   Regexp is always compiled case-insensitive, matching the cljs "gi"
   flags. *)
let replace_ignore_case s ~pattern ~replacement =
  Regexp.replace_all (Regexp.compile (regex_escape pattern))
    ~f:(fun ~match_:_ ~groups:_ ~offset:_ ~input:_ -> replacement)
    s

(* Replace one target tag ref with a page ref, preserving all other
   content unchanged: #[[UUID]] -> [[UUID]]. *)
let replace_tag_ref_with_page_ref (content : string) ~(uuid : string) : string =
  let id_ref = page_ref uuid in
  replace_ignore_case content ~pattern:("#" ^ id_ref) ~replacement:id_ref

(* common-util/clear-markdown-heading — strip leading "#"s + whitespace *)
let clear_markdown_heading (s : string) : string =
  let n = String.length s in
  let i = ref 0 in
  while !i < n && s.[!i] = '#' do
    incr i
  done;
  if !i > 0 && !i < n && (s.[!i] = ' ' || s.[!i] = '\t') then begin
    while !i < n && (s.[!i] = ' ' || s.[!i] = '\t') do
      incr i
    done;
    String.sub s !i (n - !i)
  end
  else s


(* ---------- import-side ref rewriting ---------- *)

(* The extracted-ref maps below are (attr * value) list tx maps, not
   entities — the importer works on raw tx data before transacting. *)

(* Keyword-keyed pairs out of a Map value; non-keyword keys are
   unobservable to these fns so they are dropped. *)
let pairs_of_map_value (m : value) : (attr * value) list =
  match m with
  | Map pairs ->
      List.filter_map
        (function Keyword k, v -> Some (k, v) | _ -> None)
        pairs
  | _ -> []

let ref_map_get (m : (attr * value) list) (k : attr) : value option =
  match List.assoc_opt k m with Some v -> Some v | None -> None

let ref_map_string m k =
  match ref_map_get m k with Some (String s) -> Some s | _ -> None

let ref_map_uuid m =
  match ref_map_get m "block/uuid" with Some (Uuid u) -> Some u | _ -> None

(* db-content/sort-refs over extracted-ref maps — nested pages first. *)
let sort_ref_maps (refs : (attr * value) list list) : (attr * value) list list =
  let key m =
    match ref_map_string m "block/title" with
    | None -> (0, "")
    | Some t -> ((if contains_page_ref_without_nested t then 1 else 0), t)
  in
  List.sort
    (fun a b ->
      let (n1, t1) = key a and (n2, t2) = key b in
      if n1 <> n2 then compare n2 n1 else compare t2 t1)
    refs

(* Unicode regex folding also matches long s with ASCII s. A reference
   replacement must keep the same identity as the resolved page. *)
let same_name a b = a = b || Ldb.page_name_sanity_lc a = Ldb.page_name_sanity_lc b

(* db-content/replace-tag-ref *)
let replace_tag_ref ?(caseless = true) (content : string) (page_name : string)
    (id : string) : string =
  let page = if String.contains page_name ' ' then page_ref page_name else page_name in
  let wrapped_id = page_ref id in
  let page_name' = "#" ^ page in
  let r = "#" ^ wrapped_id in
  let comma = Common_util.ideographic_comma in
  let re = Regexp.compile ~caseless
    ("(^|\\s|\\(|" ^ comma ^ ")(" ^ Common_util.escape_regex_chars page_name'
     ^ ")(?=[,.]*(?:$|\\s|\\)|" ^ comma ^ "))")
  in
  Regexp.replace_all re
    ~f:(fun ~match_ ~groups ~offset:_ ~input:_ ->
      if not caseless || same_name (Option.get groups.(2)) page_name' then
        Option.get groups.(1) ^ r
      else match_)
    content

(* db-content/replace-page-ref *)
let replace_page_ref (content : string) (page_name : string) (id : string) : string =
  let page = page_ref page_name and wrapped_id = page_ref id in
  let re = Regexp.compile ~caseless:true (Common_util.escape_regex_chars page) in
  Regexp.replace_all re
    ~f:(fun ~match_ ~groups:_ ~offset ~input ->
      if (offset > 0 && input.[offset - 1] = '#') || not (same_name match_ page)
      then match_ else wrapped_id)
    content

(* db-content/replace-page-ref-with-id *)
let replace_page_ref_with_id ?(replace_tag = false) (content : string)
    (page_name : string) (id : string) : string =
  let page_name = replace_all page_name ~pattern:"HashTag-" ~replacement:"#" in
  let content' = replace_page_ref content page_name id in
  if replace_tag then replace_tag_ref content' page_name id else content'

(* db-content/ref-replacement-title *)
let ref_replacement_title (ref : (attr * value) list) : string option =
  match ref_map_string ref "block.temp/original-page-name" with
  | Some s when not (Common_util.uuid_string s) -> Some s
  | _ -> ref_map_string ref "block/title"

(* Extracted refs are raw values (maps or [:block/uuid uuid] vectors). *)
let ref_pairs_of_value (r : value) : (attr * value) list option =
  match r with
  | Map _ ->
      let pairs = pairs_of_map_value r in
      (match ref_map_string pairs "block.temp/original-page-name" with
       | Some s when Common_util.uuid_string s ->
           Some
             (List.filter
                (fun (k, _) -> k <> "block.temp/original-page-name")
                pairs)
       | _ -> Some pairs)
  | Vector (Keyword "block/uuid" :: v :: _) ->
      Some [ ("block/uuid", v); ("block/title", String "block/uuid") ]
  | Tuple (Some (Keyword "block/uuid") :: Some v :: _) ->
      Some [ ("block/uuid", v); ("block/title", String "block/uuid") ]
  | _ -> None

(* db-content/title-ref->id-ref — refs are raw values (maps or
   [:block/uuid uuid] vectors) as they appear in extracted :block/refs. *)
let title_ref_to_id_ref ?(replace_tag = true) (title : string) (refs : value list)
    : string =
  let refs' =
    refs
    |> List.filter_map ref_pairs_of_value
    |> List.filter (fun r ->
           Option.is_some (ref_map_uuid r)
           && Option.is_some (ref_map_string r "block/title"))
    |> sort_ref_maps
  in
  List.fold_left
    (fun content (ref_ : (attr * value) list) ->
      match ref_map_uuid ref_, ref_replacement_title ref_ with
      | Some u, Some t -> replace_page_ref_with_id ~replace_tag content t u
      | _ -> content)
    title
    refs'

(* Selected and unselected tags are rewritten separately. A shorter tag
   must never consume the beginning of a longer one in either pass. *)
let replace_inline_tag content name replacement =
  let bracketed = "#" ^ page_ref name in
  let plain = "#" ^ name in
  let pattern = Common_util.escape_regex_chars bracketed ^ "|"
                ^ Common_util.escape_regex_chars plain in
  Regexp.replace_all (Regexp.compile ~caseless:true pattern)
    ~f:(fun ~match_ ~groups:_ ~offset ~input ->
      let stop = offset + String.length match_ in
      if not (same_name match_ bracketed || same_name match_ plain) then match_
      else if String.starts_with ~prefix:"#[[" match_ || tag_ends_at input stop
         || (input.[stop] = '.' && tag_ends_at input (stop + 1))
      then replacement
      else match_)
    content

(* db-content/replace-tags-with-id-refs, without the final whole-content trim.
   Line-oriented callers use this to avoid stripping indentation inside blocks. *)
let replace_tags_with_id_refs_no_trim (content : string)
    (tags : (attr * value) list list) : string =
  List.fold_left
    (fun content tag ->
      match ref_map_uuid tag, ref_map_string tag "block/title" with
      | Some u, Some t -> replace_inline_tag content t (page_ref u)
      | _ -> content)
    content (sort_ref_maps tags)

(* db-content/replace-tags-with-id-refs *)
let replace_tags_with_id_refs (content : string) (tags : (attr * value) list list)
    : string =
  Unicode.trim (replace_tags_with_id_refs_no_trim content tags)

(* db-content/replace-tag-refs-with-page-refs — extracted-ref-map version
   for the import pipeline. *)
let replace_tag_refs_with_page_refs_maps (content : string)
    (tags : (attr * value) list list) : string =
  Unicode.trim
    (List.fold_left
       (fun content tag ->
         match ref_map_uuid tag with
         | Some u ->
             let id_ref = page_ref u in
             Common_util.replace_ignore_case content ("#" ^ id_ref) id_ref
             |> fun c -> Common_util.replace_ignore_case c ("#" ^ id_ref) id_ref
         | _ -> content)
       content
       (sort_ref_maps tags))

(* entity-plus/get-block-title — cljs (:block/title e) via
   lookup-kv-then-entity: journal pages get the formatted journal
   title; other db-graph blocks get [[uuid]] refs resolved to
   [[title]] via :block/refs. *)
let block_title (e : entity) : string option =
  let db = e.db in
  let db_based = Sqlite_util.db_based_graph db in
  if db_based && Ldb.is_journal e then
    match Ldb.int_value e "block/journal-day" with
    | Some day ->
        Some (Ldb.journal_title_of_day day (Ldb.journal_title_format db))
    | None -> Ldb.string_value e "block/title"
  else
    match Ldb.value e "block/title" with
    | Some (String s) when db_based ->
        let refs = Ldb.ref_ents e "block/refs" in
        if refs = [] then Some s else Some (id_ref_to_title_ref s refs)
    | Some (String s) -> Some s
    | _ -> None
