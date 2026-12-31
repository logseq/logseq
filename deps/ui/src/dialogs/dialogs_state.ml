(* Dialog stack state for the generic dialog host (dialogs_view).
   Names: "new-graph" | "settings" | "login" | "import" | "export" —
   opened via open_ directly or a document 'ls:open-dialog' CustomEvent
   { detail: { name } }. 'ls:close-dialog' closes the topmost layer.
   Escape key closes the topmost layer too. *)

type confirm_checkbox =
  { cc_id : string
  ; cc_label : string
  ; cc_checked : bool Signal.state
  }

type confirm =
  { title : string
  ; desc : string
  ; warning : string option
  ; details : string
  ; destructive : bool
  ; autofocus_confirm : bool
  ; confirm_label : string
  ; cancel_label : string
  ; checkbox : confirm_checkbox option
  ; on_confirm : unit -> unit
  }

type file_graph_options =
  { extract_code : bool Signal.state
  ; all_tags : bool Signal.state
  ; tags : string Signal.state
  ; remove_tags : bool Signal.state
  ; properties : string Signal.state
  ; parents : string Signal.state
  }

type prompt_preview =
  { heading : string
  ; summary : string
  ; details : string
  ; logo : string option
  ; change_file : (string -> unit) option
  ; file_graph : file_graph_options option
  }

type prompt =
  { title : string
  ; preview : prompt_preview option
  ; desc : string (* optional subtitle (cljs pdf-password-input) *)
  ; multiline : bool
  ; secure : bool
  ; placeholder : string
  ; default_value : string
  ; submit_label : string
  ; on_submit : string -> unit (* handler closes via close_prompt *)
  ; on_dismiss : unit -> unit
  }

type pdf_asset_form =
  { title : string
  ; source : string
  ; pick_source : (string -> unit) -> unit
  ; create :
      current:(unit -> bool) -> title:string -> source:string ->
      (string option, string) result Js.Promise.t
  ; on_created : string -> unit
  }

(* db-worker/ui-request layer: the worker asks the UI for an e2ee
   password (request-e2ee-password). ur_reject reports cancellation
   back to the worker; the resolver lives in ui_requests.ml. *)
type ui_request =
  { ur_id : string
  ; ur_reason : string
  ; ur_reject : unit -> unit
  }

(* pdf docinfo payload — rendered `key::` / `value` run pairs plus the
   flat text Copy all writes to the clipboard (cljs docinfo-display:
   `<strong>k::</strong>  <i>json</i>` rows; innerText joined by \n) *)
type docinfo =
  { di_rows : (string * string) list
  ; di_text : string
  }

type tag = { uuid : string; db_id : int; title : string }

type layer = Named of string | Confirm | Prompt | Pdf_asset | Ui_request | Docinfo | Tag

type t =
  { order : layer list (* bottom..top *)
  ; dialogs : string list
  ; confirm : confirm option
  ; prompt : prompt option
  ; pdf_asset : pdf_asset_form option
  ; ui_request : ui_request option
  ; docinfo : docinfo option
  ; tag : tag option
  }

let initial =
  { order = []; dialogs = []; confirm = None; prompt = None; pdf_asset = None
  ; ui_request = None; docinfo = None; tag = None }

include State_cell.Make (struct
  type nonrec t = t
  let name = "dialogs"
end)

let ensure ctx = mount ctx initial

let sync_layers (d : t) =
  { d with order = List.filter (function
      | Named name -> List.mem name d.dialogs
      | Confirm -> Option.is_some d.confirm
      | Prompt -> Option.is_some d.prompt
      | Pdf_asset -> Option.is_some d.pdf_asset
      | Ui_request -> Option.is_some d.ui_request
      | Docinfo -> Option.is_some d.docinfo
      | Tag -> Option.is_some d.tag) d.order }

let push_layer layer order = List.filter (( <> ) layer) order @ [ layer ]

type focus_return =
  { return_element : Ui_services.el option
  ; return_editing : Editor_state.editing option
  ; return_selection : Editor_state.selection_snapshot option
  ; return_context : string * Model.route
  }

(* Logical restoration is only valid on the surface that owned it. Browser
   Back can close a layer and navigate away in one gesture; restoring the
   captured editing session or block selection after that navigation would
   mutate off-screen blocks through normal-mode selection shortcuts. *)
let return_context_current (repo, route) =
  Runtime.repo () = repo && Runtime.route () = route

(* Host focus handles are captured before mounting a layer. Each nested
   close returns to its own trigger; a newer layer invalidates the return.
   Mounting a dialog commits an active editor, so keep its logical session
   as the fallback when the physical textarea is retired with that commit.
   Logical block selection has no focused host element at all, so it needs
   its own snapshot for overlay-owned editors such as Quick add. *)
