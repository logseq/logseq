(** Playwright-backed implementation of the shared E2E driver surface.
    DOM selectors stay inside the existing web helpers; shared scenarios
    consume only the product-shaped operations in {!E2e_driver}. *)

open Fest.Promise

let rec block_node_of_json json =
  { E2e_driver.content =
      (match Api.get_string json "content" with
       | Some s -> s
       | None -> "")
  ; children =
      (match Api.get_list json "children" with
       | Some xs -> Array.to_list (Array.map block_node_of_json xs)
       | None -> [])
  }


let new_unique_page env =
  let title = "page " ^ Util.random_uuid () in
  let attempt () =
    let* () = Util.search env title in
    let item =
      Ls_locator.filter env ".search-results > div"
        ~has_text:(Printf.sprintf "Create page called '%s'" title)
    in
    let* () = Pw.wait_for_l item in
    let* () = Pw.click_l (Playwright.locator_first item) in
    Pw.wait_for env ~timeout:5000. ".editor-wrapper textarea"
  in
  let rec retry n =
    Pw.catch_timeout (attempt ()) (fun () ->
        if n <= 0 then attempt ()
        else
          let* () = Keyboard.esc env in
          retry (n - 1))
  in
  retry 4


let type_blocks env texts =
  let rec go first = function
    | [] -> Js.Promise.resolve ()
    | text :: rest ->
        let* () =
          if first then Js.Promise.resolve ()
          else Playwright.locator_press (Pw.q env ".editor-wrapper textarea >> nth=-1") "Enter"
        in
        let* () = Playwright.press_sequentially (Pw.q env ".editor-wrapper textarea >> nth=-1") text in
        go false rest
  in
  go true texts


let editing_text env =
  Pw.eval_js env
    "(() => { const t = document.querySelector('.editor-wrapper textarea');      if (!t) return null; const w = t.closest('.editor-wrapper');      if (!w) return null;      return [...w.querySelectorAll('.ed-line .ed-r:not(.ed-pad)')]      .map(e => e.textContent || '').join(''); })()"
  |> Js.Promise.then_ (fun v -> Js.Promise.resolve (Js.Nullable.toOption v))


let open_last_block env =
  let* () = Keyboard.esc env in
  let* () =
    Pw.click_l (Pw.q env ".page-blocks-inner .block-content >> nth=-1")
  in
  Pw.wait_for env ~timeout:5000. ".editor-wrapper textarea"

let open_page_reference env title =
  let title_text = Js.Json.stringify (Js.Json.string title) in
  let reference =
    Pw.q env
      (".page-blocks-inner .page-reference a.page-ref[data-uuid]:has(:text-is("
       ^ title_text ^ "))")
  in
  let* () = Pw.click_l reference in
  let* landed = Ls_page.wait_page_name env title in
  if landed = title then Js.Promise.resolve ()
  else Js.Promise.reject (Failure ("Page reference did not open " ^ title))

let of_env env =
  let tree () =
    let* page_name = Ls_page.get_page_name env in
    let* json =
      Api.ls_api_call env "editor.getPageBlocksTree" [| Api.str page_name |]
    in
    Js.Promise.resolve
      (match Js.Json.decodeArray json with
       | Some xs -> Array.to_list (Array.map block_node_of_json xs)
       | None -> [])
  in
  { E2e_driver.new_page = (fun () -> new_unique_page env)
  ; current_page_name = (fun () -> Ls_page.get_page_name env)
  ; open_page_reference = open_page_reference env
  ; wait_for_linked_reference = (fun ~block_text ->
      Pw.wait_for_l (Ls_locator.filter env ".references .block-content"
        ~has_text:block_text))
  ; open_last_block = (fun () -> open_last_block env)
  ; new_blocks = (fun texts -> type_blocks env texts)
  ; input_text = (fun text -> Playwright.press_sequentially (Pw.q env ".editor-wrapper textarea >> nth=-1") text)
  ; press_key =
      (fun key ->
        let* () =
          Playwright.locator_press
            (Pw.q env ".editor-wrapper textarea >> nth=-1")
            key
        in
        Util.wait_timeout env 150.)
  ; exit_edit = (fun () -> Util.exit_edit env)
  ; editing_text = (fun () -> editing_text env)
  ; blocks_tree = tree
  ; select_blocks = (fun n -> Block.select_blocks env n)
  ; copy = (fun () -> Block.copy env)
  ; paste = (fun () -> Block.paste env)
  ; undo = (fun () -> Block.undo env)
  ; redo = (fun () -> Block.redo env)
  ; search_open = (fun text -> Ls_page.goto_page env text)
  ; toggle_right_sidebar = (fun () -> Pw.click env ".toggle-right-sidebar")
  ; right_sidebar_open =
      (fun () ->
        Pw.eval_js env
          "(() => { const el = document.querySelector('.cp__right-sidebar'); return !!el && el.classList.contains('open'); })()")
  ; clipboard_write = (fun text -> Util.clipboard_write env text)
  ; wait_ms = (fun ms -> Util.wait_timeout env ms)
  }
