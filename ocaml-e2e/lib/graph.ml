(** Graph management helpers, mirroring clj-e2e's [graph.clj]. *)

open Fest.Promise

let refresh_all_remote_graphs env =
  let enabled_refresh = "button:not([disabled]):has-text(\"Refresh\")" in
  (* the button stays disabled while remote-graphs are loading; a busy
     local sync server can take a while to answer /graphs *)
  let* () = Pw.wait_for env ~timeout:120000. enabled_refresh in
  Pw.click_l ~timeout:30000. (Pw.q env enabled_refresh)

let goto_all_graphs env =
  let* _ = Pw.eval_js env "location.hash = '#/graphs'" in
  Pw.wait_for env "[role=heading]:text-is('All graphs')"

let e2ee_password_modal = ".e2ee-password-modal-content"

let e2ee_new_password_input =
  e2ee_password_modal ^ " input[placeholder=\"Enter password\"]"

let e2ee_new_password_confirm_input =
  e2ee_password_modal ^ " input[placeholder=\"Enter password again\"]"

let e2ee_password_input =
  e2ee_password_modal ^ " .ls-toggle-password-input input"

let e2ee_password_submit = e2ee_password_modal ^ " button:has-text(\"Submit\")"
let cloud_ready_indicator = ".cp__rtc-sync-indicator .cloud.on.idle"
let new_graph_dialog = ".new-graph"
let new_graph_submit =
  new_graph_dialog ^ " button:not([disabled]):has-text(\"Submit\")"
let e2ee_password_poll_ms = 250.
let e2ee_password_prompt_grace_ms = 2000.

let input_e2ee_password env =
  let* confirm = Pw.visible env e2ee_new_password_confirm_input in
  let* () =
    if confirm then
      let* () = Pw.click env e2ee_new_password_input in
      let* () = Util.input env "e2etest" in
      let* () = Pw.click env e2ee_new_password_confirm_input in
      Util.input env "e2etest"
    else
      let* () = Pw.click_l (Playwright.locator_first (Pw.q env e2ee_password_input)) in
      Util.input env "e2etest"
  in
  let* () = Pw.click env e2ee_password_submit in
  Pw.wait_for_hidden env e2ee_password_modal

(** Password prompt is optional for accounts whose keys are already
    initialized. Cloud-ready may still be visible from the previous graph
    right after submit, so require it to stay visible briefly before treating
    it as the terminal state.  Dependencies are injectable so the pure state
    machine can be unit-tested (mirroring graph-test.clj's with-redefs). *)
let maybe_input_e2ee_password_gen ~visible ~wait_timeout ~input_password () =
  let rec loop remaining_ms cloud_ready_ms =
    let* modal = visible e2ee_password_modal in
    if modal then input_password ()
    else
      let* cloud_ready = visible cloud_ready_indicator in
      if cloud_ready_ms >= e2ee_password_prompt_grace_ms && cloud_ready then
        Js.Promise.resolve ()
      else if remaining_ms <= 0. then Js.Promise.resolve ()
      else
        let* () = wait_timeout e2ee_password_poll_ms in
        loop
          (remaining_ms -. e2ee_password_poll_ms)
          (if cloud_ready then cloud_ready_ms +. e2ee_password_poll_ms
           else 0.)
  in
  loop 20000. 0.

let maybe_input_e2ee_password env =
  maybe_input_e2ee_password_gen
    ~visible:(Pw.visible env)
    ~wait_timeout:(Util.wait_timeout env)
    ~input_password:(fun () -> input_e2ee_password env)
    ()

let cloud_idle_dump env =
  let* state =
    Pw.eval_js env
      "JSON.stringify({url: location.hash, online: navigator.onLine, \
       transactions: document.querySelector('[data-testid=rtc-tx]')?.textContent, \
       indicator: document.querySelector('.cp__rtc-sync-indicator .cloud')?.className, \
       toasts: [...document.querySelectorAll('.lui-toast')].map(t => t.textContent.slice(0,200))})"
  in
  Js.log2 "cloud-idle-timeout" state;
  Env.console_logs env |> List.rev
  |> (fun l ->
       let rec take n = function
         | [] -> []
         | _ when n <= 0 -> []
         | x :: xs -> x :: take (n - 1) xs
       in
       take 50 l)
  |> List.iter (fun m -> Js.log ("[cloud-idle-console] " ^ m));
  Js.Promise.resolve ()

(* The cloud indicator is idle when the active graph is online, sync is
   open, and there are no pending local, asset, or server operations. *)
let wait_rtc_idle env ~timeout_ms =
  Pw.wait_for env ~timeout:timeout_ms cloud_ready_indicator
  |> Js.Promise.catch (fun e ->
         let* () = cloud_idle_dump env in
         Playwright.throw_error e)

let new_graph_helper ?(sync_timeout_ms = 300000.) env graph_name ~enable_sync ~graph_e2ee =
  let* () = goto_all_graphs env in
  let* () =
    Pw.click_l
      (Playwright.get_by_role ~name:"Create a new graph" (Env.page env) "button")
  in
  let* () = Pw.wait_for env "#ls-dialog-title-new-graph" in
  let* () = Pw.fill env ".new-graph input[placeholder='your graph name']" graph_name in
  let* () =
    if enable_sync then
      let* () = Pw.click env "#rtc-sync input:not(:checked)" in
      let* () = Pw.wait_for env "#rtc-sync input:checked" in
      if graph_e2ee then Js.Promise.resolve ()
      else
        let* () = Pw.click env "#rtc-graph-e2ee input:checked" in
        Pw.wait_for env "#rtc-graph-e2ee input:not(:checked)"
    else Js.Promise.resolve ()
  in
  let* () = Pw.click env new_graph_submit in
  let* () = Pw.wait_for_hidden env ~timeout:30000. new_graph_dialog in
  let* () =
    if enable_sync then
      let* () = maybe_input_e2ee_password env in
      wait_rtc_idle env ~timeout_ms:sync_timeout_ms
    else Js.Promise.resolve ()
  in
  E2e_assert.graph_loaded env
  |> Js.Promise.catch (fun e ->
      let* () = cloud_idle_dump env in
      Playwright.throw_error e)

let new_graph ?sync_timeout_ms env graph_name ~enable_sync ?(graph_e2ee = true) () =
  let* _ = new_graph_helper ?sync_timeout_ms env graph_name ~enable_sync ~graph_e2ee in
  Js.Promise.resolve ()

let wait_for_remote_graph env graph_name =
  let* () = goto_all_graphs env in
  let target =
    Pw.q env (Printf.sprintf "div[data-testid='logseq_db_%s']" graph_name)
  in
  Util.repeat_until_visible env 5 target (fun () ->
      refresh_all_remote_graphs env)

let remove_graph env ~menu_item ~confirm_label graph_name =
  let* () = wait_for_remote_graph env graph_name in
  let action_btn =
    Playwright.locator_first
      (Pw.q env
         (Printf.sprintf "div[data-testid='logseq_db_%s'] .graph-action-btn"
            graph_name))
  in
  let* () = Pw.click_l action_btn in
  let* () = Pw.click env menu_item in
  Pw.click env
    (Printf.sprintf "[role='alertdialog'] button:has-text('%s')" confirm_label)

let remove_local_graph env graph_name =
  remove_graph env ~menu_item:".delete-local-graph-menu-item"
    ~confirm_label:"Delete local graph" graph_name

let remove_remote_graph env graph_name =
  remove_graph env ~menu_item:".delete-remote-graph-menu-item"
    ~confirm_label:"Delete from server" graph_name

let switch_graph env to_graph_name ~wait_sync ~need_input_password =
  (* The graph list can re-render during the click. Wait for the route to
     leave All graphs before reading sync readiness for the opened graph. *)
  let rec click_until_navigated tries =
    let* () = goto_all_graphs env in
    let* () =
      Pw.click_l
        (Playwright.locator_last
           (Pw.q env
              (Printf.sprintf
                 "div[data-testid='logseq_db_%s'] span:has-text('%s')"
                 to_graph_name to_graph_name)))
    in
    let deadline = Js.Date.now () +. 15000. in
    let rec poll () =
      let* hash =
        Pw.eval_js env "(() => location.hash)()"
        |> Js.Promise.then_ (fun h ->
               Js.Promise.resolve
                 (match Js.Json.decodeString h with
                  | Some s -> s
                  | None -> ""))
      in
      if hash <> "#/graphs" && hash <> "" then Js.Promise.resolve true
      else if Js.Date.now () > deadline then Js.Promise.resolve false
      else
        let* () = Pw.wait_timeout env 250. in
        poll ()
    in
    let* navigated = poll () in
    if navigated then Js.Promise.resolve ()
    else if tries <= 1 then
      Js.Promise.reject (Failure ("switch_graph did not open " ^ to_graph_name))
    else click_until_navigated (tries - 1)
  in
  let* () = click_until_navigated 3 in
  let* () =
    if wait_sync then
      let* () =
        if need_input_password then maybe_input_e2ee_password env
        else Js.Promise.resolve ()
      in
      wait_rtc_idle env ~timeout_ms:300000.
    else Js.Promise.resolve ()
  in
  E2e_assert.graph_loaded env
  |> Js.Promise.catch (fun e ->
      let* () = cloud_idle_dump env in
      Playwright.throw_error e)

type summary = { valid : bool }

let validate_graph env =
  let success_toast = ".lui-toast.success:has-text('Your graph is valid')" in
  let attempt () =
    let* () = Keyboard.esc env in
    let* () = Keyboard.esc env in
    let* () = Util.search_and_click env "(Dev) Validate current graph" in
    Pw.catch_timeout
      (Js.Promise.then_ (fun () -> Js.Promise.resolve true)
         (Pw.wait_for env ~timeout:60000. success_toast))
      (fun () ->
        let* toasts =
          Pw.eval_js env
            "(() => [...document.querySelectorAll('.lui-toast')].map(t => t.textContent.slice(0,300)).join('\\n---\\n'))()"
        in
        let* () = Js.Promise.resolve (Js.log2 "[validate-dbg] toasts:" toasts) in
        Js.Promise.resolve false)
  in
  let* ok = attempt () in
  (* the validator auto-fixes invalid blocks and asks for a re-run *)
  let* ok =
    if ok then Js.Promise.resolve true
    else
      let* () =
        Pw.eval_js env
          "(() => document.querySelectorAll('.lui-toast button[aria-label=\"Close\"]').forEach(b => b.click()))()"
      in
      attempt ()
  in
  let* () =
    if ok then Js.Promise.resolve ()
    else (
      let* toasts =
        Pw.eval_js env
          "(() => [...document.querySelectorAll('.lui-toast')].map(t => t.textContent.slice(0,400)).join('\\n---\\n'))()"
      in
      let toast_text =
        match Js.Json.decodeString toasts with
        | Some s -> s
        | None -> "<none>"
      in
      Js.log ("[validate-dbg] toasts: " ^ toast_text);
      Env.console_logs env |> List.rev
      |> (fun l -> let rec take n = function [] -> [] | x::tl -> if n<=0 then [] else x :: take (n-1) tl in take 60 l)
      |> List.iter (fun m -> Js.log ("[validate-dbg] " ^ m));
      Js.Promise.reject (Failure "validate_graph: no success toast"))
  in
  let* () =
    Pw.eval_js env
      "(() => document.querySelectorAll('.lui-toast.success button[aria-label=\"Close\"]')\
       .forEach((button) => button.click()))()"
  in
  Js.Promise.resolve { valid = true }
