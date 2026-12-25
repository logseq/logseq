open Fest.Promise

type t = { main : string; side : string }

let pane = ".ls-pane"
let selected = pane ^ "[data-active='true']"

let id_of env selector =
  Pw.eval_js env
    (Printf.sprintf "document.querySelector(\"%s\")?.id ?? ''" selector)

(* The document handles a Shift-click on any page link. A temporary link opens
   an exact page or block without a search. *)
let open_beside env uuid =
  let* before = id_of env selected in
  let* _ = Pw.eval_js_arg env
      {js|uuid => {
        const link = document.createElement('a')
        link.className = 'page-ref'
        link.dataset.uuid = uuid
        document.body.append(link)
        link.dispatchEvent(new MouseEvent('click',
          { shiftKey: true, bubbles: true, cancelable: true }))
        link.remove()
      }|js} uuid in
  let* _ = Playwright.wait_for_function_value (Env.page env)
      (Printf.sprintf
        "(id => id && id !== '%s')(document.querySelector(\"%s\")?.id)" before selected) in
  let* () = Pw.wait_for env (selected ^ " .ls-pane-content") in
  let* side = id_of env selected in
  let* main = if before <> "" then Js.Promise.resolve before
    else id_of env (pane ^ "[data-active='false']") in
  Js.Promise.resolve { main = "#" ^ main ^ " "; side = "#" ^ side ^ " " }

let rec close_all env =
  let* count = Pw.count env pane in
  if count = 0 then Js.Promise.resolve ()
  else
    let* () = Pw.click env (selected ^ " button[aria-label='Close pane']") in
    let* () = E2e_assert.have_count env pane (if count = 2 then 0 else count - 1) in
    close_all env
