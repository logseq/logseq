(** The shared editor scenarios run here against the SDL host. *)

let shared_test name scenario =
  Fest.Promise.test name (fun () ->
    Native_fixture.with_host (fun fixture ->
      scenario (E2e_driver_native.of_fixture fixture)))

let capabilities = if Config.mac then [] else [ Shared_registry.Os_clipboard ]

let () =
  Fest.Promise.test "native-search-result-keys" (fun () ->
    let open E2e_driver_native in
    let node id parent kind key text =
      obj ["id", Json.number id; "parent", Json.number parent; "kind", Json.string kind;
           "cmdkItemKey", key; "text", Json.string text; "rect", obj []]
    in
    let recent = [node 1. 0. "box" (Json.string "recent-42") "";
                  node 2. 1. "text" Json.null "My page"] in
    let result = [node 3. 0. "box" (Json.string "node-42-0") "";
                  node 4. 3. "text" Json.null "";
                  node 5. 4. "text" Json.null "My ";
                  node 6. 4. "text" Json.null "page"] in
    let find = search_result_key ~nodes_only:true in
    Fest.deep_equal (find "My page" recent) None Fest.expect;
    Fest.deep_equal (find "My page" (recent @ result)) (Some "node-42-0") Fest.expect;
    Fest.deep_equal (find "page" result) None Fest.expect;
    Js.Promise.resolve ())

let () =
  List.iter
    (fun (entry : Shared_registry.scenario) -> shared_test entry.name entry.run)
    (Shared_registry.supported capabilities)

let () =
  let open Fest.Promise in
  let source_test kind =
    Fest.Promise.test ("native-" ^ kind ^ "-block-opens-editor") (fun () ->
    Native_fixture.with_host (fun fixture ->
      let module Driver = E2e_driver_native in
      let driver = Driver.of_fixture fixture in
      let request op fields = Native_fixture.request fixture op (Driver.obj fields) in
      let textarea ?(matches = fun _ -> true) () =
        let* tree = request "tree"
            ["target", Driver.obj ["kind", Js.Json.string "textarea"];
             "visible", Js.Json.boolean true] in
        Js.Promise.resolve (match Driver.list tree "nodes" with
          | [node] when matches node -> Some node
          | _ -> None)
      in
      let* () = driver.new_page () in
      let* () = driver.run_slash_command (String.capitalize_ascii kind ^ " block") in
      let* () = E2e_driver_native.click_node fixture "the visible code editor" (fun () -> textarea ()) in
      let* _ = Driver.until "the focused code editor"
          (textarea ~matches:(fun node -> Driver.bool node "focused")) in
      let type_source source = request "type" ["text", Js.Json.string source] in
      let expect_source source =
        Driver.until "source text in the focused editor"
          (textarea ~matches:(fun node ->
            Driver.bool node "focused" &&
            Option.bind (Driver.optional node "text") Js.Json.decodeString = Some source)) in
      let source = "const café = 1; /" in
      let* _ = type_source source in
      let* _ = expect_source source in
      let* () = driver.press_key "ControlOrMeta+k" in
      let* _ = expect_source source in
      let* () = driver.press_key "ControlOrMeta+Shift+p" in
      let* _ = expect_source source in
      let* () = driver.press_key "ControlOrMeta+b" in
      let* () = driver.press_key "ControlOrMeta+Enter" in
      let* _ = type_source "second" in
      let* () = driver.press_key "Shift+Enter" in
      let* _ = type_source "third" in
      let* _ = expect_source (source ^ "\nsecond\nthird") in
      let* () = driver.press_key "Escape" in
      let* _ = Driver.until "source editor lost focus" (fun () ->
        let* current = textarea ~matches:(fun node -> Driver.bool node "focused") () in
        Js.Promise.resolve (if Option.is_none current then Some () else None)) in
      Js.Promise.resolve ())) in
  List.iter source_test ["code"; "math"]

