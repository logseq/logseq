(* Minimal EDN reader/writer producing Wire.t — covers the config.edn
   subset: maps, vectors, lists, sets, strings, keywords, symbols,
   numbers, bools, nil. Tagged literals parse as Tagged (tag, value). *)

type token =
  | TOpen of char
  | TClose of char
  | TStr of string
  | TAtom of string
  | TDiscard
  | TSetOpen

let is_delim c =
  List.mem c
    [ ' '; '\t'; '\n'; '\r'; ','; '{'; '}'; '['; ']'; '('; ')'; '"'; ';' ]

let rec skip_ws s i =
  if i >= String.length s then i
  else
    match String.get s i with
    | ' ' | '\t' | '\n' | '\r' | ',' -> skip_ws s (i + 1)
    | ';' ->
        let rec to_eol j =
          if j >= String.length s || String.get s j = '\n' then j
          else to_eol (j + 1)
        in
        skip_ws s (to_eol i)
    | _ -> i

exception Parse_error of string

let read_string s i =
  let b = Buffer.create 16 in
  let rec go j =
    if j >= String.length s then raise (Parse_error "Unterminated string")
    else
      match String.get s j with
      | '"' -> (Buffer.contents b, j + 1)
      | '\\' when j + 1 < String.length s && s.[j + 1] = 'u' ->
          let pos = ref (j + 2) in
          Ui_unicode.add_json_escape b s pos (Parse_error "Invalid Unicode escape");
          go !pos
      | '\\' when j + 1 < String.length s ->
          let c =
            match String.get s (j + 1) with
            | 'n' -> '\n'
            | 't' -> '\t'
            | 'r' -> '\r'
            | 'b' -> '\b'
            | 'f' -> '\012'
            | '"' -> '"'
            | '\\' -> '\\'
            | c -> c
          in
          Buffer.add_char b c;
          go (j + 2)
      | c ->
          Buffer.add_char b c;
          go (j + 1)
  in
  go (i + 1)

let read_token s i =
  let i = skip_ws s i in
  if i >= String.length s then (None, i)
  else
    match String.get s i with
    | ('{' | '[' | '(') as c -> (Some (TOpen c), i + 1)
    | ('}' | ']' | ')') as c -> (Some (TClose c), i + 1)
    | '#' when i + 1 < String.length s && String.get s (i + 1) = '_' ->
        (Some TDiscard, i + 2)
    | '#' when i + 1 < String.length s && String.get s (i + 1) = '{' ->
        (Some TSetOpen, i + 2)
    | '"' -> let str, j = read_string s i in (Some (TStr str), j)
    | _ ->
        let rec go j =
          if j >= String.length s then j
          else if
            j = i + 1 && String.get s i = '\\'
            && is_delim (String.get s j)
            && not (List.mem (String.get s j) [ ' '; '\t'; '\n'; '\r'; ',' ])
          then go (j + 1)
          else if is_delim (String.get s j) then j
          else go (j + 1)
        in
        let j = go i in
        (Some (TAtom (String.sub s i (j - i))), j)

let atom_to_wire a =
  match a with
  | "nil" -> Wire.Nil
  | "true" -> Wire.Bool true
  | "false" -> Wire.Bool false
  | _ when String.length a > 0 && String.get a 0 = ':' ->
      Wire.Keyword (String.sub a 1 (String.length a - 1))
  | _ -> (
      match int_of_string_opt a with
      | Some n -> Wire.Int n
      | None -> (
          match float_of_string_opt a with
          | Some f -> Wire.Float f
          | None -> Wire.Symbol a))

let rec parse_value s i =
  match read_token s i with
  | Some (TStr v), j -> (Wire.String v, j)
  | Some (TAtom "#"), j when j < String.length s && s.[j] = '"' ->
      (* The worker reads regex escapes, not EDN string escapes. *)
      let rec finish k =
        if k >= String.length s then raise (Parse_error "Unterminated regex")
        else match s.[k] with
          | '"' -> k
          | '\\' -> finish (k + 2)
          | _ -> finish (k + 1)
      in
      let last = finish (j + 1) in
      Wire.Tagged ("", Wire.String (String.sub s (j + 1) (last - j - 1))), last + 1
  | Some (TAtom "#"), _ -> raise (Parse_error "Missing EDN tag")
  | Some (TAtom tag), j when String.starts_with ~prefix:"#" tag ->
      let value, j = parse_value s j in
      let tag = String.sub tag 1 (String.length tag - 1) in
      let value = match tag, value with
        | "uuid", Wire.String uuid -> Wire.Uuid uuid
        | "inst", Wire.String date ->
            (match Ui_services.time_parse date with
             | Some ms when Float.is_finite ms -> Wire.Date_ms (Int64.of_float ms)
             | _ -> raise (Parse_error "Invalid #inst literal"))
        | ("uuid" | "inst"), _ -> raise (Parse_error ("Invalid #" ^ tag ^ " literal"))
        | _ -> Wire.Tagged (tag, value) in
      value, j
  | Some (TAtom a), j -> (atom_to_wire a, j)
  | Some (TOpen c), j -> parse_collection s j c
  | Some TDiscard, j ->
      let _, j = parse_value s j in
      parse_value s j
  | Some TSetOpen, j -> parse_collection s j '#'
  | Some (TClose c), _ -> raise (Parse_error (Printf.sprintf "unexpected %c" c))
  | None, j -> (Wire.Nil, j)

