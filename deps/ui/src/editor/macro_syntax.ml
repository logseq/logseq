(* Shared by inline rendering and the rich block editor. *)
let sub s off len = Js.String.slice ~start:off ~end_:(off + len) s

let macro name args = "{{" ^ name ^ " " ^ args ^ "}}"

let cloze_answer_cue arg_str =
  let rec last_from pos acc =
    match Str_util.index_from arg_str pos "\\\\" with
    | Some j -> last_from (j + 2) j
    | _ -> acc
  in
  match last_from 0 (-1) with
  | j when j >= 0 ->
      let cue = String.trim (sub arg_str (j + 2) (String.length arg_str - j - 2)) in
      (String.trim (sub arg_str 0 j), if cue = "" then None else Some cue)
  | _ -> (String.trim arg_str, None)

let macro_args body =
  match String.index_opt body ' ' with
  | None -> (String.trim body, "")
  | Some i ->
      (String.lowercase_ascii (sub body 0 i)
      , String.trim (sub body (i + 1) (String.length body - i - 1)))

let function_macro_end s start fallback =
  let length = String.length s in
  let rec scan i braces quoted =
    if i >= length then fallback
    else match s.[i] with
      | '\\' -> scan (i + 2) braces quoted
      | '"' -> scan (i + 1) braces (not quoted)
      | '{' when not quoted -> scan (i + 1) (braces + 1) false
      | '}' when not quoted && braces > 0 -> scan (i + 1) (braces - 1) false
      | '}' when not quoted && Str_util.starts_at s i "}}" -> i
      | _ -> scan (i + 1) braces quoted
  in
  scan start 0 false

(* mldoc inline.ml macro_arg: a [[page ref]], [nested](link),
   or "quoted" arg may contain commas — only the bare
   fallback splits at ',' *)
let split_macro_args args =
  let n = String.length args in
  let buf = Buffer.create n in
  let out = ref [] in
  let push () =
    let a = String.trim (Buffer.contents buf) in
    Buffer.clear buf;
    if a <> "" then out := a :: !out
  in
  let rec go i depth quoted =
    if i >= n then (
      push ();
      List.rev !out)
    else
      let c = String.unsafe_get args i in
      if quoted then (
        Buffer.add_char buf c;
        match c with
        | '\\' when i + 1 < n ->
            Buffer.add_char buf (String.unsafe_get args (i + 1));
            go (i + 2) depth quoted
        | '"' -> go (i + 1) depth false
        | _ -> go (i + 1) depth quoted)
      else
        match c with
        | '"' ->
            Buffer.add_char buf c;
            go (i + 1) depth true
        | '[' ->
            Buffer.add_char buf c;
            go (i + 1) (depth + 1) quoted
        | ']' ->
            Buffer.add_char buf c;
            let depth' = max 0 (depth - 1) in
            if depth' = 0 && i + 1 < n && args.[i + 1] = '(' then
              (* (url) tail of a nested link — commas inside are part
                 of the same argument *)
              go_link_tail (i + 1) 0
            else go (i + 1) depth' quoted
        | ',' when depth = 0 ->
            push ();
            go (i + 1) depth quoted
        | _ ->
            Buffer.add_char buf c;
            go (i + 1) depth quoted
  and go_link_tail i pd =
    if i >= n then (
      push ();
      List.rev !out)
    else
      match String.unsafe_get args i with
      | '\\' when i + 1 < n ->
          Buffer.add_char buf '\\';
          Buffer.add_char buf args.[i + 1];
          go_link_tail (i + 2) pd
      | '(' ->
          Buffer.add_char buf '(';
          go_link_tail (i + 1) (pd + 1)
      | ')' ->
          Buffer.add_char buf ')';
          if pd = 1 then go (i + 1) 0 false else go_link_tail (i + 1) (pd - 1)
      | c ->
          Buffer.add_char buf c;
          go_link_tail (i + 1) pd
  in
  go 0 0 false

(* cljs macro-cp: when the args are ≥2 and the first opens a page ref
   while the last closes one, the whole list is a single (multi-ref)
   argument *)
let macro_arguments arg_str =
  match split_macro_args arg_str with
  | (first :: _) as args
    when List.length args >= 2
         && Str_util.starts_with first "[["
         && Str_util.ends_with (List.nth args (List.length args - 1)) "]]" ->
      [ String.concat ", " args ]
  | args -> args
