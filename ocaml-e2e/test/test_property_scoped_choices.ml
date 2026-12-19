(** Port of property_scoped_choices_test.clj. *)

open Fest.Promise

let test name body =
  Fest.Promise.test name (fun () ->
    Fixtures.with_page_open (fun env ->
      let* _ = E2e_assert.graph_loaded env in
      let* () = Fixtures.new_logseq_page env in
      body env))

let seed_property env property_name value =
  let* page = Ls_page.get_page_name env in
  let* _ = Api.ls_api_call env "editor.insertBlock"
      [| Api.str page; Api.str "setup"; Api.obj ["properties", Api.obj [property_name, Api.str value]] |] in
  E2e_assert.is_visible_l (Ls_locator.filter env ~has_text:property_name ".property-k")

let create_tag env tag =
  let* entity = Api.ls_api_call env "editor.createTag" [| Api.str tag |] in
  let* () = Pw.eval_js_arg env "uuid => { location.hash = '#/page/' + uuid; }"
      (Option.get (Api.get_string entity "uuid")) in
  let* _ = E2e_assert.is_visible_l (Ls_locator.filter env ~has_text:tag "[data-testid='page title']") in
  Pw.wait_for env "button:has-text('Add tag property')"

let add_tag_property env property_name =
  let* () = Pw.click env "button:has-text('Add tag property')" in
  let* () = Pw.fill env ".ls-property-dialog input[placeholder^='Add property to #']" property_name in
  let* () = Pw.click_l (Ls_locator.filter env ~has_text:property_name ".ls-property-dialog button") in
  E2e_assert.is_visible_l (Ls_locator.filter env ~has_text:property_name ".ls-table-header-cell")

let open_choices_pane env property_name =
  let* () = Pw.click_l (Ls_locator.filter env ~has_text:property_name
      ".ls-table-header-cell:visible, .property-k:visible") in
  let trigger = Pw.get_by_role env ~name:"Available choices" "menuitem" in
  let rec open_menu tries =
    let* () = Playwright.focus trigger in
    let* () = Keyboard.press env "ArrowRight" in
    Js.Promise.catch
      (fun _ -> if tries > 1 then open_menu (tries - 1) else Js.Promise.reject (Failure "Choices menu did not open"))
      (E2e_assert.is_visible_l ~timeout:1200. (Util.get_by_text env "Add choice" true))
  in
  open_menu 3

let add_choice env property_name choice =
  let* () = open_choices_pane env property_name in
  let* () = Pw.click_l (Util.get_by_text env "Add choice" true) in
  let* () = Pw.fill env "input[placeholder='title']" choice in
  let* () = Pw.click env "button:has-text('Save')" in
  let* _ = E2e_assert.is_hidden env "input[placeholder='title']" in
  Keyboard.esc env

let hide_choice_for_tag env property_name choice tag =
  let* _ = Util.refresh_until_graph_loaded env in
  let* () = open_choices_pane env property_name in
  let* () =
    Pw.click env
      (Printf.sprintf
         "[data-choice-id]:has-text('%s') button[aria-label='More settings']"
         choice)
  in
  let* () = Util.wait_timeout env 100. in
  let* () =
    Pw.click_l
      (Ls_locator.filter env
         ~has_text:("Hide for #" ^ tag)
         "[role='menuitem']")
  in
  Keyboard.esc env

let open_property_value_select env property_name =
  let* () =
    Pw.click env
      (Printf.sprintf
         ".bottom-property-pill:has(.property-k:has-text('%s')) \
          .property-value-container .pv-closed-value:visible"
         property_name)
  in
  let* _ =
    E2e_assert.is_visible env
      (Printf.sprintf "input[placeholder='Set %s']" property_name)
  in
  let* () =
    Pw.click env
      (Printf.sprintf "input[placeholder='Set %s']" property_name)
  in
  let* _v = E2e_assert.is_visible env ".lui-popup-portal .lui-list-item" in
  Js.Promise.resolve ()

let () =
  test "tag-scoped-property-choices-test" (fun env ->
    let tag = "Device" in
    let property_name = "device-type" in
    let scoped_choice = "wired" in
    let global_choice = "wireless" in
    let* () = seed_property env property_name global_choice in
    let* () = open_choices_pane env property_name in
    let* () = Pw.click_l (Util.get_by_text env "Add choice" true) in
    let* () = Pw.click_l (Util.get_by_text env "Add choices" true) in
    let* _ = E2e_assert.is_hidden env "button:has-text('Add choices')" in
    let* () = Keyboard.esc env in
    let* () = create_tag env tag in
    let* _ = add_tag_property env property_name in
    let* () = add_choice env property_name scoped_choice in
    let* () = Util.wait_timeout env 100. in
    let* () = Keyboard.esc env in
    let* () = hide_choice_for_tag env property_name global_choice tag in
    let* () = Util.wait_timeout env 100. in
    let* () = Keyboard.esc env in
    let* () = Ls_page.new_page env "scoped-choices-test" in
    let* () = Block.new_block env "Device item" in
    let* _ = Util.set_tag env tag in
    let* _ = open_property_value_select env property_name in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env
           ~has_text:scoped_choice
           ".lui-popup-portal .lui-list-item")
    in
    let* () =
      E2e_assert.have_count_l
        (Ls_locator.filter env
           ~has_text:global_choice
           ".lui-popup-portal .lui-list-item")
        0
    in
    Fixtures.validate_graph env)

let () =
  test "tag-scoped-property-choices-isolated-test" (fun env ->
    let tag_a = "Device2" in
    let tag_b = "Vehicle" in
    let property_name = "device2-type" in
    let choice_a = "wired2" in
    let choice_b = "gas" in
    let* _ = Api.ls_api_call env "editor.upsertProperty"
        [| Api.str property_name; Api.obj ["type", Api.str "default"] |] in
    let* () = create_tag env tag_a in
    let* _ = add_tag_property env property_name in
    let* () = add_choice env property_name choice_a in
    let* () = Util.wait_timeout env 100. in
    let* () = Keyboard.esc env in
    let* () = create_tag env tag_b in
    let* _ = add_tag_property env property_name in
    let* () = add_choice env property_name choice_b in
    let* () = Util.wait_timeout env 100. in
    let* () = Keyboard.esc env in
    let* () = Ls_page.new_page env "scoped-choices-device2" in
    let* () = Block.new_block env "Device2 item" in
    let* _ = Util.set_tag env tag_a in
    let* _ = open_property_value_select env property_name in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env ~has_text:choice_a
           ".lui-popup-portal .lui-list-item")
    in
    let* () =
      E2e_assert.have_count_l
        (Ls_locator.filter env ~has_text:choice_b
           ".lui-popup-portal .lui-list-item")
        0
    in
    let* () = Keyboard.esc env in
    let* () = Ls_page.new_page env "scoped-choices-vehicle" in
    let* () = Block.new_block env "Vehicle item" in
    let* _ = Util.set_tag env tag_b in
    let* _ = open_property_value_select env property_name in
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env ~has_text:choice_b
           ".lui-popup-portal .lui-list-item")
    in
    let* () =
      E2e_assert.have_count_l
        (Ls_locator.filter env ~has_text:choice_a
           ".lui-popup-portal .lui-list-item")
        0
    in
    Fixtures.validate_graph env)
