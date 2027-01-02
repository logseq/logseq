(** Port of view_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

let has_text env text sel =
  Ls_locator.filter env ~has_text:text sel

let select_view_type env view_type =
  let* () = Pw.click env "button[aria-label='View Type']" in
  Pw.click_l (Pw.get_by_role env ~name:view_type "button")

let seed_table_view ?(status = "Open") env tag_name =
  let* container_page = Ls_page.get_page_name env in
  let* _ =
    Api.ls_api_call env "editor.createTag"
      [| Api.str tag_name
       ; Api.obj
           [ ( "tagProperties"
             , Api.arr
                 [| Api.obj [ "name", Api.str "Status" ]
                  ; Api.obj
                      [ "name", Api.str "Priority"
                      ; "schema", Api.obj [ "type", Api.str "number" ] ]
                 |] ) ]
      |]
  in
  let rec go = function
    | [] -> Js.Promise.resolve ()
    | (title, status, priority) :: rest ->
        let* _ =
          Api.ls_api_call env "editor.insertBlock"
            [| Api.str container_page
             ; Api.str (title ^ " #" ^ tag_name)
             ; Api.obj
                 [ ( "properties"
                   , Api.obj
                       [ "Status", Api.str status
                       ; "Priority", Api.num priority ] ) ]
            |]
        in
        go rest
  in
  let* () =
    go [ "Alpha table object", status, 2.; "Beta table object", "Closed", 1. ]
  in
  let* () = Ls_page.goto_page env tag_name in
  let* _ =
    E2e_assert.is_visible env ".ls-view-body .ls-table-header-cell"
  in
  let* () = Pw.click env ".views button.ls-add-view" in
  let* _ =
    E2e_assert.is_visible_l (has_text env "New view" ".views > button")
  in
  let* () = select_view_type env "List View" in
  let* () = select_view_type env "Table View" in
  let* _ =
    E2e_assert.is_visible_l
      (has_text env "Alpha table object" ".ls-view-body .ls-table-row")
  in
  E2e_assert.is_visible_l
    (has_text env "Beta table object" ".ls-view-body .ls-table-row")

let () =
  Fest.Promise.test "pinned-property-stays-under-its-header-on-horizontal-scroll" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = seed_table_view ~status:"Open and waiting for a second opinion" env "table-pin-status" in
    let* () = Pw.click_l (has_text env "Status" ".ls-table-header-cell") in
    let* () = Pw.click_l (Util.get_by_text env "Pin" true) in
    let* _ = E2e_assert.is_visible env ".ls-table-row .sticky-columns:has-text('Open')" in
    let* (aligned : bool) = Pw.eval_js env
      {|(async () => {
        const table = document.querySelector('.ls-view-body .ls-table-rows');
        table.style.maxWidth = '640px';
        table.scrollLeft = 300;
        await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
        const header = [...table.querySelectorAll('.ls-table-header-cell')].find(el => el.innerText === 'Status');
        const cells = [...table.querySelectorAll('.ls-table-row .sticky-columns .ls-table-cell')]
          .filter(el => el.innerText.startsWith('Open') || el.innerText === 'Closed');
        const left = header.getBoundingClientRect().left;
        return table.scrollLeft > 0 && left >= table.getBoundingClientRect().left &&
          cells.length === 2 && cells.every(el =>
            Math.abs(el.getBoundingClientRect().left - left) <= 1 && el.scrollHeight <= el.clientHeight + 1);
      })()|} in
    Fest.equal aligned true Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "table-resize-keeps-the-left-edge-of-a-flexible-property" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = seed_table_view env "table-resize-property" in
    let header = has_text env "Status" ".ls-table-header-cell" in
    let bounds loc =
      let* rect = Playwright.bounding_box loc in
      let box = Option.get (Js.Nullable.toOption rect) in
      Js.Promise.resolve (Playwright.box_x box, Playwright.box_width box) in
    let* left, width = bounds header in
    let* x, y = Pw.bounding_xy_l (Pw.sub header ".ls-table-resize-handle") in
    let mouse = Playwright.page_mouse (Pw.page env) in
    let* () = Playwright.mouse_move mouse (x +. 1.) (y +. 14.) in
    let* () = Playwright.mouse_down mouse in
    let* () = Playwright.mouse_move mouse (x +. 41.) (y +. 14.) in
    let* current, preview = bounds header in
    Fest.equal preview (Float.round width +. 40.) Fest.expect;
    Fest.equal (abs_float (current -. left) <= 1.) true Fest.expect;
    let* () = Playwright.mouse_up mouse in
    let* _, saved = bounds header in
    Fest.equal saved preview Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "table-header-drag-reaches-clipped-pinned-columns" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = seed_table_view env "table-pin-drag" in
    let pin name =
      let* () = Pw.click_l (has_text env name ".ls-table-header-cell") in
      let* () = Pw.click_l (Pw.get_by_role env ~name:"Pin" "menuitem") in
      E2e_assert.is_visible_l (has_text env name ".sticky-columns .ls-table-header-cell") in
    let* _ = pin "Status" in
    let* _ = pin "Priority" in
    let* _ = Pw.eval_js env
      {|(() => {
        const table = document.querySelector('.ls-view-body .ls-table-rows');
        table.style.maxWidth = '170px';
        table.scrollLeft = table.scrollWidth - table.clientWidth - 100;
      })()|} in
    let* x, y = Pw.bounding_xy_l (Pw.q env ".ls-view-body .ls-table-rows") in
    let mouse = Playwright.page_mouse (Pw.page env) in
    let* () = Playwright.mouse_move mouse (x +. 56.) (y +. 16.) in
    let* () = Playwright.mouse_down mouse in
    let* () = Playwright.mouse_move mouse (x +. 165.) (y +. 16.) in
    let* _ = Playwright.wait_for_function (Pw.page env)
      {|(() => {
        const table = document.querySelector('.ls-view-body .ls-table-rows');
        const pinned = table.querySelector('.sticky-columns:has(.ls-table-resize-handle)');
        return table.scrollLeft > 0 && pinned.getBoundingClientRect().right <= table.getBoundingClientRect().right + 1;
      })()|} in
    let* () = Keyboard.esc env in
    let* () = Playwright.mouse_up mouse in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "table-footer-saves-only-confirmed-nonempty-titles" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = seed_table_view env "table-inline-add" in
    let new_row () = Pw.click_l (Util.get_by_text env "New" true) in
    let* () = new_row () in
    let* _ = E2e_assert.is_visible env ".ls-table-rows input:focus" in
    let* () = Util.press_seq env "Discard" in
    let* () = Keyboard.tab env in
    let draft = Pw.q env ".ls-table-rows input[aria-label='New node']" in
    let* _ = E2e_assert.is_visible_l draft in
    let* value = Pw.input_value_l draft in
    Fest.equal value "Discard" Fest.expect;
    let* () = Playwright.focus draft in
    let* () = Keyboard.esc env in
    let* () = E2e_assert.have_count env ".ls-view-body .ls-table-row" 2 in
    let* () = new_row () in
    let* _ = E2e_assert.is_visible env ".ls-table-rows input:focus" in
    let* () = Util.press_seq env "First inline object" in
    let* () = Keyboard.enter env in
    let* _ = E2e_assert.is_visible_l
      (has_text env "First inline object" ".ls-view-body .ls-table-row") in
    let* () = E2e_assert.have_count env ".ls-pane" 0 in
    let* () = Pw.refresh env in
    let* () = E2e_assert.have_count env ".ls-view-body .ls-table-row" 3 in
    let* () = E2e_assert.have_count_l
      (has_text env "First inline object" ".ls-view-body .ls-table-row") 1 in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "table-navigation-does-not-require-row-selection" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* () = seed_table_view env "table-focus" in
    let rows = Pw.q env ".ls-view-body .ls-table-row" in
    let first = Playwright.locator_first rows in
    let last_cell = Playwright.locator_last (Playwright.locator_locator first ".ls-table-cell") in
    let* () = Playwright.focus last_cell in
    let* () = Keyboard.press env "ArrowRight" in
    let* _ = E2e_assert.is_visible_l (Playwright.locator_locator
      (Playwright.locator_last rows) ".ls-table-cell:focus:has(.table-block-title)") in
    let* () = Keyboard.press env "ArrowLeft" in
    let* focused = Pw.eval_js env
      {|Array.from(document.querySelector('.ls-view-body .ls-table-row')
          .querySelectorAll('.ls-table-cell')).at(-1) === document.activeElement|} in
    Fest.equal focused true Fest.expect;
    let* () = Playwright.focus (Playwright.locator_locator first "[aria-label='Open']") in
    let* _ = Playwright.wait_for_function_value (Env.page env)
      "getComputedStyle(document.activeElement.closest('.ls-title-ghosts')).opacity === '1'" in
    let* () = Playwright.focus
      (Playwright.locator_locator first ".ls-table-cell:has(.table-block-title)") in
    let* () = Keyboard.press_all env ["ArrowRight";"ArrowDown"] in
    let* _ = E2e_assert.is_visible_l (Playwright.locator_locator
      (Playwright.locator_last rows) ".ls-table-cell:focus:has(.tag)") in
    let* () = Keyboard.press_all env ["ArrowUp";"ArrowLeft"] in
    let* _ = E2e_assert.is_visible_l (Playwright.locator_locator first
      ".ls-table-cell:focus:has(.table-block-title)") in
    let* _ = E2e_assert.is_hidden env ".table-action-bar" in
    let* () = Keyboard.press env "F2" in
    let* _ = E2e_assert.is_visible env "#ls-table-block-editor textarea:focus" in
    let* () = Keyboard.esc env in
    let* _ = E2e_assert.is_hidden env "#ls-table-block-editor" in
    let* _ = E2e_assert.is_visible_l (Playwright.locator_locator first
      ".ls-table-cell:focus:has(.table-block-title)") in
    let* () = Keyboard.enter env in
    let* () = E2e_assert.have_count env ".ls-pane" 2 in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "table-multi-value-edit-and-pane-scrolling" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* container = Ls_page.get_page_name env in
    let tag = Const.name "table-many-notes" in
    let* _ = Api.ls_api_call env "editor.createTag"
      [| Api.str tag; Api.obj [ "tagProperties", Api.arr [|
          Api.obj [ "name", Api.str "Annotations";
                    "schema", Api.obj [ "type", Api.str "default"; "cardinality", Api.str "many" ] ]
        |] ] |] in
    let rec insert n =
      if n = 0 then Js.Promise.resolve ()
      else
        let* _ = Api.ls_api_call env "editor.insertBlock"
          [| Api.str container; Api.str (Printf.sprintf "Note %d #%s" n tag);
             Api.obj [ "properties", Api.obj
               [ "Annotations", Api.arr [| Api.str "Alpha"; Api.str "Beta" |] ] ] |] in
        insert (n - 1)
    in
    let* () = insert 60 in
    let* () = Ls_page.goto_page env tag in
    let* () = Playwright.focus
      (Playwright.locator_first (has_text env "+1" ".ls-table-row .ls-table-cell")) in
    let* () = Keyboard.press env "F2" in
    let* _ = E2e_assert.is_visible env ".ls-table-block textarea:focus" in
    let* () = Keyboard.esc env in
    let* page = Api.ls_api_call env "editor.getPage" [| Api.str tag |] in
    let* { Panes.side; main } =
      Panes.open_beside env (Option.get (Api.get_uuid page ())) in
    let* _ = E2e_assert.is_visible env (side ^ ".ls-table-row") in
    let* (aligned : bool) = Pw.eval_js_arg env
      {|(async ([side, other]) => {
        const pane = document.querySelector(side + '.ls-pane-scroll');
        const main = document.querySelector(other + '.ls-pane-scroll');
        const previous = main.scrollTop;
        const top = pane.getBoundingClientRect().top;
        const table = pane.querySelector('.ls-table-rows');
        const header = table.querySelector('.ls-table-header');
        pane.scrollTop += table.getBoundingClientRect().top - top + 150;
        await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
        return table.getBoundingClientRect().top < top && main.scrollTop === previous &&
          Math.abs(header.getBoundingClientRect().top - top) <= 1;
      })|} [| side; main |] in
    Fest.equal aligned true Fest.expect;
    let* () = Panes.close_all env in
    let* () = Pw.click env ".ls-view-head button[aria-label='Search']" in
    (* Wait for the debounced filter to take effect before adding an excluded row. *)
    let* () = Pw.fill_l (Pw.q env "input[placeholder='Type to search']") "Note 1" in
    let* _ = E2e_assert.is_visible_l (has_text env "Note 1" ".ls-table-row") in
    let* () = E2e_assert.have_count_l (has_text env "Note 2" ".ls-table-row") 0 in
    let* () = Pw.click env ".ls-table-rows :text-is('New')" in
    let* _ = E2e_assert.is_visible env ".ls-table-rows input:focus" in
    let* () = Util.press_seq env "Outside results" in
    let* () = Keyboard.enter env in
    let* _ = E2e_assert.is_visible_l (has_text env "Outside results" Panes.selected) in
    Fixtures.validate_graph env)

