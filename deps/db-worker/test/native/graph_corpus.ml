type profile =
  | Basic
  | Rich
  | Unicode
  | Org
  | Legacy
  | Malformed
  | Stress

type config =
  { seed : int
  ; scale : int
  ; profile : profile
  }

type reference_kind =
  | Page_ref
  | Block_ref
  | Tag_ref
  | Embed_page_ref
  | Embed_block_ref
  | Asset_ref

type reference_relation =
  | Direct_ref
  | Forward_ref
  | Cyclic_ref
  | Missing_ref

type reference =
  { kind : reference_kind
  ; relation : reference_relation
  ; target : string
  ; exists : bool
  ; syntax : string
  ; role : string
  }

type block =
  { id : string
  ; uuid : string option
  ; uuid_declared : bool
  ; parent_id : string option
  ; order : int
  ; depth : int
  ; source_title : string
  ; properties : (string * string) list
  ; references : reference list
  }

type page =
  { index : int
  ; title : string
  ; file : string
  ; format : string
  ; journal : bool
  ; journal_day : int option
  ; aliases : string list
  ; properties : (string * string) list
  ; references : reference list
  ; blocks : block list
  }

type auxiliary_file =
  { path : string
  ; content : string
  ; kind : string
  ; import_expectation : string
  }

type graph =
  { config : config
  ; pages : page list
  ; auxiliary_files : auxiliary_file list
  }

let graph_pages g = g.pages
let page_is_journal p = p.journal
let page_title p = p.title
let page_journal_day p = p.journal_day
let page_blocks p = p.blocks

let graph_block_count g =
  List.fold_left (fun acc p -> acc + List.length p.blocks) 0 g.pages

let config ~seed ~scale ~profile =
  if scale < 0 || scale > 50000 then
    invalid_arg
      (Printf.sprintf "graph corpus scale must be between 0 and 50000, got %d" scale);
  { seed; scale; profile }

let profile_to_string = function
  | Basic -> "basic"
  | Rich -> "rich"
  | Unicode -> "unicode"
  | Org -> "org"
  | Legacy -> "legacy"
  | Malformed -> "malformed"
  | Stress -> "stress"

let profile_of_string = function
  | "basic" -> Some Basic
  | "rich" -> Some Rich
  | "unicode" -> Some Unicode
  | "org" -> Some Org
  | "legacy" -> Some Legacy
  | "malformed" -> Some Malformed
  | "stress" -> Some Stress
  | _ -> None

let mask32 = 0xffffffff

let xorshift32 x =
  let x = x lxor ((x lsl 13) land mask32) in
  let x = x lxor (x lsr 17) in
  let x = x lxor ((x lsl 5) land mask32) in
  x land mask32

let random_at seed domain index n =
  if n <= 0 then invalid_arg "random_at requires a positive bound";
  let domain_seed = (domain * 1000003) + index + 20260222 in
  let x = (seed * 1664525) + (domain_seed * 1013904223) + 747796405 in
  let x = xorshift32 x in
  let x = xorshift32 x in
  let x = xorshift32 x in
  x mod n

let uuid_of page_index block_index =
  Printf.sprintf "%08x-0000-4000-8000-%012x"
    (page_index land mask32)
    (((page_index * 104729) + block_index + 1) land 0xffffffffffff)

let missing_uuid n =
  Printf.sprintf "d0000000-0000-4000-8000-%012x" (n land 0xffffffffffff)

let replace_all s pattern replacement =
  let pattern_len = String.length pattern in
  if pattern_len = 0 then s
  else begin
    let buf = Buffer.create (String.length s) in
    let rec loop pos =
      let len = String.length s in
      let rec find i =
        if i + pattern_len > len then None
        else if String.sub s i pattern_len = pattern then Some i
        else find (i + 1)
      in
      match find pos with
      | None ->
          if pos < len then Buffer.add_substring buf s pos (len - pos)
      | Some found ->
          Buffer.add_substring buf s pos (found - pos);
          Buffer.add_string buf replacement;
          loop (found + pattern_len)
    in
    loop 0;
    Buffer.contents buf
  end

let filename_format cfg =
  match cfg.profile with
  | Legacy when cfg.seed mod 2 = 0 -> "legacy"
  | _ -> "triple-lowbar"

let journal_title_format cfg =
  let formats = [| "yyyy_MM_dd"; "MMM do, yyyy"; "EEE, dd.MM.yyyy" |] in
  match cfg.profile with
  | Basic | Stress -> "yyyy_MM_dd"
  | _ -> formats.(abs cfg.seed mod Array.length formats)

let encode_page_file cfg title ext =
  let body =
    if filename_format cfg = "triple-lowbar" then replace_all title "/" "___"
    else replace_all title "/" "."
  in
  "pages/" ^ body ^ ext

let collision_namespace_title = "Corpus/Collision/Leaf"

let collides_in_namespace cfg index =
  match cfg.profile with
  | Rich | Unicode | Org | Legacy | Malformed -> index = 7 || index = 8
  | Basic | Stress -> false

