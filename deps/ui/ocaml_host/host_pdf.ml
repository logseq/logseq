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
external render_page_rgba : document -> int -> float -> int * int * bytes = "logseq_pdf_render_rgba"
external select_json : document -> int -> float -> float -> float -> float -> string = "logseq_pdf_selection_json_bytecode" "logseq_pdf_selection_json"
external select_across_pages : document -> int -> (float * float) -> int -> (float * float) -> string list
  = "logseq_pdf_selection_across_pages"
external select_across_pages_json : document -> int -> (float * float) -> int -> (float * float) -> string list
  = "logseq_pdf_selection_across_pages_json"
external find_page : document -> int -> string -> bool ->
  (bool * (int array -> (int * int) list)) -> box list list = "logseq_pdf_search_page"
external read_outline : document -> bookmark list = "logseq_pdf_outline"
external read_metadata : document -> (string * string) list = "logseq_pdf_metadata"

type retained = { path : string; document : document; unlocked : bool; mutable refs : int;
                  mutable on_release : unit -> unit }

let mutex = Mutex.create ()
let documents : (string, retained) Hashtbl.t = Hashtbl.create 8

let path_of_url_or_path path =
  if String.length path > 7 && String.sub path 0 7 = "file://" then
    Platform_native.file_uri_path (Uri.of_string path)
  else path

let with_cache path f =
  let path = path_of_url_or_path path in
  Mutex.protect mutex (fun () -> f path)

let prepare_document path password =
  with_cache path (fun path ->
    if Hashtbl.mem documents path then `Ready
    else
      match open_document path password with
      | Opened document ->
          Hashtbl.add documents path
            { path; document; unlocked = Option.is_some password; refs = 0; on_release = ignore };
          `Ready
      | Password_required -> `Password
      | Unavailable -> `Unavailable)

let forget_unlocked path ~on_release =
  with_cache path (fun path ->
    match Hashtbl.find_opt documents path with
    | None -> on_release ()
    | Some entry ->
        if entry.unlocked || entry.refs = 0 then Hashtbl.remove documents path;
        if entry.refs = 0 then begin
          close_document entry.document;
          on_release ()
        end else entry.on_release <- on_release)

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
          let entry = { path; document = open_path path; unlocked = false; refs = 0; on_release = ignore } in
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
      close_document entry.document;
      entry.on_release ()
    end)

let page_count path = with_document path count_pages
let metadata path = with_document path read_metadata

let page_size path page =
  if page < 1 then invalid_arg "PDF page must be positive";
  with_document path (fun document -> size_of_page document (page - 1))

let render_image path page scale =
  if page < 1 then invalid_arg "PDF page must be positive";
  if not (Float.is_finite scale) || scale <= 0. then invalid_arg "PDF scale must be positive";
  let w, h, pixels = with_document path (fun document -> render_page_rgba document (page - 1) scale) in
  Lui_scene.new_image ~w ~h pixels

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

(* PDFium misses supplementary characters in ordinary searches.
   For BMP queries only supplement matches across discretionary hyphens. *)
let pdfium_extra_matches ~query ~match_case ~supplementary =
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
    let encoded = Buffer.create 64 in
    let after_space = ref false in
    let after_ideograph = ref false in
    Moji.iter (fun u ->
      let space = is_space (Uchar.to_int u) in
      let ideograph = supplementary && Uucp.Cjk.is_ideographic u in
      (* PDFium allows whitespace between adjacent ideographs. *)
      if !after_ideograph && ideograph then Buffer.add_string encoded " ?";
      if space then (
        if not !after_space then Buffer.add_char encoded ' '
      ) else (
        let literal = Moji.of_scalar (fold_case u) |> Moji.Utf8.to_string in
        Buffer.add_string encoded (Str.quote literal)
      );
      after_ideograph := ideograph;
      after_space := space) query;
    let query = Buffer.contents encoded in
    Str.regexp query, String.length query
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
              let u, next =
                if space then Uchar.of_char ' ', i + 1
                else if Uchar.is_valid cp then Uchar.of_int cp, i + 1
                else if i + 1 < count then
                  match Moji.Utf16.scalar ~first:cp ~second:(Some chars.(i + 1)) with
                  | Ok u -> u, i + 2
                  | Error _ -> Uchar.rep, i + 1
                else Uchar.rep, i + 1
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
        | [] when not supplementary -> List.rev hits
        | wraps ->
            match Str.search_forward pattern text offset with
            | exception Not_found -> List.rev hits
            | start ->
                let finish = Str.match_end () in
                let wraps = List.drop_while (fun wrap -> wrap <= start) wraps in
                let hits =
                  match wraps with
                  | [] when not supplementary -> hits
                  | wrap :: _ when not supplementary && wrap >= finish -> hits
                  | _ ->
                      let i = original.(start) in
                      (i, original.(finish - 1) + 1 - i) :: hits
                in
                search (start + 1) wraps hits
      in
      search 0 (List.rev !wraps) []

let search path ~query ~match_case ~cancelled =
  let utf16 = Buffer.create (2 * String.length query + 2) in
  let text = Moji.Utf8.of_string_lossy query in
  let supplementary = Moji.Utf16.fold_units (fun supplementary unit ->
    Buffer.add_uint16_le utf16 unit;
    supplementary || (unit >= 0xd800 && unit < 0xdc00)) false text in
  Buffer.add_uint16_le utf16 0;
  let encoded = Buffer.contents utf16 in
  let extra = supplementary, pdfium_extra_matches ~query:text ~match_case ~supplementary in
  let count = page_count path in
  let rec scan index hits =
    if cancelled () then [||]
    else if index = count then Array.of_list (List.rev hits)
    else
      let page_hits =
        with_document path (fun doc -> find_page doc index encoded match_case extra)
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
