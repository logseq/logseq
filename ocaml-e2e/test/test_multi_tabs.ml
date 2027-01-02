(** Port of multi_tabs_basic_test.clj. *)

open Fest.Promise

let ctx_browser = Fixtures.shared_new_context

let env_cell = ref None

(** A single env whose [page] is swapped across the shared context's tabs —
    mirrors clj's [w/with-page]. *)
let env_of first_page =
  match !env_cell with
  | Some e -> e
  | None ->
      let e = Env.make first_page in
      env_cell := Some e;
      e

let add_blocks_and_check_on_other_tabs env new_blocks add_tab check_tabs =
  let* () =
    Env.with_page env add_tab (fun () -> Block.new_blocks env new_blocks)
  in
  let rec go = function
    | [] -> Js.Promise.resolve ()
    | p :: rest ->
        let* () =
          Env.with_page env p (fun () ->
              Block.assert_blocks_visible env new_blocks)
        in
        go rest
  in
  go check_tabs

let () =
  Fest.Promise.test "multi-tabs-test" (fun () ->
    let* context, _browser = ctx_browser () in
    let* _ = Fixtures.open_pages context 3 in
    let pages = Array.to_list (Fixtures.context_pages context) in
    match pages with
    | [ p1; p2; p3 ] ->
        let env = env_of p1 in
        let blocks_to_add = List.init 10 (fun i -> Const.text ("b" ^ string_of_int i)) in
        let* () =
          add_blocks_and_check_on_other_tabs env blocks_to_add p1 [ p2; p3 ]
        in
        let switch_to_graph_then_edit_and_check graph_name =
          let* _g2 =
            Env.with_page env p2 (fun () ->
                let* () = Util.goto_journals env in
                let* _ok = E2e_assert.in_normal_mode env in
                Graph.switch_graph env graph_name ~wait_sync:false
                  ~need_input_password:false)
          in
          let* _g3 =
            Env.with_page env p3 (fun () ->
                let* () = Util.goto_journals env in
                let* _ok = E2e_assert.in_normal_mode env in
                Graph.switch_graph env graph_name ~wait_sync:false
                  ~need_input_password:false)
          in
          let* _g1 =
            Env.with_page env p1 (fun () ->
                let* () = Util.goto_journals env in
                let* _ok = E2e_assert.in_normal_mode env in
                Graph.switch_graph env graph_name ~wait_sync:false
                  ~need_input_password:false)
          in
          let graph_new_blocks =
            List.init 5 (fun i ->
                Const.text (graph_name ^ "-b1-" ^ string_of_int i))
          in
          add_blocks_and_check_on_other_tabs env graph_new_blocks p1 [ p2; p3 ]
        in
        let* () =
          Env.with_page env p1 (fun () ->
              let* () = Graph.new_graph env (Const.name "graph1") ~enable_sync:false () in
              let* () = Graph.new_graph env (Const.name "graph2") ~enable_sync:false () in
              Graph.new_graph env (Const.name "graph3") ~enable_sync:false ())
        in
        let* () =
          Env.with_page env p2 (fun () ->
              let* _ = Util.refresh_until_graph_loaded env in
              Js.Promise.resolve ())
        in
        let* () =
          Env.with_page env p3 (fun () ->
              let* _ = Util.refresh_until_graph_loaded env in
              Js.Promise.resolve ())
        in
        let* () = switch_to_graph_then_edit_and_check (Const.name "graph1") in
        let* () = switch_to_graph_then_edit_and_check (Const.name "graph2") in
        switch_to_graph_then_edit_and_check (Const.name "graph3")
    | _ ->
        Js.Promise.reject
          (Failure "multi-tabs: expected exactly 3 pages"))

let () =
  Fest.Promise.test "reload recovers when a silent replacement master exits" (fun () ->
      let* context, browser = Fixtures.open_new_context () in
      Fixtures.after (fun () -> Playwright.browser_close browser);
      let* holder = Fixtures.context_open_page context in
      let env = Env.make holder in
      let* repo = Pw.eval_js env "(async () => (await logseq.api.get_current_graph()).url)()" in
      (* Keep the origin but unload the app and its worker. *)
      let* _ = Playwright.goto holder ~wait_until:"load"
          (Printf.sprintf "http://localhost:%d/icon.png" Config.port) in
      let* () = Pw.eval_js_arg env
          {|async name => {
            const hold = () => new Promise(acquired =>
              navigator.locks.request(name, () => new Promise(release => acquired(release))));
            const waitForWatch = async () => {
              const deadline = performance.now() + 10000;
              while (!(await navigator.locks.query()).pending.some(lock => lock.name === name)) {
                if (performance.now() > deadline) throw Error("No pending watch for " + name);
                await new Promise(requestAnimationFrame);
              }
            };
            const release = await hold();
            window.handoff = async () => {
              await waitForWatch();
              const replacement = hold();
              release();
              const releaseReplacement = await replacement;
              await waitForWatch();
              releaseReplacement();
            };
          }|} repo in
      let* page = Playwright.new_page context in
      let client = Env.make page in
      let* _ = Pw.navigate client (Fixtures.test_url ()) in
      (* Neither lock owner acknowledges registration or announces itself. *)
      let* () = Pw.eval_js env "handoff()" in
      let* _ = E2e_assert.graph_loaded client in
      let blocks = [ "saved after failover" ] in
      let* () = Block.new_blocks client blocks in
      let* _ = Pw.refresh client in
      let* _ = E2e_assert.graph_loaded client in
      Block.assert_blocks_visible client blocks)

let () =
  Fest.Promise.test "queries during failover wait for the replacement database" (fun () ->
    let* context, browser = Fixtures.open_new_context () in
    Fixtures.after (fun () -> Playwright.browser_close browser);
    let* master = Fixtures.context_open_page context in
    let* followers = Fixtures.open_pages context 2 in
    let query page =
      Pw.eval_js (Env.make page)
        {|logseq.api.datascript_query('[:find ?v . :where [?e :db/ident :logseq.kv/db-type] [?e :kv/value ?v]]')|}
    in
    let* () = Playwright.page_close master in
    let* results = Js.Promise.all (Array.map query (Array.of_list followers)) in
    Array.iter (fun result -> Fest.equal result "db" Fest.expect) results;
    Js.Promise.resolve ())
