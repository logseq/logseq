(** SDL implementation of the shared editor driver, over protocol v1. *)

open Fest.Promise
module Json = Js.Json

external promise_error_message : Js.Promise.error -> string option = "message"
[@@mel.get]

let string_contains haystack needle =
  let n = String.length needle in
  let rec found i =
    i + n > String.length haystack
    || (String.sub haystack i n = needle || found (i + 1))
  in
  found 0

(* The host rejects a click with target_not_found when no visible retained
   node matches at the instant the click is processed. *)
let is_target_not_found error =
  match promise_error_message error with
  | Some message -> string_contains message "target_not_found"
  | None -> false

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

let parent_id node =
  Option.map (fun value -> int_of_float (require "parent" (Json.decodeNumber value)))
    (optional node "parent")

let retained_identifier node =
  Option.bind (optional node "identifier") Json.decodeString

let identifier_starts_with prefix node =
  Option.exists (String.starts_with ~prefix) (retained_identifier node)

let find_ancestor nodes =
  let by_id = Hashtbl.create (List.length nodes) in
  List.iter (fun node -> Hashtbl.add by_id (int node "id") node) nodes;
  let rec find matches node =
    match Option.bind (parent_id node) (Hashtbl.find_opt by_id) with
    | Some parent when matches parent -> Some parent
    | Some parent -> find matches parent
    | None -> None
  in
  find

let is_table_body node = retained_identifier node = Some "virtuoso-item-list"

let uuid json = Option.map (fun value -> require "uuid" (Json.decodeString value)) (optional json "uuid")

let rec block_node json =
  E2e_driver.node (string json "title") (List.map block_node (list json "children"))

let rec find_block matches blocks =
  List.find_map (fun block ->
      if matches block
      then Some block
      else find_block matches (list block "children")) blocks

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
        | "Control" | "Ctrl" -> "Ctrl"
        | "ControlOrMeta" -> if Config.mac then "Meta" else "Ctrl"
        | ("Shift" | "Alt" | "Meta") as modifier -> modifier
        | modifier -> invalid_arg ("Unsupported native key modifier: " ^ modifier)) modifiers
      in
      key, modifiers
  | _ -> invalid_arg ("Invalid native key chord: " ^ chord)

let click_send fixture target_fields =
  let* _ = Native_fixture.request fixture "click" (obj ["target", obj target_fields]) in
  let* _ = Native_fixture.request fixture "wait" (obj []) in
  Js.Promise.resolve ()

(* A click needs a visible retained layout rect at the instant the host
   processes it. Layout can lag behind model readiness at boot, and
   reconciliation can remount a row between resolution and the click.
   Retry target_not_found briefly: selector targets are re-resolved by
   the host on every attempt, so a later frame makes the click land. *)
let click_target fixture target_fields =
  let deadline = Js.Date.now () +. 4000. in
  let rec attempt () =
    Js.Promise.catch
      (fun error ->
        if not (is_target_not_found error) then Playwright.throw_error error
        else if Js.Date.now () < deadline then
          let* () = Native_fixture.delay 75. in
          attempt ()
        else Playwright.throw_error error)
      (click_send fixture target_fields)
  in
  attempt ()

(* Numeric retained ids go stale when reconciliation remounts the row.
   [click_node] re-runs [resolve] against a fresh tree snapshot on every
   attempt instead of retrying a dead id. *)
let click_node fixture description resolve =
  let deadline = Js.Date.now () +. 10_000. in
  let rec loop () =
    let* node = until description resolve in
    Js.Promise.catch
      (fun error ->
        if not (is_target_not_found error) then Playwright.throw_error error
        else if Js.Date.now () < deadline then
          let* () = Native_fixture.delay 75. in
          loop ()
        else Playwright.throw_error error)
      (click_send fixture
        ["id", Json.number (float_of_int (int node "id"))])
  in
  loop ()