let regex_quote s =
  (* escape regex metacharacters (JS syntax; \Q\E is Java-only) *)
  let buf = Buffer.create (String.length s * 2) in
  String.iter
    (fun c ->
      if String.contains "-/^$*+?.()|[]{}\\" c then Buffer.add_char buf '\\';
      Buffer.add_char buf c)
    s;
  Buffer.contents buf

let contains_sub s sub =
  let n = String.length s and m = String.length sub in
  let rec go i =
    if i + m > n then false
    else if String.sub s i m = sub then true
    else go (i + 1)
  in
  go 0

let assert_body_text_order env before after =
  let re =
    Js.Re.fromString
      (regex_quote before ^ "[\\s\\S]*" ^ regex_quote after)
  in
  E2e_assert.to_have_text_re (Pw.q env ".ls-view-body") re

let view_action_button env icon =
  let label =
    match icon with
    | "dots" -> "Show more"
    | "filter" -> "Filter"
    | "plus" -> "New node"
    | "search" -> "Search"
    | other -> other
  in
  Playwright.locator_first
    (Pw.q env (Printf.sprintf ".ls-view-head button[aria-label='%s']" label))

let open_view_more_actions env = Pw.click_l (view_action_button env "dots")

let () =
  Fest.Promise.test "deadline-empty-filter-reopens-its-value-picker" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* page = Api.ls_api_call env "editor.createPage" [| Api.str "Deadline check" |] in
      let* _ = Api.ls_api_call env "editor.insertBlock"
        [| Api.str (Option.get (Api.get_string page "uuid")); Api.str "Review #Task" |] in
      let* task = Api.ls_api_call env "editor.getPage" [| Api.str "Task" |] in
      let* _ = Api.ls_api_call env "app.pushState"
        [| Api.str "page"; Api.obj ["name", Api.str (Option.get (Api.get_string task "uuid"))] |] in
      let* () = Pw.click_l (view_action_button env "filter") in
      let* () = Pw.click_l (has_text env "Deadline" ".ls-view-select-option") in
      let* () = Pw.click_l (Util.get_by_text env "Is Empty" true) in
      let* () = Util.double_esc env in
      let* () = Pw.click_l (has_text env "Empty" ".filters-row button") in
      let* _ = E2e_assert.is_visible env ".cp__select-input[placeholder='Deadline']" in
      let* () = Pw.click_l (Playwright.locator_last (Util.get_by_text env "Empty" true)) in
      let* _ = E2e_assert.is_visible_l (has_text env "Review" ".ls-table-row") in
      Fixtures.validate_graph env))

let open_view_submenu env label =
  let item_index =
    match label with
    | "Columns visibility" -> 0
    | "Group by" -> 1
    | "Sort groups by" -> 2
    | "Sort groups order" -> 3
    | _ -> failwith ("open_view_submenu: unknown " ^ label)
  in
  (* click the item by label — keyboard nav (Home+ArrowDown xN) loses
     presses under load and lands on a sibling submenu *)
  let label_item =
    Pw.q env
      (Printf.sprintf "[role='menuitem']:text-is('%s')" label)
  in
  let* opened_by_click =
    Js.Promise.catch
      (fun _ -> Js.Promise.resolve false)
      (let* () = Pw.click_l ~timeout:4000. label_item in
       Js.Promise.resolve true)
  in
  let* () =
    if opened_by_click then Js.Promise.resolve ()
    else begin
      let* () = Keyboard.press env "Home" in
      let* () =
        Keyboard.press_all env (List.init item_index (fun _ -> "ArrowDown"))
      in
      Js.Promise.resolve ()
    end
  in
  (* the submenu opens async and the ArrowRight can land mid-remount;
     verify a second menu appeared before returning, retrying once *)
  let submenu_item =
    Playwright.locator_last
      (Pw.q env "[role='menu'] >> [role='menuitemcheckbox']")
  in
  let opened () =
    Js.Promise.catch
      (fun _ -> Js.Promise.resolve false)
      (let* _ = E2e_assert.is_visible_l ~timeout:5000. submenu_item in
       Js.Promise.resolve true)
  in
  let* () = Keyboard.arrow_right env in
  let* ok = opened () in
  if ok then Js.Promise.resolve ()
  else begin
    let* () = Keyboard.arrow_right env in
    let* _ = opened () in
    Js.Promise.resolve ()
  end

let seed_reference_view env =
  let* _ = Pw.eval_js env
    {|(async () => {
        const api = logseq.api;
        await api.create_page("Target", {}, {redirect: false});
        for (const name of ["Alpha", "Beta", "\u00c9cole"]) {
          const page = await api.create_page(name, {}, {redirect: false});
          await api.insert_block(page.uuid, name + " links [[Target]]");
        }
      })()|} in
  Ls_page.goto_page env "Target"

let () =
  Fest.Promise.test "linked-view-toggle-and-restore-reference-filters" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = seed_reference_view env in
      let open_filter () = Pw.click env "button[aria-label='Page filter']" in
      let option ?(scope = ".ls-filters") name =
        Pw.q env (scope ^ " .ls-ref-btn[aria-label='" ^ name ^ "']") in
      let count expected = E2e_assert.is_visible_l (has_text env expected ".views") in
      let school = {js|École|js} in
      let* () = open_filter () in
      let* () = Pw.click_l (option "Alpha") in
      let* _ = count "1/3" in
      let* () = Pw.click_l (option "Alpha") in
      let* () = E2e_assert.is_visible_l (option ~scope:".ls-filters-refs" "Alpha") in
      let* () = Pw.click_l (option "Alpha") in
      let* _ = count "1/3" in
      let* () = Keyboard.esc env in
      let* _ = E2e_assert.is_hidden env ".ls-filters" in
      let* () = open_filter () in
      let* () = Pw.click_l (option "Alpha") in
      let* _ = E2e_assert.is_visible_l (option "Beta") in
      let* () = Pw.click_l ~modifiers:[|"Shift"|] (option school) in
      let* _ = count "2/3" in
      let* () = Keyboard.esc env in
      let* _ = Util.refresh_until_graph_loaded env in
      let* _ = count "2/3" in
      let* () = open_filter () in
      let* _ = E2e_assert.have_count_l (option school) 1 in
      let* () = Pw.click_l (option school) in
      let* () = E2e_assert.is_visible_l (option ~scope:".ls-filters-refs" school) in
      let* () = Pw.click_l ~modifiers:[|"Shift"|] (option "Page") in
      let* _ = count "0/3" in
      let* () = Pw.click_l (option "Page") in
      let* _ = E2e_assert.is_visible_l (has_text env (school ^ " links") ".ls-view-body") in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "linked-view-deselect-group-sort" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = seed_reference_view env in
      let check_sort name =
        let* () = open_view_more_actions env in
        let* () = Pw.hover_l (Playwright.locator_last (Util.get_by_text env "Sort groups by" true)) in
        E2e_assert.is_visible_l (has_text env name "[role=menuitemcheckbox][aria-checked=true]") in
      let toggle () =
        let* () = Pw.click_l (has_text env "Page name" "[role=menuitemcheckbox]") in
        Util.double_esc env in
      let* _ = check_sort "Journal date" in
      let* _ = toggle () in
      let* _ = check_sort "Page name" in
      let select name =
        let* () = Pw.click_l (has_text env name "[role=menuitemcheckbox]") in
        let checked = "[role=menuitemcheckbox][aria-checked=true]" in
        let* _ = E2e_assert.have_count env checked 1 in
        E2e_assert.is_visible_l (has_text env name checked) in
      let* _ = select "Page updated date" in
      let* _ = select "Page name" in
      let* _ = toggle () in
      let* _ = check_sort "Journal date" in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "table-number-enter-edits-and-saves" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = seed_table_view env "Editable" in
      let cell = ".ls-table-cell:has(:text-is('2'))" in
      let* () = Playwright.focus (Pw.q env cell) in
      let* () = Keyboard.press_all env ["ArrowLeft"; "ArrowRight"; "Enter"] in
      let* () = Pw.fill env ".ls-table-cell input:focus" "17" in
      let* () = Keyboard.enter env in
      let* _ = E2e_assert.is_visible env ".ls-table-cell:has(:text-is('17'))" in
      let* () = E2e_assert.have_count env ".ls-pane" 0 in
      let* _ = Util.refresh_until_graph_loaded env in
      let* _ = E2e_assert.is_visible env ".ls-table-cell:has(:text-is('17'))" in
      Fixtures.validate_graph env))

let seed_view_properties env =
  let* _ = Pw.eval_js env
    {|(async () => {
        const api = logseq.api;
        await api.create_tag("Candidates", {tagProperties: [
          {name: "Reviewed", schema: {type: "checkbox"}},
          {name: "Reviewer", schema: {type: "node"}},
          {name: "Cover", schema: {type: "url"}}
        ]});
        const records = await api.create_page("Records", {}, {redirect: false});
        for (const name of ["First", "Second"]) {
          const owner = await api.create_page(name + " owner", {}, {redirect: false});
          const review = await api.insert_block(owner.uuid, "Review");
          await api.insert_block(records.uuid, name + " #Candidates", {properties: {
            Reviewed: name === "First", Reviewer: review.id, Cover: location.origin + "/img/credits.png"
          }});
        }
      })()|} in
  Ls_page.goto_page env "Candidates"

