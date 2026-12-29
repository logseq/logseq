(* Read-only block selection and clipboard export for the inline Time Machine.
   The production selection pipeline is backed by live outliner entities; this
   parallel path keeps historical selection ordered by the rendered temporal
   tree and never resolves clipboard content through live block state. *)

module S = Editor_state

type context =
  { mutable version : int option
  ; mutable rich : bool
  ; mutable blocks : Model.block list
  ; mutable raw_blocks : Wire.t list
  ; mutable rows : string list
  }

let context =
  { version = None; rich = false; blocks = []; raw_blocks = []; rows = [] }

(* Registered by History_view to close the inline Time Machine panel on Escape
   without creating a dependency cycle from editor/ into pages/. *)
let escape_handler : (unit -> bool) ref = ref (fun () -> false)

let handle_escape () = !escape_handler ()

let uuid_chars_at value start =
  let len = String.length value in
  start + 39 < len
  && value.[start] = '['
  && value.[start + 1] = '['
  && value.[start + 38] = ']'
  && value.[start + 39] = ']'

let extract_uuid_refs title =
  let len = String.length title in
  let rec scan index acc =
    if index + 39 >= len then List.rev acc
    else if uuid_chars_at title index then
      let uuid = String.sub title (index + 2) 36 in
      if Wire.is_uuid_string uuid then scan (index + 40) (uuid :: acc)
      else scan (index + 1) acc
    else scan (index + 1) acc
  in
  scan 0 []

let tag_char c =
  (c >= 'a' && c <= 'z')
  || (c >= 'A' && c <= 'Z')
  || (c >= '0' && c <= '9')
  || List.mem c [ '-'; '_'; '/'; '?'; '&'; '='; '.' ]

let trim_tag_stop value length =
  let rec trim index =
    if index > 0 && List.mem value.[index - 1] [ '.'; '?'; '!'; ','; ';' ]
    then trim (index - 1)
    else index
  in
  trim length

let extract_name_refs title =
  let len = String.length title in
  let rec scan index acc =
    if index >= len then List.rev acc
    else if title.[index] = '#' && index + 1 < len
            && title.[index + 1] <> '[' && tag_char title.[index + 1]
    then
      let rec stop position =
        if position < len && tag_char title.[position] then stop (position + 1)
        else position
      in
      let stop = stop (index + 1) in
      let raw = String.sub title (index + 1) (stop - index - 1) in
      let length = trim_tag_stop raw (String.length raw) in
      if length = 0 then scan stop acc
      else scan stop (String.sub raw 0 length :: acc)
    else if Str_util.starts_at title index "[["
            && not (uuid_chars_at title index)
    then
      match Str_util.index_from title (index + 2) "]]" with
      | Some close when close > index + 2 ->
          let name = String.trim (String.sub title (index + 2) (close - index - 2)) in
          scan (close + 2) (if name = "" then acc else name :: acc)
      | _ -> scan (index + 1) acc
    else scan (index + 1) acc
  in
  scan 0 []

let prime_placeholder_title title =
  List.iter Render_inline.prime_temporal_ref_placeholder (extract_uuid_refs title);
  List.iter Render_inline.prime_temporal_name_placeholder (extract_name_refs title)

let rec prime_placeholder_block (block : Model.block) =
  (match block.Model.block_uuid with
   | Some uuid -> Render_inline.prime_temporal_owner uuid
   | None -> ());
  prime_placeholder_title block.Model.block_title;
  List.iter prime_placeholder_block block.Model.block_children

let wire_children wire =
  match Wire.get wire "block/children" with
  | Some children -> Wire.elems children
  | None -> []

let rec prime_raw_ref_metadata wire =
  (match Wire.get wire "block/title" with
   | Some (Wire.String title) -> prime_placeholder_title title
   | _ -> ());
  (match Wire.get wire "block/refs" with
   | Some refs ->
       List.iter
         (fun ref_wire ->
           match Wire.get ref_wire "block/uuid" with
           | Some (Wire.Uuid uuid) | Some (Wire.String uuid) ->
               Render_inline.prime_temporal_ref_meta uuid ref_wire
           | _ -> ())
         (Wire.elems refs)
   | None -> ());
  List.iter prime_raw_ref_metadata (wire_children wire)