let focus_returns : (layer * focus_return) list ref = ref []

(* Editor_actions installs the concrete session restoration once the editor
   command layer is initialized. Dialog state stays below that layer. *)
let editing_restore_hook : (Editor_state.editing -> unit) ref = ref (fun _ -> ())
let set_editing_restore_hook hook = editing_restore_hook := hook
let selection_restore_hook : (Editor_state.selection_snapshot -> unit) ref = ref (fun _ -> ())
let set_selection_restore_hook hook = selection_restore_hook := hook
let editing_exit_hook : (Editor_state.editing -> (unit -> unit) -> unit) ref =
  ref (fun _ after -> after ())
let set_editing_exit_hook hook = editing_exit_hook := hook

let same_editing_session (a : Editor_state.editing) (b : Editor_state.editing) =
  a.Editor_state.epoch == b.Editor_state.epoch
  && a.Editor_state.uuid = b.Editor_state.uuid
  && a.Editor_state.scope = b.Editor_state.scope

let focus_return_current ~order ~context ~editing =
  let layers = if ready () then (value ()).order else [] in
  layers = order && return_context_current context
  && match Editor_state.editing () with
     | None -> true
     | Some current -> Option.exists (same_editing_session current) editing

let capture_focus_return () =
  let order = if ready () then (value ()).order else [] in
  let context = Runtime.repo (), Runtime.route () in
  let editing = Editor_state.editing () in
  let selection = Editor_state.selection_snapshot () in
  fun () ->
    focus_return_current ~order ~context ~editing
    && match Editor_state.selection_snapshot (), selection with
       | None, _ -> true
       | Some live, Some previous ->
           (* The action bar can appear while the palette is open. Its
              visibility does not change which occurrence owns focus. *)
           { live with snapshot_action_bar = previous.snapshot_action_bar } = previous
       | Some _, None -> false

let has_layer (d : t) =
  d.dialogs <> [] || Option.is_some d.confirm
  || Option.is_some d.prompt || Option.is_some d.ui_request
  || Option.is_some d.docinfo || Option.is_some d.pdf_asset || Option.is_some d.tag

let set ?(dismiss = true) f =
  let before = value () in
  let next = sync_layers (f before) in
  let opened = List.filter (fun layer -> not (List.mem layer before.order)) next.order in
  List.iter (fun layer ->
      let selection = Editor_state.selection_snapshot () in
      let editing =
        match Editor_state.editing () with
        | Some _ as current -> current
        | None ->
            (* Clicking an overlay trigger commonly blur-commits the editor
               before the layer exists. Use that logical exit context only
               when Escape did not already leave a block selection. *)
            if Option.is_none selection
            then Editor_state.exited_editing ()
            else None
      in
      focus_returns :=
        (layer,
         { return_element = Ui_services.dom_active_element ()
         ; return_editing = editing
         ; return_selection = selection
         ; return_context = (Runtime.repo (), Runtime.route ())
         })
        :: List.remove_assoc layer !focus_returns) opened;
  let closed = List.filter (fun layer -> not (List.mem layer next.order)) before.order in
  let return_to = match List.rev before.order with
    | top :: _ when List.mem top closed -> List.assoc_opt top !focus_returns
    | _ -> None
  in
  focus_returns := List.filter (fun (layer, _) -> not (List.mem layer closed)) !focus_returns;
  (* The tag dialog's property popups are mounted outside its view tree.
     Retire them, including pending opens, at the dialog boundary. *)
  if List.mem Tag opened || List.mem Tag closed then Properties_state.close_overlays ();
  if List.mem "settings" before.dialogs && not (List.mem "settings" next.dialogs)
  then Settings_state.deactivate ();
  Signal.set (state ()) next;
  Runtime.flush ();
  (* An editing session first created inside the closing layer is retired
     with that layer. Its DOM sink can disappear without a host blur (the
     close control is pressed in the same gesture), so waiting for focus
     events would leave a stale logical editor swallowing normal-mode keys.
     A session captured from the outer surface is not owned by this layer. *)
  let overlay_editing =
    match return_to, Editor_state.editing () with
    | Some { return_editing = prior; _ }, Some current ->
        let outer_session =
          match prior with
          | Some prior -> same_editing_session prior current
          | None -> false
        in
        if outer_session then None else Some current
    | _ -> None
  in
  let element_takes_return =
    match return_to with
    | Some { return_element = Some el; _ } -> el.Ui_services.connected ()
    | _ -> false
  in
  let editing_to_restore =
    match return_to with
    | Some { return_editing = Some editing; return_context; _ }
      when not element_takes_return ->
        Some (editing, return_context)
    | _ -> None
  in
  let schedule_editing_restore (editing, return_context) =
    Ui_services.timers_later ~ms:0 (fun () ->
        if focus_return_current ~order:next.order ~context:return_context
             ~editing:(Some editing)
        then !editing_restore_hook editing)
  in
  let after_overlay_exit () =
    Option.iter schedule_editing_restore editing_to_restore
  in
  (match overlay_editing with
   | Some editing -> !editing_exit_hook editing after_overlay_exit
   | None -> after_overlay_exit ());
  if List.mem (Named "quick-add") closed then Option.iter (fun f -> f ()) !Quick_add_state.on_close;
  (match return_to with
   | Some { return_element = Some el; _ } when el.Ui_services.connected () ->
       Ui_services.timers_later ~ms:0 (fun () ->
           if (value ()).order = next.order && el.Ui_services.connected ()
           then el.Ui_services.focus ())
   | _ -> ());
  (match return_to with
   | Some { return_editing = None; return_selection = Some selection; return_context; _ } ->
       Ui_services.timers_later ~ms:0 (fun () ->
           (* A still-visible selection in the snapshot's owner was never
              displaced by the layer (or has already been superseded). An
              overlay-owned selection lives in another scope and is retired
              with that overlay, so it does not count as a replacement. *)
           let superseded =
             Editor_state.selection_active ()
             && Editor_state.selection_scope () = selection.Editor_state.snapshot_scope
           in
           if (value ()).order = next.order && not superseded
              && return_context_current return_context
           then !selection_restore_hook selection)
   | _ -> ());
  if dismiss && before.prompt != next.prompt then
    Option.iter (fun p -> p.on_dismiss ()) before.prompt

