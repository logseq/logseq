(** Port of property_config_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

let menu_item env label =
  Ls_locator.filter env ~has_text:label
    "[role='menuitem']"

let text_span env =
  Ls_locator.and_l (Pw.q env "span") (Util.get_by_text env "Text" true)

let add_text_property env property_name =
  let* () = Block.new_block env (Const.text "property target") in
  let* () = Util.input_command env "Add property" in
  let* () = Pw.fill env ".ls-property-dialog .ls-property-select-input" property_name in
  let* () = Pw.click_l (Util.get_by_text env "New option:" false) in
  let* () = Pw.click_l (text_span env) in
  let* () = Pw.wait_for env "[data-testid='block editor']:focus" in
  let* () = Keyboard.esc env in
  E2e_assert.is_visible env
    (Printf.sprintf ".property-k:has-text('%s')" property_name)

let open_choices_pane env property_name =
  let* () = Util.double_esc env in
  let* () =
    Pw.click_l
      (Ls_locator.filter env ~has_text:property_name
         ".property-pair .property-k, .bottom-properties-pills-strip .property-k")
  in
  let* () = Playwright.focus (Pw.get_by_role env ~name:"Available choices" "menuitem") in
  let* () = Keyboard.press env "ArrowRight" in
  E2e_assert.is_visible_l (Util.get_by_text env "Add choice" true)

let add_choice env property_name choice =
  let* () = Pw.click_l (menu_item env "Add choice") in
  let* () = Pw.fill env "input[placeholder='title']" choice in
  let* () = Pw.click env "button:has-text('Save')" in
  let* () = Pw.wait_for_hidden env "input[placeholder='title']" in
  let* () = open_choices_pane env property_name in
  E2e_assert.is_visible env
    (Printf.sprintf "[data-choice-id]:has-text('%s')" choice)

let more_settings choice =
  Printf.sprintf
    "[data-choice-id]:has-text('%s') button[aria-label='More settings']" choice

let () =
  Fest.Promise.test
    "property-choices-configuration-and-mod-p-stay-reactive-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let property_name = Const.name "reactive-priority" in
    let choice_before = Const.name "Choice before" in
    let choice_after = Const.name "Choice after" in
    let removable_choice = Const.name "Choice to delete" in
    let* _ = add_text_property env property_name in
    let* () = open_choices_pane env property_name in
    let* _ = add_choice env property_name choice_before in
    let* _ = E2e_assert.is_visible env "[data-choice-id]:has-text('Empty')" in
    let* _ = E2e_assert.is_visible env ".bottom-properties-pills-strip .pv-closed-value:has-text('Empty')" in
    let* () =
      Pw.click env
        (Printf.sprintf "[data-choice-id]:has-text('%s') [role=menuitem]" choice_before)
    in
    let* () = Pw.fill env "input[placeholder='title']" choice_after in
    let* () = Pw.click env "button:has-text('Save')" in
    let* () = Pw.wait_for_hidden env "input[placeholder='title']" in
    let* () = open_choices_pane env property_name in
    let* _ =
      E2e_assert.is_visible env
        (Printf.sprintf "[data-choice-id]:has-text('%s')" choice_after)
    in
    let* () =
      E2e_assert.have_count env
        (Printf.sprintf "[data-choice-id]:has-text('%s')" choice_before)
        0
    in
    let* () = Pw.click env (more_settings choice_after) in
    let* () = Pw.click_l (menu_item env "Set as default choice") in
    let* () = Pw.wait_for_hidden env "[role=menuitem]:has-text('Set as default choice')" in
    let* () = Pw.click env (more_settings choice_after) in
    let* _ = E2e_assert.is_visible env
      "[role=menuitem][data-selected]:has-text('Set as default choice')" in
    (* Clear the default so adding the property below opens its manual picker. *)
    let* () = Pw.click_l (menu_item env "Set as default choice") in
    let* () = Pw.wait_for_hidden env "[role=menuitem]:has-text('Set as default choice')" in
    let* () = open_choices_pane env property_name in
    let* _ = add_choice env property_name removable_choice in
    let* () = Pw.click env (more_settings removable_choice) in
    let* () = Pw.click_l (Util.get_by_text env "Delete" true) in
    let* () = Pw.click env "[role=alertdialog] button:has-text('Delete')" in
    let* () = open_choices_pane env property_name in
    let* () =
      E2e_assert.have_count env
        (Printf.sprintf "[data-choice-id]:has-text('%s')" removable_choice)
        0
    in
    let* () = Util.double_esc env in
    let* () = Block.new_block env (Const.text "closed choice target") in
    let* () =
      Keyboard.press env
        (if Config.mac then "ControlOrMeta+p" else "Control+Alt+p")
    in
    let* () =
      Pw.fill env ".ls-property-dialog .ls-property-select-input" property_name
    in
    let* () =
      Pw.click_l
        (Ls_locator.filter env ~has_text:property_name
           ".ls-property-dialog button")
    in
    let* _ =
      E2e_assert.is_visible env
        (Printf.sprintf ".ls-property-dialog input[placeholder='Set %s']"
           property_name)
    in
    let* () =
      E2e_assert.have_count env ".ls-property-dialog :text('Empty')" 0
    in
    let* () =
      Pw.click_l
        (Ls_locator.filter env ~has_text:choice_after
           ".ls-property-dialog .lui-list-item")
    in
    let* _ =
      E2e_assert.is_visible env
        (Printf.sprintf ".ls-block :text('%s')" choice_after)
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "property-page-default-choice-can-switch-and-clear" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let name = "priority-from-title" in
    let* _ = add_text_property env name in
    let* () = open_choices_pane env name in
    let* _ = add_choice env name "High" in
    let* _ = add_choice env name "Low" in
    let* () = Util.double_esc env in
    let* () = Ls_page.goto_page env name in
    let open_config () =
      let* () = Pw.click env ".ls-page-title-actions button:has-text('Configure')" in
      let* () = Pw.click_l (Pw.get_by_role env ~name:"Available choices" "menuitem") in
      Pw.wait_for env (more_settings "High")
    in
    let toggle choice selected =
      let* () = Pw.click env (more_settings choice) in
      let* () = Pw.click env (Printf.sprintf
        "[role=menuitem]%s:has-text('Set as default choice')"
        (if selected then "[data-selected]" else ":not([data-selected])")) in
      Pw.wait_for_hidden env "[role=menuitem]:has-text('Set as default choice')"
    in
    let* () = open_config () in
    let* () = toggle "High" false in
    let* () = toggle "Low" false in
    let* () = Pw.click env ".ls-table-header-cell >> nth=0" in
    let* () = open_config () in
    let* () = toggle "Low" true in
    let* () = Pw.click env ".ls-table-header-cell >> nth=0" in
    let* () = open_config () in
    let* () = Pw.click env (more_settings "Low") in
    let* _ = E2e_assert.is_visible env
      "[role=menuitem]:not([data-selected]):has-text('Set as default choice')" in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "mod-p-creates-and-sets-text-property-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let property_name = Const.name "mod-p-text" in
    let property_value = Const.text "created from mod p" in
    let* () = Block.new_block env (Const.text "mod p target") in
    let* () =
      Keyboard.press env
        (if Config.mac then "ControlOrMeta+p" else "Control+Alt+p")
    in
    let* () =
      Pw.fill env ".ls-property-dialog .ls-property-select-input" property_name
    in
    let* () = Pw.click_l (Util.get_by_text env "New option:" false) in
    let* () = Pw.click_l (text_span env) in
    let* () = Pw.wait_for env "[data-testid='block editor']:focus" in
    let* () = Keyboard.type_in_editor env property_value in
    let* () = Keyboard.esc env in
    let* _ =
      E2e_assert.is_visible env
        (Printf.sprintf ".property-k:has-text('%s')" property_name)
    in
    let* _ =
      E2e_assert.is_visible env
        (Printf.sprintf ".property-pair:has-text('%s'):has-text('%s')"
           property_name property_value)
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "property-table-hides-internal-id-column-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let property_name = Const.name "table-without-internal-id" in
    let* _ = add_text_property env property_name in
    let* () = Util.double_esc env in
    let* () = Ls_page.goto_page env property_name in
    let* _ =
      E2e_assert.is_visible env ".ls-table-header-cell"
    in
    let* () =
      E2e_assert.have_count env
        ".ls-table-header-cell:text('#')"
        0
    in
    Fixtures.validate_graph env)

