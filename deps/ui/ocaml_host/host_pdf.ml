(* Platform PDF document access for the self-drawn viewer. macOS uses
   PDFKit offscreen; other platforms use the same OCaml contract once
   their PDFium adapter is linked. *)

type document = nativeint
type box = float * float * float * float
type destination = int * float * float * float option
type bookmark = { title : string; destination : destination option; children : bookmark list }

type open_result = Opened of document | Password_required | Unavailable

external open_document : string -> string option -> open_result = "logseq_pdf_open"
external close_document : document -> unit = "logseq_pdf_close"
external count_pages : document -> int = "logseq_pdf_page_count"
external size_of_page : document -> int -> float * float = "logseq_pdf_page_size"
external render_page_ppm : document -> int -> float -> Bytes.t = "logseq_pdf_render_ppm"
external select_json : document -> int -> float -> float -> float -> float -> string = "logseq_pdf_selection_json_bytecode" "logseq_pdf_selection_json"
external select_across_pages : document -> int -> (float * float) -> int -> (float * float) -> string list
  = "logseq_pdf_selection_across_pages"
external select_across_pages_json : document -> int -> (float * float) -> int -> (float * float) -> string list
  = "logseq_pdf_selection_across_pages_json"
external find_page : document -> int -> string -> bool ->
  (int array -> (int * int) list) -> box list list = "logseq_pdf_search_page"
external read_outline : document -> bookmark list = "logseq_pdf_outline"
external read_metadata : document -> (string * string) list = "logseq_pdf_metadata"

type retained = { path : string; document : document; unlocked : bool; mutable refs : int }

let mutex = Mutex.create ()
let documents : (string, retained) Hashtbl.t = Hashtbl.create 8

let path_of_url_or_path path =
  if String.length path > 7 && String.sub path 0 7 = "file://" then
    Platform_native.file_uri_path (Uri.of_string path)
  else path

let with_cache path f =
  let path = path_of_url_or_path path in
  Mutex.protect mutex (fun () -> f path)

let needs_password path password =
  with_cache path (fun path ->
    if Hashtbl.mem documents path then false
    else
      match open_document path password with
      | Opened document ->
          Hashtbl.add documents path
            { path; document; unlocked = Option.is_some password; refs = 0 };
          false
      | Password_required -> true
      | Unavailable -> false)

let forget_unlocked path =
  with_cache path (fun path ->
    match Hashtbl.find_opt documents path with
    | Some entry when entry.unlocked || entry.refs = 0 ->
        Hashtbl.remove documents path;
        if entry.refs = 0 then close_document entry.document
    | _ -> ())

let open_path path =
  match open_document path None with
  | Opened document -> document
  | Password_required | Unavailable -> invalid_arg ("PDF document is unavailable: " ^ path)

let with_document path f =
  with_cache path (fun path ->
    match Hashtbl.find_opt documents path with
    | Some entry -> f entry.document
    | None ->
        let document = open_path path in
        Fun.protect ~finally:(fun () -> close_document document) (fun () -> f document))

let retain path =
  with_cache path (fun path ->
    let entry =
      match Hashtbl.find_opt documents path with
      | Some entry -> entry
      | None ->
          let entry = { path; document = open_path path; unlocked = false; refs = 0 } in
          Hashtbl.add documents path entry;
          entry
    in
    let pages = count_pages entry.document in
    entry.refs <- entry.refs + 1;
    pages, entry)

let release entry =
  Mutex.protect mutex (fun () ->
    assert (entry.refs > 0);
    entry.refs <- entry.refs - 1;
    if entry.refs = 0 then begin
      (* An unlocked document may have been replaced after the viewer closed. *)
      (match Hashtbl.find_opt documents entry.path with
       | Some current when current == entry -> Hashtbl.remove documents entry.path
       | _ -> ());
      close_document entry.document
    end)

let page_count path = with_document path count_pages
let metadata path = with_document path read_metadata

let page_size path page =
  if page < 1 then invalid_arg "PDF page must be positive";
  with_document path (fun document -> size_of_page document (page - 1))

let render_ppm path page scale =
  if page < 1 then invalid_arg "PDF page must be positive";
  if not (Float.is_finite scale) || scale <= 0. then invalid_arg "PDF scale must be positive";
  with_document path (fun document -> render_page_ppm document (page - 1) scale)

let selection_json path page x1 y1 x2 y2 =
  if page < 1 then invalid_arg "PDF page must be positive";
  let finite value = Float.is_finite value in
  if not (List.for_all finite [ x1; y1; x2; y2 ]) then invalid_arg "PDF selection coordinates must be finite";
  with_document path (fun document ->
    select_json document (page - 1) x1 y1 x2 y2)

let with_selection_across_pages select path (first, start) (last, finish) =
  if first < 1 || first >= last then invalid_arg "PDF selection pages must be in ascending order";
  let finite (x, y) = Float.is_finite x && Float.is_finite y in
  if not (finite start && finite finish) then invalid_arg "PDF selection coordinates must be finite";
  with_document path (fun document ->
    select document (first - 1) start (last - 1) finish)