let of_fixture fixture =
  let booted = ref false in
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
  let click_target target_fields = click_target fixture target_fields in
  let click field value = click_target [field, value] in
  let click_node description resolve = click_node fixture description resolve in
  let search_result_node ?(nodes_only=false) title () =
      let* nodes = tree ~visible:false [] in
      let by_id = Hashtbl.create (List.length nodes) in
      let children = Hashtbl.create 32 in
      List.iter (fun node ->
        Hashtbl.add by_id (int node "id") node;
        match parent_id node with
        | Some parent when string node "kind" = "text" ->
          let siblings = Option.value (Hashtbl.find_opt children parent) ~default:[] in
          Hashtbl.replace children parent (node :: siblings)
        | _ -> ()) nodes;
      let parent node = Option.bind (parent_id node) (Hashtbl.find_opt by_id) in
      let rec within kind node =
        match parent node with
        | None -> None
        | Some parent when string parent "kind" = kind -> Some parent
        | Some parent -> within kind parent
      in
      let data_attrs node = Option.bind (optional node "dataAttrs") Json.decodeString in
      (* Recently updated rows can match before the worker finishes the
         current query. Page navigation waits for the Nodes row so the click
         targets a result produced for the text just typed. *)
      let rec in_nodes_result node =
        (not nodes_only)
        || match data_attrs node with
           | Some attrs
             when string_contains attrs "data-item-key" && string_contains attrs "node-" ->
               true
           | _ -> (
               match parent node with
               | Some parent -> in_nodes_result parent
               | None -> false)
      in
      let visible node = optional node "rect" <> None in
      let text node =
        Option.bind (optional node "text") Json.decodeString
        |> Option.value ~default:""
      in
      (* Search highlights split a title into siblings. Match their combined
         text inside the result scroller, then click a visible fragment. *)
      Js.Promise.resolve (List.find_map (fun node ->
        if string node "kind" <> "text" || not (in_nodes_result node) then None
        else
          match within "scroll" node with
          | Some scroller when within "dialog" scroller <> None ->
              (match Hashtbl.find_opt children (int node "id") with
               | Some reversed_fragments ->
                   let fragments = List.rev reversed_fragments in
                   if String.concat "" (List.map text fragments) = title
                   then List.find_opt visible fragments else None
               | None ->
                   let is_fragment =
                     match parent node with
                     | Some parent -> string parent "kind" = "text"
                     | None -> false
                   in
                   if not is_fragment && text node = title && visible node
                   then Some node else None)
          | _ -> None) nodes)
  in
  let find_search_result ?nodes_only title =
    until ("search result " ^ title) (search_result_node ?nodes_only title)
  in
  let click_search_result ?nodes_only title =
    click_node ("search result " ^ title) (search_result_node ?nodes_only title)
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
  let wait_for_image_asset () =
    let block_prefix = "ls-block-" in
    until "an image asset on the current page" (fun () ->
      let* current = page () in
      let blocks = list current "blocks" in
      let* nodes = tree ~visible:false [] in
      let ancestor = find_ancestor nodes in
      let asset_uuid node =
        let owner = ancestor (identifier_starts_with block_prefix) node in
        Option.bind (Option.bind owner retained_identifier) (fun identifier ->
          let prefix_len = String.length block_prefix in
          let id = String.sub identifier prefix_len (String.length identifier - prefix_len) in
          if find_block (fun block -> uuid block = Some id) blocks <> None then Some id else None)
      in
      Js.Promise.resolve (List.find_map (fun node ->
        if string node "kind" = "image" && optional node "rect" <> None
        then asset_uuid node else None) nodes))
  in
  let open_page_reference title =
    let* () = click_node ("page reference " ^ title) (fun () ->
      let* nodes = tree ["kind", Json.string "link"; "text", Json.string title] in
      Js.Promise.resolve (match nodes with [node] -> Some node | _ -> None))
    in
    let* _ = await_page title in
    Js.Promise.resolve ()
  in
  let wait_for_linked_reference ~block_text =
    (* On the destination page, the off-page block is rendered in Linked
       References. Inline text runs may include surrounding whitespace. *)
    until ("linked reference containing " ^ block_text) (fun () ->
      let* nodes = tree ["kind", Json.string "text"] in
      let matches node =
        Option.exists
          (fun text -> String.trim (require "retained text" (Json.decodeString text)) = block_text)
          (optional node "text")
      in
      Js.Promise.resolve (if List.exists matches nodes then Some () else None))
  in
  let await_focused_input ~kind description =
    until description (fun () ->
      let* nodes = tree ["kind", Json.string kind] in
      Js.Promise.resolve (if List.exists (fun node -> bool node "focused") nodes
        then Some () else None))
  in
  let click_unique description target =
    click_node description (fun () ->
      let* nodes = tree target in
      Js.Promise.resolve (match nodes with [node] -> Some node | _ -> None))
  in
  let click_text text =
    click_unique ("visible text " ^ text) ["kind", Json.string "text"; "text", Json.string text]
  in
  let run_slash_command ?(prefix = "") command =
    let* _ = await_editor () in
    let* () = type_text (prefix ^ "/") in
    let* () = type_text command in
    click_text command
  in
  let scoped_node matches scope () =
    let* nodes = tree ~visible:false [] in
    let ancestor = find_ancestor nodes in
    Js.Promise.resolve (List.find_opt (fun node ->
      optional node "rect" <> None && matches node && Option.is_some (ancestor scope node))
      nodes)
  in
  let find_scoped_node description matches scope =
    until description (scoped_node matches scope)
  in
  let has_text text node = Option.bind (optional node "text") Json.decodeString = Some text in
  let insert_block_reference ~block_text =
    let* () = type_text "[" in
    let* () = type_text "[" in
    let* () = type_text block_text in
    click_node ("Node reference result " ^ block_text)
      (scoped_node (has_text block_text) (identifier_starts_with "ac-"))
  in
  let wait_for_block_reference ~block_text =
    let* _ = find_scoped_node ("rendered block reference " ^ block_text)
      (has_text block_text) (fun node -> string node "kind" = "link") in
    Js.Promise.resolve ()
  in
  let set_text_property ~name ~value =
    let* editor = await_editor () in
    let* () = run_slash_command ~prefix:" " "Add property" in
    let* () = await_focused_input ~kind:"text-field" "property picker input focus" in
    let* () = type_text name in
    let* () = click_text name in
    let* _ = await_editor ~after:(string editor "uuid") () in
    let* () = type_text value in
    press_key "Enter"
  in
  let wait_for_text_property ~value =
    until ("text property value " ^ value) (fun () ->
      let* nodes = tree ["kind", Json.string "button"; "label", Json.string value] in
      Js.Promise.resolve (if nodes = [] then None else Some ()))
  in
  let wait_for_tagged_object ~block_text =
    until ("tagged object " ^ block_text) (fun () ->
      let* nodes = tree ~visible:false [] in
      let ancestor = find_ancestor nodes in
      (* The same block can also appear in Linked References. *)
      let matches node =
        optional node "rect" <> None
        && Option.exists (fun text -> String.trim text = block_text)
          (Option.bind (optional node "text") Json.decodeString)
        && Option.is_some (ancestor is_table_body node)
      in
      Js.Promise.resolve (if List.exists matches nodes then Some () else None))
  in
  let add_query_text_filter text =
    let* () = click_node "query builder Filter button" (fun () ->
      let* nodes = tree ["kind", Json.string "button"; "label", Json.string "Filter"] in
      Js.Promise.resolve (List.find_opt (identifier_starts_with "qba-") nodes))
    in
    let* () = click_text "Full text search" in
    let* () = click_unique "query text filter input"
      ["identifier", Json.string "query-builder-search"] in
    let* () = type_text text in
    press_key "Enter"
  in
  let set_query_view view =
    let* () = click_unique "query View Type button"
      ["kind", Json.string "button"; "label", Json.string "View Type"] in
    click_text (E2e_driver.query_view_label view)
  in
  let wait_for_query_results ~view block_texts =
    let count = E2e_driver.query_result_count_label (List.length block_texts) in
    let description = E2e_driver.query_view_label view ^ " query results: "
      ^ String.concat ", " block_texts in
    until description (fun () ->
      let* nodes = tree ~visible:false [] in
      let ancestor = find_ancestor nodes in
      (* The result may also be visible in the main outliner. Scope the
         match to the block that owns the query toolbar. *)
      let query_block = List.find_map (fun node ->
        if identifier_starts_with "vtype-" node then
          ancestor (identifier_starts_with "ls-block-") node
        else None) nodes in
      let in_query node =
        optional node "rect" <> None
        && Option.exists (fun owner ->
          Option.is_some (ancestor (fun node -> int node "id" = int owner "id") node))
          query_block
      in
      let in_view node =
        let in_table = Option.is_some (ancestor is_table_body node) in
        match view with
        | E2e_driver.Table -> in_table
        | E2e_driver.List ->
            Option.is_some (ancestor (identifier_starts_with "block-content-") node)
            && not in_table
      in
      let query_nodes = List.filter in_query nodes in
      let has_text text node = Option.bind (optional node "text") Json.decodeString = Some text in
      let has_count = List.exists (has_text count) query_nodes in
      let has_result text = List.exists (fun node -> has_text text node && in_view node) query_nodes in
      Js.Promise.resolve (if has_count && List.for_all has_result block_texts then Some () else None))
  in
  let submit_link ~url ~label =
    let* () = await_focused_input ~kind:"input" "link URL input focus" in
    let* () = type_text url in
    let* () = press_key "Tab" in
    let* () = type_text label in
    click_unique "link Submit button" ["kind", Json.string "button"; "text", Json.string "Submit"]
  in
  let search title =
    let* () = click "identifier" (Json.string "search-button") in
    let* () = await_focused_input ~kind:"input" "search input focus" in
    type_text title
  in
  let run_command title =
    let* () = search title in
    click_search_result title
  in
  let search_open title =
    let landed () =
      let* snapshot = state () in
      Js.Promise.resolve
        (match optional snapshot "page" with
         | Some page -> string page "title" = title
         | None -> false)
    in
    let rec wait_landed remaining =
      let* landed = landed () in
      if landed then Js.Promise.resolve true
      else if remaining <= 0 then Js.Promise.resolve false
      else
        let* () = Native_fixture.delay 100. in
        wait_landed (remaining - 1)
    in
    (* Mirror the web driver's goto_page contract: a dropped result click
       must not turn later page writes into writes on the wrong page. *)
    let rec attempt remaining =
      if remaining <= 0 then
        Js.Exn.raiseError ("Timed out waiting for page " ^ title)
      else
        let* () = search title in
        let* () = click_search_result ~nodes_only:true title in
        let* landed = wait_landed 40 in
        if landed then Js.Promise.resolve ()
        else
          let* () = press_key "Escape" in
          attempt (remaining - 1)
    in
    attempt 3
  in
  let wait_for_text text =
    until text (fun () ->
      let* nodes = tree ["kind", Json.string "text"; "text", Json.string text] in
      Js.Promise.resolve (if nodes = [] then None else Some ()))
  in
  let export_current_page_edn () =
    let* () = run_command "Export page EDN data" in
    let* () = wait_for_text "Copied page's data!" in
    Native_fixture.read_clipboard ()
  in
  let import_edn data =
    let* () = run_command "Import EDN data" in
    let* () = await_focused_input ~kind:"textarea" "EDN import prompt focus" in
    let* () = Native_fixture.write_clipboard fixture data in
    let* () = press_key "Ctrl+V" in
    let* () = click_target ["kind", Json.string "button"; "text", Json.string "Import"] in
    wait_for_text "Import successful!"
  in
  let search_open_in_right_sidebar title =
    let* () = search title in
    let* _ = find_search_result ~nodes_only:true title in
    press_key "Shift+Enter"
  in
  let wait_for_right_sidebar_block ~block_text =
    let* _ = find_scoped_node ("right sidebar block " ^ block_text)
      (has_text block_text) (identifier_starts_with "sidebar-panel-content-") in
    Js.Promise.resolve ()
  in
  let new_page () =
    let* () =
      if !booted then Js.Promise.resolve ()
      else
        let* () = until "native app boot" (fun () ->
          let* snapshot = state () in
          match string snapshot "phase", optional snapshot "repo", string snapshot "journalsStatus" with
          | "ready", Some _, "loaded" -> Js.Promise.resolve (Some ())
          | "failed", _, _ -> Js.Exn.raiseError "Native app boot failed"
          | _ -> Js.Promise.resolve None)
        in
        booted := true;
        Js.Promise.resolve ()
    in
    let title = "page " ^ Native_fixture.random_uuid () in
    let* () = search title in
    let* () = click_search_result (Printf.sprintf "Create page called '%s'" title) in
    let* _ = await_page title in
    let* _ = await_editor () in
    Js.Promise.resolve ()
  in
  let move_caret_to_end uuid =
    let* () = press_key "End" in
    let* _ =
      until "the caret at the end of the block" (fun () ->
        let* snapshot = state () in
        match optional snapshot "editing" with
        | Some editor
          when string editor "uuid" = uuid
               && int editor "caret" = String.length (string editor "text") ->
            Js.Promise.resolve (Some ())
        | _ -> Js.Promise.resolve None)
    in
    Js.Promise.resolve ()
  in

  let open_last_block () =
    let* page = page () in
    let* _ = match last_block (list page "blocks") with
      | None ->
          let page_uuid = require "current page UUID" (uuid page) in
          let* () = click "parentBlockUuid" (Json.string page_uuid) in
          let* editor = await_editor () in
          move_caret_to_end (string editor "uuid")
      | Some block ->
          let uuid = string block "uuid" in
          let* snapshot = state () in
          let* () = match optional snapshot "editing" with
            | Some editor when string editor "uuid" = uuid -> Js.Promise.resolve ()
            | _ -> click "identifier" (Json.string ("block-content-" ^ uuid))
          in
          let* _ = await_editor ~uuid () in
          move_caret_to_end uuid
    in
    Js.Promise.resolve ()
  in
  let open_block ~block_text =
    let* page = page () in
    let block = require ("block titled " ^ block_text)
      (find_block (fun block -> string block "title" = block_text) (list page "blocks")) in
    let uuid = string block "uuid" in
    let* () = click_node ("main outliner block " ^ block_text)
      (scoped_node
        (fun node -> retained_identifier node = Some ("block-content-" ^ uuid))
        (fun node -> retained_identifier node = Some "main-content-container")) in
    let* _ = await_editor ~uuid () in
    move_caret_to_end uuid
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
            let id = string editor "uuid" in
            (match find_block (fun block -> uuid block = Some id) (list page "blocks") with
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
  ; open_page_reference
  ; history_back = (fun () -> click "identifier" (Json.string "nav-back"))
  ; history_forward = (fun () -> click "identifier" (Json.string "nav-fwd"))
  ; restart_app = (fun () -> Native_fixture.restart fixture)
  ; export_current_page_edn
  ; import_edn
  ; insert_block_reference
  ; wait_for_block_reference
  ; wait_for_linked_reference
  ; set_text_property
  ; wait_for_text_property
  ; wait_for_tagged_object
  ; open_block
  ; add_query_text_filter
  ; set_query_view
  ; wait_for_query_results
  ; run_slash_command = (fun command -> run_slash_command command)
  ; submit_link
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
  ; copy = (fun () -> press_key "ControlOrMeta+C")
  ; paste = (fun () -> press_key "ControlOrMeta+V")
  ; undo = (fun () -> press_key "ControlOrMeta+Z")
  ; redo = (fun () -> press_key "ControlOrMeta+Y")
  ; search_open
  ; toggle_right_sidebar =
      (fun () -> click "identifier" (Json.string "rs-toggle"))
  ; search_open_in_right_sidebar
  ; wait_for_right_sidebar_block
  ; right_sidebar_open = (fun () ->
      let* snapshot = state () in
      Js.Promise.resolve (bool snapshot "rightSidebarOpen"))
  ; clipboard_write = Native_fixture.write_clipboard fixture
  ; clipboard_write_png = (fun ~base64 -> Native_fixture.write_clipboard_png fixture base64)
  ; wait_for_image_asset
  ; wait_ms = (fun ms ->
      let* () = Native_fixture.delay ms in
      wait ())
  }
