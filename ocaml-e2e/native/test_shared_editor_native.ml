(** The shared editor scenarios run here against the SDL host. *)

let shared_test name scenario =
  Fest.Promise.test name (fun () ->
    Native_fixture.with_host (fun fixture ->
      scenario (E2e_driver_native.of_fixture fixture)))

let capabilities = if Config.mac then [] else [ Shared_registry.Os_clipboard ]

let () =
  List.iter
    (fun (entry : Shared_registry.scenario) -> shared_test entry.name entry.run)
    (Shared_registry.supported capabilities)

let () =
  let open Fest.Promise in
  Fest.Promise.test "native-code-block-opens-editor" (fun () ->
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
      let* () = driver.run_slash_command "Code block" in
      let* editor = Driver.until "the visible code editor" (fun () -> textarea ()) in
      let* _ = request "click" ["target", Driver.obj ["id", Driver.field editor "id"]] in
      let* _ = Driver.until "the focused code editor"
          (textarea ~matches:(fun node -> Driver.bool node "focused")) in
      let source = "const café = 1;" in
      let* _ = request "type" ["text", Js.Json.string source] in
      let* _ = Driver.until "text in the code editor"
          (textarea ~matches:(fun node ->
            Option.bind (Driver.optional node "text") Js.Json.decodeString = Some source)) in
      Js.Promise.resolve ()))