let regular_page_title cfg index =
  match cfg.profile with
  | _ when collides_in_namespace cfg index -> collision_namespace_title
  | Unicode when index mod 9 = 4 ->
      Printf.sprintf "语料 页面 %05d 中文" index
  | Unicode when index mod 9 = 8 ->
      Printf.sprintf "Corpus emoji %05d 😀%s" index (Db_test_util.unicode_sample "family")
  | (Rich | Unicode | Org | Legacy | Malformed) when index mod 17 = 7 ->
      Printf.sprintf "Corpus/Namespace %02d/Leaf %05d" (index mod 23) index
  | _ -> Printf.sprintf "Corpus Page %05d" index

let regular_page_file cfg index =
  let ext =
    match cfg.profile with
    | Org when index mod 5 = 2 -> ".org"
    | _ -> ".md"
  in
  if collides_in_namespace cfg index && index = 8 then
    if filename_format cfg = "triple-lowbar" then
      "pages/Corpus%2FCollision%2FLeaf" ^ ext
    else "pages/Corpus%2FCollision%2FLeaf" ^ ext
  else encode_page_file cfg (regular_page_title cfg index) ext

let journal_count cfg =
  match cfg.profile with
  | Stress -> max 1 (min 32 ((cfg.scale / 1000) + 1))
  | _ -> 3

let journal_days =
  [| 20260105; 20260106; 20260228; 20260301; 20260430; 20260501; 20261224; 20261231
   ; 20260101; 20260227; 20260302; 20260429; 20260502; 20261223; 20261230; 20260102
   ; 20260225; 20260303; 20260428; 20260503; 20261222; 20261229; 20260103; 20260224
   ; 20260304; 20260427; 20260504; 20261221; 20261228; 20260104; 20260223; 20260305 |]

let journal_title cfg day =
  Gp_exporter.int_to_journal_title day (journal_title_format cfg)

let journal_file cfg journal_index day =
  let ext =
    match cfg.profile with
    | Basic | Stress | Malformed -> ".md"
    | Rich | Unicode | Legacy ->
        if journal_index mod 3 = 1 then ".markdown"
        else if journal_index mod 3 = 2 then ".org"
        else ".md"
    | Org ->
        if journal_index mod 3 = 2 then ".markdown"
        else if journal_index mod 3 = 1 then ".org"
        else ".md"
  in
  Printf.sprintf "journals/%04d_%02d_%02d%s"
    (day / 10000) ((day / 100) mod 100) (day mod 100) ext

let document_count cfg = cfg.scale + journal_count cfg

let empty_page cfg page_index =
  match cfg.profile with
  | Rich | Unicode | Org | Legacy -> page_index = 6 && cfg.scale > 6
  | Basic | Malformed | Stress -> false

let block_count cfg page_index =
  match cfg.profile with
  | _ when empty_page cfg page_index -> 0
  | Stress -> 2 + random_at cfg.seed 11 page_index 3
  | Malformed when page_index = 0 -> 2000
  | Rich | Unicode | Org | Legacy | Malformed ->
      3 + random_at cfg.seed 11 page_index 6
  | Basic -> 3 + random_at cfg.seed 11 page_index 4

let page_title_at cfg document_index =
  if document_index < cfg.scale then regular_page_title cfg document_index
  else
    let journal_index = document_index - cfg.scale in
    journal_title cfg journal_days.(journal_index mod Array.length journal_days)

let block_uuid_for _cfg page_index block_index = uuid_of page_index block_index

let uuid_declared_for cfg page_index block_index =
  match cfg.profile with
  | Malformed when page_index = 0 && block_index mod 29 = 7 -> false
  | _ -> true

let reference_text kind relation target exists syntax role =
  { kind; relation; target; exists; syntax; role }

let tag_reference tag exists relation role =
  let syntax =
    if String.contains tag ' ' then "#[[" ^ tag ^ "]]" else "#" ^ tag
  in
  reference_text Tag_ref relation tag exists syntax role

let tag_name cfg key =
  match cfg.profile with
  | Unicode ->
      [| "语料标签"; "混合 mixed 标签"; "表情😀"; ("家族" ^ (Db_test_util.unicode_sample "family")); "corpus multi tag" |].(
        random_at cfg.seed 135 key 5)
  | _ ->
      if random_at cfg.seed 135 key 4 = 0 then "corpus multi tag"
      else Printf.sprintf "corpus-tag-%d" (random_at cfg.seed 136 key 17)

let reference_page_with_blocks cfg key domain =
  if cfg.scale <= 0 then None
  else begin
    let first = random_at cfg.seed domain key cfg.scale in
    let target =
      if block_count cfg first = 0 && cfg.scale > 1 then (first + 1) mod cfg.scale
      else first
    in
    if block_count cfg target = 0 then None else Some target
  end

let asset_link_syntax format label target =
  if format = "org" then Printf.sprintf "[[../%s][%s]]" target label
  else Printf.sprintf "[%s](../%s)" label target

