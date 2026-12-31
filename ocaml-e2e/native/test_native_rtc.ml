(** Two-client native RTC smoke lane. Graph provisioning uses the real
    all-graphs/new-graph UI; sync behavior is asserted through semantic
    native block readbacks in both directions. *)

open Fest.Promise
module Driver = E2e_driver_native

let request fixture op fields =
  Native_fixture.request fixture op (Driver.obj fields)

let state fixture = request fixture "state" []

let until ?(timeout_ms = 30_000.) description read =
  let deadline = Js.Date.now () +. timeout_ms in
  let rec poll () =
    let* value = read () in
    match value with
    | Some value -> Js.Promise.resolve value
    | None when Js.Date.now () >= deadline ->
        Js.Exn.raiseError ("Timed out waiting for " ^ description)
    | None ->
        let* () = Native_fixture.delay 100. in
        poll ()
  in
  poll ()

let click_fields fixture fields = Driver.click_target fixture fields

let click fixture field value = click_fields fixture [ field, value ]

let click_identifier fixture identifier =
  click fixture "identifier" (Js.Json.string identifier)

let click_button fixture text =
  click_fields fixture
    [ "kind", Js.Json.string "button"; "text", Js.Json.string text ]

let click_menu_item fixture text =
  click_fields fixture
    [ "kind", Js.Json.string "menu-item"; "text", Js.Json.string text ]

let wait_repo fixture repo =
  until ("repo " ^ repo) (fun () ->
    let* snapshot = state fixture in
    match Driver.optional snapshot "repo" with
    | Some value when Driver.require "repo" (Js.Json.decodeString value) = repo ->
        Js.Promise.resolve (Some ())
    | _ -> Js.Promise.resolve None)

let wait_visible_text ?timeout_ms fixture text =
  until ?timeout_ms ("visible text " ^ text) (fun () ->
    let* result =
      request fixture "tree"
        [ "target", Driver.obj [ "kind", Js.Json.string "text"; "text", Js.Json.string text ]
        ; "visible", Js.Json.boolean true ]
    in
    Js.Promise.resolve
      (match Driver.list result "nodes" with node :: _ -> Some node | [] -> None))

let goto_all_graphs fixture driver =
  ignore driver;
  let* _ = request fixture "navigate" [ "path", Js.Json.string "#/graphs" ] in
  let* _ = request fixture "wait" [] in
  until "the all-graphs route" (fun () ->
    let* snapshot = state fixture in
    Js.Promise.resolve (if Driver.string snapshot "route" = "/graphs" then Some () else None))

let create_remote_graph fixture driver name =
  let* () = goto_all_graphs fixture driver in
  let* () = click_button fixture "Create a new graph" in
  let* _ = request fixture "type" [ "text", Js.Json.string name ] in
  let* _ = request fixture "wait" [] in
  let* () = click_identifier fixture "rtc-sync" in
  let* () = click_identifier fixture "rtc-graph-e2ee" in
  let* () = click_button fixture "Submit" in
  wait_repo fixture ("logseq_db_" ^ name)

let download_remote_graph fixture driver name =
  let* () = goto_all_graphs fixture driver in
  (* The row can take a while to appear; the click itself re-resolves the
     row on every attempt so a remount cannot stale the numeric id. *)
  let* _ = wait_visible_text ~timeout_ms:60_000. fixture name in
  let* () =
    Driver.click_node fixture ("remote graph row " ^ name) (fun () ->
      let* result =
        request fixture "tree"
          [ "target", Driver.obj [ "kind", Js.Json.string "text"; "text", Js.Json.string name ]
          ; "visible", Js.Json.boolean true ]
      in
      Js.Promise.resolve
        (match Driver.list result "nodes" with node :: _ -> Some node | [] -> None))
  in
  wait_repo fixture ("logseq_db_" ^ name)

