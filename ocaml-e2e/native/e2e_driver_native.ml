(** Linux SDL implementation of the shared editor driver, over protocol v1. *)

open Fest.Promise
module Json = Js.Json

let obj fields = Json.object_ (Js.Dict.fromList fields)

let require name = function
  | Some value -> value
  | None -> Js.Exn.raiseError ("Invalid native control response: " ^ name)

let field json name =
  let fields = require "expected object" (Json.decodeObject json) in
  require name (Js.Dict.get fields name)

let string json name = require name (Json.decodeString (field json name))
let int json name = int_of_float (require name (Json.decodeNumber (field json name)))
let bool json name = require name (Json.decodeBoolean (field json name))
let list json name = Array.to_list (require name (Json.decodeArray (field json name)))
let optional json name =
  let value = field json name in
  if Json.test value Json.Null then None else Some value

let uuid json = Option.map (fun value -> require "uuid" (Json.decodeString value)) (optional json "uuid")

let rec block_node json =
  E2e_driver.node (string json "title") (List.map block_node (list json "children"))

let rec find_block id blocks =
  List.find_map (fun block ->
      if uuid block = Some id
      then Some block
      else find_block id (list block "children")) blocks

let rec last_block blocks =
  match List.rev blocks with
  | [] -> None
  | block :: _ ->
      match last_block (list block "children") with
      | None -> Some block
      | Some _ as last -> last

let until description read =
  let deadline = Js.Date.now () +. 10_000. in
  let rec poll () =
    let* value = read () in
    match value with
    | Some value -> Js.Promise.resolve value
    | None when Js.Date.now () >= deadline ->
        Js.Exn.raiseError ("Timed out waiting for " ^ description)
    | None ->
        let* () = Native_fixture.delay 25. in
        poll ()
  in
  poll ()

let key_chord chord =
  match List.rev (String.split_on_char '+' chord) with
  | key :: modifiers when key <> "" ->
      let key = match key with
        | "Enter" -> "Return"
        | "ArrowUp" -> "Up"
        | "ArrowDown" -> "Down"
        | "ArrowLeft" -> "Left"
        | "ArrowRight" -> "Right"
        | key -> key
      in
      let modifiers = List.rev_map (function
        | "Control" | "Ctrl" | "ControlOrMeta" -> "Ctrl"
        | ("Shift" | "Alt" | "Meta") as modifier -> modifier
        | modifier -> invalid_arg ("Unsupported native key modifier: " ^ modifier)) modifiers
      in
      key, modifiers
  | _ -> invalid_arg ("Invalid native key chord: " ^ chord)