let choose_reference cfg format page_index block_index salt =
  let selector =
    match cfg.profile with
    | Basic | Stress ->
        random_at cfg.seed (100 + salt) ((page_index * 4099) + block_index) 8
    | _ ->
        random_at cfg.seed (100 + salt) ((page_index * 4099) + block_index) 14
  in
  let key = (page_index * 4099) + block_index + salt in
  match selector with
  | 0 ->
      let target_index, exists =
        if page_index + 1 < cfg.scale then (page_index + 1, true)
        else (cfg.scale + 1000 + random_at cfg.seed 130 key 50, false)
      in
      let target =
        if exists then page_title_at cfg target_index
        else Printf.sprintf "Corpus Future Missing %05d" target_index
      in
      reference_text Page_ref Forward_ref target exists
        ("[[" ^ target ^ "]]") "inline"
  | 1 ->
      if cfg.scale > 1 then begin
        let target_index = (page_index + cfg.scale - 1) mod cfg.scale in
        let target = page_title_at cfg target_index in
        reference_text Page_ref Cyclic_ref target true
          ("[[" ^ target ^ "]]") "inline"
      end
      else
        reference_text Page_ref Cyclic_ref "Corpus Cyclic Missing" false
          "[[Corpus Cyclic Missing]]" "inline"
  | 2 ->
      let target =
        Printf.sprintf "Corpus Missing %05d" (random_at cfg.seed 131 key 5000)
      in
      reference_text Page_ref Missing_ref target false
        ("[[" ^ target ^ "]]") "inline"
  | 3 | 4 ->
      if cfg.scale > 0 then begin
        let target_index = random_at cfg.seed 132 key cfg.scale in
        let target = page_title_at cfg target_index in
        reference_text Page_ref Direct_ref target true
          ("[[" ^ target ^ "]]") "inline"
      end
      else
        reference_text Page_ref Direct_ref "Corpus Empty Graph" false
          "[[Corpus Empty Graph]]" "inline"
  | 5 ->
      (match reference_page_with_blocks cfg key 133 with
       | Some target_page ->
           let count = block_count cfg target_page in
           let target_block = random_at cfg.seed 134 key count in
           let target = block_uuid_for cfg target_page target_block in
           let exists = uuid_declared_for cfg target_page target_block in
           reference_text Block_ref (if exists then Direct_ref else Missing_ref) target exists
             ("((" ^ target ^ "))") "inline"
       | None ->
           let target = missing_uuid key in
           reference_text Block_ref Missing_ref target false
             ("((" ^ target ^ "))") "inline")
  | 6 ->
      let target = missing_uuid key in
      reference_text Block_ref Missing_ref target false
        ("((" ^ target ^ "))") "inline"
  | 7 -> tag_reference (tag_name cfg key) false Direct_ref "inline"
  | 8 ->
      if cfg.scale > 0 then begin
        let target_index = random_at cfg.seed 137 key cfg.scale in
        let target = page_title_at cfg target_index in
        reference_text Embed_page_ref Direct_ref target true
          ("{{embed [[" ^ target ^ "]]}}") "inline"
      end
      else
        reference_text Embed_page_ref Missing_ref "Corpus Missing Embed" false
          "{{embed [[Corpus Missing Embed]]}}" "inline"
  | 9 ->
      let target = missing_uuid (key + 91) in
      reference_text Embed_block_ref Missing_ref target false
        ("{{embed ((" ^ target ^ "))}}") "inline"
  | 10 ->
      let target_block_data =
        match reference_page_with_blocks cfg key 138 with
        | Some page ->
            let block = random_at cfg.seed 139 key (block_count cfg page) in
            Some (page, block)
        | None -> None
      in
      let target =
        match target_block_data with
        | Some (page, block) -> block_uuid_for cfg page block
        | None -> missing_uuid (key + 92)
      in
      let exists =
        match target_block_data with
        | Some (page, block) -> uuid_declared_for cfg page block
        | None -> false
      in
      reference_text Embed_block_ref (if exists then Direct_ref else Missing_ref) target exists
        ("{{embed ((" ^ target ^ "))}}") "inline"
  | 11 ->
      let n = 1 + random_at cfg.seed 140 key 3 in
      let target = Printf.sprintf "assets/corpus-image-%d.png" n in
      reference_text Asset_ref Direct_ref target true
        (asset_link_syntax format "asset" target) "inline"
  | 12 ->
      let target = Printf.sprintf "assets/missing-%d.pdf" (random_at cfg.seed 141 key 20) in
      reference_text Asset_ref Missing_ref target false
        (asset_link_syntax format "missing pdf" target) "inline"
  | _ ->
      let tag = Printf.sprintf "corpus/missing-tag-%d" (random_at cfg.seed 142 key 20) in
      tag_reference tag false Missing_ref "inline"

let unicode_text page_index block_index =
  let texts =
    [| "中文内容"
     ; "mixed 中文 and English"
     ; "العربية mixed"
     ; "日本語テキスト"
     ; "emoji 😀"
     ; "family " ^ (Db_test_util.unicode_sample "family") ^ " flag " ^ (Db_test_util.unicode_sample "us_flag")
     ; "combining " ^ (Db_test_util.unicode_sample "e_nfd") ^ " marks" |]
  in
  texts.((page_index + block_index) mod Array.length texts)

let repeated_text unit count =
  let buf = Buffer.create (String.length unit * count) in
  for _ = 1 to count do Buffer.add_string buf unit done;
  Buffer.contents buf