let string_contains haystack needle =
  let lh = String.length haystack and ln = String.length needle in
  let rec loop i =
    i + ln <= lh
    && (String.sub haystack i ln = needle || loop (i + 1))
  in
  ln = 0 || loop 0

let rec tree_has_text text nodes =
  List.exists
    (fun (node : E2e_driver.block_node) ->
      string_contains node.content text || tree_has_text text node.children)
    nodes

let wait_rtc_idle fixture =
  until "RTC idle" (fun () ->
    let* snapshot = state fixture in
    match Driver.optional snapshot "rtc" with
    | Some rtc ->
        let optint name = Js.Json.decodeNumber (Driver.field rtc name) |> Option.map int_of_float in
        let idle =
          optint "localTx" <> None
          && optint "localTx" = optint "remoteTx"
          && Driver.int rtc "pendingLocal" = 0
          && Driver.int rtc "pendingServer" = 0
          && Driver.int rtc "pendingAsset" = 0
        in
        Js.Promise.resolve (if idle then Some () else None)
    | None -> Js.Promise.resolve None)

let wait_block_text driver text =
  until ("synced block " ^ text) (fun () ->
    let* tree = driver.E2e_driver.blocks_tree () in
    Js.Promise.resolve (if tree_has_text text tree then Some () else None))

let graph_name () =
  Printf.sprintf "native-rtc-%.0f-%04x"
    (Js.Date.getTime (Js.Date.make ()))
    (int_of_float (Js.Math.random () *. 65536.) land 0xffff)


let wait_expected_tree driver expected =
  until "expected block tree" (fun () ->
    let* tree = driver.E2e_driver.blocks_tree () in
    Js.Promise.resolve (if E2e_driver.equal_tree tree expected then Some () else None))

let current_page_uuid fixture =
  let* snapshot = state fixture in
  let page = Driver.require "current page" (Driver.optional snapshot "page") in
  Js.Promise.resolve (Driver.require "current page uuid" (Driver.uuid page))

let open_page_uuid fixture uuid =
  let* _ = request fixture "navigate" [ "path", Js.Json.string ("#/page/" ^ uuid) ] in
  let* _ = request fixture "wait" [] in
  Js.Promise.resolve ()

let with_rtc_pair f =
  Native_fixture.with_host (fun fixture1 ->
    Native_fixture.with_host (fun fixture2 ->
      let driver1 = Driver.of_fixture fixture1 in
      let driver2 = Driver.of_fixture fixture2 in
      let name = graph_name () in
      let* () = create_remote_graph fixture1 driver1 name in
      let* () = wait_rtc_idle fixture1 in
      let* () = download_remote_graph fixture2 driver2 name in
      let* () = wait_rtc_idle fixture2 in
      f fixture1 fixture2 driver1 driver2))

let rename_current_page fixture driver new_name =
  let* snapshot = state fixture in
  let page = Driver.require "current page" (Driver.optional snapshot "page") in
  let uuid = Driver.require "current page uuid" (Driver.uuid page) in
  let* () = click_identifier fixture ("block-content-" ^ uuid) in
  (* Home and End only span one visual line when the title wraps. *)
  let* () = driver.E2e_driver.press_key "ControlOrMeta+a" in
  let* _ = request fixture "type" [ "text", Js.Json.string new_name ] in
  let* _ = request fixture "wait" [] in
  let* () = driver.E2e_driver.press_key "Enter" in
  until ("current page title " ^ new_name) (fun () ->
    let* current = state fixture in
    match Driver.optional current "page" with
    | Some page when Driver.string page "title" = new_name -> Js.Promise.resolve (Some ())
    | _ -> Js.Promise.resolve None)

let delete_current_page fixture =
  let* () = click_identifier fixture "toolbar-dots-btn" in
  let* () = click_menu_item fixture "Delete page" in
  click_button fixture "Delete page"

