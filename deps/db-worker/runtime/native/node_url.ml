type t = string

(* js/URL path+search parsing — path before '?', params split on '&'. *)
let parse ~base:_ s = s

let pathname t =
  match String.index_opt t '?' with
  | Some i -> String.sub t 0 i
  | None -> t

(* js/URL searchParams semantics: percent-decode %XX; '+' stays literal *)
let percent_decode s =
  let n = String.length s in
  let buf = Buffer.create n in
  let rec go i =
    if i < n then
      match s.[i] with
      | '%' when i + 2 < n -> (
          let hex = String.sub s (i + 1) 2 in
          match int_of_string_opt ("0x" ^ hex) with
          | Some c ->
              Buffer.add_char buf (Char.chr c);
              go (i + 3)
          | None ->
              Buffer.add_char buf '%';
              go (i + 1))
      | c ->
          Buffer.add_char buf c;
          go (i + 1)
  in
  go 0;
  Buffer.contents buf

let search_param t key =
  match String.index_opt t '?' with
  | None -> None
  | Some i ->
      let params = String.sub t (i + 1) (String.length t - i - 1) in
      let prefix = key ^ "=" in
      let rec find = function
        | [] -> None
        | part :: rest ->
            if String.length part >= String.length prefix
               && String.sub part 0 (String.length prefix) = prefix
            then
              Some
                (percent_decode
                   (String.sub part (String.length prefix)
                      (String.length part - String.length prefix)))
            else find rest
      in
      find (String.split_on_char '&' params)
