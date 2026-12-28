module R = Codemirror_regexp

type t = R.t

type re_match =
  { groups : string option array
  ; offset : int
  ; last : int }

let text s =
  match Moji.Utf8.of_string s with
  | Ok value -> value
  | Error _ -> invalid_arg "Regexp: invalid UTF-8"

let units value = R.Utf16.of_code_units (Moji.Utf16.to_units value)

let compile ?(caseless = false) s =
  match R.compile ~flags:(if caseless then "giu" else "gu") (units (text s)) with
  | Ok pattern -> pattern
  | Error _ -> invalid_arg ("Invalid Unicode regular expression: " ^ s)

let test t s = Option.is_some (fst (R.exec t (units (text s))))

(* ECMAScript spans index UTF-16 units. The caller slices the original UTF-8
   string, including when a capture precedes the match in a lookbehind. *)
let convert index src dst pos =
  let open Moji in
  let offset = offset_of_int src pos |> Result.get_ok in
  Index.convert ~src ~dst index offset |> Result.get_ok |> offset_to_int

let matches ?(pos = 0) t s =
  let value = text s in
  let index = Moji.Index.create value in
  let byte = convert index Moji.Units Moji.Bytes in
  let from = convert index Moji.Bytes Moji.Units pos in
  let capture (span : R.span) =
    let first = byte span.start in
    String.sub s first (byte span.stop - first)
  in
  R.find_all ~from t (units value)
  |> Seq.map (fun m ->
      let span = R.span m in
      let groups = Array.init (R.capture_count m + 1)
          (fun i -> Option.map capture (R.capture m i)) in
      { groups; offset = byte span.start; last = byte span.stop })

let exec ?(pos = 0) t s =
  if pos > String.length s then None else Seq.uncons (matches ~pos t s) |> Option.map fst

let substitute ~all t ~f s =
  let output = Buffer.create (String.length s) in
  let pos = ref 0 in
  let hits = matches t s in
  Seq.iter (fun m ->
      Buffer.add_substring output s !pos (m.offset - !pos);
      let match_ = Option.get m.groups.(0) in
      Buffer.add_string output (f ~match_ ~groups:m.groups ~offset:m.offset ~input:s);
      pos := m.last)
    (if all then hits else Seq.take 1 hits);
  Buffer.add_substring output s !pos (String.length s - !pos);
  Buffer.contents output

let replace = substitute ~all:false
let replace_all = substitute ~all:true