let base_title cfg page_index block_index =
  let base = Printf.sprintf "corpus block %05d-%03d" page_index block_index in
  let base =
    match cfg.profile with
    | Unicode -> base ^ " " ^ unicode_text page_index block_index
    | _ -> base
  in
  match cfg.profile with
  | Malformed when page_index = 1 && block_index = 0 ->
      base ^ " " ^ repeated_text "x" 20000
  | Rich | Legacy when page_index = 1 && block_index = 0 ->
      base ^ " " ^ repeated_text "very-long-line " 500
  | Unicode when page_index = 1 && block_index = 0 ->
      base ^ " " ^ repeated_text ((Db_test_util.unicode_sample "chinese_grin") ^ (Db_test_util.unicode_sample "family") ^ " ") 600
  | _ -> base

let marker_at cfg page_index block_index =
  let markers =
    match cfg.profile with
    | Basic | Stress -> [| ""; "TODO"; "DONE" |]
    | _ -> [| ""; "TODO"; "DONE"; "LATER"; "NOW"; "DOING"; "WAITING"; "IN-PROGRESS" |]
  in
  markers.(random_at cfg.seed 200 ((page_index * 4099) + block_index) (Array.length markers))

let temporal_lines cfg page_index block_index property_indent =
  if cfg.profile = Basic || cfg.profile = Stress then ""
  else
    match random_at cfg.seed 210 ((page_index * 4099) + block_index) 8 with
    | 0 -> property_indent ^ "SCHEDULED: <2026-01-05 Mon 08:30 .+1w>\n"
    | 1 -> property_indent ^ "DEADLINE: <2026-01-09 Fri +2d>\n"
    | 2 ->
        property_indent ^ "DEADLINE: <2026-01-10 Sat>\n"
        ^ property_indent ^ "SCHEDULED: <2026-01-07 Wed .+1m>\n"
    | _ -> ""

let extra_content cfg page_index block_index property_indent =
  match cfg.profile with
  | Basic | Stress -> ""
  | _ ->
      match random_at cfg.seed 220 ((page_index * 4099) + block_index) 12 with
      | 0 ->
          property_indent ^ "```clojure\n" ^ property_indent ^ "(def corpus-"
          ^ string_of_int block_index ^ " " ^ string_of_int page_index ^ ")\n"
          ^ property_indent ^ "```\n"
      | 1 ->
          property_indent ^ "$$\n" ^ property_indent ^ "x_{" ^ string_of_int block_index
          ^ "}+y\\sqrt{z}\n" ^ property_indent ^ "$$\n"
      | 2 ->
          property_indent ^ "| corpus | table |\n" ^ property_indent ^ "|---|---|\n"
          ^ property_indent ^ "| row | " ^ string_of_int block_index ^ " |\n"
      | 3 -> property_indent ^ "{{query (and [[corpus-query]] (task TODO))}}\n"
      | 4 -> property_indent ^ "{{corpus-macro argument-" ^ string_of_int block_index ^ "}}\n"
      | _ -> ""

let build_block cfg format page_index block_index depth parent_id order =
  let uuid = uuid_of page_index block_index in
  let uuid_declared =
    match cfg.profile with
    | Malformed when page_index = 0 && block_index mod 29 = 7 -> false
    | _ -> true
  in
  let key = (page_index * 4099) + block_index in
  let inline_refs =
    choose_reference cfg format page_index block_index 1
    :: (if random_at cfg.seed 230 key 3 = 0 then [ choose_reference cfg format page_index block_index 2 ] else [])
  in
  let property_refs =
    if random_at cfg.seed 231 key 4 = 0 && cfg.scale > 0 then begin
      let target_index = random_at cfg.seed 232 key cfg.scale in
      let target = page_title_at cfg target_index in
      [ reference_text Page_ref Direct_ref target true ("[[" ^ target ^ "]]") "property" ]
    end
    else []
  in
  let marker = marker_at cfg page_index block_index in
  let title_core = base_title cfg page_index block_index in
  let inline_syntax = String.concat " " (List.map (fun r -> r.syntax) inline_refs) in
  let source_title =
    (if marker = "" then "" else marker ^ " ")
    ^ title_core
    ^ (if inline_syntax = "" then "" else " " ^ inline_syntax)
  in
  let properties =
    ("corpus-rank", string_of_int (random_at cfg.seed 233 key 1000))
    :: (match property_refs with [ r ] -> [ "corpus-ref", r.syntax ] | _ -> [])
    @
    if random_at cfg.seed 234 key 5 = 0 then begin
      let text_value =
        match cfg.profile with
        | Unicode -> "值 " ^ unicode_text page_index block_index
        | _ -> "value " ^ string_of_int block_index
      in
      [ "corpus-text", text_value
      ; "corpus-number", string_of_int (random_at cfg.seed 235 key 100) ]
    end
    else []
  in
  { id = Printf.sprintf "p%d-b%d" page_index block_index
  ; uuid = Some uuid
  ; uuid_declared
  ; parent_id
  ; order
  ; depth
  ; source_title
  ; properties
  ; references = inline_refs @ property_refs
  }

