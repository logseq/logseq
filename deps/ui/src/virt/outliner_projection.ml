(* Logical rows exist independently of viewport mounting. Projection scopes
   identify interaction owners; they do not create nested viewport owners. *)

type section =
  { section_key : string
  ; repository : string option
  ; scope : string
  ; page : Model.page
  ; is_last : bool
  }

(* A zoomed page includes its own root. Split panes need not share the route. *)
let zoom_root (page : Model.page) =
  match page.page_uuid, page.page_blocks with
  | Some uuid, [root] when root.block_uuid = Some uuid -> Some uuid
  | _ -> None

type ancestor = { ancestor_block : Model.block; ancestor_scope : string }

(* Keep page identity here. A retained block row must not hold an old copy
   of the page's sibling list after a structural edit. *)
type block_row =
  { block : Model.block
  ; scope : string
  ; row_key : string
  ; header_key : string
  ; page_uuid : string option
  ; depth : int
  ; ancestors : ancestor list
  }

type row = Header of section | Block of block_row | Footer of section

let estimated_block_height = 28.

let estimated_block_height_for (block : Model.block) =
  let lines = ref 1 in
  String.iter (fun c -> if c = '\n' then incr lines) block.block_title;
  if !lines = 1 then estimated_block_height
  else Float.min 600. (24. *. float_of_int !lines +. 40.)

let estimated_heading_height = 106.

let estimated_row_height = function
  | Header _ -> estimated_heading_height
  | Footer _ -> estimated_block_height
  | Block row -> estimated_block_height_for row.block

let initial_viewport_stop height = if height > 0. then height else 500.

type projection_source =
  { source_scope : string
  ; source_blocks : Model.block list
  }

module Key_map = Map.Make (String)

type body_chunk = { id : int; entries : row array }

type indexed_row = { row : row; chunk : int option }

type projected_section =
  { section : section
  ; heading : row
  ; heading_key : string
  ; footer_key : string
  ; body : body_chunk list
  ; footer : row
  }

type t =
  { sections : projected_section list
  ; all_rows : row list Lazy.t
  ; row_count : int
  ; base_index : (string, indexed_row) Hashtbl.t
  ; index_changes : indexed_row option Key_map.t
  ; embedded_sources : projection_source list
  }

let rows projection = Lazy.force projection.all_rows

let indexed_row projection key =
  match Key_map.find_opt key projection.index_changes with
  | Some row -> row
  | None -> Hashtbl.find_opt projection.base_index key

let row_for_key projection key = Option.map (fun entry -> entry.row) (indexed_row projection key)
let contains projection key = Option.is_some (indexed_row projection key)

let make sections row_count base_index index_changes embedded_sources =
  let all_rows = lazy (
    List.fold_left (fun rows section ->
      let body = List.fold_right (fun chunk tail ->
        Array.fold_right List.cons chunk.entries tail) section.body (section.footer :: rows) in
      section.heading :: body) [] (List.rev sections)) in
  {sections; all_rows; row_count; base_index; index_changes; embedded_sources}

let scope_prefix scope = string_of_int (String.length scope) ^ ":" ^ scope ^ ":"
let scoped_key scope identity = scope_prefix scope ^ identity

let block_identity (block : Model.block) =
  match block.block_uuid, block.block_db_id with
  | Some uuid, _ -> uuid
  | None, Some id -> "db:" ^ string_of_int id
  | None, None -> invalid_arg "Projected block has no stable identity"

let repository_prefix section =
  let repository = match section.repository with None -> "0" | Some repo -> "1" ^ repo in
  scope_prefix repository

let repository_key section identity = repository_prefix section ^ identity

let header_key section =
  "header:" ^ repository_key section (scoped_key section.scope section.section_key)

let key = function
  | Header section -> header_key section
  | Footer section -> "footer:" ^ repository_key section (scoped_key section.scope section.section_key)
  | Block row -> row.row_key

let same_ancestors a b =
  a == b || List.equal (fun a b ->
    a.ancestor_scope = b.ancestor_scope && a.ancestor_block == b.ancestor_block)
    a b

let same_block_row a b =
  a == b || (
    a.block == b.block && a.scope = b.scope && a.depth = b.depth
    && a.row_key = b.row_key && a.header_key = b.header_key && a.page_uuid = b.page_uuid
    && same_ancestors a.ancestors b.ancestors)

let same_row a b = match a, b with
  | Block a, Block b -> same_block_row a b
  | Header a, Header b | Footer a, Footer b -> a.page == b.page && a.is_last = b.is_last
  | _ -> false

let embedded_scope ~scope block =
  "embed:" ^ scoped_key scope (block_identity block)

let displayed_block ~scope (block : Model.block) =
  match block.block_link with
  | Some _ -> embedded_scope ~scope block, Editor_state.rendered_block ~scope block
  | None -> scope, block

(* Domain paths include collapsed descendants. Ancestors are expansion
   metadata only; the viewport still retains exactly one projected row. *)
let find_path ~children_of ~scope ~uuid (sections : section list) =
  let requested_scope = scope in
  let rec blocks ~exact scope ancestors = function
    | [] -> None
    | (block : Model.block) :: rest ->
        let sibling_scope = scope in
        let scope, block = displayed_block ~scope block in
        let path = {ancestor_block = block; ancestor_scope = scope} :: ancestors in
        if block.block_uuid = Some uuid && (not exact || scope = requested_scope) then Some path
        else
          let children = children_of block in
          let child_scope = scope in
          (match blocks ~exact child_scope path children with
           | Some _ as found -> found
           | None -> blocks ~exact sibling_scope ancestors rest)
  in
  let preferred, others = List.partition (fun (section : section) -> section.scope = scope) sections in
  let in_sections ~exact = List.find_map (fun (section : section) ->
    blocks ~exact section.scope [] section.page.Model.page_blocks) in
  let search ~exact = match in_sections ~exact preferred with
    | Some _ as found -> found
    | None -> in_sections ~exact others in
  (* A preceding embed must not shadow the requested main/zoom occurrence
     in a later journal section. Fall back only when that scope has none. *)
  match search ~exact:true with Some _ as found -> found | None -> search ~exact:false

(* A window can skip a whole chunk by its height without visiting its rows.
   Its id stays stable across splices that fit in the same chunk. *)
let chunk_size = 64
let next_chunk_id = ref 0

let new_chunk entries =
  incr next_chunk_id;
  {id = !next_chunk_id; entries}

let chunk_body register reversed =
  let rec take count rows = function
    | [] -> rows, []
    | rest when count = 0 -> rows, rest
    | row :: rest -> take (count - 1) (row :: rows) rest
  in
  let rec pack chunks = function
    | [] -> chunks
    | remaining ->
        let rows, rest = take chunk_size [] remaining in
        let chunk = new_chunk (Array.of_list rows) in
        let id = Some chunk.id in
        Array.iter (fun row -> register {row; chunk = id}) chunk.entries;
        pack (chunk :: chunks) rest
  in
  pack [] reversed

let create_full ?previous ~expanded ~children_of (sections : section list) =
  let rows_by_key = Hashtbl.create (match previous with
    | Some projection -> projection.row_count
    | None -> 128) in
  let previous_row =
    match previous with
    | Some projection -> row_for_key projection
    | None -> fun _ -> None in
  let previous_rows = ref (match previous with Some projection -> rows projection | None -> []) in
  (* A local splice usually leaves the next occurrence where it was, or
     removes the one immediately before it. The index handles other edits. *)
  let take_previous matches =
    match !previous_rows with
    | row :: rest when matches row -> previous_rows := rest; Some row
    | _ :: row :: rest when matches row -> previous_rows := rest; Some row
    | _ -> None in
  let embedded_sources = ref [] in
  let register entry =
    let row_key = key entry.row in
    if Hashtbl.mem rows_by_key row_key then
      invalid_arg ("Duplicate projected occurrence: " ^ row_key);
    Hashtbl.add rows_by_key row_key entry
  in
  let project_boundary row =
    let row_key = key row in
    let previous = match take_previous (function
        | Block _ -> false
        | previous -> String.equal row_key (key previous)) with
      | Some _ as found -> found
      | None -> previous_row row_key in
    let row = match previous with
      | Some old when same_row old row -> old
      | _ -> row in
    register {row; chunk=None};
    row
  in
  let project_section (section : section) =
    let header_key = header_key section in
    let page_uuid = section.page.Model.page_uuid in
    let block_prefix = "block:" ^ repository_prefix section in
    let matches_row block scope depth ancestors row =
      row.block == block && row.depth = depth && row.scope = scope
      && row.header_key = header_key && row.page_uuid = page_uuid
      && same_ancestors row.ancestors ancestors in
    let rec blocks ~prefix ~scope ~depth ~ancestors reversed = function
      | [] -> reversed
      | (block : Model.block) :: rest ->
        let row_scope, row_prefix, block = match block.block_link with
          | Some _ ->
              let source_scope, displayed = displayed_block ~scope block in
              embedded_sources := {source_scope; source_blocks = [displayed]} :: !embedded_sources;
              let row_prefix = block_prefix ^ scope_prefix source_scope in
              source_scope, row_prefix, displayed
          | None -> scope, prefix, block in
        let row = match !previous_rows with
          | (Block row as previous) :: rest
            when matches_row block row_scope depth ancestors row ->
              previous_rows := rest;
              previous
          | _ :: (Block row as previous) :: rest
            when matches_row block row_scope depth ancestors row ->
              previous_rows := rest;
              previous
          | _ ->
              let row_key = row_prefix ^ block_identity block in
              let previous = match take_previous (function
                  | Block row -> String.equal row_key row.row_key | _ -> false) with
                | Some _ as found -> found
                | None -> previous_row row_key in
              match previous with
              | Some (Block previous as row)
                when matches_row block row_scope depth ancestors previous -> row
              | Some (Block previous) ->
                  Block {block; scope=row_scope; row_key=previous.row_key; header_key; page_uuid; depth; ancestors}
              | _ -> Block {block; scope=row_scope; row_key; header_key; page_uuid; depth; ancestors} in
        let reversed = row :: reversed in
        let reversed = match children_of block with
          | _ :: _ as children when expanded ~scope:row_scope block ->
            blocks ~prefix:row_prefix ~scope:row_scope ~depth:(depth + 1)
              ~ancestors:({ancestor_block = block; ancestor_scope = row_scope} :: ancestors)
              reversed children
          | _ -> reversed
        in
        blocks ~prefix ~scope ~depth ~ancestors reversed rest
    in
    let heading = project_boundary (Header section) in
    let prefix = block_prefix ^ scope_prefix section.scope in
    let body = chunk_body register (blocks ~prefix ~scope:section.scope
      ~depth:0 ~ancestors:[] [] section.page.Model.page_blocks) in
    let footer = project_boundary (Footer section) in
    {section; heading; heading_key=header_key; body; footer; footer_key=key footer}
  in
  let sections = List.map project_section sections in
  make sections (Hashtbl.length rows_by_key) rows_by_key Key_map.empty (List.rev !embedded_sources)

let same_section a b =
  a.section_key = b.section_key && a.repository = b.repository
  && a.scope = b.scope && a.is_last = b.is_last
  && a.page.Model.page_uuid = b.page.Model.page_uuid

let splice_root previous ~expanded ~children_of old_section (section : section) =
  let leaf (block : Model.block) = block.block_link = None && children_of block = [] in
  let insert kept cursor chunks row =
    match chunks with
    | [] ->
        let chunk = new_chunk [|row|] in
        List.rev (chunk :: kept), [{row; chunk=Some chunk.id}]
    | current :: rest ->
        let size = Array.length current.entries + 1 in
        let entry i =
          if i = cursor then row
          else current.entries.(if i < cursor then i else i - 1)
        in
        if size <= chunk_size * 2 then
          let chunk = {current with entries=Array.init size entry} in
          List.rev_append kept (chunk :: rest), [{row; chunk=Some chunk.id}]
        else
          let first = {current with entries=Array.init chunk_size entry} in
          let second = new_chunk (Array.init (size - chunk_size) (fun i -> entry (i + chunk_size))) in
          let second_id = Some second.id in
          let slots = Array.fold_right (fun row tail -> {row; chunk=second_id} :: tail) second.entries [] in
          let slots = if cursor < chunk_size then {row; chunk=Some first.id} :: slots else slots in
          List.rev_append kept (first :: second :: rest), slots
  in
  let delete kept cursor chunk rest =
    let size = Array.length chunk.entries - 1 in
    let rest =
      if size = 0 then rest
      else
        let entries = Array.init size (fun i -> chunk.entries.(if i < cursor then i else i + 1)) in
        {chunk with entries} :: rest
    in
    List.rev_append kept rest
  in
  (* A local indent or outdent preserves preorder. Reuse the index and
     measured chunks only if the visible keys and the remaining roots
     agree. Crossing a chunk boundary or an embed uses normal projection. *)
  let reparent kept cursor chunk rest old_roots new_roots =
    let scope = section.scope in
    let exception Reproject in
    let remaining = ref old_roots and pos = ref cursor and changes = ref [] in
    let rec visit depth ancestors (block : Model.block) =
      if block.block_link <> None || !pos = Array.length chunk.entries then raise Reproject;
      let old = match chunk.entries.(!pos) with
        | Block row when row.scope = scope && block_identity row.block = block_identity block -> row
        | _ -> raise Reproject in
      if old.depth = 0 then remaining := List.tl !remaining;
      let row = Block {old with block; depth; ancestors} in
      changes := {row; chunk=Some chunk.id} :: !changes;
      incr pos;
      match children_of block with
      | _ :: _ as children when expanded ~scope block ->
          List.iter (visit (depth + 1) ({ancestor_block=block; ancestor_scope=scope} :: ancestors)) children
      | _ -> ()
    in
    let rec roots = function
      | [] -> if !remaining <> [] then raise Reproject
      | fresh :: tail ->
          visit 0 [] fresh;
          match tail, !remaining with
          | [], [] -> ()
          | next :: _, old :: _ when next == old ->
              if not (tail == !remaining || List.equal ( == ) tail !remaining) then raise Reproject
          | _ -> roots tail
    in
    try
      roots new_roots;
      (* The old run must also end at a root boundary. *)
      let next = if !pos < Array.length chunk.entries then Some chunk.entries.(!pos)
        else Option.map (fun next -> next.entries.(0)) (List.nth_opt rest 0) in
      match next with
      | Some (Block {depth; _}) when depth <> 0 -> None
      | _ ->
          let entries = Array.copy chunk.entries in
          List.iteri (fun i slot -> entries.(!pos - i - 1) <- slot.row) !changes;
          Some (List.rev_append kept ({chunk with entries} :: rest), None, !changes, 0)
    with Reproject -> None
  in
  (* The unchanged Model suffix proves that the remaining rows can be
     shared. The cursor walks expanded descendants, even across chunks. *)
  let rec splice kept cursor chunks old_roots new_roots =
    match chunks with
    | chunk :: rest when cursor = Array.length chunk.entries && rest <> [] ->
        splice (chunk :: kept) 0 rest old_roots new_roots
    | _ ->
        match old_roots, new_roots, chunks with
        | old :: old_rest, fresh :: new_rest, chunk :: _
          when old == fresh && cursor < Array.length chunk.entries ->
            after_descendants kept (cursor + 1) chunks old_rest new_rest
        | _, block :: rest, _ when old_roots == rest && leaf block ->
            let row_key = "block:" ^ repository_key section (scoped_key section.scope (block_identity block)) in
            if contains previous row_key then invalid_arg ("Duplicate projected occurrence: " ^ row_key);
            let row = Block {block; scope=section.scope; row_key; header_key=old_section.heading_key;
              page_uuid=section.page.Model.page_uuid; depth=0; ancestors=[]} in
            let body, slots = insert kept cursor chunks row in
            Some (body, None, slots, 1)
        | block :: rest, _, chunk :: next
          when rest == new_roots && cursor < Array.length chunk.entries && leaf block ->
            (match chunk.entries.(cursor) with
             | Block row when row.depth = 0 && row.block == block ->
                 Some (delete kept cursor chunk next, Some row.row_key, [], -1)
             | _ -> None)
        | _ :: _, _ :: _, chunk :: rest ->
            reparent kept cursor chunk rest old_roots new_roots
        | _ -> None
  and after_descendants kept cursor chunks old_roots new_roots =
    match chunks with
    | chunk :: rest when cursor = Array.length chunk.entries && rest <> [] ->
        after_descendants (chunk :: kept) 0 rest old_roots new_roots
    | chunk :: _ when cursor < Array.length chunk.entries ->
        (match chunk.entries.(cursor) with
         | Block row when row.depth > 0 ->
             after_descendants kept (cursor + 1) chunks old_roots new_roots
         | _ -> splice kept cursor chunks old_roots new_roots)
    | _ -> splice kept cursor chunks old_roots new_roots
  in
  splice [] 0 old_section.body old_section.section.page.Model.page_blocks section.page.Model.page_blocks

(* Fold the bounded overlay into a new index without regenerating the
   projected rows or mutating an earlier snapshot. *)
let compact_index ?(threshold = 64) base_index index_changes =
  if Key_map.cardinal index_changes < threshold then base_index, index_changes
  else
    let index = Hashtbl.copy base_index in
    Key_map.iter (fun key -> function
      | Some row -> Hashtbl.replace index key row
      | None -> Hashtbl.remove index key) index_changes;
    index, Key_map.empty

let reuse_sections previous ~expanded ~children_of sections =
  let same_unchanged old fresh = same_section old.section fresh && old.section.page == fresh.page in
  let update index entry = Key_map.add (key entry.row) (Some entry) index in
  let rec unchanged old fresh = match old, fresh with
    | [], [] -> true
    | prior :: rest, section :: next -> same_unchanged prior section && unchanged rest next
    | _ -> false in
  let rec find kept old fresh = match old, fresh with
    | prior :: rest, section :: next when same_unchanged prior section ->
        find (prior :: kept) rest next
    | [prior], section :: (_ :: _ as appended)
      when prior.section.is_last && not section.is_last
           && prior.section.page == section.page
           && same_section {prior.section with is_last=false} section ->
        (* Pagination changes the old footer and adds new sections. Keep
           the measured body chunks for every journal already loaded. *)
        let added = create_full ~expanded ~children_of appended in
        let heading = Header section and footer = Footer section in
        let index = update (update previous.index_changes {row=heading; chunk=None})
          {row=footer; chunk=None} in
        let index = Hashtbl.fold (fun id entry index ->
          if contains previous id then invalid_arg ("Duplicate projected occurrence: " ^ id);
          Key_map.add id (Some entry) index) added.base_index index in
        let threshold = max 64 (Hashtbl.length previous.base_index / 4) in
        let base_index, index_changes = compact_index ~threshold previous.base_index index in
        Some (make (List.rev_append kept ({prior with section; heading; footer} :: added.sections))
          (previous.row_count + added.row_count) base_index index_changes
          (previous.embedded_sources @ added.embedded_sources))
    | prior :: rest, section :: next when same_section prior.section section && unchanged rest next ->
        Option.map (fun (body, removed, slots, count_change) ->
          let heading = Header section and footer = Footer section in
          let index_changes = match removed with
            | Some id when Hashtbl.mem previous.base_index id ->
                Key_map.add id None previous.index_changes
            | Some id -> Key_map.remove id previous.index_changes
            | None -> previous.index_changes in
          let index_changes = List.fold_left update index_changes slots
            |> fun index -> update (update index {row=heading; chunk=None}) {row=footer; chunk=None} in
          let base_index, index_changes = compact_index previous.base_index index_changes in
          make (List.rev_append kept ({prior with section; heading; body; footer} :: rest))
            (previous.row_count + count_change) base_index index_changes
            previous.embedded_sources)
          (splice_root previous ~expanded ~children_of prior section)
    | _ -> None
  in
  find [] previous.sections sections

(* Reuse requires the same expansion state and child resolver as the
   previous projection. The viewport checks its collapse signal. *)
let create ?previous ?(reuse_roots = false) ~expanded ~children_of sections =
  let reused = if reuse_roots then
      Option.bind previous (fun previous -> reuse_sections previous ~expanded ~children_of sections)
    else None in
  match reused with
  | Some projection -> projection
  | None -> create_full ?previous ~expanded ~children_of sections

let block_prefix ~scope ~collapsed ~height blocks =
  let rec prefix remaining visible = function
    | [] -> remaining, visible
    | _ when remaining <= 0. -> remaining, visible
    | block :: siblings ->
        let block = Editor_state.rendered_block ~scope block in
        let remaining = remaining -. estimated_block_height_for block in
        let visible = block :: visible in
        let remaining, visible =
          if collapsed block then remaining, visible
          else prefix remaining visible (Editor_state.children_of block) in
        prefix remaining visible siblings
  in
  let remaining, visible = prefix height [] blocks in
  List.rev visible, remaining

let page_prefix ?(collapsed = Editor_state.String_set.empty) ~height (page : Model.page) =
  let is_collapsed (b : Model.block) =
    b.Model.block_default_collapsed
    || Option.fold ~none:false
         ~some:(fun u -> Editor_state.String_set.mem u collapsed)
         b.Model.block_uuid
  in
  block_prefix ~scope:"main" ~collapsed:is_collapsed
    ~height:(height -. estimated_heading_height) page.page_blocks

let initial_page_window ?collapsed ~height page =
  let visible, remaining = page_prefix ?collapsed ~height:(initial_viewport_stop height) page in
  visible, remaining > 0.

let journal_min_height = 500.

(* Spend one viewport across the feed, including short days and their footers. *)
let initial_journal_window ~height pages =
  let rec take remaining rows footers = function
    | page :: rest when remaining > 0. ->
        let visible, left = page_prefix ~height:remaining page in
        let footers = if left > 0. then page :: footers else footers in
        take (min left (remaining -. journal_min_height))
          (List.rev_append visible rows) footers rest
    | _ -> List.rev rows, List.rev footers
  in
  take (initial_viewport_stop height) [] [] pages

(* Lookup runs for an explicit navigation intent, before DOM polling. Its
   index counts all logical rows, including section boundaries. *)
let find_block projection ~scope ~uuid =
  let rec find index = function
    | [] -> None
    | Block row :: _ when row.scope = scope && Model.block_has_uuid uuid row.block ->
        Some (index, row)
    | _ :: rest -> find (index + 1) rest
  in
  find 0 (rows projection)

let indexed_block projection section identity uuid =
  let row_key = "block:" ^ repository_key section.section identity in
  match row_for_key projection row_key with
  | Some (Block row) when row.header_key = section.heading_key
      && Model.block_has_uuid uuid row.block -> Some row
  | _ -> None

let key_for_uuid projection ~scope ~uuid =
  let identity = scoped_key scope uuid in
  List.find_map (fun section ->
    Option.map (fun row -> row.row_key) (indexed_block projection section identity uuid))
    projection.sections

(* Editing can originate in another surface. Preserve projection order when
   an embedded occurrence precedes the block in its ordinary section. *)
let first_block_for_uuid projection uuid =
  if projection.embedded_sources = [] then
    List.find_map (fun section ->
      indexed_block projection section (scoped_key section.section.scope uuid) uuid)
      projection.sections
  else
    List.find_map (fun section ->
      List.find_map (fun chunk ->
        Array.find_map (function
          | Block row when Model.block_has_uuid uuid row.block -> Some row
          | _ -> None) chunk.entries) section.body) projection.sections