let assert_page_absent fixture driver title =
  let* () = driver.E2e_driver.press_key "ControlOrMeta+k" in
  let* _ = request fixture "type" [ "text", Js.Json.string title ] in
  let* _ = request fixture "wait" [] in
  let create_title = Printf.sprintf "Create page called '%s'" title in
  let* _ = wait_visible_text ~timeout_ms:10_000. fixture create_title in
  let* _ = request fixture "key" [ "key", Js.Json.string "Escape" ] in
  let* _ = request fixture "wait" [] in
  Js.Promise.resolve ()


let set_rtc fixture running =
  let* _ = request fixture "rtc" [ "running", Js.Json.boolean running ] in
  let* _ = request fixture "wait" [] in
  Js.Promise.resolve ()


let native_client fixture driver : Shared_rtc.client =
  { driver
  ; with_driver = (fun f -> f driver)
  ; rtc_stop = (fun () -> set_rtc fixture false)
  ; rtc_start = (fun () -> set_rtc fixture true)
  ; wait_rtc_idle = (fun () -> wait_rtc_idle fixture)
  }

let () =
  Fest.Promise.test "native-rtc-two-client-block-sync" (fun () ->
    Native_fixture.with_host (fun fixture1 ->
      Native_fixture.with_host (fun fixture2 ->
        let driver1 = Driver.of_fixture fixture1 in
        let driver2 = Driver.of_fixture fixture2 in
        let name = graph_name () in
        let* () = create_remote_graph fixture1 driver1 name in
        let* () = wait_rtc_idle fixture1 in
        let* () = download_remote_graph fixture2 driver2 name in
        let* () = wait_rtc_idle fixture2 in
        let* () = driver1.E2e_driver.new_page () in
        let* page_name = driver1.E2e_driver.current_page_name () in
        let forward = "native rtc forward " ^ Native_fixture.random_uuid () in
        let* () = driver1.E2e_driver.new_blocks [ forward ] in
        let* () = driver1.E2e_driver.exit_edit () in
        let* () = wait_rtc_idle fixture1 in
        let* () = driver2.E2e_driver.search_open page_name in
        let* () = wait_block_text driver2 forward in
        let* () = wait_rtc_idle fixture2 in
        let backward = "native rtc backward " ^ Native_fixture.random_uuid () in
        let* () = driver2.E2e_driver.open_last_block () in
        let* () = driver2.E2e_driver.new_blocks [ ""; backward ] in
        let* () = driver2.E2e_driver.exit_edit () in
        let* () = wait_rtc_idle fixture2 in
        wait_block_text driver1 backward)))

let () =
  Fest.Promise.test "native-rtc-outliner-structure-sync" (fun () ->
    with_rtc_pair (fun fixture1 fixture2 driver1 driver2 ->
      let* () = driver1.E2e_driver.new_page () in
      let* page_name = driver1.E2e_driver.current_page_name () in
      let suffix = Native_fixture.random_uuid () in
      let b0 = "rtc structure root " ^ suffix in
      let b1 = "rtc structure child " ^ suffix in
      let b2 = "rtc structure leaf " ^ suffix in
      let leaf text = E2e_driver.leaf text in
      let node text children = E2e_driver.node text children in
      let initial = [ leaf b0; leaf b1; leaf b2 ] in
      let* () = driver1.E2e_driver.new_blocks [ b0; b1; b2 ] in
      let* () = driver1.E2e_driver.exit_edit () in
      let* () = wait_rtc_idle fixture1 in
      let* () = driver2.E2e_driver.search_open page_name in
      let* () = wait_expected_tree driver2 initial in

      let* () = driver1.E2e_driver.open_block ~block_text:b1 in
      let* () = driver1.E2e_driver.press_key "Tab" in
      let* () = driver1.E2e_driver.exit_edit () in
      let* () = wait_rtc_idle fixture1 in
      let first_indent = [ node b0 [ leaf b1 ]; leaf b2 ] in
      let* () = wait_expected_tree driver2 first_indent in

      let* () = driver2.E2e_driver.open_block ~block_text:b2 in
      let* () = driver2.E2e_driver.press_key "Tab" in
      let* () = driver2.E2e_driver.press_key "Tab" in
      let* () = driver2.E2e_driver.exit_edit () in
      let* () = wait_rtc_idle fixture2 in
      let nested = [ node b0 [ node b1 [ leaf b2 ] ] ] in
      let* () = wait_expected_tree driver1 nested in

      let* () = driver1.E2e_driver.open_block ~block_text:b2 in
      let* () = driver1.E2e_driver.press_key "Shift+Tab" in
      let* () = driver1.E2e_driver.exit_edit () in
      let* () = wait_rtc_idle fixture1 in
      let outdented = [ node b0 [ leaf b1; leaf b2 ] ] in
      wait_expected_tree driver2 outdented))

