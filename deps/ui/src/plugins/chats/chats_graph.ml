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