let () =
  let open Fest.Promise in
  Fest.Promise.test "native-block-selection-scroll" (fun () ->
    Native_fixture.with_host (fun fixture ->
      let open E2e_driver_native in
      let driver = of_fixture fixture in
      let press = driver.press_key in
      let request op fields = Native_fixture.request fixture op (obj fields) in
      let* journal = until "the initial journal" (fun () ->
        let* state = request "state" [] in
        Js.Promise.resolve (match list state "journals" with day :: _ -> uuid day | [] -> None)) in
      let* () = click_target fixture ["parentBlockUuid", Json.string journal] in
      (* Keep the parent's fold control above the viewport while its children are visible. *)
      let* () = driver.new_blocks [String.concat "\n" (List.init 60 (fun _ -> "line")); "nice"] in
      let* () = press "Tab" in
      let* () = press "Enter" in
      let* () = driver.new_blocks ["good"; "bingo"] in
      let* () = press "Tab" in
      let* () = driver.exit_edit () in
      let* () = press "Escape" in
      let* () = click_target fixture ["text", Json.string "nice"] in
      let* () = driver.exit_edit () in
      let visible_rows () =
        let* tree = request "tree" ["visible", Json.boolean true] in
        Js.Promise.resolve (List.filter_map (fun node ->
          match Option.bind (optional node "text") Json.decodeString with
          | Some ("nice" | "good" | "bingo" as text) -> Some (text, int (field node "rect") "y")
          | _ -> None) (list tree "nodes"))
      in
      let selected () =
        let* state = request "state" [] in
        Js.Promise.resolve (list state "selected")
      in
      let* initial = selected () in
      Fest.deep_equal (List.length initial) 1 Fest.expect;
      let* before = visible_rows () in
      Fest.deep_equal (List.map fst before) ["nice"; "good"; "bingo"] Fest.expect;
      let* () = press "Shift+ArrowDown" in
      let* extended = selected () in
      Fest.deep_equal (List.length extended) 2 Fest.expect;
      let* after = visible_rows () in
      Fest.deep_equal after before Fest.expect;
      let* () = press "Shift+ArrowUp" in
      let* restored = selected () in
      Fest.deep_equal restored initial Fest.expect;
      let* contracted = visible_rows () in
      Fest.deep_equal contracted before Fest.expect;
      Js.Promise.resolve ()))

let () =
  let open Fest.Promise in
  Fest.Promise.test "journal-text-property-children-stay-live" (fun () ->
    Native_fixture.with_host (fun fixture ->
      let open E2e_driver_native in
      let driver = of_fixture fixture in
      let request op fields = Native_fixture.request fixture op (obj fields) in
      let* journal = until "the initial journal" (fun () ->
        let* state = request "state" [] in
        Js.Promise.resolve (match string state "journalsStatus", list state "journals" with
          | "loaded", day :: _ -> uuid day
          | _ -> None)) in
      let* () = click_target fixture ["parentBlockUuid", Json.string journal] in
      let* () = driver.new_blocks ["Journal owner"] in
      let* () = driver.set_text_property ~name:"Description" ~value:"Root value" in
      let* () = driver.new_blocks ["First"; "Second"; "Third"; "Fourth"] in
      let order expected =
        until ("visible property rows " ^ String.concat ", " expected) (fun () ->
          let* tree = request "tree" ["visible", Json.boolean true] in
          let rows = List.filter_map (fun node ->
            match Option.bind (optional node "text") Json.decodeString with
            | Some ("First" | "Second" | "Third" | "Fourth" as text) ->
                Some (text, int node "id")
            | _ -> None) (list tree "nodes") in
          Js.Promise.resolve (if List.map fst rows = expected then Some rows else None))
      in
      let initial = ["First"; "Second"; "Third"; "Fourth"] in
      let* rows = order initial in
      let first = List.assoc "First" rows in
      let press = driver.press_key in
      let move key = press ((if Config.mac then "Meta" else "Alt") ^ "+Shift+" ^ key) in
      let* () = move "ArrowUp" in
      let* _ = order ["First"; "Second"; "Fourth"; "Third"] in
      let* () = move "ArrowDown" in
      let* _ = order initial in
      let* () = press "Escape" in
      let* () = press "Shift+ArrowUp" in
      let* () = move "ArrowUp" in
      let* _ = order ["First"; "Third"; "Fourth"; "Second"] in
      let* () = move "ArrowDown" in
      let* _ = order initial in
      let* () = press "Backspace" in
      let* remaining = order ["First"; "Second"] in
      Fest.deep_equal (List.assoc "First" remaining) first Fest.expect;
      let* _ = until "focus on the previous child" (fun () ->
        let* text = driver.editing_text () in
        Js.Promise.resolve (if text = Some "Second" then Some () else None)) in
      let* () = press "Enter" in
      let* () = press "Enter" in
      let* _ = request "type" ["text", Json.string "Continued"] in
      until "typing after consecutive Enter presses" (fun () ->
        let* text = driver.editing_text () in
        Js.Promise.resolve (if text = Some "Continued" then Some () else None))))

let () =
  let open Fest.Promise in
  Fest.Promise.test "number-pill-commits-input-and-keeps-keyboard-focus" (fun () ->
    Native_fixture.with_host (fun fixture ->
      let open E2e_driver_native in
      let driver = of_fixture fixture in
      let request op fields = Native_fixture.request fixture op (obj fields) in
      let type_text text =
        let* _ = request "type" ["text", Json.string text] in
        Js.Promise.resolve () in
      let find matches () =
        let* tree = request "tree" ["visible", Json.boolean true] in
        Js.Promise.resolve (List.find_opt matches (list tree "nodes")) in
      let focused kind =
        until ("focused " ^ kind) (find (fun n -> string n "kind" = kind && bool n "focused")) in
      let value text =
        until ("number value " ^ text) (find (fun n ->
          string n "kind" = "button" && Option.bind (optional n "label") Json.decodeString = Some text)) in
      let click kind text =
        click_target fixture ["kind", Json.string kind; "text", Json.string text] in
      let press = driver.press_key in
      let* () = driver.new_page () in
      let* () = driver.new_blocks ["Owner "] in
      let* () = driver.run_slash_command "Add property" in
      let* _ = focused "text-field" in
      let* () = type_text "Points" in
      let* () = click "text" "+ New option: Points" in
      let* () = click "menu-item" "Number" in
      let* _ = focused "text-field" in
      let* () = type_text "42" in
      let* () = click "text" "+ New option: 42" in
      let replace text =
        let* _ = focused "text-field" in
        let* () = press "ControlOrMeta+a" in
        type_text text in
      let* _ = value "42" in
      let* () = click_target fixture ["kind", Json.string "button"; "label", Json.string "42"] in
      let* () = replace "123" in
      let* () = press "Enter" in
      let* _ = value "123" in
      let* () = press "ArrowUp" in
      let* _ = until "the owner editor" (fun () -> driver.editing_text ()) in
      let* () = press "ArrowDown" in
      let* _ = until "the first pill" (find (fun n ->
        identifier_starts_with "property-nav-" n && bool n "focused")) in
      let* () = press "Enter" in
      let* () = replace "0" in
      let* () = press "Escape" in
      let* _ = value "0" in
      let* () = press "Enter" in
      let* () = replace "27" in
      let* () = click_node fixture "outside the pill" (find (identifier_starts_with "block-content-")) in
      let* _ = value "27" in
      Js.Promise.resolve ()))