let is_open name = List.mem name (value ()).dialogs

let is_top name =
  match List.rev (value ()).order with
  | Named top :: _ -> top = name
  | _ -> false

let open_ name =
  if name = "settings" && Settings_state.open_detached () then ()
  else if not (is_open name) then
    set (fun d -> { d with dialogs = d.dialogs @ [ name ];
      order = push_layer (Named name) d.order })

let close_prompt () = set ~dismiss:false (fun d -> { d with prompt = None })

let dismiss_prompt () = set (fun d -> { d with prompt = None })

let close_top () =
  (match List.rev (value ()).order, (value ()).ui_request with
   | Ui_request :: _, Some request -> request.ur_reject ()
   | _ -> ());
  set (fun d -> match List.rev d.order with
      | Prompt :: _ -> { d with prompt = None }
      | Pdf_asset :: _ -> { d with pdf_asset = None }
      | Confirm :: _ -> { d with confirm = None }
      | Ui_request :: _ -> { d with ui_request = None }
      | Docinfo :: _ -> { d with docinfo = None }
      | Tag :: _ -> { d with tag = None }
      | Named name :: _ -> { d with dialogs = List.filter (( <> ) name) d.dialogs }
      | [] -> d)

(* Keep the New Graph form mounted while its encryption setup asks for a
   password so it can show readiness and retain the entered graph name. *)
let open_ui_request r =
  set (fun d ->
    let dialogs =
      if Platform.desktop && r.ur_reason = "generate-user-rsa-key-pair" then
        List.filter (function "new-graph" | "add-graph" -> true | _ -> false) d.dialogs
      else [] in
    { initial with dialogs; order = List.map (fun name -> Named name) dialogs @ [Ui_request];
      ui_request = Some r })

let clear_ui_request () = set (fun d -> { d with ui_request = None })

let expire_ui_request id =
  match (value ()).ui_request with
  | Some r when r.ur_id = id -> clear_ui_request ()
  | _ -> ()

let close_named name =
  set (fun d ->
      { d with dialogs = List.filter (fun n -> n <> name) d.dialogs })

let update_return_selection layer f =
  focus_returns := List.map (fun (key, target) ->
    if key = layer then
      key, {target with return_selection = Option.bind target.return_selection f}
    else key, target) !focus_returns

let close_all () =
  (match (value ()).ui_request with
   | Some r -> r.ur_reject ()
   | None -> ());
  set (fun _ -> initial)

let ask ~title ~desc ?warning ?(details = "") ~destructive
    ?autofocus_confirm ?(confirm_label = I18n.t "ui/confirm")
    ?(cancel_label = I18n.t "ui/cancel") ?checkbox ~on_confirm () =
  let autofocus_confirm = Option.value autofocus_confirm ~default:(not destructive) in
  set (fun d -> { d with confirm = Some { title; desc; warning; details;
      destructive; autofocus_confirm; confirm_label; cancel_label; checkbox; on_confirm };
    order = push_layer Confirm d.order })

let close_confirm () = set (fun d -> { d with confirm = None })

let confirm () =
  match (value ()).confirm with
  | Some c ->
      close_confirm ();
      c.on_confirm ()
  | None -> ()