let of_fixture fixture =
  let request op fields = Native_fixture.request fixture op (obj fields) in
  let state () = request "state" [] in
  let wait () =
    let* _ = request "wait" [] in
    Js.Promise.resolve ()
  in
  let send op fields =
    let* _ = request op fields in
    wait ()
  in
  let tree ?(visible = true) target =
    let* result = request "tree" ["target", obj target; "visible", Json.boolean visible] in
    Js.Promise.resolve (list result "nodes")
  in
  let press_key chord =
    let key, modifiers = key_chord chord in
    send "key" ["key", Json.string key; "modifiers", Json.array (Array.of_list (List.map Json.string modifiers))]
  in
  let type_text text = send "type" ["text", Json.string text] in
  let click field value = send "click" ["target", obj [field, value]] in
  let click_id node = click "id" (Json.number (float_of_int (int node "id"))) in
  let find_text text =
    until ("the retained text " ^ text) (fun () ->
      let* nodes = tree ["text", Json.string text] in
      Js.Promise.resolve (match nodes with [node] -> Some node | _ -> None))
  in
  let await_editor ?uuid ?after () =
    until "the focused block editor" (fun () ->
      let* snapshot = state () in
      match optional snapshot "editing" with
      | Some editor
        when (uuid = None || uuid = Some (string editor "uuid"))
             && after <> Some (string editor "uuid") ->
          (* A blank native editor can own focus before it has a visible rect. *)
          let* nodes = tree ~visible:false ["kind", Json.string "extension:logseq-editor"] in
          Js.Promise.resolve (if List.exists (fun node -> bool node "focused") nodes
            then Some editor else None)
      | _ -> Js.Promise.resolve None)
  in
  let page () =
    until "the current page" (fun () ->
      let* snapshot = state () in
      Js.Promise.resolve (optional snapshot "page"))
  in
  let await_page title =
    until ("page " ^ title) (fun () ->
      let* snapshot = state () in
      match optional snapshot "page" with
      | Some page when string page "title" = title -> Js.Promise.resolve (Some page)
      | _ -> Js.Promise.resolve None)
  in
  let search title =
    let* () = click "identifier" (Json.string "search-button") in
    let* () = until "search input focus" (fun () ->
      let* nodes = tree ["kind", Json.string "input"] in
      Js.Promise.resolve (if List.exists (fun node -> bool node "focused") nodes
        then Some () else None))
    in
    type_text title
  in
  let new_page () =
    let* () = until "native app boot" (fun () ->
      let* snapshot = state () in
      match string snapshot "phase", optional snapshot "repo" with
      | "ready", Some _ -> Js.Promise.resolve (Some ())
      | "failed", _ -> Js.Exn.raiseError "Native app boot failed"
      | _ -> Js.Promise.resolve None)
    in
    let title = "page " ^ Native_fixture.random_uuid () in
    let* () = search title in
    let* result = find_text (Printf.sprintf "Create page called '%s'" title) in
    let* () = click_id result in
    let* _ = await_page title in
    let* _ = await_editor () in
    Js.Promise.resolve ()
  in
  let open_last_block () =
    let* page = page () in
    let* _ = match last_block (list page "blocks") with
      | None ->
          let page_uuid = require "current page UUID" (uuid page) in
          let* () = click "parentBlockUuid" (Json.string page_uuid) in
          await_editor ()
      | Some block ->
          let uuid = string block "uuid" in
          let* snapshot = state () in
          let* () = match optional snapshot "editing" with
            | Some editor when string editor "uuid" = uuid -> Js.Promise.resolve ()
            | _ -> click "identifier" (Json.string ("block-content-" ^ uuid))
          in
          await_editor ~uuid ()
    in
    Js.Promise.resolve ()
  in
  let input_text text =
    let* _ = await_editor () in
    if text = "" then Js.Promise.resolve () else type_text text
  in
  let new_blocks texts =
    let rec append = function
      | [] -> Js.Promise.resolve ()
      | text :: rest ->
          let* editor = await_editor () in
          let* () = press_key "Enter" in
          let* _ = await_editor ~after:(string editor "uuid") () in
          let* () = input_text text in
          append rest
    in
    match texts with
    | [] -> Js.Promise.resolve ()
    | text :: rest ->
        let* () = input_text text in
        append rest
  in
  let exit_edit () =
    let* snapshot = state () in
    let* () = press_key "Escape" in
    until "the closed editor and its saved block" (fun () ->
      let* current = state () in
      let saved = match optional snapshot "editing", optional current "page" with
        | Some editor, Some page ->
            let title = string editor "text" in
            (match find_block (string editor "uuid") (list page "blocks") with
             | Some block -> string block "title" = title
             | None -> title = "")
        | _ -> true
      in
      Js.Promise.resolve (if optional current "editing" = None && saved then Some () else None))
  in
  let select_blocks count =
    let rec extend remaining =
      if remaining = 0 then Js.Promise.resolve ()
      else
        let* () = press_key "Shift+ArrowUp" in
        extend (remaining - 1)
    in
    if count < 0 then invalid_arg "Negative native block selection count";
    let* () = extend count in
    until "selected blocks" (fun () ->
      let* snapshot = state () in
      Js.Promise.resolve (if List.length (list snapshot "selected") >= count then Some () else None))
  in
  { E2e_driver.new_page
  ; current_page_name = (fun () ->
      let* page = page () in
      Js.Promise.resolve (string page "title"))
  ; open_last_block
  ; new_blocks
  ; input_text
  ; press_key
  ; exit_edit
  ; editing_text = (fun () ->
      let* snapshot = state () in
      Js.Promise.resolve (Option.map (fun editor -> string editor "text") (optional snapshot "editing")))
  ; blocks_tree = (fun () ->
      let* page = page () in
      Js.Promise.resolve (List.map block_node (list page "blocks")))
  ; select_blocks
  ; copy = (fun () -> press_key "Ctrl+C")
  ; paste = (fun () -> press_key "Ctrl+V")
  ; undo = (fun () -> press_key "Ctrl+Z")
  ; redo = (fun () -> press_key "Ctrl+Y")
  ; search_open = (fun title ->
      let* () = search title in
      let* result = find_text title in
      let* () = click_id result in
      let* _ = await_page title in
      Js.Promise.resolve ())
  ; clipboard_write = Native_fixture.write_clipboard fixture
  ; wait_ms = (fun ms ->
      let* () = Native_fixture.delay ms in
      wait ())
  }
