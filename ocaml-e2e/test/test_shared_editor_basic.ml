(** Shared scenarios running on the web Playwright driver.  The scenario
    registry is the single source of truth; native lanes filter the same list
    through their supported capabilities. *)

let shared_test name scenario =
  Fest.Promise.test name (fun () ->
      Fixtures.with_page_open (fun env ->
          scenario (E2e_driver_web.of_env env)))

let () =
  List.iter
    (fun (entry : Shared_registry.scenario) -> shared_test entry.name entry.run)
    (Shared_registry.supported [ Shared_registry.Os_clipboard ])