let choose_view_filter env field label =
  let* () = Pw.click_l (view_action_button env "filter") in
  let* () = Pw.click_l (has_text env field ".ls-view-select-option") in
  let* () = Pw.click_l (has_text env label ".ls-view-select-option") in
  Keyboard.esc env

let () =
  Fest.Promise.test "table-checkbox-filter-keeps-operand" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = seed_view_properties env in
      let* () = choose_view_filter env "Reviewed" "true" in
      let* _ = E2e_assert.have_count env ".ls-table-row" 1 in
      let* () = Pw.click_l (Util.get_by_text env "is" true) in
      let* () = Pw.click_l (Util.get_by_text env "is not" true) in
      let* _ = E2e_assert.is_visible_l (has_text env "Second" ".ls-table-row") in
      let* _ = Util.refresh_until_graph_loaded env in
      let* _ = E2e_assert.is_visible_l (has_text env "true" ".filters-row") in
      let* _ = E2e_assert.have_count env ".ls-table-row" 1 in
      let* _ = E2e_assert.is_visible_l (has_text env "Second" ".ls-table-row") in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "table-node-filter-distinguishes-owners" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = seed_view_properties env in
      let label = "Review (First owner)" in
      let* () = choose_view_filter env "Reviewer" label in
      let* _ = E2e_assert.have_count env ".ls-table-row" 1 in
      let* _ = Util.refresh_until_graph_loaded env in
      let* _ = E2e_assert.is_visible_l (has_text env label ".filters-row") in
      let* _ = E2e_assert.is_visible_l (has_text env "First" ".ls-table-row") in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "table-node-filter-same-page-paths" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* _ = Pw.eval_js env
        {|(async () => {
            const api = logseq.api;
            await api.create_tag("Records", {tagProperties: [{name: "Reviewer", schema: {type: "node"}}]});
            const page = await api.create_page("Projects", {}, {redirect: false});
            const records = await api.create_page("Samples", {}, {redirect: false});
            for (const section of ["Design", "Release"]) {
              const parent = await api.insert_block(page.uuid, section);
              for (const name of (section === "Design" ? ["Draft", "Layout"] : ["Launch"])) {
                const target = await api.insert_block(parent.uuid, "Review", {sibling: false});
                await api.insert_block(records.uuid, name + " #Records", {properties: {Reviewer: target.id}});
              }
            }
          })()|} in
      let* () = Ls_page.goto_page env "Records" in
      let* () = Pw.click_l (view_action_button env "filter") in
      let* () = Pw.click_l (has_text env "Reviewer" ".ls-view-select-option") in
      let* _ = E2e_assert.have_count env ".ls-view-select-option" 3 in
      let* names = Pw.eval_js env
        {|new Set([...document.querySelectorAll(".ls-view-select-option")].map(e => e.innerText)).size|} in
      Fest.equal names 3 Fest.expect;
      let label = "Review (Projects / Release)" in
      let* () = Pw.click_l (has_text env label ".ls-view-select-option") in
      let* () = Keyboard.esc env in
      let* _ = E2e_assert.have_count env ".ls-table-row" 1 in
      let* _ = Util.refresh_until_graph_loaded env in
      let* _ = E2e_assert.is_visible_l (has_text env label ".filters-row") in
      let* _ = E2e_assert.is_visible_l (has_text env "Launch" ".ls-table-row") in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "gallery-url-covers-load-after-reload" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = seed_view_properties env in
      let* () = select_view_type env "Gallery View" in
      let loaded () = Playwright.wait_for_function_value (Env.page env)
          {|(() => {
            const images = document.querySelectorAll('.ls-view-body img[src$="/img/credits.png"]');
            return images.length === 2 && [...images].every(image => image.naturalWidth > 0);
          })()|} in
      let* _ = loaded () in
      let* () = open_view_more_actions env in
      let* () = Pw.hover_l (Util.get_by_text env "Cover property" true) in
      let* () = Pw.click_l (has_text env "Cover" "[role=menuitemcheckbox]") in
      let* _ = Util.double_esc env in
      let* _ = Util.refresh_until_graph_loaded env in
      let* _ = loaded () in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "gallery-display-properties-persist-after-reload" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* () = seed_table_view env "gallery-display-properties" in
      let* () = select_view_type env "Gallery View" in
      let* () = E2e_assert.have_count env ".ls-card-item" 2 in
      let* () = open_view_more_actions env in
      let* () = Pw.hover_l (Util.get_by_text env "Display properties" true) in
      let* () =
        Pw.click_l
          (has_text env "Status" "[role='menuitemcheckbox']")
      in
      let* () = Util.double_esc env in
      let assert_status_values () =
        let* _ =
          E2e_assert.is_visible_l
            (has_text env "Open" ".ls-card-item .ls-gallery-card-property")
        in
        E2e_assert.is_visible_l
          (has_text env "Closed" ".ls-card-item .ls-gallery-card-property")
      in
      let* _ = assert_status_values () in
      let* _ = Util.refresh_until_graph_loaded env in
      let* () = Pw.click_l (has_text env "New view" ".views > button") in
      let* _ = assert_status_values () in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "gallery-short-cards-keep-the-title-and-fields-accessible" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* () = seed_table_view env "gallery-short-cards" in
      let* () = select_view_type env "Gallery View" in
      let* () = open_view_more_actions env in
      let* () = Pw.hover_l (Util.get_by_text env "Display properties" true) in
      let show name = Pw.click_l (has_text env name "[role='menuitemcheckbox']") in
      let* () = show "Status" in
      let* () = show "Priority" in
      let* () = show "Created At" in
      let* () = Util.double_esc env in
      let* () = E2e_assert.have_count_l (Util.get_by_text env "Card size" true) 0 in
      let* () = open_view_more_actions env in
      let* () = Pw.hover_l (Util.get_by_text env "Card size" true) in
      let* () = Pw.fill_l (Pw.get_by_role env ~name:"Height" "slider") "100" in
      let* _ = Playwright.wait_for_function_value (Env.page env)
        {|(() => {
          const card = document.querySelector('.ls-card-item');
          if (card?.offsetHeight !== 100) return false;
          const title = card.querySelector('.ls-gallery-card-title');
          const open = title?.closest('button');
          if (!open || open.offsetHeight < 36) return false;
          const fields = card.querySelectorAll('.ls-gallery-card-property');
          return fields.length === 3 && fields[0].getBoundingClientRect().top >=
            title.getBoundingClientRect().bottom;
        })()|} in
      let* () = Util.double_esc env in
      let* () = Pw.click_l (Playwright.locator_first (Pw.q env ".ls-card-item button[aria-label^='Open ']")) in
      E2e_assert.have_count env ".ls-card-item" 0))

let () =
  Fest.Promise.test "table-row-selection-shows-action-bar-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _ = seed_table_view env "table-row-selection-actions" in
    let rec go = function
      | [] -> Js.Promise.resolve ()
      | title :: rest ->
          let row = has_text env title ".ls-view-body .ls-table-row" in
          let* () = Playwright.hover row in
          let* () = Pw.click_l (Playwright.locator_locator row "[aria-label='Select row']") in
          go rest
    in
    let* () = go [ "Alpha table object"; "Beta table object" ] in
    let* _ = E2e_assert.is_visible env ".table-action-bar" in
    let* _ =
      E2e_assert.is_visible_l
        (Util.get_by_text env "Selected: 2" true)
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test
    "all-pages-delete-confirm-stays-open-on-pointer-release-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* page_name = Ls_page.get_page_name env in
    let* _ = Api.ls_api_call env "app.pushState" [| Api.str "all-pages"; Api.obj [] |] in
    let* _ = E2e_assert.is_visible env ".ls-all-pages" in
    let row = has_text env page_name ".ls-view-body .ls-table-row" in
    let* () = Playwright.hover row in
    let* _ = Pw.click_l (Playwright.locator_locator row "[aria-label='Select row']") in
    let* _ = E2e_assert.is_visible env ".table-action-bar" in
    let* _ = Pw.click env ".table-action-bar button[aria-label='Delete']" in
    let* _ = E2e_assert.is_visible env "[role=alertdialog]" in
    let* _ = E2e_assert.is_visible env "#ls-confirm-title" in
    let* () =
      Pw.click_l (has_text env "Cancel" "[role=alertdialog] button")
    in
    let* _ = E2e_assert.is_hidden env "[role=alertdialog]" in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "all-pages-link-colors-follow-hover-and-keyboard-focus" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* _ = Api.ls_api_call env "app.pushState" [| Api.str "all-pages"; Api.obj [] |] in
      let row = ".ls-all-pages .ls-table-row:has(a.tag) " in
      let cell name = row ^ ".ls-table-cell[id$='-block/" ^ name ^ "']" in
      let first selector = Playwright.locator_first (Pw.q env selector) in
      let color selector = Pw.eval_on_element env selector "el => getComputedStyle(el).color" in
      let move_away () = Pw.hover_l (first ".ls-all-pages .ls-table-header-cell") in
      let* _ = Pw.wait_for env (cell "tags" ^ " a.tag") in
      let* () = move_away () in
      let title = cell "title" ^ " a.page-ref" in
      let* link_color = color title in
      let check name ~from ~key =
        let link = cell name ^ " a" in
        let expect_color expected =
          let* actual = color link in
          Fest.equal actual expected Fest.expect;
          Js.Promise.resolve () in
        let* initial = color link in
        Fest.equal (initial <> link_color) true Fest.expect;
        let* () = Pw.hover_l (first link) in
        let* () = expect_color link_color in
        let* () = move_away () in
        let* () = expect_color initial in
        let* () = Playwright.focus (first from) in
        let* () = Pw.press env key in
        let* () = expect_color link_color in
        let* () = Playwright.focus (first title) in
        expect_color initial in
      let* () = check "tags" ~from:title ~key:"Tab" in
      let* () = check "created-at" ~from:(cell "tags") ~key:"ArrowRight" in
      check "updated-at" ~from:(cell "title") ~key:"ArrowRight"))

let () =
  Fest.Promise.test "table-link-colors-follow-custom-property-types" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* _ = Pw.eval_js env
        {|(async () => {
          const api = logseq.api;
          const tag = await api.create_tag("Events", {tagProperties: [
            {name: "Day", schema: {type: "date"}},
            {name: "Starts", schema: {type: "datetime"}},
            {name: "Milestones", schema: {type: "date", cardinality: "many"}},
            {name: "Location", schema: {type: "node"}},
            {name: "Participants", schema: {type: "node", cardinality: "many"}}
          ]});
          const day = await api.create_journal_page("2026-11-12");
          const end = await api.create_journal_page("2026-11-15");
          const host = await api.create_page("Conference", {}, {redirect: false});
          await api.insert_block(host.uuid, "Workshop #Events", {properties: {
            Day: day.id, Starts: new Date(2026, 10, 12, 15, 30).getTime(),
            Milestones: [day.id, end.id], Location: host.id, Participants: [host.id, tag.id]
          }});
        })()|} in
      let* () = Ls_page.goto_page env "Events" in
      let cell name = ".ls-table-row .ls-table-cell[id$='/" ^ name ^ "'] " in
      let color selector = Pw.eval_on_element env selector "el => getComputedStyle(el).color" in
      let tag = cell "tags" ^ "a.tag" in
      let* () = Pw.hover_l (Pw.q env tag) in
      let* link_color = color tag in
      let* date_color = color (cell "created-at" ^ "a") in
      let check selector ~date =
        let target = Playwright.locator_first (Pw.q env selector) in
        let expect_color expected =
          let* _ = Playwright.wait_for_function_value (Pw.page env)
            (Printf.sprintf "getComputedStyle(document.querySelector(%S)).color === %S" selector expected) in
          Js.Promise.resolve () in
        let* initial = color selector in
        if date then Fest.equal initial date_color Fest.expect;
        Fest.equal (initial <> link_color) true Fest.expect;
        let* () = Pw.hover_l target in
        let* () = expect_color link_color in
        let* () = Pw.hover_l (Pw.q env tag) in
        let* () = expect_color initial in
        let* () = Pw.press env "Tab" in
        let* () = Playwright.focus target in
        let* () = expect_color link_color in
        let* () = Playwright.focus (Pw.q env tag) in
        expect_color initial in
      let* () = check (cell "Day" ^ "a") ~date:true in
      let* () = check (cell "Starts" ^ "a") ~date:true in
      let* () = check (cell "Milestones" ^ "a") ~date:true in
      let* () = check (cell "Location" ^ "[data-property-chip]") ~date:false in
      check (cell "Participants" ^ "a") ~date:false))

