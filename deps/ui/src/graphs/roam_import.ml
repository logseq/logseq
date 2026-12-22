let invalid () = invalid_arg "Invalid Roam export"
let required = function Some value -> value | None -> invalid ()
let field obj key = Js.Dict.get obj key
let string obj key =
  required (Option.bind (field obj key) Js.Json.decodeString)
let children obj = match field obj "children" with
  | None -> []
  | Some json -> Array.to_list (required (Js.Json.decodeArray json))

let timestamps obj =
  List.filter_map (fun (key, attr) ->
      Option.map (fun json ->
          let time = required (Js.Json.decodeNumber json) in
          if not (Float.is_integer time) || time < 0. || time > 9007199254740991.
          then invalid ();
          Wire.kw attr, Wire.Int64 (Int64.of_float time)) (field obj key))
    ["create-time", "block/created-at"; "edit-time", "block/updated-at"]

(* Keep literal examples intact, including fenced blocks and inline code. *)
let outside_code rewrite text =
  let n = String.length text in
  let out = Buffer.create n in
  let rec loop start =
    match String.index_from_opt text start '`' with
    | None -> Buffer.add_string out (rewrite (String.sub text start (n - start)))
    | Some first ->
        Buffer.add_string out (rewrite (String.sub text start (first - start)));
        let rec skip i = if i < n && text.[i] = '`' then skip (i + 1) else i in
        let next = skip first in
        let marker = String.sub text first (next - first) in
        match Str_util.index_from text next marker with
        | None -> Buffer.add_substring out text first (n - first)
        | Some last ->
            let stop = last + String.length marker in
            Buffer.add_substring out text first (stop - first);
            loop stop
  in
  if not (String.contains text '`') then rewrite text
  else (loop 0; Buffer.contents out)

let references pages blocks text =
  let rewrite start finish ids s =
    let out = Buffer.create (String.length s) in
    let rec go pos =
      match Str_util.index_from s pos start with
      | None -> Buffer.add_substring out s pos (String.length s - pos)
      | Some i ->
          match Str_util.index_from s (i + 2) finish with
          | None -> Buffer.add_substring out s pos (String.length s - pos)
          | Some j ->
              Buffer.add_substring out s pos (i - pos);
              let key = String.sub s (i + 2) (j - i - 2) in
              (match Hashtbl.find_opt ids key with
               | None -> Buffer.add_substring out s i (j + 2 - i)
               | Some uuid -> Buffer.add_string out ("[[" ^ uuid ^ "]]"));
              go (j + 2)
    in
    go 0;
    Buffer.contents out
  in
  text
  |> rewrite "[[" "]]" pages
  |> rewrite "((" "))" blocks

(* Roam uses MM-DD-YYYY as the uid of a daily note. Match the calendar
   date as well as its title to avoid converting ordinary page names. *)
let journal obj =
  match Option.bind (field obj "uid") Js.Json.decodeString with
  | Some uid when String.length uid = 10 && uid.[2] = '-' && uid.[5] = '-' ->
      let parts = String.split_on_char '-' uid |> List.map int_of_string_opt in
      (match parts with
       | [Some m; Some d; Some y] when y >= 1000 && y <= 9999 && m >= 1 && m <= 12 &&
                                      d >= 1 && d <= Dates.days_in_month ~y ~m ->
           let month = [|"January"; "February"; "March"; "April"; "May"; "June"; "July";
                         "August"; "September"; "October"; "November"; "December"|].(m - 1) in
           let title = Printf.sprintf "%s %d%s, %d" month d (Dates.ordinal_suffix d) y in
           if string obj "title" = title then Some (y * 10000 + m * 100 + d) else None
       | _ -> None)
  | _ -> None

let task body =
  let rec find = function
    | [] -> body, []
    | (marker, status) :: rest ->
        if String.starts_with ~prefix:marker body then
          let n = String.length marker in
          let text = Str_util.ltrim (String.sub body n (String.length body - n)) in
          text, [Wire.kw "build/tags", Wire.Set [Wire.kw "logseq.class/Task"];
                 Wire.kw "build/properties",
                 Wire.Map [Wire.kw "logseq.property/status", Wire.kw status]]
        else find rest
  in
  find ["{{[[TODO]]}}", "logseq.property/status.todo";
        "{{[[DONE]]}}", "logseq.property/status.done"]

let parse text =
  let root = try Platform.json_parse text with _ -> invalid () in
  let pages = Array.to_list (required (Js.Json.decodeArray root)) in
  if pages = [] then invalid ();
  let names = Hashtbl.create 128 and ids = Hashtbl.create 256 in
  let add table key uuid =
    if String.trim key = "" || Hashtbl.mem table key then invalid ();
    Hashtbl.add table key uuid
  in
  (* Index the entire graph before emitting titles. References can point
     forward and across pages, and Roam identifiers are not Logseq UUIDs. *)
  let rec index depth json =
    if depth > 256 then invalid ();
    let obj = required (Js.Json.decodeObject json) in
    let day = if depth = 0 then journal obj else None in
    let uuid = match day with
      | None -> Ui_services.env_random_uuid ()
      | Some n -> Printf.sprintf "00000001-%04d-%04d-0000-000000000000" (n / 10000) (n mod 10000)
    in
    if depth = 0 then add names (string obj "title") uuid;
    (match field obj "uid" with
     | None -> ()
     | Some uid -> add ids (required (Js.Json.decodeString uid)) uuid);
    let attrs = (Wire.kw "block/uuid", Wire.Uuid uuid) ::
                (Wire.kw "build/keep-uuid?", Wire.Bool true) :: timestamps obj in
    let nested = List.map (index (depth + 1)) (children obj) in
    if depth = 0 then
      let page = match day with
        | None -> Wire.kw "block/title", Wire.String (string obj "title")
        | Some n -> Wire.kw "build/journal", Wire.Int n
      in
      fun () ->
        Wire.Map [Wire.kw "page", Wire.Map (page :: attrs);
                  Wire.kw "blocks", Wire.Array (List.map (fun f -> f ()) nested)]
    else
      let body, properties = task (string obj "string") in
      fun () ->
        Wire.Map ((Wire.kw "block/title", Wire.String (outside_code (references names ids) body)) ::
                  (Wire.kw "build/children", Wire.Array (List.map (fun f -> f ()) nested)) :: (properties @ attrs))
  in
  let emit = List.map (index 0) pages in
  Wire.Map [Wire.kw "pages-and-blocks", Wire.Array (List.map (fun f -> f ()) emit)]