let build_blocks cfg format page_index count =
  let depths = Array.make count 0 in
  for i = 1 to count - 1 do
    let previous = depths.(i - 1) in
    let max_depth = min 8 (previous + 1) in
    let key = (page_index * 4099) + i in
    let irregular =
      cfg.profile <> Basic && cfg.profile <> Stress && random_at cfg.seed 240 key 4 = 0
    in
    depths.(i) <-
      if irregular then random_at cfg.seed 241 key (max_depth + 1)
      else if random_at cfg.seed 242 key 3 = 0 then max_depth
      else max 0 (previous - random_at cfg.seed 243 key (previous + 1))
  done;
  let last_at_depth = Array.make 10 (-1) in
  let sibling_counts = Hashtbl.create 31 in
  Array.to_list depths
  |> List.mapi
       (fun i depth ->
         let parent_position = if depth = 0 then None else Some last_at_depth.(depth - 1) in
         last_at_depth.(depth) <- i;
         let parent_key = Option.value ~default:(-1) parent_position in
         let order = Hashtbl.find_opt sibling_counts parent_key |> Option.value ~default:0 in
         Hashtbl.replace sibling_counts parent_key (order + 1);
         let parent_id =
           match parent_position with
           | None -> None
           | Some position -> Some (Printf.sprintf "p%d-b%d" page_index position)
         in
         build_block cfg format page_index i depth parent_id order)

let indentation_unit cfg page_index =
  match cfg.profile with
  | Rich | Legacy | Malformed when page_index mod 11 = 5 -> "\t"
  | _ -> "  "

let line_endings cfg page_index =
  match cfg.profile with
  | Rich | Unicode | Org | Legacy | Malformed when page_index mod 10 = 3 -> "crlf"
  | _ -> "lf"

let text_encoding cfg page_index =
  match cfg.profile with
  | Rich | Unicode | Org | Legacy | Malformed when page_index mod 10 = 9 -> "utf8-bom"
  | _ -> "utf8"

let repeated_indent unit depth =
  let buf = Buffer.create (String.length unit * depth) in
  for _ = 1 to depth do Buffer.add_string buf unit done;
  Buffer.contents buf

let render_block cfg page_index block_index block =
  let unit = indentation_unit cfg page_index in
  let indent = repeated_indent unit block.depth in
  let property_indent = indent ^ unit in
  let buf = Buffer.create 256 in
  Buffer.add_string buf indent;
  Buffer.add_string buf "- ";
  Buffer.add_string buf block.source_title;
  Buffer.add_char buf '\n';
  Buffer.add_string buf (temporal_lines cfg page_index block_index property_indent);
  if block.uuid_declared then
    (match block.uuid with
     | Some uuid ->
         Buffer.add_string buf property_indent;
         Buffer.add_string buf "id:: ";
         Buffer.add_string buf uuid;
         Buffer.add_char buf '\n'
     | None -> ());
  List.iter
    (fun (name, value) ->
      Buffer.add_string buf property_indent;
      Buffer.add_string buf name;
      Buffer.add_string buf ":: ";
      Buffer.add_string buf value;
      Buffer.add_char buf '\n')
    block.properties;
  Buffer.add_string buf (extra_content cfg page_index block_index property_indent);
  Buffer.contents buf

let page_aliases cfg index =
  match cfg.profile with
  | Basic | Stress ->
      if index mod 7 = 1 then [ Printf.sprintf "Corpus Alias %05d" index ] else []
  | _ ->
      (if index mod 7 = 1 then [ Printf.sprintf "Corpus Alias %05d" index ] else [])
      @ (if index mod 11 = 3 then [ "Shared Corpus Alias" ] else [])
      @ (if index mod 13 = 5 && index > 0 then [ Printf.sprintf "Corpus Alias %05d" (index - 1) ] else [])

let page_property_reference cfg index =
  if cfg.scale > 1 && cfg.profile <> Basic && cfg.profile <> Stress && random_at cfg.seed 310 index 3 = 0 then begin
    let target_index = random_at cfg.seed 311 (index + 17) cfg.scale in
    let target = page_title_at cfg target_index in
    Some
      ( reference_text Page_ref Direct_ref target true ("[[" ^ target ^ "]]") "page-property"
      , ("corpus-related", "[[" ^ target ^ "]]") )
  end
  else None

let build_page cfg document_index =
  if document_index < cfg.scale then begin
    let title = regular_page_title cfg document_index in
    let file = regular_page_file cfg document_index in
    let format = if Filename.check_suffix file ".org" then "org" else "markdown" in
    let count = block_count cfg document_index in
    { index = document_index
    ; title
    ; file
    ; format
    ; journal = false
    ; journal_day = None
    ; aliases = (if empty_page cfg document_index then [] else page_aliases cfg document_index)
    ; properties =
        (if empty_page cfg document_index then []
         else
           [ "corpus-page-index", string_of_int document_index
           ; "corpus-page-kind", "ordinary" ]
           @ (match page_property_reference cfg document_index with
              | Some (_, property) -> [ property ]
              | None -> []))
    ; references =
        (if empty_page cfg document_index then []
         else
           match page_property_reference cfg document_index with
           | Some (reference, _) -> [ reference ]
           | None -> [])
    ; blocks = build_blocks cfg format document_index count
    }
  end
  else begin
    let journal_index = document_index - cfg.scale in
    let day = journal_days.(journal_index mod Array.length journal_days) in
    let file = journal_file cfg journal_index day in
    let format = if Filename.check_suffix file ".org" then "org" else "markdown" in
    { index = document_index
    ; title = journal_title cfg day
    ; file
    ; format
    ; journal = true
    ; journal_day = Some day
    ; aliases = []
    ; properties = [ "corpus-page-kind", "journal" ]
    ; references = []
    ; blocks = build_blocks cfg format document_index (2 + random_at cfg.seed 300 journal_index 3)
    }
  end

