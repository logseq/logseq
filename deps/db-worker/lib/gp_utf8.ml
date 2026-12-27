let bom = Unicode.of_utf16_units [| 0xfeff |]

let strip_bom text =
  if String.starts_with ~prefix:bom text then
    String.sub text (String.length bom) (String.length text - String.length bom)
  else text

let substring (arr : string) (start : int) ?end_ () : string =
  let n = String.length arr in
  let start = min (max start 0) n in
  let end_ = match end_ with Some e -> min e n | None -> n in
  if end_ <= start then "" else String.sub arr start (end_ - start)

(* Mldoc offsets are UTF-8 bytes. Melange slices strings in UTF-16 units.
   Index the content once for the whole outline, including pre-blocks. *)
type source = { text : string; offset : int -> int }

let encode text =
  match Runtime_env.kind () with
  | Native -> { text; offset = Fun.id }
  | (Node | Browser_worker) when String.for_all (fun c -> Char.code c < 0x80) text ->
      { text; offset = Fun.id }
  | Node | Browser_worker ->
      let ends = Unicode.utf16_units text in
      let byte_count = ref 0 in
      Array.iteri (fun i u ->
        let width =
          if u < 0x80 then 1
          else if u < 0x800 then 2
          (* Each surrogate pair occupies four UTF-8 bytes. Mldoc
             only reports boundaries between complete code points. *)
          else if u >= 0xd800 && u <= 0xdfff then 2
          else 3
        in
        byte_count := !byte_count + width;
        ends.(i) <- !byte_count) ends;
      let offset pos =
        let rec search lo hi =
          if lo >= hi then lo
          else
            let mid = lo + (hi - lo) / 2 in
            if ends.(mid) <= pos then search (mid + 1) hi else search lo mid
        in
        search 0 (Array.length ends)
      in
      { text; offset }

let slice source start ?end_ () =
  substring source.text (source.offset start) ?end_:(Option.map source.offset end_) ()