let more_settings_first_open_position env : Js.Json.t Js.Promise.t =
  Pw.eval_js env
    "(() => { \
     const trigger = document.querySelector(\"[data-choice-id] button[aria-label='More settings']\"); \
     const menu = [...document.querySelectorAll('[role=menuitem]')].find(x => x.innerText.includes('Set as default choice'))?.closest('[role=menu]'); \
     if (!trigger || !menu) { \
       return {ok: false, reason: 'missing'}; \
     } \
     const t = trigger.getBoundingClientRect(); \
     const m = menu.getBoundingClientRect(); \
     const dx = Math.min(Math.abs(m.left - t.right), Math.abs(m.right - t.left), Math.abs(m.left - t.left)); \
     const dy = Math.min(Math.abs(m.top - t.bottom), Math.abs(m.bottom - t.top)); \
     return { \
       ok: m.left > 8 && m.top > 8 && dx < 240 && dy < 120, \
       menu: {left: m.left, top: m.top}, \
       trigger: {left: t.left, top: t.top, right: t.right, bottom: t.bottom}, \
       dx, dy \
     }; \
     })()"

let () =
  Fest.Promise.test
    "property-choice-more-settings-menu-anchors-on-first-open-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let property_name = Const.name "choice-more-settings-pos" in
    let choice = Const.name "option1" in
    let* _ = add_text_property env property_name in
    let* () = open_choices_pane env property_name in
    let* _ = add_choice env property_name choice in
    let* () = Pw.click env (more_settings choice) in
    let* _ = E2e_assert.is_visible_l (Util.get_by_text env "Set as default choice" true) in
    let* pos = more_settings_first_open_position env in
    let ok =
      Js.Nullable.toOption (Api.get pos "ok")
      |> Option.value ~default:false
    in
    Fest.equal ok true Fest.expect;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "available-choices-list-is-scrollable-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let property_name = Const.name "many-choices-scroll" in
    let* _ = add_text_property env property_name in
    let* () = open_choices_pane env property_name in
    let rec add_all i =
      if i > 15 then Js.Promise.resolve ()
      else
        let* _ = add_choice env property_name (Printf.sprintf "Choice %d" i) in
        add_all (i + 1)
    in
    let* () = add_all 1 in
    let* (scrolled : bool) =
      Pw.eval_js env
        "(() => { \
         const list = document.querySelector('.ls-property-choices'); \
         if (!list || list.scrollHeight <= list.clientHeight) return false; \
         const last = [...list.querySelectorAll('[data-choice-id]')].find(row => row.innerText.includes('Choice 15')); \
         if (!last) return false; \
         const bounds = list.getBoundingClientRect(); \
         list.scrollTop = list.scrollHeight; \
         const row = last.getBoundingClientRect(); \
         return list.scrollTop > 0 && row.top < bounds.bottom && row.bottom > bounds.top; })()"
    in
    Fest.equal scrolled true Fest.expect;
    let* _ =
      E2e_assert.is_visible_l
        (Ls_locator.filter env ~has_text:"Choice 15"
           "[data-choice-id]")
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test
    "text-property-default-value-can-be-set-from-config-menu-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let property_name = Const.name "ui-default-value" in
    let default_text = Const.text "shipped default" in
    let* _ = add_text_property env property_name in
    let* () =
      Pw.click_l
        (Ls_locator.filter env ~has_text:property_name
           ".property-k")
    in
    let* () = Playwright.focus (menu_item env "Default value") in
    let* () = Keyboard.press env "ArrowRight" in
    let* () = Pw.fill env "input[placeholder='Set value']" default_text in
    let* () = Keyboard.enter env in
    let* () = Pw.wait_for_hidden env "input[placeholder='Set value']" in
    let* () = Util.double_esc env in
    let* () =
      Pw.click_l
        (Ls_locator.filter env ~has_text:property_name
           ".property-k")
    in
    let* _ = E2e_assert.is_visible_l (menu_item env default_text) in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "right-click-property-name-opens-only-property-menu" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* page = Ls_page.get_page_name env in
    let* _ = Api.ls_api_call env "editor.insertBlock"
        [| Api.str page; Api.str "target";
           Api.obj ["properties", Api.obj ["context-priority", Api.str "high"]] |] in
    let* () = Pw.click_right env ".property-k:has-text('context-priority')" in
    let* () = E2e_assert.is_visible_l (Pw.get_by_role env ~name:"Available choices" "menuitem") in
    let* _ = E2e_assert.is_hidden env ".ls-context-menu-content" in
    let* () = Keyboard.esc env in
    let* () = Pw.click_right env "div[data-testid='page title']" in
    let* _ = E2e_assert.is_visible env ".ls-context-menu-content" in
    Keyboard.esc env)

