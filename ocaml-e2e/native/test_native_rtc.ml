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
