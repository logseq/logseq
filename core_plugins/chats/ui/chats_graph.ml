open Plugin_api
(* A thread is a direct child of Chats. Only the two visible message blocks
   form a turn. Read only the selected thread when opening history. *)
open Promise_ext

type role = User | Assistant
type message = { role : role; text : string }
type thread = { uuid : string; title : string }
type turn = {
  thread : thread;
  fresh : bool;
  question : string;
  answer : string;
  provider : string;
  question_id : string;
  answer_id : string;
}

let iter_page_refs text visit =
  let rec ticks i stop =
    if i < stop && text.[i] = '`' then ticks (i + 1) stop else i in
  let prose start stop =
    let unmatched = Hashtbl.create 2 in
    let rec blank i =
      i < stop && match text.[i] with
      | '\n' -> true
      | ' ' | '\t' | '\r' -> blank (i+1)
      | _ -> false in
    let rec close width i =
      if i >= stop || (text.[i] = '\n' && blank (i+1)) then None
      else if text.[i] <> '`' then close width (i + 1)
      else
        let next = ticks i stop in
        if next - i = width then Some next else close width next in
    let rec scan i =
      if i < stop then match text.[i] with
      | '\n' when blank (i+1) -> Hashtbl.clear unmatched; scan (i+1)
      | '\\' -> scan (i + 2)
      | '`' ->
          let next = ticks i stop in
          let width = next - i in
          if Hashtbl.mem unmatched width then scan next
          else (match close width next with
            | Some after -> scan after
            | None -> Hashtbl.add unmatched width (); scan next)
      | '[' when i + 40 <= stop && text.[i+1] = '[' && Str_util.starts_at text (i+38) "]]" ->
          let id = String.sub text (i+2) 36 in
          if Block_parse.uuid_shaped id then (visit i id; scan (i+40))
          else scan (i+1)
      | _ -> scan (i+1) in
    scan start in
  let start = List.fold_left (fun from (first,last) ->
    prose from first;
    max from last) 0 (List.sort compare (Title_refs.source_ranges text)) in
  prose start (String.length text)

let display ~lookup text =
  let titles = Hashtbl.create 4 and matches = ref [] in
  iter_page_refs text (fun i id ->
    match lookup id with
    | None -> ()
    | Some title -> Hashtbl.replace titles id title; matches := (i,title) :: !matches);
  if !matches = [] then text else
  let nested = lazy (
    let refs = Hashtbl.fold (fun id name acc -> (Wire.Uuid id, Wire.String name) :: acc) titles [] in
    Title_refs.breadcrumb_display ~refs:(Some (Wire.Map refs))) in
  let out = Buffer.create (String.length text) and copied = ref 0 in
  List.iter (fun (i,title) ->
    Buffer.add_substring out text !copied (i - !copied);
    if String.contains title '[' then
      Buffer.add_string out ((Lazy.force nested) (String.sub text i 40))
    else (Buffer.add_string out "[["; Buffer.add_string out title; Buffer.add_string out "]]");
    copied := i+40) (List.rev !matches);
  Buffer.add_substring out text !copied (String.length text - !copied);
  Buffer.contents out

let providers = ["ChatGPT"; "Claude"; "Ollama"]
let prefix provider = provider ^ {js| · |js}
let role_label provider = function User -> "**You**\n" | Assistant -> "**" ^ provider ^ "**\n"
let strip label s =
  if String.starts_with ~prefix:label s then
    Some (String.sub s (String.length label) (String.length s - String.length label))
  else None

let page repo =
  let* w = Runtime.invoke2 "thread-api/get-case-page" (Wire.String repo) (Wire.String "Chats") in
  Js.Promise.resolve (Sdk_util.block_uuid_of w)

let children repo uuid =
  let* w = Runtime.invoke2 "thread-api/get-block-immediate-children"
    (Wire.String repo) (Wire.Uuid uuid) in
  Js.Promise.resolve (Wire.elems w |> List.filter_map (fun child ->
    match Sdk_util.block_uuid_of child, Wire.map_get_string child "block/title" with
    | Some id, Some title -> Some (id, title)
    | _ -> None))

let history repo =
  let* root = page repo in
  match root with
  | None -> Js.Promise.resolve []
  | Some uuid ->
      let* items = children repo uuid in
      Js.Promise.resolve (List.filter_map (fun (uuid, s) ->
        Option.map (fun title -> { uuid; title }) (List.find_map (fun provider -> strip (prefix provider) s) providers)) items)

let messages repo thread =
  let* rows = children repo thread.uuid in
  let parse (_, s) =
    List.find_map (fun role ->
      Option.map (fun text -> { role; text }) (List.find_map (fun provider -> strip (role_label provider role) s) providers))
      [User; Assistant] in
  Js.Promise.resolve (List.filter_map parse rows)

let turn ?(provider="ChatGPT") thread question answer =
  let fresh = Option.is_none thread in
  let thread = match thread with
    | Some t -> t
    | None ->
        let first = List.hd (String.split_on_char '\n' question) in
        { uuid = Ui_services.env_random_uuid (); title = Ui_unicode.truncate_utf16 ~preserve_graphemes:true first (Ui_unicode.utf16_budget 64) }
  in
  { thread; fresh; question; answer; provider;
    question_id = Ui_services.env_random_uuid (); answer_id = Ui_services.env_random_uuid () }

let save repo ~current t =
  let ensure_current () = if not (current ()) then failwith "Chat pane closed" in
  let* root = page repo in
  ensure_current ();
  let* root = match root with
    | Some id -> Js.Promise.resolve id
    | None when t.fresh ->
        let* created = Sdk_util.create_page_for_repo ~origin:User_edit repo "Chats" in
        (match created with
         | Some (id, _) -> Js.Promise.resolve id
         | None -> Js.Promise.reject (Failure "Chats page was not created"))
    | None -> Js.Promise.reject (Failure "Chats page was removed")
  in
  let* threads = children repo root in
  let present = List.mem_assoc t.thread.uuid threads in
  let* existing = if present then children repo t.thread.uuid else Js.Promise.resolve [] in
  if List.mem_assoc t.answer_id existing then Js.Promise.resolve ()
  else if not present && not t.fresh then Js.Promise.reject (Failure "Chat was removed")
  else
    let block id title =
      Wire.Map [Wire.kw "block/uuid", Wire.Uuid id; Wire.kw "block/title", Wire.String title] in
    let parent = if present then [] else
        [Outliner_ops.insert_blocks [block t.thread.uuid (prefix t.provider ^ t.thread.title)]
           root ~sibling:false] in
    let pair = Outliner_ops.insert_blocks ~bottom:true
        [block t.question_id (role_label t.provider User ^ t.question);
         block t.answer_id (role_label t.provider Assistant ^ t.answer)]
        t.thread.uuid ~sibling:false in
    let* _ = Sdk_util.apply_ops_for_repo ~origin:User_edit ~resolve_refs:false
      ~before_commit:ensure_current repo (parent @ [pair]) (Wire.Map []) in
    Js.Promise.resolve ()

let max_backtick_run text =
  let rec loop index current best =
    if index >= String.length text then max current best
    else if text.[index] = '`' then
      let current = current + 1 in
      loop (index + 1) current (max current best)
    else loop (index + 1) 0 best
  in
  loop 0 0 0

let quote_untrusted_notes notes =
  let fence_length = max 3 (max_backtick_run notes + 1) in
  let fence = String.make fence_length '`' in
  fence ^ "untrusted-notes\n" ^ notes ^ "\n" ^ fence