let () =
  Fest.Promise.test "all-pages-search-keeps-bulk-actions-in-scope" (fun () ->
    let* env = env in
    let create title = Api.ls_api_call env "editor.createPage" [| Api.str title |] in
    let* _ = create "Orchid review A" in
    let* _ = create "Orchid review B" in
    let* _ = create "Outside the search" in
    let* _ = Api.ls_api_call env "app.pushState" [| Api.str "all-pages"; Api.obj [] |] in
    let rows = ".ls-all-pages .ls-table-row" in
    let input = ".ls-all-pages .view-action-search input" in
    let search query =
      let* () = Pw.click env ".ls-all-pages button[aria-label='Search']" in
      Pw.fill env input query in
    let select_both () =
      let* () = E2e_assert.have_count env rows 2 in
      let* () = Pw.click env ".ls-all-pages [aria-label='Select all']" in
      E2e_assert.is_visible_l (has_text env "Selected: 2" ".table-action-bar") in
    let outside = has_text env "Outside the search" rows in
    let* _ = E2e_assert.is_visible_l outside in
    let* () = search "Orchid review" in
    let* () = E2e_assert.have_count env rows 2 in
    (* Dismiss before the pending clear has been applied by the debounce. *)
    let* () = Pw.press_all env ["ControlOrMeta+a"; "Backspace"; "Escape"] in
    let* _ = E2e_assert.is_hidden env input in
    let* _ = E2e_assert.is_visible_l outside in
    let* () = search "Orchid review" in
    let* () = select_both () in
    let* () = Pw.click env ".table-action-bar button[aria-label='Delete']" in
    let* _ = E2e_assert.is_visible_l (has_text env "Total: 2" "[role=alertdialog]") in
    let* _ = E2e_assert.is_visible_l (has_text env "Delete 2 pages" "[role=alertdialog] button") in
    let* _ = E2e_assert.is_visible_l (has_text env "Orchid review A" "[role=alertdialog]") in
    let* _ = E2e_assert.is_visible_l (has_text env "Orchid review B" "[role=alertdialog]") in
    let* () = Pw.click_l (has_text env "Cancel" "[role=alertdialog] button") in
    let* () = Pw.click env ".ls-all-pages .view-action-search button[aria-label='Close']" in
    let* _ = E2e_assert.is_visible_l outside in
    let* _ = E2e_assert.is_hidden env ".table-action-bar" in
    let* () = search "no such Orchid review" in
    let* () = Pw.click_l (Util.get_by_text env "Clear search" true) in
    let* _ = E2e_assert.is_visible_l outside in
    let* _ = E2e_assert.is_visible env (input ^ ":focus") in
    let* () = Keyboard.esc env in
    let* () = Playwright.focus (Pw.sub outside "[aria-label='Select row']") in
    let* () = Keyboard.press env "Tab" in
    let* _ = E2e_assert.is_visible_l (Pw.sub outside "a.page-ref:focus") in
    let* () = Keyboard.press env "Enter" in
    let* _ = E2e_assert.is_visible_l (has_text env "Outside the search" "[data-testid='page title']") in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "all-pages-selection-spans-table-windows" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* _ = Pw.eval_js env
        {|(async () => {
            for (let i = 1; i <= 150; i++)
              await logseq.api.create_page('Window test ' + i, {}, {redirect: false});
          })()|} in
      let* _ = Api.ls_api_call env "app.pushState" [| Api.str "all-pages"; Api.obj [] |] in
      let* () = Pw.click env ".ls-all-pages button[aria-label='Search']" in
      let* () = Pw.fill env ".ls-all-pages .view-action-search input" "Window test" in
      let* _ = E2e_assert.is_visible_l (has_text env "150" ".ls-all-pages .views") in
      let scroll position =
        Pw.eval_on_element env "#main-content-container" (match position with
          | `Top -> "el => { el.scrollTop = 0 }"
          | `Bottom -> "el => { el.scrollTop = el.scrollHeight }") in
      let rows = Pw.q env ".ls-all-pages .ls-table-row" in
      let first = Playwright.locator_first rows and last = Playwright.locator_last rows in
      let choose ?modifiers row =
        let* () = Pw.hover_l row in
        Pw.click_l ?modifiers (Pw.sub row "[aria-label='Select row']") in
      let title row = Pw.text_of_l (Pw.sub row "a.page-ref[data-uuid]") in
      let* start = title first in
      let* () = choose first in
      let* () = scroll `Bottom in
      let* () = E2e_assert.have_count_l (has_text env start ".ls-all-pages a.page-ref") 0 in
      let* finish = title last in
      let* () = choose last in
      let* _ = E2e_assert.is_visible_l (has_text env "Selected: 2" ".table-action-bar") in
      let* (in_view : bool) = Pw.eval_on_element env ".table-action-bar"
        "el => { const r = el.getBoundingClientRect(); return r.top >= 0 && r.bottom <= innerHeight }" in
      Fest.equal in_view true Fest.expect;
      let* () = scroll `Top in
      let* _ = E2e_assert.is_visible_l (has_text env start ".ls-all-pages a.page-ref") in
      let* () = Pw.click env ".table-action-bar button[aria-label='Copy']" in
      let* _ = E2e_assert.is_hidden env ".table-action-bar" in
      let* (content : string) = Pw.eval_js env "navigator.clipboard.readText()" in
      Fest.equal content (start ^ "\n" ^ finish) Fest.expect;
      let* () = choose first in
      let* () = scroll `Bottom in
      let* () = E2e_assert.have_count_l (has_text env start ".ls-all-pages a.page-ref") 0 in
      let* () = choose ~modifiers:[|"Shift"|] last in
      let* _ = E2e_assert.is_visible_l (has_text env "Selected: 150" ".table-action-bar") in
      Fixtures.validate_graph env))

external set_viewport_size : Playwright.page -> 'a Js.t -> unit Js.Promise.t =
  "setViewportSize" [@@mel.send]

let () =
  Fest.Promise.test "linked-view-search-beyond-visible-reference-options" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* _ = Pw.eval_js env
        {|(async () => {
            const api = logseq.api;
            await api.create_page("Target", {}, {redirect: false});
            const page = await api.create_page("Source".repeat(16), {}, {redirect: false});
            await api.insert_batch_block(page.uuid, Array.from({length: 125}, (_, i) =>
              ({content: "[[Target]] [[Facet " + i + "]]"})));
          })()|} in
      let* () = Ls_page.goto_page env "Target" in
      let page = Pw.page env in
      let* () = set_viewport_size page [%mel.obj {width = 480; height = 740}] in
      let* () = Pw.click env "button[aria-label='Page filter']" in
      let* _ = E2e_assert.is_visible env ".ls-ref-btn" in
      let* _ = Playwright.wait_for_function_value page
        {|(() => {
          const {left, right} = document.querySelector('.ls-filters').getBoundingClientRect();
          const options = [...document.querySelectorAll('.ls-ref-btn')];
          return left >= 0 && right <= innerWidth && options.length < 100 &&
            options.every(option => option.getBoundingClientRect().right <= right);
        })()|} in
      let search = ".ls-filters input" in
      let* () = Pw.fill env search "Facet 124" in
      let* _ = E2e_assert.is_visible env ".ls-ref-btn[aria-label='Facet 124']" in
      let* _ = E2e_assert.is_hidden env ".ls-ref-btn[aria-label='Page']" in
      let* () = Pw.click env ".ls-filters button[aria-label='Clear search']" in
      let* _ = E2e_assert.is_visible env (search ^ ":focus") in
      let* value = Pw.input_value env search in
      Fest.equal value "" Fest.expect;
      let* _ = E2e_assert.is_visible env ".ls-filters-refs .ls-ref-btn[aria-label='Page']" in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "all-pages-overflowing-tabs-keep-view-actions-visible" (fun () ->
    Fixtures.with_page_open (fun env ->
      let page = Pw.page env in
      let* () = set_viewport_size page [%mel.obj {width = 940; height = 750}] in
      let* _ = Api.ls_api_call env "app.pushState" [|Api.str "all-pages"; Api.obj []|] in
      let rec add n =
        if n > 10 then Js.Promise.resolve () else
        let* () = Pw.click env ".views .ls-add-view" in
        let* _ = E2e_assert.have_count_l (has_text env "New view" ".views button") n in
        add (n + 1) in
      let* () = add 1 in
      let* _ = Playwright.wait_for_function_value page
        {|(() => {
          const tabs = document.querySelector('.ls-view-head-left');
          const filter = document.querySelector('.ls-view-head button[aria-label="Filter"]');
          const selected = tabs.querySelector('.ls-view-tab[aria-pressed=true]');
          const other = tabs.querySelector('.ls-view-tab[aria-pressed=false]');
          return tabs.scrollWidth > tabs.clientWidth && filter.getBoundingClientRect().right <= innerWidth
            && getComputedStyle(selected).touchAction === 'pan-y pinch-zoom'
            && getComputedStyle(other).touchAction === 'auto';
        })()|} in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "journal-and-page-use-the-default-reading-width" (fun () ->
    Fixtures.with_page_open (fun env ->
      let page = Pw.page env in
      let check_width () =
        let* _ = Playwright.wait_for_function page
          {|() => {
            const column = document.querySelector(".cp__sidebar-main-content");
            return column && column.offsetWidth === 960 && column.contains(document.querySelector(".ls-page-title"));
          }|} in
        Js.Promise.resolve ()
      in
      let* () = set_viewport_size page [%mel.obj { width = 1903; height = 920 }] in
      let* () = check_width () in
      let* () = Ls_page.new_page env (Const.name "Reading width") in
      check_width ()))

let () =
  Fest.Promise.test "table-header-drag-previews-cancels-and-persists" (fun () ->
    Fixtures.with_page_open (fun env ->
      let page = Pw.page env in
      let* () = set_viewport_size page [%mel.obj { width = 1320; height = 680 }] in
      let* _ = Api.ls_api_call env "app.pushState" [| Api.str "all-pages"; Api.obj [] |] in
      let header name = has_text env name ".ls-all-pages .ls-table-header-cell" in
      let* _ = E2e_assert.is_visible_l (header "Backlinks") in
      let* bounds = Playwright.bounding_box (header "Backlinks") in
      let box = Option.get (Js.Nullable.toOption bounds) in
      let x, y = Playwright.box_x box, Playwright.box_y box in
      let* left, _ = Pw.bounding_xy_l (header "Updated At") in
      let shifted = left +. Playwright.box_width box in
      let mouse = Playwright.page_mouse page in
      let move pos = Playwright.mouse_move mouse (pos +. 30.) (y +. 16.) in
      let grab () =
        let* () = move x in
        Playwright.mouse_down mouse in
      let expect_positions backlinks updated =
        Playwright.wait_for_function page (Printf.sprintf
          {|(() => {
            const headers = [...document.querySelectorAll('.ls-all-pages .ls-table-header-cell')];
            const rect = name => headers.find(h => h.innerText === name)?.getBoundingClientRect();
            const a = rect('Backlinks'), b = rect('Updated At');
            return a && b && Math.abs(a.left - %f) < 1 && Math.abs(b.left - %f) < 1;
          })()|} backlinks updated) in
      let* () = grab () in
      let* () = move (x -. 24.) in
      let* _ = expect_positions (x -. 24.) left in
      let* () = move left in
      let* _ = expect_positions left shifted in
      let* () = Keyboard.esc env in
      let* () = Playwright.mouse_up mouse in
      let* _ = expect_positions x left in
      let* () = grab () in
      let* () = move left in
      let* () = Playwright.mouse_up mouse in
      let* _ = expect_positions left shifted in
      (* The press that belongs to the completed drag is queued behind the
         window pointerup. Give that queued activation a chance to arrive,
         then verify it neither opens the header menu nor poisons the next
         intentional click. *)
      let* () = Pw.wait_timeout env 100. in
      let* () = Pw.wait_for_hidden env "[role='menu']" in
      let* () = Pw.click_l (header "Backlinks") in
      let* _ = E2e_assert.is_visible env "[role='menu']" in
      let* () = Keyboard.esc env in
      let* () = Pw.wait_for_hidden env "[role='menu']" in
      let* () = Pw.refresh env in
      let* _ = expect_positions left shifted in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "table-header-drag-without-release-click-allows-later-click" (fun () ->
    Fixtures.with_page_open (fun env ->
      let page = Pw.page env in
      let* () = set_viewport_size page [%mel.obj { width = 1320; height = 680 }] in
      let* _ = Api.ls_api_call env "app.pushState" [| Api.str "all-pages"; Api.obj [] |] in
      let header name = has_text env name ".ls-all-pages .ls-table-header-cell" in
      let* _ = E2e_assert.is_visible_l (header "Backlinks") in
      let* bounds = Playwright.bounding_box (header "Backlinks") in
      let box = Option.get (Js.Nullable.toOption bounds) in
      let* left, _ = Pw.bounding_xy_l (header "Updated At") in
      let shifted = left +. Playwright.box_width box in
      let expect_positions backlinks updated =
        Playwright.wait_for_function page (Printf.sprintf
          {|(() => {
            const headers = [...document.querySelectorAll('.ls-all-pages .ls-table-header-cell')];
            const rect = name => headers.find(h => h.innerText === name)?.getBoundingClientRect();
            const a = rect('Backlinks'), b = rect('Updated At');
            return a && b && Math.abs(a.left - %f) < 1 && Math.abs(b.left - %f) < 1;
          })()|} backlinks updated) in
      (* Synthetic pointer events exercise the native-style path where the
         release itself produces no click. They are asynchronous so the drag
         measurement can complete and the drop can commit the reorder. *)
      let* (release : float array) = Pw.eval_js env
        {|(async () => {
          const headers = [...document.querySelectorAll('.ls-all-pages .ls-table-header-cell')];
          const source = headers.find(h => h.innerText === 'Backlinks');
          const target = headers.find(h => h.innerText === 'Updated At');
          const sourceRect = source.getBoundingClientRect();
          const targetRect = target.getBoundingClientRect();
          const sx = sourceRect.left + 30, y = sourceRect.top + 16, rx = targetRect.left + 30;
          const common = {bubbles: true, cancelable: true, pointerId: 77, pointerType: 'mouse', isPrimary: true};
          const at = document.elementFromPoint(sx, y) || source;
          const frame = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
          at.dispatchEvent(new PointerEvent('pointerdown', {...common, clientX: sx, clientY: y, button: 0, buttons: 1}));
          for (const x of [sx + 12, (sx + rx) / 2, rx]) {
            window.dispatchEvent(new PointerEvent('pointermove', {...common, clientX: x, clientY: y, button: 0, buttons: 1}));
            await frame();
          }
          window.dispatchEvent(new PointerEvent('pointerup', {...common, clientX: rx, clientY: y, button: 0, buttons: 0}));
          return [rx, y];
        })()|} in
      let* _ = expect_positions left shifted in
      (* Once the release-click dispatch window has passed, a fresh click at
         the same coordinates belongs to the remounted header and must not be
         intercepted by the completed drag's one-shot release suppression. *)
      let* () = Pw.wait_timeout env 50. in
      let mouse = Playwright.page_mouse page in
      let* () = Playwright.mouse_move mouse release.(0) release.(1) in
      let* () = Playwright.mouse_down mouse in
      let* () = Playwright.mouse_up mouse in
      let* _ = E2e_assert.is_visible env "[role='menu']" in
      Fixtures.validate_graph env))

let start_header_drag env =
  let* _ = Api.ls_api_call env "app.pushState" [| Api.str "all-pages"; Api.obj [] |] in
  let header = ".ls-all-pages button[aria-label='Backlinks']" in
  let* _ = Pw.wait_for env header in
  (* Synthetic pointer events let us omit the release click. *)
  let* _ = Pw.eval_js_arg env
    {|async selector => {
      const button = document.querySelector(selector);
      const {left, top} = button.getBoundingClientRect();
      const down = {bubbles: true, button: 0, buttons: 1, clientX: left + 30, clientY: top + 16};
      button.dispatchEvent(new PointerEvent('pointerdown', down));
      await new Promise(requestAnimationFrame);
      window.dispatchEvent(new PointerEvent('pointermove', {...down, clientX: left + 44}));
    }|} header in
  Js.Promise.resolve (Pw.q env header)

let () =
  List.iter (fun event ->
    Fest.Promise.test ("table-header-drag-enter-after-" ^ event) (fun () ->
      Fixtures.with_page_open (fun env ->
        let* header = start_header_drag env in
        let* x, y = Pw.bounding_xy_l header in
        let* _ = Pw.eval_js_arg env
          {|({event, x, y}) => window.dispatchEvent(event === 'blur' ? new Event(event) :
              new PointerEvent(event, {button: 0, clientX: x + 30, clientY: y + 16}))|}
          [%mel.obj {event; x; y}] in
        let* () = Playwright.focus header in
        let* () = Keyboard.enter env in
        E2e_assert.is_visible_l (Pw.q env "[role='menu']"))))
    ["pointercancel"; "blur"; "pointerup"]

let () =
  List.iter (fun (name, interrupt) ->
    Fest.Promise.test ("table-header-drag-click-after-" ^ name) (fun () ->
      Fixtures.with_page_open (fun env ->
        let* _ = start_header_drag env in
        let* () = interrupt env in
        let* () = Pw.click env "#search-button" in
        E2e_assert.is_visible_l (Pw.q env ".cp__cmdk input"))))
    [ "escape", Keyboard.esc
    ; "escape-cancel", (fun env ->
        let* () = Keyboard.esc env in
        Pw.eval_js env {|window.dispatchEvent(new PointerEvent('pointercancel'))|})
    ; "lost-release", (fun env ->
        Pw.eval_js env {|window.dispatchEvent(new PointerEvent('pointermove', {buttons: 0}))|}) ]

let () =
  Fest.Promise.test "table-header-drag-scrolls-only-after-horizontal-motion" (fun () ->
    Fixtures.with_page_open (fun env ->
      let page = Pw.page env in
      let* _ = Api.ls_api_call env "app.pushState" [| Api.str "all-pages"; Api.obj [] |] in
      let header = has_text env "Backlinks" ".ls-all-pages .ls-table-header-cell" in
      let* _ = E2e_assert.is_visible_l header in
      let* scroll = Pw.eval_js env
        {|(() => {
          const table = document.querySelector('.ls-all-pages .ls-table-rows');
          table.style.maxWidth = '360px';
          table.scrollLeft = 335;
          return table.scrollLeft;
        })()|} in
      let* x, y = Pw.bounding_xy_l header in
      let mouse = Playwright.page_mouse page in
      let* () = Playwright.mouse_move mouse (x +. 20.) (y +. 16.) in
      let* () = Playwright.mouse_down mouse in
      let* () = Playwright.mouse_move mouse (x +. 20.) (y +. 48.) in
      let* held = Pw.eval_js env
        {|new Promise(resolve => setTimeout(() =>
          resolve(document.querySelector('.ls-all-pages .ls-table-rows').scrollLeft), 200))|} in
      Fest.equal (held : int) scroll Fest.expect;
      let* () = Playwright.mouse_move mouse (x +. 8.) (y +. 48.) in
      let* _ = Playwright.wait_for_function page (Printf.sprintf
        {|(() => document.querySelector('.ls-all-pages .ls-table-rows').scrollLeft < %d)()|} scroll) in
      let* () = Keyboard.esc env in
      let* () = Playwright.mouse_up mouse in
      Fixtures.validate_graph env))

let cancel_resize env =
  Pw.eval_js env
    {|(() => {
      const grip = document.querySelector('.ls-all-pages .ls-table-resize-handle:active');
      grip.dispatchEvent(new PointerEvent('pointercancel', {bubbles:true, pointerId:1}));
    })()|}

let () =
  Fest.Promise.test "all-pages-resize-preserves-the-scroll-position-on-cancel" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* _ = Api.ls_api_call env "app.pushState" [| Api.str "all-pages"; Api.obj [] |] in
      let header = has_text env "Tags" ".ls-all-pages .ls-table-header-cell" in
      let* _ = E2e_assert.is_visible_l header in
      let* (right : int) = Pw.eval_js env
        {|(() => {
          const table = document.querySelector('.ls-all-pages .ls-table-rows');
          table.style.maxWidth = '480px';
          table.scrollLeft = table.scrollWidth;
          return table.scrollLeft;
        })()|} in
      Fest.equal (right > 60) true Fest.expect;
      let offset () = Pw.eval_js env {|document.querySelector('.ls-all-pages .ls-table-rows').scrollLeft|} in
      let* x, y = Pw.bounding_xy_l (Pw.sub header ".ls-table-resize-handle") in
      let mouse = Playwright.page_mouse (Pw.page env) in
      let* () = Playwright.mouse_move mouse (x +. 1.) (y +. 16.) in
      let* () = Playwright.mouse_down mouse in
      let* () = Playwright.mouse_move mouse (x -. 59.) (y +. 16.) in
      let* during = offset () in
      let* () = cancel_resize env in
      let* () = Playwright.mouse_up mouse in
      let* after = offset () in
      Fest.equal after right Fest.expect;
      Fest.equal during right Fest.expect;
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "all-pages-resize-starts-at-the-rendered-column-width" (fun () ->
    let check_width width =
      Fixtures.with_page_open (fun env ->
        let page = Pw.page env in
        let* () = set_viewport_size page [%mel.obj { width; height = 680 }] in
        let* _ = Api.ls_api_call env "editor.createPage" [| Api.str "Resize sample" |] in
        let* _ = Api.ls_api_call env "app.pushState" [| Api.str "all-pages"; Api.obj [] |] in
        let column = has_text env "Backlinks" ".ls-all-pages .ls-table-header-cell" in
        let measure () =
          let* _ = E2e_assert.is_visible_l column in
          let* rect = Playwright.bounding_box column in
          Js.Promise.resolve (Playwright.box_width (Option.get (Js.Nullable.toOption rect))) in
        let drag ?(cancel = false) delta =
          let* before = measure () in
          let* left, _ = Pw.bounding_xy_l column in
          let* x, y = Pw.bounding_xy_l (Pw.sub column ".ls-table-resize-handle") in
          let mouse = Playwright.page_mouse page in
          let* () = Playwright.mouse_move mouse (x +. 1.5) (y +. 16.) in
          let* () = Playwright.mouse_down mouse in
          let* () = Playwright.mouse_move_opts mouse (x +. 1.5 +. delta) (y +. 16.)
            [%mel.obj { steps = 6 }] in
          let* preview = measure () in
          Fest.equal preview (Float.round before +. delta) Fest.expect;
          let* current, _ = Pw.bounding_xy_l column in
          Fest.equal (abs_float (current -. left) <= 1.) true Fest.expect;
          let* (aligned : bool) = Pw.eval_js env
            {|(() => {
              const table = document.querySelector('.ls-all-pages .ls-table-rows');
              const headers = [...table.querySelectorAll('.ls-table-header-cell')];
              const i = headers.findIndex(h => h.innerText === 'Backlinks');
              const header = headers[i].getBoundingClientRect();
              const body = table.querySelector('.ls-table-row').querySelectorAll('.ls-table-cell')[i].getBoundingClientRect();
              return body.left === header.left && body.width === header.width;
            })()|} in
          Fest.equal aligned true Fest.expect;
          let* () = if cancel then cancel_resize env else Js.Promise.resolve () in
          let* () = Playwright.mouse_up mouse in
          let* after = measure () in
          Fest.equal after (if cancel then before else preview) Fest.expect;
          Js.Promise.resolve after in
        let* _ = drag ~cancel:true 70. in
        let* saved = drag 10. in
        let* x, _ = Pw.bounding_xy_l column in
        let next_width = if width = 960 then 1440 else 960 in
        let* () = set_viewport_size page [%mel.obj { width = next_width; height = 680 }] in
        let* _ = Playwright.wait_for_function page (Printf.sprintf
          {|(() => {
            const headers = [...document.querySelectorAll('.ls-all-pages .ls-table-header-cell')];
            const rect = headers.find(h => h.innerText === 'Backlinks').getBoundingClientRect();
            return Math.abs(rect.left - %f) > 10 && rect.width === %f;
          })()|} x saved) in
        let* adapted, _ = Pw.bounding_xy_l column in
        let* () = Pw.refresh env in
        let* restored = measure () in
        Fest.equal restored saved Fest.expect;
        let* reopened, _ = Pw.bounding_xy_l column in
        Fest.equal reopened adapted Fest.expect;
        let* _ = drag (-7.) in
        Fixtures.validate_graph env) in
    let* () = check_width 960 in
    check_width 1440)

let () =
  Fest.Promise.test "all-pages-backlink-counts-at-the-scan-limit" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* _ = Pw.eval_js env
        {|(async () => {
            const api = logseq.api;
            const create = title => api.create_page(title, {}, {redirect: false});
            await create('Unlinked target');
            await create('At limit');
            await create('Over limit');
            const source = await create('Reference source');
            await api.insert_batch_block(source.uuid, Array.from({length: 501}, (_, i) => ({
              content: 'Note ' + i + ' [[Over limit]]' + (i < 500 ? ' [[At limit]]' : '')
            })));
          })()|} in
      let* _ = Api.ls_api_call env "app.pushState" [| Api.str "all-pages"; Api.obj [] |] in
      let row title = has_text env title ".ls-all-pages .ls-table-row" in
      let count title n =
        E2e_assert.is_visible_l (Playwright.locator_get_by_text ~exact:true (row title) n) in
      let* _ = count "Unlinked target" "0" in
      let* _ = count "At limit" "500" in
      let* _ = count "Over limit" "500+" in
      let* () = Pw.click_l (Pw.sub (row "Over limit") "button[aria-label='Show exact backlink count']") in
      let* _ = count "Over limit" "501" in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "view-tab-drag-previews-and-persists" (fun () ->
    Fixtures.with_page_open (fun env ->
      let page = Pw.page env in
      let* _ = Api.ls_api_call env "app.pushState" [|Api.str "all-pages"; Api.obj []|] in
      let* () = Pw.click env ".views .ls-add-view" in
      let* _ = E2e_assert.is_visible env ".block-title-wrap input:focus" in
      let* () = Util.press_seq env "Projects" in
      let* () = Keyboard.enter env in
      let tab = Pw.q env ".views > button[aria-label='Projects']" in
      let* _ = E2e_assert.is_visible_l tab in
      let* _ = Playwright.wait_for_function_value page
        {|!document.querySelector('.views').getAnimations({subtree:true}).length|} in
      let* x, y = Pw.bounding_xy_l tab in
      let* left, _ = Pw.bounding_xy_l (Pw.q env ".views > button:first-child") in
      let mouse = Playwright.page_mouse page in
      let* () = Playwright.mouse_move mouse (x +. 30.) (y +. 12.) in
      let* () = Playwright.mouse_down mouse in
      let* () = Playwright.mouse_move mouse (x +. 15.) (y +. 12.) in
      let* _ = Playwright.wait_for_function_value page
        {|Math.abs(parseFloat(getComputedStyle(document.querySelector('.views [aria-label="Projects"]')).left) + 15) < 1|} in
      let* () = Playwright.mouse_move mouse left (y +. 12.) in
      let* () = Playwright.mouse_up mouse in
      let first = ".views > button:first-child[aria-label='Projects'][aria-pressed=true]" in
      let* _ = E2e_assert.is_visible env first in
      let* () = Pw.refresh env in
      let* _ = E2e_assert.is_visible env first in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "view-lifecycle-and-display-type-persistence-test"
    (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let tag_name = "view-lifecycle" in
    let* container_page = Ls_page.get_page_name env in
    let object_title = Const.text "view lifecycle object" in
    let view_title = Const.name "Persistent view" in
    let* _ = Api.ls_api_call env "editor.createTag" [| Api.str tag_name |] in
    let* _ =
      Api.ls_api_call env "editor.insertBlock"
        [| Api.str container_page
         ; Api.str (object_title ^ " #" ^ tag_name)
         ; Api.obj [ "properties", Api.obj [] ] |]
    in
    let* () = Ls_page.goto_page env tag_name in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env object_title ".ls-view-body")
    in
    let* () = Pw.click env ".views button.ls-add-view" in
    let* _ = E2e_assert.is_visible env ".block-title-wrap input:focus" in
    let* () = Keyboard.esc env in
    let* () =
      Pw.click_l (has_text env "New view" ".views > button")
    in
    let* () =
      Pw.click_l (has_text env "Rename" "[role='menuitem']")
    in
    let* () = Playwright.mouse_move (Playwright.page_mouse (Pw.page env)) 20. 20. in
    let* () = Pw.wait_for_hidden env ".block-title-wrap input" in
    let* () = Pw.hover_l (has_text env "Rename" "[role='menuitem']") in
    let* original = Pw.input_value env ".block-title-wrap input" in
    let* () = Pw.fill env ".block-title-wrap input" "Discard this draft" in
    let* () = Keyboard.esc env in
    let* () = Pw.wait_for_hidden env ".block-title-wrap input" in
    let* () = Playwright.mouse_move (Playwright.page_mouse (Pw.page env)) 20. 20. in
    let* () = Pw.hover_l (has_text env "Rename" "[role='menuitem']") in
    let* restored = Pw.input_value env ".block-title-wrap input" in
    Fest.deep_equal restored original Fest.expect;
    let* () = Pw.click env "[role='menu'] .block-title-wrap" in
    let* () = Util.press_seq env view_title in
    let* () = Playwright.mouse_move (Playwright.page_mouse (Pw.page env)) 20. 20. in
    let* () = Util.wait_timeout env 450. in
    let* _ = E2e_assert.is_visible env ".block-title-wrap input:focus" in
    let* () = Keyboard.enter env in
    let* _ =
      E2e_assert.is_visible_l (has_text env view_title ".views > button")
    in
    let* () = Util.double_esc env in
    let* () = select_view_type env "List View" in
    let* _ = E2e_assert.is_visible env "button[aria-label='View Type'] [data-name='app:list']" in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env object_title ".ls-view-body .ls-block")
    in
    let* () = select_view_type env "Gallery View" in
    let* _ =
      E2e_assert.is_visible env "button[aria-label='View Type'] [data-name='app:layout-grid']"
    in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env object_title ".ls-card-item")
    in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ =
      E2e_assert.is_visible_l (has_text env view_title ".views > button")
    in
    let* _ = E2e_assert.is_visible env "button[aria-label='View Type'] [data-name='app:table']" in
    let* () = Pw.click_l (has_text env view_title ".views > button") in
    let* _ =
      E2e_assert.is_visible env "button[aria-label='View Type'] [data-name='app:layout-grid']"
    in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env object_title ".ls-card-item")
    in
    let* () = Pw.click_l (has_text env view_title ".views > button") in
    let* () = Pw.click_l (has_text env "Delete" "[role='menuitem']") in
    let* () =
      E2e_assert.have_count_l (has_text env view_title ".views > button") 0
    in
    let* _ = E2e_assert.is_visible_l (has_text env "All" ".views > button") in
    Fixtures.validate_graph env)

external write_file_sync : string -> string -> unit = "writeFileSync"
  [@@mel.module "node:fs"]

let upload_asset_file env title extension mime_type content =
  ignore mime_type;
  let path =
    Printf.sprintf "/tmp/%s-%s.%s" title (Util.random_uuid ()) extension
  in
  write_file_sync path content;
  let chooser_p = Playwright.wait_for_event (Env.page env) "filechooser" in
  let* () = Util.input_command env "Upload an asset" in
  let* (chooser : Playwright.file_chooser) = chooser_p in
  let* _ = Playwright.file_chooser_set_files chooser [| path |] in
  E2e_assert.is_visible_l
    (has_text env title ".page-blocks-inner .ls-block .block-content")

let goto_asset_tag_page env =
  let* asset_tag =
    Api.ls_api_call env "editor.getTag" [| Api.str "logseq.class/Asset" |]
  in
  let uuid = Option.value ~default:"" (Api.get_uuid asset_tag ()) in
  Api.ls_api_call env "app.pushState"
    [| Api.str "page"; Api.obj [ "name", Api.str uuid ]; Api.null |]

let check_gallery_fields env table_only =
  let* _ = E2e_assert.is_visible_l (has_text env table_only ".ls-table-header-cell") in
  let* () = Pw.click env ".views button.ls-add-view" in
  let* () = E2e_assert.is_visible_l (has_text env "New view" ".views > button") in
  let* () = select_view_type env "Gallery View" in
  let* _ = E2e_assert.is_visible env ".ls-card-item" in
  let* () = open_view_more_actions env in
  let* () = Pw.hover_l (Util.get_by_text env "Display properties" true) in
  let created = Pw.get_by_role env ~name:"Created At" "menuitemcheckbox" in
  let* () = E2e_assert.is_visible_l created in
  let* () = E2e_assert.have_count_l (Util.get_by_text env table_only true) 0 in
  let* () = Pw.click_l created in
  let* () = Util.double_esc env in
  E2e_assert.is_visible_l (has_text env "Created At" ".ls-gallery-card-property")

let () =
  Fest.Promise.test "gallery-all-pages-omits-backlinks-from-display-properties" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* _ = Api.ls_api_call env "app.pushState" [| Api.str "all-pages"; Api.obj [] |] in
      check_gallery_fields env "Backlinks"))

let () =
  Fest.Promise.test "gallery-assets-omits-file-from-display-properties" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* () = Block.new_block env "Assets" in
      let* _ = upload_asset_file env "Gallery document" "txt" "text/plain" "hello" in
      let* () = Util.double_esc env in
      let* _ = goto_asset_tag_page env in
      check_gallery_fields env "File"))

let () =
  Fest.Promise.test "table-search-keeps-focus-through-debounced-refresh-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _ = seed_table_view env "table-search-focus" in
    let* () = Pw.click_l (view_action_button env "search") in
    let input = Pw.q env "input[placeholder='Type to search']" in
    let* () = Pw.fill_l input "Alpha" in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env "Alpha table object" ".ls-view-body .ls-table-row")
    in
    let* () =
      E2e_assert.have_count_l
        (has_text env "Beta table object" ".ls-view-body .ls-table-row")
        0
    in
    let* _ =
      Pw.eval_js env
        "(() => { const el = document.activeElement; el.dataset.searchFocusProbe = 'kept'; return el.matches(\"input[placeholder='Type to search']\"); })()"
    in
    let* () = Util.wait_timeout env 700. in
    let* (same_input : bool) =
      Pw.eval_js env
        "(() => document.activeElement?.dataset?.searchFocusProbe === 'kept')()"
    in
    Fest.equal same_input true Fest.expect;
    let* () = Util.press_seq env " table" in
    let* value = Pw.input_value_l input in
    Fest.equal value "Alpha table" Fest.expect;
    let* () = Pw.fill_l input "missing title" in
    let* _ = E2e_assert.is_visible_l
      (Util.get_by_text env "No results for" false) in
    let* () = Keyboard.esc env in
    let* _ = E2e_assert.have_count_l (Pw.q env ".ls-view-body .ls-table-row") 2 in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "table-view-raw-number-zero-filter-does-not-crash-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let zero_name = Const.name "Empty document" in
    let five_name = Const.name "Sample document" in
    let* () = Block.new_block env "Assets" in
    let* _ = upload_asset_file env zero_name "pdf" "application/pdf" "" in
    let* _ = upload_asset_file env five_name "txt" "text/plain" "hello" in
    let* () = Util.double_esc env in
    let* _ = goto_asset_tag_page env in
    let* _ = E2e_assert.is_visible env ".ls-view-body .ls-table-header-cell" in
    let zero_row = has_text env zero_name ".ls-view-body .ls-table-row" in
    let five_row = has_text env five_name ".ls-view-body .ls-table-row" in
    let* _ = E2e_assert.is_visible_l zero_row in
    let* _ = E2e_assert.is_visible_l five_row in
    let* () = Pw.click_l (view_action_button env "filter") in
    let* () =
      Pw.click_l (has_text env "File Size" ".cp__select-results .ls-view-select-option")
    in
    let zero_choice = Pw.q env ".cp__select-results .ls-view-select-option[aria-label='0']" in
    let* _ = E2e_assert.is_visible_l zero_choice in
    let* () = Pw.click_l zero_choice in
    let* () = Util.double_esc env in
    let* () =
      E2e_assert.have_count_l (Util.get_by_text env "Something went wrong" false) 0
    in
    let* _ = E2e_assert.is_visible env ".ls-view-body .ls-table-row" in
    let* _ = E2e_assert.is_visible_l zero_row in
    let* () = E2e_assert.have_count_l five_row 0 in
    let* () = Pw.refresh env in
    let* _ = E2e_assert.is_visible_l zero_row in
    let* () = E2e_assert.have_count_l five_row 0 in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "table-view-search-filter-and-new-record-actions-test"
    (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _ = seed_table_view env "table-search-filter-actions" in
    let* () = Pw.click_l (view_action_button env "search") in
    let* () = Pw.fill env "input[placeholder='Type to search']" "Alpha" in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env "Alpha table object" ".ls-view-body .ls-table-row")
    in
    let* () =
      E2e_assert.have_count_l
        (has_text env "Beta table object" ".ls-view-body .ls-table-row")
        0
    in
    let* () = Pw.click_l (view_action_button env "search") in
    let* () = Pw.fill env "input[placeholder='Type to search']" "" in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env "Beta table object" ".ls-view-body .ls-table-row")
    in
    let* () = Pw.click_l (view_action_button env "filter") in
    let* () =
      Pw.click_l (has_text env "Status" ".cp__select-results .ls-view-select-option")
    in
    let* _ =
      E2e_assert.is_visible env ".cp__select-input[placeholder='Status']"
    in
    let* () = Pw.click_l (Util.get_by_text env "Is Not Empty" true) in
    let* _ = E2e_assert.is_visible env ".filters-row" in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env "Alpha table object" ".ls-view-body .ls-table-row")
    in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env "Beta table object" ".ls-view-body .ls-table-row")
    in
    let* () = Util.double_esc env in
    let* () = Pw.click_l (view_action_button env "search") in
    let input = Pw.q env "input[placeholder='Type to search']" in
    let* () = Pw.fill_l input "missing title" in
    let* () = Pw.click_l (Util.get_by_text env "Clear search" true) in
    let* _ = E2e_assert.have_count_l (Pw.q env ".ls-view-body .ls-table-row") 2 in
    let* _ = E2e_assert.is_visible env "input[placeholder='Type to search']:focus" in
    let* value = Pw.input_value_l input in
    Fest.equal value "" Fest.expect;
    let* _ = E2e_assert.is_visible env ".filters-row" in
    let* () = Pw.refresh env in
    let* () = Pw.click_l (has_text env "New view" ".views > button") in
    let* _ = E2e_assert.is_visible env ".filters-row" in
    let* () =
      Pw.click env ".filters-row button[aria-label='Delete']"
    in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env "Alpha table object" ".ls-view-body .ls-table-row")
    in
    let* () = Pw.click_l (view_action_button env "plus") in
    let* () = E2e_assert.have_count env ".ls-pane" 2 in
    let* () = Util.wait_editor_visible env in
    let* () = Util.press_seq env "New table object" in
    let* () = Util.exit_edit env in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env "New table object" ".ls-view-body .ls-table-row")
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "table-property-picker-anchors-and-submenus-dismiss-on-leave" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _ = seed_table_view env "table-picker-controls" in
    let trigger = "button[id^='view-add-property-']" in
    let input = ".ls-property-select-input" in
    let* () = Pw.click env trigger in
    let* _ = E2e_assert.is_visible env input in
    let* (anchored : bool) = Pw.eval_js env
      {|(() => {
        const button = document.querySelector("button[id^='view-add-property-']").getBoundingClientRect();
        const picker = document.querySelector('.ls-property-select-input').getBoundingClientRect();
        return picker.left < button.right && picker.right >= button.left - 32
          && Math.abs(picker.top - button.bottom) < 40;
      })()|} in
    Fest.deep_equal anchored true Fest.expect;
    let* () = Pw.fill env input "Table test field" in
    let* () = Pw.click_l (Util.get_by_text env "New option:" false) in
    let* () = Pw.click_l (Util.get_by_text env "Text" true) in
    let* _ = E2e_assert.is_visible_l (has_text env "Table test field" ".ls-table-header-cell") in
    let* () = open_view_more_actions env in
    let* () = open_view_submenu env "Columns visibility" in
    let* () = Pw.hover_l (has_text env "Status" "[role='menuitemcheckbox']") in
    let* () = Util.wait_timeout env 450. in
    let* _ = E2e_assert.is_visible_l (has_text env "Status" "[role='menuitemcheckbox']") in
    let* () = Playwright.mouse_move (Playwright.page_mouse (Pw.page env)) 20. 20. in
    let* () = Pw.wait_for_hidden env ~timeout:3000. "[role='menuitemcheckbox']" in
    let* _ = E2e_assert.is_visible_l (has_text env "Columns visibility" "[role='menuitem']") in
    let* () = Keyboard.esc env in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "table-view-column-visibility-action-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _ = seed_table_view env "table-column-actions" in
    let* () = open_view_more_actions env in
    let* () = open_view_submenu env "Columns visibility" in
    let* () =
      Pw.click_l
        (has_text env "Status" "[role='menuitemcheckbox']")
    in
    let* () =
      E2e_assert.have_count_l
        (has_text env "Status" ".ls-table-header-cell")
        0
    in
    let* () = Playwright.mouse_move (Playwright.page_mouse (Pw.page env)) 20. 20. in
    let* () = Pw.wait_for_hidden env "[role='menuitemcheckbox']" in
    let* () = Pw.hover_l (has_text env "Columns visibility" "[role='menuitem']") in
    let* _ = E2e_assert.is_visible_l
      (has_text env "Status" "[role='menuitemcheckbox'][aria-checked='false']") in
    let* () = Util.double_esc env in
    let* () = open_view_more_actions env in
    let* () = open_view_submenu env "Columns visibility" in
    let* () =
      Pw.click_l
        (has_text env "Status" "[role='menuitemcheckbox'][aria-checked='false']")
    in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env "Status" ".ls-table-header-cell")
    in
    let* () = Util.double_esc env in
    let* _ = Util.refresh_until_graph_loaded env in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env "Status" ".ls-table-header-cell")
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "table-view-group-and-export-actions-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _ = seed_table_view env "table-group-export-actions" in
    let* () = open_view_more_actions env in
    let* () = open_view_submenu env "Group by" in
    let* () =
      Pw.click_l
        (has_text env "Status" "[role='menuitemcheckbox']")
    in
    (* the menu closes on toggle — verify the grouping took effect via the
       group bodies, not menu state *)
    let* _ =
      E2e_assert.is_visible_l ~timeout:30000.
        (has_text env "Open" ".ls-view-body")
    in
    let* _ =
      E2e_assert.is_visible_l ~timeout:30000.
        (has_text env "Closed" ".ls-view-body")
    in
    let* () = Util.double_esc env in
    let* () = Pw.click_l (Playwright.locator_nth (Pw.q env "button[id^='view-add-property-']") 1) in
    let* _ = E2e_assert.is_visible env ".ls-property-select-input" in
    let* (second_header : bool) = Pw.eval_js env
      {|(() => {
        const buttons = document.querySelectorAll("button[id^='view-add-property-']");
        const picker = document.querySelector('.ls-property-select-input').closest('.ls-property-dialog').getBoundingClientRect();
        const button = buttons[1].getBoundingClientRect();
        return Math.min(Math.abs(picker.top - button.bottom), Math.abs(picker.bottom - button.top)) < 24;
      })()|} in
    Fest.deep_equal second_header true Fest.expect;
    let* () = Keyboard.esc env in
    let* () = open_view_more_actions env in
    let* () = open_view_submenu env "Sort groups by" in
    let* () =
      Pw.click_l
        (has_text env "Page name" "[role='menuitemcheckbox']")
    in
    let* () = Util.double_esc env in
    let* () = open_view_more_actions env in
    let* () = open_view_submenu env "Sort groups by" in
    let* _ =
      E2e_assert.is_visible_l ~timeout:15000.
        (has_text env "Page name"
           "[role='menuitemcheckbox'][aria-checked='true']")
    in
    let* () = Util.double_esc env in
    let* () = open_view_more_actions env in
    let* () = open_view_submenu env "Sort groups order" in
    let* () =
      Pw.click_l
        (has_text env "Descending" "[role='menuitemcheckbox']")
    in
    let* () = Util.double_esc env in
    let* () = assert_body_text_order env "Open" "Closed" in
    let* () = open_view_more_actions env in
    let* () =
      Pw.click_l
        (Playwright.locator_last
           (has_text env "Export EDN" "[role='menuitem']"))
    in
    let* _ =
      E2e_assert.is_visible_l (Util.get_by_text env "Copied view nodes" false)
    in
    let* (content : string) =
      Pw.eval_js env "navigator.clipboard.readText()"
    in
    Fest.equal (contains_sub content "Alpha table object") true Fest.expect;
    Fest.equal (contains_sub content "Beta table object") true Fest.expect;
    Fixtures.validate_graph env)

let sort_table_column env column_name direction =
  let* () =
    Pw.click_l
      (has_text env column_name ".ls-view-body .ls-table-header-cell")
  in
  let* () = Pw.click_l (Pw.get_by_role env ~name:direction "menuitem") in
  E2e_assert.is_visible_l
    (has_text env "Alpha table object" ".ls-view-body .ls-table-row")

let () =
  Fest.Promise.test "table-view-column-sort-does-not-crash-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* _ = seed_table_view env "table-column-sort" in
    let* _v = sort_table_column env "Name" "Sort ascending" in
    let* () =
      assert_body_text_order env "Alpha table object" "Beta table object"
    in
    let* () = Pw.click_l (Pw.get_by_role env ~name:"Reverse sort for Name" "button") in
    let* () = assert_body_text_order env "Beta table object" "Alpha table object" in
    let* () = Pw.click_l (Pw.get_by_role env ~name:"Reverse sort for Name" "button") in
    let* () = assert_body_text_order env "Alpha table object" "Beta table object" in
    let* _v = sort_table_column env "Priority" "Sort ascending" in
    let* () =
      assert_body_text_order env "Beta table object" "Alpha table object"
    in
    let* _v = sort_table_column env "Created At" "Sort descending" in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env "Alpha table object" ".ls-view-body .ls-table-row")
    in
    let* _ =
      E2e_assert.is_visible_l
        (has_text env "Beta table object" ".ls-view-body .ls-table-row")
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "gallery-packs-rows-and-selects-like-table" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* container = Ls_page.get_page_name env in
    let tag = Const.name "gallery-pack-and-select" in
    let* _ = Api.ls_api_call env "editor.createTag" [| Api.str tag |] in
    let rec seed n =
      if n = 0 then Js.Promise.resolve ()
      else
        let* _ = Api.ls_api_call env "editor.insertBlock"
            [| Api.str container; Api.str (Printf.sprintf "Gallery card %d #%s" n tag) |] in
        seed (n - 1)
    in
    let* () = seed 8 in
    let* () = Ls_page.goto_page env tag in
    let* _ = Pw.click env ".views button.ls-add-view" in
    let* () = select_view_type env "Gallery View" in
    let cards = Pw.q env ".ls-card-item" in
    let* _ = E2e_assert.have_count_l cards 8 in
    let* _ = Pw.eval_js env
        "document.querySelector('.ls-view-body').style.maxWidth = '720px'" in
    let rows_js =
      "Array.from(document.querySelectorAll('.ls-card-item')).reduce((rows, el) => {        const y = Math.round(el.getBoundingClientRect().top);        rows[y] = (rows[y] || 0) + 1; return rows; }, {})" in
    let rec packing attempts =
      let* packed = Pw.eval_js env
          ("Object.values(" ^ rows_js ^ ").join(',') === '3,3,2'") in
      if packed || attempts = 0 then Js.Promise.resolve packed
      else let* () = Pw.wait_timeout env 50. in packing (attempts - 1)
    in
    let* packed = packing 60 in
    Fest.equal packed true Fest.expect;
    let* aligned = Pw.eval_js env
      {|(() => {
        const cards = [...document.querySelectorAll('.ls-card-item')].map(el => el.getBoundingClientRect());
        return cards[0].height < 140 && cards.slice(3).every((card, i) =>
          Math.abs(card.left - cards[i % 3].left) < 1 && card.width === cards[i % 3].width);
      })()|} in
    Fest.equal aligned true Fest.expect;
    let first = Playwright.locator_first cards in
    let* () = Playwright.hover first in
    let* _ = Pw.click_l (Playwright.locator_locator first "[aria-label='Select row']") in
    let select_all = Pw.get_by_role env ~name:"Select all" "checkbox" in
    let* _ = Pw.click_l select_all in
    let* _ = E2e_assert.is_visible_l (Util.get_by_text env "Selected: 8" true) in
    let* _ = Pw.click_l select_all in
    let* _ = E2e_assert.is_hidden_l select_all in
    let before = Pw.url env in
    let* _ = Pw.click_l (Playwright.locator_locator first "button[aria-label^='Open ']") in
    let* _ = E2e_assert.is_hidden_l first in
    let after = Pw.url env in
    Fest.equal (after <> before) true Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "table-copy-keeps-child-blocks" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* page = Api.ls_api_call env "editor.createPage" [| Api.str "Copy check" |] in
      let* _ = Api.ls_api_call env "editor.insertBatchBlock"
        [| Api.get_raw page "uuid"; Api.arr [| Api.obj [
            "content", Api.str "Copy parent #Task";
            "children", Api.arr [| Api.obj [ "content", Api.str "Copy child #Task" ] |] ] |] |] in
      let* task = Api.ls_api_call env "editor.getPage" [| Api.str "Task" |] in
      let* _ = Api.ls_api_call env "app.pushState"
        [| Api.str "page"; Api.obj ["name", Api.get_raw task "uuid"] |] in
      let select title =
        let row = has_text env title ".ls-table-row" in
        let* () = Playwright.hover row in
        Pw.click_l (Playwright.locator_locator row "[aria-label='Select row']") in
      let copy () =
        let* () = Pw.click env ".table-action-bar [aria-label='Copy']" in
        let* _ = E2e_assert.is_hidden env ".table-action-bar" in
        let* copied = Pw.eval_js env
          {|(async () => {
            const [item] = await navigator.clipboard.read();
            const formats = ['text/plain', 'text/html', 'web application/logseq'];
            const contents = await Promise.all(formats.map(async type => (await item.getType(type)).text()));
            return contents.every(value => value.includes('Copy parent') && value.split('Copy child').length === 2);
          })()|} in
        Fest.equal copied true Fest.expect;
        Js.Promise.resolve () in
      let* () = select "Copy parent" in
      let* () = copy () in
      let* () = Util.clipboard_write env "Before copying both rows" in
      let* () = select "Copy child" in
      let* () = select "Copy parent" in
      let* () = copy () in
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "table-copy-mixed-pages-and-descendant" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* tag = Api.ls_api_call env "editor.createTag" [| Api.str "Plan" |] in
      let add_page title =
        let* page = Api.ls_api_call env "editor.createPage"
          [| Api.str title; Api.obj []; Api.obj ["redirect", Api.bool false] |] in
        let* _ = Api.ls_api_call env "editor.addBlockTag"
          [| Api.get_raw page "uuid"; Api.get_raw tag "uuid" |] in
        Js.Promise.resolve page in
      let* projects = add_page "Projects" in
      let* _ = add_page "Notes" in
      let* _ = Api.ls_api_call env "editor.insertBlock"
        [| Api.get_raw projects "uuid"; Api.str "Draft #Plan" |] in
      let* _ = Api.ls_api_call env "app.pushState"
        [| Api.str "page"; Api.obj ["name", Api.get_raw tag "uuid"] |] in
      let select title =
        let row = Pw.q env (Printf.sprintf ".ls-table-row:has(.table-block-title:has-text('%s'))" title) in
        let* () = Playwright.hover row in
        Pw.click_l (Playwright.locator_locator row "[aria-label='Select row']") in
      let* () = select "Projects" in
      let* () = select "Notes" in
      let* () = select "Draft" in
      let* _ = E2e_assert.is_visible_l (has_text env "Selected: 3" ".table-action-bar") in
      let* () = Pw.click env ".table-action-bar [aria-label='Copy']" in
      let* _ = E2e_assert.is_hidden env ".table-action-bar" in
      let* copies = Pw.eval_js env
        {|(async () => {
          const [item] = await navigator.clipboard.read();
          const formats = ['text/plain', 'text/html', 'web application/logseq'];
          return Promise.all(formats.map(async type => {
            const text = await (await item.getType(type)).text();
            const titles = type === 'web application/logseq' ? ['Draft'] : ['Projects', 'Notes', 'Draft'];
            return titles.every(title => text.split(title).length === 2);
          }));
        })()|} in
      Fest.deep_equal copies [| true; true; true |] Fest.expect;
      Fixtures.validate_graph env))

let () =
  Fest.Promise.test "view-type-picker-stays-compact-across-widths" (fun () ->
    Fixtures.with_page_open (fun env ->
      let* () = Fixtures.new_logseq_page env in
      let* _ = seed_table_view env "narrow-switch" in
      let page = Pw.page env in
      let assert_picker icon =
        let* _ = E2e_assert.is_visible env
          (Printf.sprintf ".view-actions button[aria-label='View Type'] [data-name='app:%s']" icon) in
        E2e_assert.have_count env
          ".view-actions button:is([aria-label='Table View'], [aria-label='List View'], \
           [aria-label='Gallery View'], [aria-label='Columns visibility'], [aria-label='Display properties'])" 0
      in
      let* () = assert_picker "table" in
      let* () = set_viewport_size page [%mel.obj {width = 420; height = 740}] in
      let* () = select_view_type env "Gallery View" in
      let* _ = E2e_assert.have_count env ".ls-card-item" 2 in
      let* () = assert_picker "layout-grid" in
      let* () = set_viewport_size page [%mel.obj {width = 1080; height = 740}] in
      let* () = assert_picker "layout-grid" in
      let* () = select_view_type env "Table View" in
      let* () = assert_picker "table" in
      E2e_assert.is_visible_l (has_text env "Beta table object" ".ls-view-body .ls-table-row")))