let () =
  Fest.Promise.test "positioned-property-chips-open-the-property-menu" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let* page = Ls_page.get_page_name env in
    let* block = Api.ls_api_call env "editor.insertBlock"
        [| Api.str page; Api.str "Review" |] in
    let* _ = Api.ls_api_call env "editor.upsertBlockProperty"
        [| Api.get_raw block "uuid"; Api.str "Score"; Js.Json.number 95.;
           Api.obj ["schema", Api.obj ["type", Api.str "number"]] |] in
    let pill = ".bottom-properties-pills-strip .property-k:has-text('Score')" in
    let move_to label =
      let* () = Pw.hover_l (Util.get_by_text env "UI position" true) in
      let* () = Pw.click_l (Util.get_by_text env label true) in
      Util.double_esc env
    in
    let open_chip position =
      let chip = Pw.q env (position ^ " .property-value-inner:has-text('95')") in
      let* () = Pw.hover_l chip in
      let* _ = E2e_assert.is_visible env "[role='tooltip'] :text-is('Score')" in
      let* () = Pw.click_l ~button:"right" chip in
      let* _ = E2e_assert.is_visible_l (menu_item env "UI position") in
      E2e_assert.is_hidden env ".ls-context-menu-content"
    in
    let* () = Pw.click env pill in
    let* () = move_to "End of the block" in
    let* _ = open_chip ".block-right" in
    let* () = move_to "Beginning of the block" in
    let* _ = open_chip ".block-left" in
    let* () = move_to "Below the block" in
    let* _ = E2e_assert.is_visible env pill in
    Fixtures.validate_graph env)