let render_property_lines properties aliases =
  let buf = Buffer.create 128 in
  if aliases <> [] then begin
    Buffer.add_string buf "alias:: ";
    Buffer.add_string buf (String.concat ", " (List.map (fun a -> "[[" ^ a ^ "]]") aliases));
    Buffer.add_char buf '\n'
  end;
  List.iter
    (fun (name, value) ->
      Buffer.add_string buf name;
      Buffer.add_string buf ":: ";
      Buffer.add_string buf value;
      Buffer.add_char buf '\n')
    properties;
  if aliases <> [] || properties <> [] then Buffer.add_char buf '\n';
  Buffer.contents buf

let render_org_block block =
  let stars = String.make (block.depth + 1) '*' in
  let buf = Buffer.create 256 in
  Buffer.add_string buf stars;
  Buffer.add_char buf ' ';
  Buffer.add_string buf block.source_title;
  Buffer.add_char buf '\n';
  if block.uuid_declared || block.properties <> [] then begin
    Buffer.add_string buf ":PROPERTIES:\n";
    if block.uuid_declared then
      (match block.uuid with
       | Some uuid ->
           Buffer.add_string buf ":ID: ";
           Buffer.add_string buf uuid;
           Buffer.add_char buf '\n'
       | None -> ());
    List.iter
      (fun (name, value) ->
        Buffer.add_char buf ':';
        Buffer.add_string buf (String.uppercase_ascii name);
        Buffer.add_string buf ": ";
        Buffer.add_string buf value;
        Buffer.add_char buf '\n')
      block.properties;
    Buffer.add_string buf ":END:\n"
  end;
  Buffer.contents buf

let finish_page_text cfg page raw =
  if empty_page cfg page.index then ""
  else begin
    let raw =
      if line_endings cfg page.index = "crlf" then replace_all raw "\n" "\r\n"
      else raw
    in
    if text_encoding cfg page.index = "utf8-bom" then "\239\187\191" ^ raw else raw
  end

let render_page cfg page =
  finish_page_text cfg page
    (if page.format = "org" then begin
    let buf = Buffer.create 1024 in
    Buffer.add_string buf "#+title: ";
    Buffer.add_string buf page.title;
    Buffer.add_char buf '\n';
    if page.aliases <> [] then begin
      Buffer.add_string buf "#+alias: ";
      Buffer.add_string buf (String.concat ", " page.aliases);
      Buffer.add_char buf '\n'
    end;
    List.iter
      (fun (name, value) ->
        Buffer.add_string buf "#+";
        Buffer.add_string buf name;
        Buffer.add_string buf ": ";
        Buffer.add_string buf value;
        Buffer.add_char buf '\n')
      page.properties;
    Buffer.add_char buf '\n';
    List.iter (fun block -> Buffer.add_string buf (render_org_block block)) page.blocks;
    Buffer.contents buf
  end
  else begin
    let buf = Buffer.create 2048 in
    Buffer.add_string buf (render_property_lines page.properties page.aliases);
    List.iteri (fun i block -> Buffer.add_string buf (render_block cfg page.index i block)) page.blocks;
    Buffer.contents buf
  end)

let page_document cfg index =
  let page = build_page cfg index in
  (page, render_page cfg page)

let config_content cfg =
  let format_value =
    if filename_format cfg = "triple-lowbar" then ":triple-lowbar" else ":legacy"
  in
  let date_key =
    match cfg.profile with
    | Legacy when cfg.seed mod 2 = 1 -> ":date-formatter"
    | _ -> ":journal/page-title-format"
  in
  let preferred_format = if cfg.profile = Org then ":org" else ":markdown" in
  Printf.sprintf
    "{:preferred-format %s\n %s \"%s\"\n :file/name-format %s\n :default-home {:page \"Corpus Home\"}\n :feature/enable-timetracking? %s\n :ui/show-brackets? %s\n :macros {:corpus-macro \"corpus macro $1\"}}\n"
    preferred_format date_key (journal_title_format cfg) format_value
    (if cfg.seed mod 2 = 0 then "true" else "false")
    (if cfg.seed mod 3 = 0 then "false" else "true")

let png_bytes =
  let byte n = Char.chr (n land 0xff) in
  String.concat ""
    [ String.make 1 (byte 0x89); "PNG\r\n"; String.make 1 (byte 0x1a); String.make 1 (byte 0x0a)
    ; "corpus-generated-image" ]

let whiteboard_edn =
  "{:logseq.io/created-at 1767225600000\n :logseq.io/file-type :whiteboard\n :logseq.io/version 1\n :logseq.io/pages-and-blocks []}\n"

let malformed_auxiliary_files =
  [ { path = "pages/Corpus Invalid UTF8.md"
    ; content = "\255\254not utf-8\n- invalid bytes\n"
    ; kind = "invalid-utf8-page"
    ; import_expectation = "best-effort-or-reported-error" }
  ; { path = "pages/Corpus Truncated.md"
    ; content = "- truncated corpus block [[unterminated-reference\n  id:: 11111111-0000-4000-8000-000000000000"
    ; kind = "truncated-page"
    ; import_expectation = "best-effort-or-reported-error" }
  ; { path = "pages/Corpus Empty Auxiliary.md"
    ; content = ""
    ; kind = "empty-page"
    ; import_expectation = "empty-or-ignored" } ]