let prompt ~title ?preview ?(desc = "") ?(multiline = false) ?(secure = false) ?(placeholder = "")
    ?(default_value = "") ?(submit_label = I18n.t "ui/submit")
    ?(on_dismiss = fun () -> ()) ~on_submit () =
  set (fun d -> { d with prompt = Some { title; preview; desc; multiline; secure; placeholder;
      default_value; submit_label; on_submit; on_dismiss };
    order = push_layer Prompt d.order })

let submit_prompt v =
  match (value ()).prompt with
  | Some p -> p.on_submit v
  | None -> ()

let open_pdf_asset form =
  set (fun d -> { d with pdf_asset = Some form;
    order = push_layer Pdf_asset d.order })

let close_pdf_asset () = set (fun d -> { d with pdf_asset = None })

(* pdf_toolbar opens the docinfo modal once get_metadata resolves — the
   metadata json is flattened to run pairs there so the layer carries
   ready-to-render text. *)
let open_docinfo di =
  set (fun d -> { d with docinfo = Some di; order = push_layer Docinfo d.order })

let close_docinfo () = set (fun d -> { d with docinfo = None })

let open_tag ~uuid ~db_id ~title =
  set (fun d -> { d with tag = Some { uuid; db_id; title };
    order = push_layer Tag d.order })

let close_tag () = set (fun d -> { d with tag = None })

let detail_field (ev : Ui_services.ev) key =
  Option.value (ev.Ui_services.detail key) ~default:""

let init_done = ref false

(* -- modal focus trap (radix Dialog/AlertDialog): Tab/Shift+Tab cycle
   inside the topmost dialog content; focus leaving the layer wraps
   back to its first/last focusable *)
let focusable_sel =
  "a[href],button:not([disabled]),input:not([disabled])\
   ,textarea:not([disabled]),select:not([disabled])\
   ,[tabindex]:not([tabindex='-1'])"

let top_content () =
  match
    Ui_services.dom_query_all
      ".ui__alert-dialog-content,.lui-dialog"
  with
  | [] -> None
  | els -> Some (List.nth els (List.length els - 1))

(* the services layer offers no element-identity op: two els bound to
   the same host element contain each other, and nothing else does.
   (On the native host contains never self-matches, so these checks
   conservatively stay off there.) *)
let same_el (a : Ui_services.el) (b : Ui_services.el) =
  a.Ui_services.contains b && b.Ui_services.contains a

let trap_tab ev =
  match top_content () with
  | None -> ()
  | Some content -> (
      let fs = content.Ui_services.query_all focusable_sel in
      match fs with
      | [] ->
          ev.Ui_services.prevent_default ();
          content.Ui_services.focus ()
      | first :: _ ->
          let last = List.nth fs (List.length fs - 1) in
          (match Ui_services.dom_active_element () with
           | Some a when content.Ui_services.contains a ->
               (* inside the dialog: wrap at both ends; the container
                  itself (tabindex -1) counts as before-first *)
               if same_el a content then (
                 ev.Ui_services.prevent_default ();
                 (if ev.Ui_services.shift then last else first)
                   .Ui_services.focus ())
               else if same_el a last && not ev.Ui_services.shift then (
                 ev.Ui_services.prevent_default ();
                 first.Ui_services.focus ())
               else if same_el a first && ev.Ui_services.shift then (
                 ev.Ui_services.prevent_default ();
                 last.Ui_services.focus ())
           | Some a -> (
               (* focus outside the dialog but inside a higher layer
                  (open menu/popup) belongs to that layer's own trap —
                  only pull focus in when the page body holds it *)
               if same_el a (Ui_services.dom_body ()) then (
                 ev.Ui_services.prevent_default ();
                 (if ev.Ui_services.shift then last else first)
                   .Ui_services.focus ()))
           | None ->
               ev.Ui_services.prevent_default ();
               first.Ui_services.focus ()))

(* names this host renders — other components own the rest (e.g. "cards") *)
let known name =
  List.mem name
    [ "new-graph"; "add-graph"; "settings"; "login"; "import"; "importer"
    ; "export"; "export-graph"; "export-page"; "publish-page"; "plugins"
    ; "plugin-readme"; "plugin-settings"; "sync-server"; "publish-server"
    ; "rtc-collaborators"; "quick-add"; "graph-open"; "graph-remove"
    ; "themes-select" ]

let init () =
  if !init_done then ()
  else (
    init_done := true;
    Ui_services.dom_on_document_event "ls:open-dialog" (fun ev ->
        match detail_field ev "name" with
        | "" -> ()
        | name -> if known name then open_ name);
    Ui_services.dom_on_document_event "ls:close-dialog" (fun _ ->
        close_top ());
    Ui_services.dom_on_document_event "keydown" (fun ev ->
        if
          ev.Ui_services.key = Some "Tab" && ready ()
          && not ev.Ui_services.composing
        then trap_tab ev))