let prime_temporal_metadata ~rich raw_blocks blocks =
  Render_inline.clear_temporal_ref_metas ();
  if rich then begin
    List.iter prime_raw_ref_metadata raw_blocks;
    (* Ref summaries can be absent for legacy rows. Placeholder entries keep
       those preview-quality cases from falling through to live pulls. *)
    List.iter prime_placeholder_block blocks
  end
  else List.iter prime_placeholder_block blocks

let down = ref false
let dragged = ref false
let anchor = ref None

let closest sel target =
  match target with Some el -> el.Ui_services.closest sel | None -> None

let in_history target = closest "[data-history-selection]" target <> None

let interactive target =
  closest
    ".block-editor,.block-control-wrap,.ui-fenced-code-editor,button,input,textarea,select,a,[contenteditable],[data-keep-selection]"
    target
  <> None

let copy_source_sync = ref (fun () -> ())

let schedule_copy_source_sync () =
  Ui_services.timers_later ~ms:0 (fun () -> !copy_source_sync ())

let clear_selection () =
  if S.selection_scope () = "history" then begin
    S.set (fun st ->
        { st with
          S.selected = S.String_set.empty
        ; anchor = None
        ; action_bar = false
        ; selected_footer = None
        ; selection_scope = "history" });
    schedule_copy_source_sync ()
  end

let reset () =
  down := false;
  dragged := false;
  anchor := None;
  context.version <- None;
  context.rich <- false;
  context.blocks <- [];
  context.raw_blocks <- [];
  context.rows <- [];
  Render_inline.clear_temporal_ref_metas ();
  clear_selection ();
  if S.selection_scope () = "history" then
    S.set (fun st -> { st with S.selection_scope = "main" })

let set_context ~version ~rich ?raw_blocks blocks =
  if context.version <> Some version then clear_selection ();
  context.version <- Some version;
  context.rich <- rich;
  context.blocks <- blocks;
  context.raw_blocks <- (match raw_blocks with Some rows -> rows | None -> []);
  prime_temporal_metadata ~rich context.raw_blocks blocks

let set_rows rows = context.rows <- rows

let index_of rows uuid =
  let rec loop index = function
    | [] -> -1
    | row :: _ when row = uuid -> index
    | _ :: rest -> loop (index + 1) rest
  in
  loop 0 rows

let range_between first last =
  let rows = context.rows in
  let a = index_of rows first and b = index_of rows last in
  if a < 0 || b < 0 then []
  else
    let lo = min a b and hi = max a b in
    List.filteri (fun index _ -> index >= lo && index <= hi) rows

let set_selected selected ~next_anchor =
  S.set (fun st ->
      { st with
        S.selection_scope = "history"
      ; selected = S.String_set.of_list selected
      ; anchor = next_anchor
      ; action_bar = false
      ; selected_footer = None });
  schedule_copy_source_sync ()

let select_single uuid =
  set_selected [ uuid ] ~next_anchor:(Some uuid);
  anchor := Some uuid

let modifier_select (ev : Ui_services.ev) uuid =
  let shift = ev.Ui_services.shift in
  let meta = ev.Ui_services.meta || ev.Ui_services.ctrl in
  if not (shift || meta) then false
  else begin
    (if shift && meta then
       match !anchor with
       | Some first ->
           let range = range_between first uuid in
           let current = S.selected () in
           let selected =
             List.fold_left (fun acc uuid -> S.String_set.add uuid acc) current range
           in
           S.set (fun st ->
               { st with
                 S.selection_scope = "history"
               ; selected
               ; anchor = !anchor
               ; action_bar = false
               ; selected_footer = None });
           schedule_copy_source_sync ()
       | None -> select_single uuid
     else if meta then begin
       let selected_now = S.selected () in
       let adding = not (S.String_set.mem uuid selected_now) in
       S.set (fun st ->
           let selected =
             if S.String_set.mem uuid st.S.selected then S.String_set.remove uuid st.S.selected
             else S.String_set.add uuid st.S.selected
           in
           { st with
             S.selection_scope = "history"
           ; selected
           ; anchor = (if S.String_set.is_empty selected then None else Some uuid)
           ; action_bar = false
           ; selected_footer = None });
       schedule_copy_source_sync ();
       if adding then anchor := Some uuid
     end
     else
       match !anchor with
       | Some first ->
           let range = range_between first uuid in
           if range = [] then select_single uuid
           else set_selected range ~next_anchor:(Some first)
       | None -> select_single uuid);
    ev.Ui_services.prevent_default ();
    true
  end