let auxiliary_files cfg =
  let base =
    [ { path = "logseq/config.edn"
      ; content = config_content cfg
      ; kind = "config"
      ; import_expectation = "config" } ]
  in
  let malformed = if cfg.profile = Malformed then malformed_auxiliary_files else [] in
  match cfg.profile with
  | Basic -> base @ malformed
  | Stress ->
      base
      @ [ { path = "assets/corpus-image-1.png"
          ; content = png_bytes
          ; kind = "asset"
          ; import_expectation = "asset" } ]
      @ malformed
  | _ ->
      base
      @ [ { path = "assets/corpus-image-1.png"
          ; content = png_bytes
          ; kind = "asset"
          ; import_expectation = "asset" }
        ; { path = "assets/corpus-image-2.png"
          ; content = png_bytes ^ "-2"
          ; kind = "asset"
          ; import_expectation = "asset" }
        ; { path = "assets/corpus-image-3.png"
          ; content = png_bytes ^ "-3"
          ; kind = "asset"
          ; import_expectation = "asset" }
        ; { path = "whiteboards/corpus-whiteboard.edn"
          ; content = whiteboard_edn
          ; kind = "whiteboard"
          ; import_expectation = "legacy-tolerated-or-skipped" }
        ; { path = "logseq/custom.css"
          ; content = "/* corpus custom css */\n.corpus-note { color: #345; }\n"
          ; kind = "custom-css"
          ; import_expectation = "copied-logseq-file" }
        ; { path = "logseq/custom.js"
          ; content = "// corpus custom js\nconsole.log('corpus custom js');\n"
          ; kind = "custom-js"
          ; import_expectation = "copied-logseq-file" }
        ; { path = "logseq/bak/legacy-page.md"
          ; content = "- legacy backup data not part of live graph\n"
          ; kind = "legacy-backup"
          ; import_expectation = "logseq-file-not-document" } ]
      @ malformed

let generate cfg =
  { config = cfg
  ; pages = List.init (document_count cfg) (fun i -> build_page cfg i)
  ; auxiliary_files = auxiliary_files cfg
  }

let json_escape s =
  let buf = Buffer.create (String.length s + 8) in
  String.iter
    (fun c ->
      match c with
      | '"' -> Buffer.add_string buf "\\\""
      | '\\' -> Buffer.add_string buf "\\\\"
      | '\n' -> Buffer.add_string buf "\\n"
      | '\r' -> Buffer.add_string buf "\\r"
      | '\t' -> Buffer.add_string buf "\\t"
      | c when Char.code c < 0x20 ->
          Buffer.add_string buf (Printf.sprintf "\\u%04x" (Char.code c))
      | c -> Buffer.add_char buf c)
    s;
  Buffer.contents buf

let json_string s = "\"" ^ json_escape s ^ "\""
let json_bool b = if b then "true" else "false"
let json_string_list xs = "[" ^ String.concat "," (List.map json_string xs) ^ "]"

let json_properties properties =
  "["
  ^ String.concat ","
      (List.map
         (fun (name, value) ->
           "{\"name\":" ^ json_string name ^ ",\"value\":" ^ json_string value ^ "}")
         properties)
  ^ "]"

let reference_kind_string = function
  | Page_ref -> "page"
  | Block_ref -> "block"
  | Tag_ref -> "tag"
  | Embed_page_ref -> "embed-page"
  | Embed_block_ref -> "embed-block"
  | Asset_ref -> "asset"

let reference_relation_string = function
  | Direct_ref -> "direct"
  | Forward_ref -> "forward"
  | Cyclic_ref -> "cyclic"
  | Missing_ref -> "missing"

let reference_json (r : reference) =
  "{\"kind\":" ^ json_string (reference_kind_string r.kind)
  ^ ",\"relation\":" ^ json_string (reference_relation_string r.relation)
  ^ ",\"target\":" ^ json_string r.target
  ^ ",\"exists\":" ^ json_bool r.exists
  ^ ",\"syntax\":" ^ json_string r.syntax
  ^ ",\"role\":" ^ json_string r.role
  ^ "}"

let nullable_string_json = function
  | None -> "null"
  | Some s -> json_string s

let block_json b =
  "{\"id\":" ^ json_string b.id
  ^ ",\"uuid\":" ^ nullable_string_json b.uuid
  ^ ",\"uuidDeclared\":" ^ json_bool b.uuid_declared
  ^ ",\"parent\":" ^ nullable_string_json b.parent_id
  ^ ",\"order\":" ^ string_of_int b.order
  ^ ",\"depth\":" ^ string_of_int b.depth
  ^ ",\"sourceTitle\":" ^ json_string b.source_title
  ^ ",\"properties\":" ^ json_properties b.properties
  ^ ",\"references\":[" ^ String.concat "," (List.map reference_json b.references) ^ "]}"

