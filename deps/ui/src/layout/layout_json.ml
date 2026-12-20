(* Minimal JSON parser — just enough for the layout document: objects,
   arrays, strings, numbers, bools, null. Total: raises nothing, returns
   [None] via the `parse` entry on malformed input. *)

type value =
  [ `Null
  | `Bool of bool
  | `Float of float
  | `String of string
  | `List of value list
  | `Assoc of (string * value) list
  ]

exception Bail

let parse (s : string) : value option =
  let n = String.length s in
  let pos = ref 0 in
  let peek () = if !pos < n then Some s.[!pos] else None in
  let adv () = incr pos in
  let skip_ws () =
    while
      match peek () with
      | Some (' ' | '\t' | '\n' | '\r') -> adv (); true
      | _ -> false
    do
      ()
    done
  in
  let expect c = skip_ws (); match peek () with Some x when x = c -> adv () | _ -> raise Bail in
  let rec parse_value () =
    skip_ws ();
    match peek () with
    | Some '{' -> parse_obj ()
    | Some '[' -> parse_arr ()
    | Some '"' -> `String (parse_str ())
    | Some ('-' | '0' .. '9') -> parse_num ()
    | Some 't' -> expect_lit "true"; `Bool true
    | Some 'f' -> expect_lit "false"; `Bool false
    | Some 'n' -> expect_lit "null"; `Null
    | _ -> raise Bail
  and expect_lit lit =
    for i = 0 to String.length lit - 1 do
      match peek () with
      | Some c when c = lit.[i] -> adv ()
      | _ -> raise Bail
    done
  and parse_str () =
    expect '"';
    let b = Buffer.create 32 in
    let rec go () =
      match peek () with
      | None -> raise Bail
      | Some '"' -> adv (); Buffer.contents b
      | Some '\\' ->
          adv ();
          (match peek () with
           | Some '"' -> Buffer.add_char b '"'
           | Some '\\' -> Buffer.add_char b '\\'
           | Some '/' -> Buffer.add_char b '/'
           | Some 'n' -> Buffer.add_char b '\n'
           | Some 'r' -> Buffer.add_char b '\r'
           | Some 't' -> Buffer.add_char b '\t'
           | Some 'b' -> Buffer.add_char b '\b'
           | Some 'u' ->
               adv ();
               Ui_unicode.add_json_escape b s pos Bail;
               decr pos
           | _ -> raise Bail);
          adv ();
          go ()
      | Some c -> Buffer.add_char b c; adv (); go ()
    in
    go ()
  and parse_num () =
    let start = !pos in
    (match peek () with Some '-' -> adv () | _ -> ());
    while
      match peek () with
      | Some ('0' .. '9' | '.' | 'e' | 'E' | '+' | '-') -> adv (); true
      | _ -> false
    do
      ()
    done;
    let txt = String.sub s start (!pos - start) in
    match float_of_string_opt txt with
    | Some f -> `Float f
    | None -> raise Bail
  and parse_arr () =
    expect '[';
    skip_ws ();
    let rec items acc =
      skip_ws ();
      match peek () with
      | Some ']' -> adv (); List.rev acc
      | Some ',' -> adv (); items acc
      | Some _ ->
          let v = parse_value () in
          items (v :: acc)
      | None -> raise Bail
    in
    `List (items [])
  and parse_obj () =
    expect '{';
    skip_ws ();
    let rec items acc =
      skip_ws ();
      match peek () with
      | Some '}' -> adv (); List.rev acc
      | Some ',' -> adv (); items acc
      | Some '"' ->
          let k = parse_str () in
          expect ':';
          let v = parse_value () in
          items ((k, v) :: acc)
      | _ -> raise Bail
    in
    `Assoc (items [])
  in
  try
    let v = parse_value () in
    Some v
  with Bail -> None

(* accessors *)
let get k v = match v with `Assoc kv -> List.assoc_opt k kv | _ -> None
let as_str v = match v with `String s -> Some s | _ -> None
let as_float v = match v with `Float f -> Some f | _ -> None
let as_int v = match v with `Float f -> Some (int_of_float f) | _ -> None
let as_list v = match v with `List l -> Some l | _ -> None