let pointerdown (ev : Ui_services.ev) =
  down := false;
  dragged := false;
  if ev.Ui_services.buttons <> 1 || not (in_history ev.Ui_services.target) then false
  else if interactive ev.Ui_services.target then true
  else
    match closest ".ls-block" ev.Ui_services.target with
    | Some block_el -> (
        match block_el.Ui_services.attr "data-blockid" with
        | Some uuid when uuid <> "" ->
            if not (modifier_select ev uuid) then select_single uuid;
            down := true;
            true
        | _ -> true)
    | None -> true

let pointermove (ev : Ui_services.ev) =
  if ev.Ui_services.buttons land 1 = 0 then begin
    down := false;
    false
  end
  else if not !down then in_history ev.Ui_services.target
  else begin
    (match !anchor, closest ".ls-block" ev.Ui_services.target with
     | Some first, Some block_el -> (
         match block_el.Ui_services.attr "data-blockid" with
         | Some uuid when uuid <> first || !dragged ->
             let range = range_between first uuid in
             if range <> [] then begin
               if List.length range > 1 then begin
                 dragged := true;
                 ev.Ui_services.prevent_default ()
               end;
               set_selected range ~next_anchor:(Some first)
             end
         | _ -> ())
     | _ -> ());
    true
  end

let pointerup () =
  let active = !down in
  down := false;
  dragged := false;
  active

let rec path_to uuid blocks =
  match blocks with
  | [] -> None
  | block :: rest -> (
      if block.Model.block_uuid = Some uuid then Some []
      else
        match path_to uuid block.Model.block_children with
        | Some path -> Some (block :: path)
        | None -> path_to uuid rest)

let find_block uuid blocks =
  match path_to uuid blocks with
  | None -> None
  | Some _ -> (
      let rec find items =
        match items with
        | [] -> None
        | block :: rest ->
            if block.Model.block_uuid = Some uuid then Some block
            else
              match find block.Model.block_children with
              | Some _ as found -> found
              | None -> find rest
      in
      find blocks)

let has_selected_ancestor selected uuid =
  match path_to uuid context.blocks with
  | None -> false
  | Some ancestors ->
      List.exists
        (fun block ->
          match block.Model.block_uuid with
          | Some ancestor -> S.String_set.mem ancestor selected
          | None -> false)
        ancestors

let ordered_selection selected =
  List.filter (fun uuid -> S.String_set.mem uuid selected) context.rows

let selected_root_blocks () =
  let selected = S.selected () in
  ordered_selection selected
  |> List.filter (fun uuid -> not (has_selected_ancestor selected uuid))
  |> List.filter_map (fun uuid -> find_block uuid context.blocks)

let indent depth = String.make depth '\t'

let append_markdown_title buffer depth title =
  Buffer.add_string buffer (indent depth);
  Buffer.add_string buffer "- ";
  match String.split_on_char '\n' title with
  | [] -> Buffer.add_char buffer '\n'
  | first :: rest ->
      Buffer.add_string buffer first;
      Buffer.add_char buffer '\n';
      List.iter
        (fun line ->
          Buffer.add_string buffer (indent depth);
          Buffer.add_string buffer "  ";
          Buffer.add_string buffer line;
          Buffer.add_char buffer '\n')
        rest

let markdown_of_blocks roots =
  let buffer = Buffer.create 1024 in
  let rec walk depth block =
    append_markdown_title buffer depth block.Model.block_title;
    List.iter (walk (depth + 1)) block.Model.block_children
  in
  List.iter (walk 0) roots;
  let text = Buffer.contents buffer in
  if String.length text > 0 && text.[String.length text - 1] = '\n' then
    String.sub text 0 (String.length text - 1)
  else text

let selected_markdown () =
  if S.selection_scope () = "history" && not (S.String_set.is_empty (S.selected ()))
  then markdown_of_blocks (selected_root_blocks ())
  else ""

let escape_html value =
  let buffer = Buffer.create (String.length value) in
  String.iter
    (function
      | '&' -> Buffer.add_string buffer "&amp;"
      | '<' -> Buffer.add_string buffer "&lt;"
      | '>' -> Buffer.add_string buffer "&gt;"
      | '"' -> Buffer.add_string buffer "&quot;"
      | c -> Buffer.add_char buffer c)
    value;
  Buffer.contents buffer