let page_json cfg p =
  "{\"index\":" ^ string_of_int p.index
  ^ ",\"name\":" ^ json_string p.title
  ^ ",\"file\":" ^ json_string p.file
  ^ ",\"format\":" ^ json_string p.format
  ^ ",\"journal\":" ^ json_bool p.journal
  ^ ",\"journalDay\":"
  ^ (match p.journal_day with None -> "null" | Some day -> string_of_int day)
  ^ ",\"lineEndings\":" ^ json_string (line_endings cfg p.index)
  ^ ",\"encoding\":" ^ json_string (text_encoding cfg p.index)
  ^ ",\"indentation\":"
  ^ json_string (if indentation_unit cfg p.index = "\t" then "tabs" else "spaces")
  ^ ",\"empty\":" ^ json_bool (empty_page cfg p.index)
  ^ ",\"aliases\":" ^ json_string_list p.aliases
  ^ ",\"properties\":" ^ json_properties p.properties
  ^ ",\"references\":[" ^ String.concat "," (List.map reference_json p.references) ^ "]"
  ^ ",\"blocks\":[" ^ String.concat "," (List.map block_json p.blocks) ^ "]}"

let auxiliary_json (f : auxiliary_file) =
  "{\"path\":" ^ json_string f.path
  ^ ",\"kind\":" ^ json_string f.kind
  ^ ",\"bytes\":" ^ string_of_int (String.length f.content)
  ^ ",\"importExpectation\":" ^ json_string f.import_expectation
  ^ "}"

let rec mkdir_p path =
  if path = "" || path = "." || path = "/" then ()
  else if Sys.file_exists path then begin
    if not (Sys.is_directory path) then failwith ("not a directory: " ^ path)
  end
  else begin
    mkdir_p (Filename.dirname path);
    Unix.mkdir path 0o755
  end

let write_binary_file root relative content =
  let path = Filename.concat root relative in
  mkdir_p (Filename.dirname path);
  let oc = open_out_bin path in
  output_string oc content;
  close_out oc

let prepare_output_dir dir =
  if Sys.file_exists dir then begin
    if not (Sys.is_directory dir) then failwith ("output path is not a directory: " ^ dir);
    if Array.length (Sys.readdir dir) <> 0 then
      failwith ("output directory is not empty: " ^ dir)
  end
  else mkdir_p dir

let write_graph cfg dir =
  prepare_output_dir dir;
  List.iter (fun f -> write_binary_file dir f.path f.content) (auxiliary_files cfg);
  let manifest_path = Filename.concat dir "manifest.json" in
  mkdir_p (Filename.dirname manifest_path);
  let oc = open_out_bin manifest_path in
  output_string oc "{\"version\":1";
  output_string oc (",\"seed\":" ^ string_of_int cfg.seed);
  output_string oc (",\"scale\":" ^ string_of_int cfg.scale);
  output_string oc (",\"profile\":" ^ json_string (profile_to_string cfg.profile));
  output_string oc (",\"filenameFormat\":" ^ json_string (filename_format cfg));
  output_string oc (",\"journalTitleFormat\":" ^ json_string (journal_title_format cfg));
  output_string oc (",\"pageCount\":" ^ string_of_int (document_count cfg));
  output_string oc ",\"pages\":[\n";
  for i = 0 to document_count cfg - 1 do
    let page, content = page_document cfg i in
    write_binary_file dir page.file content;
    if i > 0 then output_string oc ",\n";
    output_string oc (page_json cfg page)
  done;
  output_string oc "\n],\"auxiliaryFiles\":[";
  output_string oc (String.concat "," (List.map auxiliary_json (auxiliary_files cfg)));
  output_string oc "]}\n";
  close_out oc;
  dir

let write_graph_cli argv =
  if Array.length argv < 2 || argv.(1) <> "write-graph-corpus" then false
  else begin
    let seed = ref 1 in
    let scale = ref 100 in
    let profile = ref Basic in
    let output = ref None in
    let usage () =
      Printf.eprintf
        "usage: %s write-graph-corpus --output DIR [--seed N] [--scale N] [--profile basic|rich|unicode|org|legacy|malformed|stress]\n%!"
        argv.(0)
    in
    let rec parse i =
      if i < Array.length argv then begin
        match argv.(i) with
        | "--seed" when i + 1 < Array.length argv ->
            seed := int_of_string argv.(i + 1);
            parse (i + 2)
        | "--scale" when i + 1 < Array.length argv ->
            scale := int_of_string argv.(i + 1);
            parse (i + 2)
        | "--profile" when i + 1 < Array.length argv ->
            (match profile_of_string argv.(i + 1) with
             | Some p -> profile := p
             | None -> usage (); exit 2);
            parse (i + 2)
        | "--output" when i + 1 < Array.length argv ->
            output := Some argv.(i + 1);
            parse (i + 2)
        | "--help" | "-h" -> usage (); exit 0
        | _ -> usage (); exit 2
      end
    in
    (try parse 2 with
     | Failure _ | Invalid_argument _ -> usage (); exit 2);
    match !output with
    | None -> usage (); exit 2
    | Some dir ->
        let cfg = config ~seed:!seed ~scale:!scale ~profile:!profile in
        ignore (write_graph cfg dir);
        Printf.printf "wrote graph corpus seed=%d scale=%d profile=%s pages=%d to %s\n%!"
          cfg.seed cfg.scale (profile_to_string cfg.profile) (document_count cfg) dir;
        true
  end