let () =
  Fest.Promise.test "native-rtc-property-sync" (fun () ->
    with_rtc_pair (fun fixture1 fixture2 driver1 driver2 ->
      let* () = driver1.E2e_driver.new_page () in
      let* page_name = driver1.E2e_driver.current_page_name () in
      let suffix = Native_fixture.random_uuid () in
      let block_text = "rtc property owner " ^ suffix in
      let property_name = "Description" in
      let property_value = "rtc native property value " ^ suffix in
      let* () = driver1.E2e_driver.new_blocks [ block_text ] in
      let* () = driver1.E2e_driver.set_text_property ~name:property_name ~value:property_value in
      let* () = driver1.E2e_driver.exit_edit () in
      let* () = wait_rtc_idle fixture1 in
      let* () = driver2.E2e_driver.search_open page_name in
      let* () = wait_block_text driver2 block_text in
      let* () = driver2.E2e_driver.wait_for_text_property ~value:property_value in
      wait_rtc_idle fixture2))

let () =
  Fest.Promise.test "native-rtc-page-rename-delete-sync" (fun () ->
    with_rtc_pair (fun fixture1 fixture2 driver1 driver2 ->
      let* () = driver1.E2e_driver.new_page () in
      let* old_name = driver1.E2e_driver.current_page_name () in
      let marker = "rtc page marker " ^ Native_fixture.random_uuid () in
      let* () = driver1.E2e_driver.new_blocks [ marker ] in
      let* () = driver1.E2e_driver.exit_edit () in
      let* () = wait_rtc_idle fixture1 in
      let* () = driver2.E2e_driver.search_open old_name in
      let* () = wait_expected_tree driver2 [ E2e_driver.leaf marker ] in

      let* page_uuid = current_page_uuid fixture1 in
      let new_name = old_name ^ " renamed" in
      let* () = rename_current_page fixture1 driver1 new_name in
      let* () = wait_rtc_idle fixture1 in
      let* () = wait_rtc_idle fixture2 in
      let* () = open_page_uuid fixture2 page_uuid in
      let* _ = wait_visible_text fixture2 new_name in
      let* () = wait_expected_tree driver2 [ E2e_driver.leaf marker ] in

      let* () = delete_current_page fixture2 in
      let* () = wait_rtc_idle fixture2 in
      let* () = wait_rtc_idle fixture1 in
      let* () = assert_page_absent fixture1 driver1 new_name in
      assert_page_absent fixture2 driver2 new_name))

let shared_rtc_test name scenario =
  Fest.Promise.test name (fun () ->
    with_rtc_pair (fun fixture1 fixture2 driver1 driver2 ->
      scenario
        (native_client fixture1 driver1)
        (native_client fixture2 driver2)))

let () = shared_rtc_test "shared-rtc-offline-reconnect-sync" Shared_rtc.offline_reconnect
let () = shared_rtc_test "shared-rtc-concurrent-offline-converges" Shared_rtc.concurrent_offline_converges
