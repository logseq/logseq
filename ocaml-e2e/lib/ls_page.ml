(** Page operations, mirroring clj-e2e's [page.clj]. Named [Ls_page] because
    [Page] collides conceptually with the Playwright page handle. *)

open Fest.Promise

let get_page_name env =
  Util.get_text env "div[data-testid='page title'] .block-title-wrap"

(** The title element stays mounted across navigations; its text updates
    async.  Poll until it reads [page_name] (bounded). *)
let wait_page_name env page_name =
  let rec loop n =
    let* t = get_page_name env in
    if String.lowercase_ascii t = String.lowercase_ascii page_name then
      Js.Promise.resolve t
    else if n <= 0 then Js.Promise.resolve t
    else
      let* () = Util.wait_timeout env 250. in
      loop (n - 1)
  in
  loop 20

(** clj's goto-page only clicks the search result; a dropped click can
    leave the client on whatever page it was on (e.g. today's journal),
    which later ops then write into.  Poll the visible page title and
    retry the whole search+click until the app actually lands. *)
let goto_page env page_name =
  let landed () =
    Pw.catch_timeout
      (let* t = get_page_name env in
       if String.lowercase_ascii t = String.lowercase_ascii page_name
       then Js.Promise.resolve true
       else Js.Promise.resolve false)
      (fun () -> Js.Promise.resolve false)
  in
  let rec wait_landed n =
    let* ok = landed () in
    if ok then Js.Promise.resolve true
    else if n <= 0 then Js.Promise.resolve false
    else
      let* () = Util.wait_timeout env 200. in
      wait_landed (n - 1)
  in
  let rec attempt n =
    if n <= 0 then
      Js.Promise.reject
        (Failure ("goto_page: never landed on " ^ page_name))
    else
      let* () =
        Pw.catch_timeout
          (Util.search_and_click env page_name)
          (fun () ->
            let* () = Keyboard.esc env in
            Util.search_and_click env page_name)
      in
      let* ok = wait_landed 40 in
      if ok then Js.Promise.resolve ()
      else
        let* () = Keyboard.esc env in
        attempt (n - 1)
  in
  attempt 3

let new_page env title =
  let create_item env =
    Ls_locator.filter env ".search-results > div"
      ~has_text:(Printf.sprintf "Create page called '%s'" title)
  in
  let attempt env =
    let* () = Util.search env title in
    let item = create_item env in
    let* () = Pw.wait_for_l item in
    Pw.click_l (Playwright.locator_first item)
  in
  let* () =
    Pw.catch_timeout
      (attempt env)
      (fun () ->
        let* () = Keyboard.esc env in
        attempt env)
  in
  Util.wait_editor_visible env

let delete_page env page_name =
  let* () = goto_page env page_name in
  let* () = Pw.click env ".toolbar-dots-btn" in
  let* () = Pw.click env ".ui__dropdown-menu-item:has-text('Delete page')" in
  Pw.click env "[role='alertdialog'] button:has-text('Delete page')"

let rename_page env old_name new_name =
  let* () = goto_page env old_name in
  let* () = Pw.click env "div[data-testid='page title']" in
  let* () = Block.save_block env new_name in
  Keyboard.esc env

let set_tag_extends env ?(retry_count = 20) extends =
  let* page_name = get_page_name env in
  let rec add_each = function
    | [] -> Js.Promise.resolve ()
    | tag :: rest ->
        let rec attempt n =
          Js.Promise.catch
            (fun e ->
              if n <= 0 then Playwright.throw_error e
              else
                let* () = Util.wait_timeout env 250. in
                attempt (n - 1))
            (Api.ls_api_call env "editor.addTagExtends"
               [| Api.str page_name; Api.str tag |])
        in
        let* _ = attempt retry_count in
        add_each rest
  in
  add_each extends

let convert_to_tag ?(extends = []) env page_name =
  let* () = goto_page env page_name in
  let item =
    Ls_locator.filter env "[role='menuitem']" ~has_text:"convert to tag"
  in
  (* Page tag metadata can load after the title row. If the first context
     menu opens before the page is known to be an internal Page, the item is
     absent until the menu is reopened, so retry the whole right-click flow. *)
  let rec open_item attempts =
    let* () = Pw.click_right env "div[data-testid='page title']" in
    let* visible =
      Pw.catch_timeout
        (Js.Promise.then_
           (fun () -> Js.Promise.resolve true)
           (E2e_assert.is_visible_l ~timeout:1500. item))
        (fun () -> Js.Promise.resolve false)
    in
    if visible then Pw.click_l item
    else if attempts <= 0 then Pw.click_l item
    else
      let* () = Keyboard.esc env in
      let* () = Util.wait_timeout env 250. in
      open_item (attempts - 1)
  in
  let* () = open_item 10 in
  let* _ = E2e_assert.is_visible env ".ls-page-icon" in
  match extends with
  | [] -> Js.Promise.resolve ()
  | es ->
      let* () = set_tag_extends env es in
      Keyboard.esc env
