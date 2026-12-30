type keyword = Melange_edn_melange.keyword Melange_edn_melange.t
type graph = string
type repo = string
type db_id = int64
type uuid = string
type path = string
type url = string
type email = string
type shell = Bash | Zsh
type port = int
type pid = int
type owner_source = Cli | Electron | Unknown | Other of string

type ds_where_clause =
  | V of Melange_edn_melange.vector Melange_edn_melange.t
  | L of Melange_edn_melange.list_ Melange_edn_melange.t

type datascript_query = {
  find : Melange_edn_melange.any Rrbvec.t;
  in_ : Melange_edn_melange.symbol Melange_edn_melange.t Rrbvec.t option;
  where : ds_where_clause Rrbvec.t;
}

let trim = String.trim
let db_version_prefix = "logseq_db_"

let starts_with ~prefix value =
  let prefix_len = String.length prefix in
  String.length value >= prefix_len && String.sub value 0 prefix_len = prefix

let digit_value c =
  if c >= '0' && c <= '9' then Char.code c - Char.code '0'
  else if c >= 'a' && c <= 'f' then Char.code c - Char.code 'a' + 10
  else if c >= 'A' && c <= 'F' then Char.code c - Char.code 'A' + 10
  else -1

let parse_nonnegative_int64 ~min ~max value =
  if Int64.compare min 0L < 0 || Int64.compare max min < 0 then None
  else
    let len = String.length value in
    let sign, start =
      if len > 0 && value.[0] = '+' then (1, 1)
      else if len > 0 && value.[0] = '-' then (-1, 1)
      else (1, 0)
    in
    if start >= len then None
    else if sign < 0 && Int64.compare min 0L > 0 then None
    else
      let base, digit_start =
        if start + 1 < len && value.[start] = '0' then
          match value.[start + 1] with
          | 'x' | 'X' -> (16, start + 2)
          | 'o' | 'O' -> (8, start + 2)
          | 'b' | 'B' -> (2, start + 2)
          | 'u' | 'U' -> (10, start + 2)
          | _ -> (10, start)
        else (10, start)
      in
      let limit = if sign < 0 then 0L else max in
      let base64 = Int64.of_int base in
      let cutoff = Int64.div limit base64 in
      let cutlim = Int64.to_int (Int64.rem limit base64) in
      let first =
        if digit_start < len then digit_value value.[digit_start] else -1
      in
      if first < 0 || first >= base then None
      else if Int64.compare (Int64.of_int first) limit > 0 then None
      else
        let rec loop index acc =
          if index >= len then Some acc
          else
            let c = value.[index] in
            if c = '_' then loop (index + 1) acc
            else
              let digit = digit_value c in
              if digit < 0 || digit >= base then None
              else if
                Int64.compare acc cutoff > 0
                || (Int64.compare acc cutoff = 0 && digit > cutlim)
              then None
              else
                loop (index + 1)
                  (Int64.add (Int64.mul acc base64) (Int64.of_int digit))
        in
        match loop (digit_start + 1) (Int64.of_int first) with
        | None -> None
        | Some magnitude ->
            let parsed = if sign < 0 then Int64.neg magnitude else magnitude in
            if Int64.compare parsed min >= 0 && Int64.compare parsed max <= 0
            then Some parsed
            else None

let create_graph value = Js.String.trim value

let create_repo value =
  let trimmed = Js.String.trim value in
  let graph_name =
    if starts_with ~prefix:db_version_prefix trimmed then
      let prefix_len = String.length db_version_prefix in
      String.sub trimmed prefix_len (String.length trimmed - prefix_len)
    else trimmed
  in
  db_version_prefix ^ Js.String.trim graph_name

let string_of_graph graph = graph
let string_of_repo repo = repo

let non_empty s =
  let s = trim s in
  if s = "" then None else Some s

let is_uuid_hex = function
  | '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true
  | _ -> false

let is_uuid_string s =
  let s = String.trim s in
  let valid_char idx ch =
    match idx with 8 | 13 | 18 | 23 -> ch = '-' | _ -> is_uuid_hex ch
  in
  let rec loop idx =
    idx = String.length s || (valid_char idx s.[idx] && loop (idx + 1))
  in
  String.length s = 36 && loop 0

let shell_of_string = function
  | "bash" -> Some Bash
  | "zsh" -> Some Zsh
  | _ -> None

let string_of_owner_source = function
  | Cli -> "cli"
  | Electron -> "electron"
  | Unknown -> "unknown"
  | Other s -> s

let make_datascript_query ~find ?in_ ~where () =
  let in_ =
    match in_ with
    | None -> None
    | Some values when Vec.is_empty values -> None
    | Some values -> Some values
  in
  { find; in_; where }

let datascript_query_to_edn query =
  let input_clause =
    match query.in_ with
    | None -> Vec.empty
    | Some inputs ->
        Vec.push_front
          (inputs |> Vec.map (fun value -> Edn_util.any value))
          (Edn_util.keyword "in")
  in
  let where_clause = function
    | V value -> Edn_util.any value
    | L value -> Edn_util.any value
  in
  Edn_util.vector_t_vec
    (Vec.append
       (Vec.push_front query.find (Edn_util.keyword "find"))
       (Vec.append input_clause
          (Vec.push_front
             (query.where |> Vec.map where_clause)
             (Edn_util.keyword "where"))))