let html_of_blocks roots =
  let buffer = Buffer.create 1024 in
  let rec walk block =
    Buffer.add_string buffer "<li>";
    Buffer.add_string buffer (escape_html block.Model.block_title);
    (match block.Model.block_children with
     | [] -> ()
     | children ->
         Buffer.add_string buffer "<ul>";
         List.iter walk children;
         Buffer.add_string buffer "</ul>");
    Buffer.add_string buffer "</li>"
  in
  Buffer.add_string buffer "<ul>";
  List.iter walk roots;
  Buffer.add_string buffer "</ul>";
  Buffer.contents buffer

let raw_children wire =
  match Wire.get wire "block/children" with
  | Some children -> Wire.elems children
  | None -> []

let clipboard_ref_value key value =
  if key = "block/parent" || key = "block/page" then
    match Wire.get value "block/uuid" with
    | Some (Wire.Uuid _ as uuid) -> Wire.Array [ Wire.kw "block/uuid"; uuid ]
    | _ -> value
  else value

let sanitize_raw_block wire =
  match wire with
  | Wire.Map attrs ->
      Wire.Map
        (List.filter_map
           (fun (key, value) ->
             match key with
             | Wire.Keyword name
               when name = "db/id" || name = "block/children" || name = "block/level"
                    || String.starts_with ~prefix:"logseq.temporal/" name ->
                 None
             | Wire.Keyword name -> Some (key, clipboard_ref_value name value)
             | _ -> Some (key, value))
           attrs)
  | _ -> wire

let flatten_raw_block wire acc =
  let rec loop wire acc =
    let acc = sanitize_raw_block wire :: acc in
    List.fold_left (fun acc child -> loop child acc) acc (raw_children wire)
  in
  loop wire acc

let rec find_raw uuid wires =
  match wires with
  | [] -> None
  | wire :: rest -> (
      match Wire.get wire "block/uuid" with
      | Some (Wire.Uuid value) | Some (Wire.String value) when value = uuid -> Some wire
      | _ -> (
          match find_raw uuid (raw_children wire) with
          | Some _ as found -> found
          | None -> find_raw uuid rest))

let raw_selected_blocks roots =
  if not context.rich then []
  else
    roots
    |> List.filter_map (fun block ->
           match block.Model.block_uuid with
           | Some uuid -> find_raw uuid context.raw_blocks
           | None -> None)
    |> List.concat_map (fun wire -> List.rev (flatten_raw_block wire []))

let write_task task =
  ignore
    (Ui_task.catch task (fun error ->
         Ui_services.log_error ("history clipboard write failed", error);
         Ui_task.reject error))

let copy_selected () =
  if S.selection_scope () <> "history" || S.String_set.is_empty (S.selected ()) then false
  else
    let roots = selected_root_blocks () in
    if roots = [] then false
    else begin
      let text = markdown_of_blocks roots in
      let html = html_of_blocks roots in
      let raw = raw_selected_blocks roots in
      (if raw = [] then write_task (Ui_services.clipboard_write_text text)
       else
         let content =
           { Ui_services.text
           ; html
           ; logseq = Editor_actions.encode_block_clipboard ~repo:(Runtime.repo ()) ~cut:false raw
           }
         in
         write_task (Ui_services.clipboard_write_blocks ~cut:false (Ui_task.resolve content)));
      true
    end

let copy_selection (ev : Ui_services.ev) =
  if copy_selected () then begin
    ev.Ui_services.prevent_default ();
    true
  end
  else false

let cut_selection (ev : Ui_services.ev) =
  if S.selection_scope () = "history" && not (S.String_set.is_empty (S.selected ())) then begin
    ev.Ui_services.prevent_default ();
    true
  end
  else false

let active_selection () =
  S.selection_scope () = "history" && not (S.String_set.is_empty (S.selected ()))

let () =
  copy_source_sync :=
    (fun () ->
      if active_selection () then begin
        (match Ui_services.dom_query "[data-history-copy-button]" with
         | Some button -> button.Ui_services.focus ()
         | None -> ());
        match Ui_services.dom_query "[data-history-copy-source]" with
        | Some source -> Ui_services.dom_select_contents source
        | None -> ()
      end
      else Ui_services.dom_clear_text_selection ())