and parse_collection s j open_c =
  let close_c =
    match open_c with
    | '{' | '#' -> '}'
    | '[' -> ']'
    | _ -> ')'
  in
  let rec go acc j =
    match read_token s j with
    | Some (TClose c), j' when c = close_c -> (List.rev acc, j')
    | None, _ -> raise (Parse_error "unterminated collection")
    | Some TDiscard, j ->
        let _, j' = parse_value s j in
        go acc j'
    | _ ->
        let v, j' = parse_value s j in
        go (v :: acc) j'
  in
  let elems, j' = go [] j in
  match open_c with
  | '{' -> (
      let rec pairs acc = function
        | k :: v :: rest -> pairs ((k, v) :: acc) rest
        | [] -> acc
        | [_] -> raise (Parse_error "Map requires an even number of forms")
      in
      (Wire.Map (List.rev (pairs [] elems)), j'))
  | '[' -> (Wire.Array elems, j')
  | '#' -> (Wire.Set elems, j')
  | _ -> (Wire.List elems, j')

let parse s = fst (parse_value s 0)

let parse_exact s =
  let value, i = parse_value s 0 in
  let rec trailing i =
    match read_token s i with
    | None, _ -> value
    | Some TDiscard, j ->
        let _, j = parse_value s j in
        trailing j
    | Some _, _ -> raise (Parse_error "Trailing forms")
  in
  trailing i

let rec write b (w : Wire.t) =
  match w with
  | Wire.Nil -> Buffer.add_string b "nil"
  | Wire.Bool v -> Buffer.add_string b (string_of_bool v)
  | Wire.Int n -> Buffer.add_string b (string_of_int n)
  | Wire.Int64 n -> Buffer.add_string b (Int64.to_string n)
  | Wire.Float f ->
      let text = Printf.sprintf "%.17g" f in
      (match classify_float f with
       | Float.FP_nan | Float.FP_infinite -> Buffer.add_string b text
       | _ ->
           let is_float_form =
             String.contains text '.' || String.contains text 'e' || String.contains text 'E'
           in
           Buffer.add_string b (if is_float_form then text else text ^ ".0"))
  | Wire.String s -> Buffer.add_string b (esc_str s)
  | Wire.Keyword s -> Buffer.add_string b (":" ^ s)
  | Wire.Symbol s -> Buffer.add_string b s
  | Wire.Array xs -> write_seq b "[" xs "]"
  | Wire.List xs -> write_seq b "(" xs ")"
  | Wire.Set xs -> write_seq b "#{" xs "}"
  | Wire.Map kvs ->
      Buffer.add_char b '{';
      List.iteri
        (fun i (k, v) ->
          if i > 0 then Buffer.add_char b ' ';
          write b k;
          Buffer.add_char b ' ';
          write b v)
        kvs;
      Buffer.add_char b '}'
  | Wire.Tagged ("", Wire.String pattern) ->
      Buffer.add_string b "#\"";
      Buffer.add_string b pattern;
      Buffer.add_char b '"'
  | Wire.Tagged (t, v) ->
      Buffer.add_string b ("#" ^ t ^ " ");
      write b v
  | Wire.Uuid s -> Buffer.add_string b ("#uuid \"" ^ s ^ "\"")
  | Wire.Date_ms ms ->
      Buffer.add_string b "#inst ";
      write b (Wire.String (Js.Date.toISOString (Js.Date.fromFloat (Int64.to_float ms))))
  | _ -> Buffer.add_string b "nil"

and write_seq b o xs c =
  Buffer.add_string b o;
  List.iteri
    (fun i v ->
      if i > 0 then Buffer.add_char b ' ';
      write b v)
    xs;
  Buffer.add_string b c

and esc_str s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter
    (fun c ->
      match c with
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\t' -> Buffer.add_string b "\\t"
      | _ -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"';
  Buffer.contents b

let to_string w = let b = Buffer.create 64 in write b w; Buffer.contents b

let pretty w =
  let buffer = Buffer.create 128 in
  let formatter = Format.formatter_of_buffer buffer in
  let rec print f = function
    | Wire.Map entries ->
        Format.fprintf f "@[<hov 1>{%a}@]"
          (Format.pp_print_list ~pp_sep:(fun f () -> Format.fprintf f ",@ ")
             (fun f (key, value) -> Format.fprintf f "@[<hov 1>%a %a@]" print key print value)) entries
    | Wire.Array values -> sequence f "[" "]" values
    | Wire.List values -> sequence f "(" ")" values
    | Wire.Set values -> sequence f "#{" "}" values
    | value -> Format.pp_print_string f (to_string value)
  and sequence f left right values =
    Format.fprintf f "@[<hov 1>%s%a%s@]" left
      (Format.pp_print_list ~pp_sep:Format.pp_print_space print) values right
  in
  Format.pp_set_margin formatter 80;
  print formatter w;
  Format.pp_print_newline formatter ();
  Buffer.contents buffer