let selection_across_pages = with_selection_across_pages select_across_pages
let selection_across_pages_json = with_selection_across_pages select_across_pages_json

(* PDFium supplies ordinary matches. Find only ranges that cross one of its
   discretionary hyphens and return the original character indices. *)
let find_pdfium_wraps ~query ~match_case =
  let is_space = function 0x20 | 0xd | 0xa | 0xa0 -> true | _ -> false in
  let fold_case u =
    if match_case then u
    else
      match Uucp.Case.Fold.fold u with
      | `Self -> u
      | `Uchars [folded] -> folded
      | `Uchars _ ->
          (* Use simple lowercase for folds that expand one character.
             U+0130 has simple lowercase i, without the combining dot. *)
          match Uucp.Case.Map.to_lower u with
          | `Uchars [lower] -> lower
          | `Uchars [lower; dot] when Uchar.to_int dot = 0x0307 -> lower
          | _ -> u
  in
  let pattern = lazy (
    let encoded = Buffer.create (String.length query) in
    let rec encode offset after_space =
      if offset < String.length query then (
        let decoded = String.get_utf_8_uchar query offset in
        let u = Uchar.utf_decode_uchar decoded in
        let space = is_space (Uchar.to_int u) in
        if space then (
          if not after_space then Buffer.add_char encoded ' '
        ) else Buffer.add_utf_8_uchar encoded (fold_case u);
        encode (offset + Uchar.utf_decode_length decoded) space)
    in
    encode 0 false;
    let query = Buffer.contents encoded in
    Str.regexp_string query, String.length query
  ) in
  fun chars ->
    let pattern, length = Lazy.force pattern in
    if length < 2 then []
    else
      let count = Array.length chars in
      let text = Buffer.create count in
      (* Each mapped UTF-8 endpoint is a PDFium character index. *)
      let original = Array.make (4 * count) 0 in
      let wraps = ref [] in
      let rec encode i after_space =
        if i < count then
          match chars.(i) with
          | -1 ->
              wraps := Buffer.length text :: !wraps;
              encode (i + 1) after_space
          | cp when after_space && is_space cp -> encode (i + 1) true
          | cp ->
              let space = is_space cp in
              let cp, next =
                if cp >= 0xd800 && cp < 0xdc00 && i + 1 < count then
                  let low = chars.(i + 1) in
                  if low >= 0xdc00 && low < 0xe000 then
                    0x10000 + ((cp - 0xd800) lsl 10) + low - 0xdc00, i + 2
                  else cp, i + 1
                else cp, i + 1
              in
              let u =
                if space then Uchar.of_char ' '
                else if Uchar.is_valid cp then Uchar.of_int cp else Uchar.rep
              in
              let start = Buffer.length text in
              Buffer.add_utf_8_uchar text (fold_case u);
              let finish = Buffer.length text in
              original.(start) <- i;
              original.(finish - 1) <- next - 1;
              encode next space
      in
      encode 0 false;
      let text = Buffer.contents text in
      let rec search offset wraps hits =
        match List.drop_while (fun wrap -> wrap <= offset) wraps with
        | [] -> List.rev hits
        | wraps ->
            match Str.search_forward pattern text offset with
            | exception Not_found -> List.rev hits
            | start ->
                let finish = start + length in
                let wraps = List.drop_while (fun wrap -> wrap <= start) wraps in
                let hits = match wraps with
                  | wrap :: _ when wrap < finish ->
                      let i = original.(start) in
                      (i, original.(finish - 1) + 1 - i) :: hits
                  | _ -> hits
                in
                search (start + 1) wraps hits
      in
      search 0 (List.rev !wraps) []

let search path ~query ~match_case ~cancelled =
  let utf16 = Buffer.create (2 * String.length query + 2) in
  let rec encode offset =
    if offset < String.length query then (
      let decoded = String.get_utf_8_uchar query offset in
      Buffer.add_utf_16le_uchar utf16 (Uchar.utf_decode_uchar decoded);
      encode (offset + Uchar.utf_decode_length decoded))
  in
  encode 0;
  Buffer.add_string utf16 "\000\000";
  let encoded = Buffer.contents utf16 in
  let wraps = find_pdfium_wraps ~query ~match_case in
  let count = page_count path in
  let rec scan index hits =
    if cancelled () then [||]
    else if index = count then Array.of_list (List.rev hits)
    else
      let page_hits =
        with_document path (fun doc -> find_page doc index encoded match_case wraps)
      in
      let hits = List.fold_right (fun boxes rest -> (index + 1, List.rev boxes) :: rest)
          page_hits hits in
      Thread.yield ();
      scan (index + 1) hits
  in
  if query = "" then [||] else scan 0 []

let outline path = with_document path read_outline

let reset_for_tests () =
  Mutex.lock mutex;
  Fun.protect ~finally:(fun () -> Mutex.unlock mutex) (fun () ->
    Hashtbl.iter (fun _ entry -> if entry.refs = 0 then close_document entry.document) documents;
    Hashtbl.reset documents)
