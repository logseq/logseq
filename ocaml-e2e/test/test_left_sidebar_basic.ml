(** Port of left_sidebar_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

let open_navigation_filter env =
  let* open_ = Pw.visible env "#left-sidebar.is-open" in
  let* () = if not open_ then Pw.click env "#left-menu" else Js.Promise.resolve () in
  let* () = Pw.hover_l (Pw.q env ".sidebar-header-container .sidebar-content-group .hd") in
  Pw.click env ".sidebar-header-container .as-edit"

let set_navigation env ~label ~checked =
  let* () = open_navigation_filter env in
  let item =
    Pw.q env
      (Printf.sprintf "[role='menu'] [aria-checked]:has-text('%s')" label)
  in
  let* aria = Pw.attr_l item "aria-checked" in
  let* () =
    if aria <> Some (string_of_bool checked) then Pw.click_l item
    else Js.Promise.resolve ()
  in
  Keyboard.esc env

let assert_class_navigations env =
  let pairs = [ ("tasks", "Task"); ("assets", "Asset") ] in
  let rec go = function
    | [] -> Js.Promise.resolve ()
    | (nav, title) :: rest ->
        let selector = ".sidebar-navigations ." ^ nav in
        let* _ = E2e_assert.is_visible env selector in
        let* () = E2e_assert.have_count env selector 1 in
        let* () = Pw.click env selector in
        (* the click routes async; poll the title instead of reading once —
           clj's JVM latency covered the gap *)
        let deadline = Js.Date.now () +. 8000. in
        let rec wait_name () =
          let* name = Ls_page.get_page_name env in
          if name = title || Js.Date.now () > deadline then
            Js.Promise.resolve name
          else
            let* () = Util.wait_timeout env 150. in
            wait_name ()
        in
        let* name = wait_name () in
        Fest.equal name title Fest.expect;
        go rest
  in
  go pairs

let () =
  Fest.Promise.test "sidebar-toggles-keep-matching-icon-sizes" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let check_sizes () =
      let* () = Pw.wait_for env ".toggle-right-sidebar svg" in
      let* () = Pw.wait_for env "#left-menu svg" in
      let* (sizes : int array) = Pw.eval_js env {js|
        ["#left-menu", ".toggle-right-sidebar"].flatMap(selector => {
          const button = document.querySelector(selector)
          const icon = button.querySelector("svg").getBoundingClientRect()
          return [button.offsetWidth, button.offsetHeight, icon.width, icon.height]
        })
      |js} in
      Fest.deep_equal (Array.to_list sizes) [32; 32; 20; 20; 32; 32; 20; 20] Fest.expect;
      Js.Promise.resolve () in
    let* () = check_sizes () in
    let* () = Pw.click env "#left-menu" in
    let* () = check_sizes () in
    Pw.click env "#left-menu");

  Fest.Promise.test
    "selected-class-navigations-survive-graph-lifecycle-test" (fun () ->
    let* env = env in
    (* :each new-logseq-page *)
    let* () = Fixtures.new_logseq_page env in
    let* () = set_navigation env ~label:"Tasks" ~checked:true in
    let* () = set_navigation env ~label:"Assets" ~checked:true in
    let* () = assert_class_navigations env in
    let* () =
      let rec go = function
        | [] -> Js.Promise.resolve ()
        | (label, nav) :: rest ->
            let* () = set_navigation env ~label ~checked:false in
            let* () =
              E2e_assert.have_count env (".sidebar-navigations ." ^ nav) 0
            in
            let* () = set_navigation env ~label ~checked:true in
            let* _ =
              E2e_assert.is_visible env (".sidebar-navigations ." ^ nav)
            in
            go rest
      in
      go [ ("Tasks", "tasks"); ("Assets", "assets") ]
    in
    let* _ = Util.refresh_until_graph_loaded env in
    let* () = assert_class_navigations env in
    let* () =
      Graph.new_graph env
        ("sidebar-navigation-" ^ Js.String.make (Js.Date.now ()))
        ~enable_sync:false ()
    in
    let* () = assert_class_navigations env in
    let* _ =
      Graph.switch_graph env "Demo" ~wait_sync:false ~need_input_password:false
    in
    let* () = assert_class_navigations env in
    let* () = set_navigation env ~label:"Tasks" ~checked:false in
    let* () = set_navigation env ~label:"Assets" ~checked:false in
    (* :each validate-graph *)
    Fixtures.validate_graph env)


(* Keyboard activation and truncation tooltip coverage for the rows the
   browser cannot activate natively (pressable div rows). *)
let () =
  Fest.Promise.test "sidebar-keyboard-activation-and-truncated-title-tooltip-test"
    (fun () ->
    let* env = env in
    let suffix = Util.random_uuid () in
    (* The short title must fit in the default sidebar, even with page actions. *)
    let page_a = "kb-" ^ List.hd (String.split_on_char '-' suffix) in
    let page_b = "kb-away-" ^ suffix in
    let long_page =
      "kb-truncated-" ^ suffix
      ^ "-with-a-very-long-title-that-overflows-the-sidebar-width"
    in
    let favorite () = Keyboard.press env "ControlOrMeta+Shift+f" in
    let* () = Ls_page.new_page env page_a in
    let* () = favorite () in
    let* () = Util.exit_edit env in
    let* () = Ls_page.new_page env long_page in
    let* () = favorite () in
    let* () = Util.exit_edit env in
    let* () = Ls_page.new_page env page_b in
    let* () = Util.exit_edit env in
    let* () =
      let* visible = Pw.visible env "#left-sidebar.is-open" in
      if visible then Js.Promise.resolve ()
      else Pw.click env "#left-menu"
    in
    let* () = Pw.wait_for env ".favorites .favorite-item" in
    let focus_row_js name =
      Printf.sprintf
        "(() => { const rows = [...document.querySelectorAll('.favorites [tabindex]')];          const row = rows.find(r => r.textContent.includes('%s'));          if (!row) return 'missing'; row.focus();          return document.activeElement === row ? 'focused' : 'unfocused'; })()"
        name
    in
    (* Enter on a focused favorite row navigates to the page *)
    let* (focus_state : string) = Pw.eval_js env (focus_row_js page_a) in
    Fest.equal focus_state "focused" Fest.expect;
    let* () = Keyboard.press env "Enter" in
    let deadline = Js.Date.now () +. 8000. in
    let rec wait_name want =
      let* name = Ls_page.get_page_name env in
      if name = want || Js.Date.now () > deadline then Js.Promise.resolve name
      else
        let* () = Util.wait_timeout env 150. in
        wait_name want
    in
    let* name = wait_name page_a in
    Fest.equal name page_a Fest.expect;
    (* Enter on a pressable nav row runs the same navigation as its click *)
    let* (nav_hash_before : string) =
      Pw.eval_js env "(() => location.hash)()"
    in
    let* (nav_focus : string) =
      Pw.eval_js env
        "(() => { const row = document.querySelector('.sidebar-navigations [data-kb-action]');          if (!row) return 'missing'; row.focus();          return document.activeElement === row ? 'focused' : 'unfocused'; })()"
    in
    Fest.equal nav_focus "focused" Fest.expect;
    let* () = Keyboard.press env "Enter" in
    let rec wait_hash_change () =
      let* (h : string) = Pw.eval_js env "(() => location.hash)()" in
      if h <> nav_hash_before || Js.Date.now () > deadline then
        Js.Promise.resolve h
      else
        let* () = Util.wait_timeout env 150. in
        wait_hash_change ()
    in
    let* nav_hash_after = wait_hash_change () in
    if nav_hash_after = nav_hash_before then
      failwith "nav row Enter did not navigate";
    (* Keyboard navigation must reveal a clipped name before any pointer visit. *)
    let* (focused : string) = Pw.eval_js env (focus_row_js long_page) in
    Fest.equal focused "focused" Fest.expect;
    let* () = Pw.wait_for env "#lui-tooltip" in
    let* (hint : string) = Pw.eval_js env "document.querySelector('#lui-tooltip').textContent" in
    Fest.equal hint long_page Fest.expect;
    let* () = Keyboard.esc env in
    (* hover measurement: only the truncated title earns data-tooltip *)
    let hover_title_js name =
      Printf.sprintf
        "(() => { const spans = [...document.querySelectorAll('#left-sidebar .page-title')];          const span = spans.find(s => s.textContent.includes('%s'));          if (!span) return 'missing';          span.dispatchEvent(new MouseEvent('mousemove', {bubbles: true}));          return 'hovered'; })()"
        name
    in
    let tip_of_js name =
      Printf.sprintf
        "(() => { const spans = [...document.querySelectorAll('#left-sidebar .page-title')];          const span = spans.find(s => s.textContent.includes('%s'));          return span ? (span.getAttribute('data-tooltip') || '') : 'missing'; })()"
        name
    in
    let* (_ : string) = Pw.eval_js env (hover_title_js long_page) in
    let* (long_tip : string) = Pw.eval_js env (tip_of_js long_page) in
    Fest.equal long_tip long_page Fest.expect;
    let* (_ : string) = Pw.eval_js env (hover_title_js page_a) in
    let* (short_tip : string) = Pw.eval_js env (tip_of_js page_a) in
    Fest.equal short_tip "" Fest.expect;
    Js.Promise.resolve ())
