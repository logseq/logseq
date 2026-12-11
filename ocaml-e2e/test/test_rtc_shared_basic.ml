(** Shared multi-client RTC scenarios running on two web clients.  The same
    scenario functions run against native client pairs in the native RTC lane. *)

open Fest.Promise

let pages = Fixtures.shared_2_pages ()

let trace_setup stage run =
  Js.log ("[rtc-shared-setup] starting " ^ stage);
  let* result = run () in
  Js.log ("[rtc-shared-setup] completed " ^ stage);
  Js.Promise.resolve result

let ready : (Env.t * Env.t) Js.Promise.t Lazy.t =
  lazy
    (let* env1, env2 = pages in
     let graph_name = "rtc-shared-test-graph-" ^ Fixtures.inst_string () in
     let* _ =
       Js.Promise.all2
         ( Env.with_page env1 (Env.page env1) (fun () ->
               let* _ = Settings.developer_mode env1 in
               let* _ = Settings.refresh_test_env env1 in
               trace_setup "first client login" (fun () -> Util.login_test_account env1))
         , Env.with_page env2 (Env.page env2) (fun () ->
               let* _ = Settings.developer_mode env2 in
               let* _ = Settings.refresh_test_env env2 in
               trace_setup "second client login" (fun () -> Util.login_test_account env2)) )
     in
     let* () =
       let* () =
         Env.with_page env1 (Env.page env1) (fun () ->
             trace_setup "cloud graph creation and first client sync" (fun () ->
                 Graph.new_graph env1 graph_name ~enable_sync:true ~graph_e2ee:false
                   ~sync_timeout_ms:60000. ()))
       in
       Env.with_page env2 (Env.page env2) (fun () ->
           let* () = trace_setup "second client graph discovery" (fun () ->
               Graph.wait_for_remote_graph env2 graph_name) in
           let* _ =
             trace_setup "second client graph download and first sync" (fun () ->
                 Graph.switch_graph env2 graph_name ~wait_sync:true ~need_input_password:true)
           in
           Js.Promise.resolve ())
     in
     Fixtures.after (fun () ->
         Js.Promise.catch
           (fun e ->
             ignore e;
             Js.Promise.resolve ())
           (Env.with_page env2 (Env.page env2) (fun () ->
                let* _ = Graph.remove_remote_graph env2 graph_name in
                Js.Promise.resolve ())));
     Js.Promise.resolve (env1, env2))

let web_client env page : Shared_rtc.client =
  let driver = E2e_driver_web.of_env env in
  { driver
  ; with_driver = (fun f -> Env.with_page env page (fun () -> f driver))
  ; rtc_stop =
      (fun () -> Env.with_page env page (fun () -> Rtc.rtc_stop env))
  ; rtc_start =
      (fun () -> Env.with_page env page (fun () -> Rtc.rtc_start env))
  ; wait_rtc_idle =
      (fun () ->
        Env.with_page env page (fun () -> Graph.wait_rtc_idle env ~timeout_ms:120000.))
  }

let shared_rtc_test name scenario =
  Fest.Promise.test name (fun () ->
      let* env1, env2 = Lazy.force ready in
      scenario
        (web_client env1 (Env.page env1))
        (web_client env2 (Env.page env2)))

let () = shared_rtc_test "shared-rtc-offline-reconnect-sync" Shared_rtc.offline_reconnect
let () = shared_rtc_test "shared-rtc-concurrent-offline-converges" Shared_rtc.concurrent_offline_converges
