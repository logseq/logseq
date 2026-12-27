(* cljs components/selection.cljs action-bar + events/ui.cljs
   :editor/show-action-bar — a popover anchored side:top/align:start on
   the first selected block. The bar offers Set tags, Add comment, Copy,
   Set property, Unset property, delete and the dots selection menu.

   Mounted once per page container as a reactive over the Editor_state
   signal; when the selected set is empty it renders nothing. *)

open Lui_elements
module S = Editor_state
module Uc = Ui_components
module D = Properties_data

type parent_state =
  | Pending
  | Invalid of string
  | Unsupported_scope of string
  | Ready of string

let rec contains_block uuid blocks =
  List.exists
    (fun (block : Model.block) ->
      block.block_uuid = Some uuid || contains_block uuid block.block_children)
    blocks

let contains_selection uuid (page : Model.page) =
  page.page_uuid = Some uuid || contains_block uuid page.page_blocks

let ready_parent (page : Model.page) =
  match page.page_uuid with
  | Some uuid when uuid <> "" -> Ready uuid
  | _ -> Invalid "missing-parent-uuid"

let resolve_parent (model : Model.t) ~scope ~selected =
  let page_parent first =
    if model.page_missing then Invalid "page-load-failed"
    else
      match model.route_page with
      | None -> Pending
      | Some page when contains_selection first page -> ready_parent page
      | Some _ -> Invalid "selection-outside-page"
  in
  let journal_parent first =
    match model.journals_status with
    | Model.Journal_pending -> Pending
    | Model.Journal_failed -> Invalid "journal-load-failed"
    | Model.Journal_loaded -> (
        match List.filter (contains_selection first) model.journals with
        | [ page ] -> ready_parent page
        | [] -> Invalid "missing-journal-owner"
        | _ -> Invalid "ambiguous-journal-owner") in
  (* A pane shows its own document, whatever the route is. *)
  let pane_parent id first =
    if S.journals_in_scope scope <> None then journal_parent first
    else
      match Pane_items.find_item id with
      | Some { Pane_document.page = Some page; _ } when contains_selection first page ->
          ready_parent page
      | Some { uuid = Some uuid; _ } -> Ready uuid
      | Some _ -> Invalid "selection-outside-pane"
      | None -> Pending in
  match (model.phase, model.repo, selected) with
  | Model.Booting, _, _ | Model.Ready, None, _ -> Pending
  | Model.Failed reason, _, _ -> Invalid reason
  | _, _, [] -> Invalid "empty-selection"
  | Model.Ready, Some _, first :: _ -> (
      match Layout_state.pane_of_scope scope with
      | Some id -> pane_parent id first
      | None ->
      match (model.route, scope) with
      | (Model.Home | Model.Journals), "main" -> journal_parent first
      | (Model.Page _ | Model.Library), "main" -> page_parent first
      | Model.Block_zoom uuid, scope when scope = "zoom-" ^ uuid -> (
          match model.route_page with
          | Some page when page.page_uuid <> Some uuid ->
              Invalid "zoom-parent-mismatch"
          | _ -> page_parent first)
      | _ -> Unsupported_scope scope)

let selection_context (model : Model.t) sel =
  let scope = S.selection_scope () in
  ( model.repo,
    model.route,
    scope,
    model.context_revision,
    resolve_parent model ~scope ~selected:sel )

let parent_of (b : Model.block) =
  Option.bind b.Model.block_uuid (fun uuid ->
      Option.bind (S.find_parent uuid) fst)

let can_cut sel eligibility =
  match eligibility with
  | Some (key, true) when key = selection_context (Runtime.model ()) sel ->
      sel <> []
      && List.for_all
           (fun uuid ->
             match S.find uuid with
             | Some b -> Comments.comment_target_block_p ~parent:(parent_of b) b
             | None -> false)
           sel
  | _ -> false

let selection_matches snapshot uuids =
  snapshot = selection_context (Runtime.model ()) uuids
  && S.String_set.equal (S.selected ()) (S.String_set.of_list uuids)

let restore_bar uuids =
  let snapshot = selection_context (Runtime.model ()) uuids in
  fun () ->
    if uuids <> [] && selection_matches snapshot uuids && S.editing () = None
    then Editor_actions.show_action_bar ()

(* The toolbar disappears while its child popup is open. Keep the trigger's
   rectangle so collision handling does not depend on a disposed button. *)
let selection_anchor_requests = Ui_effect.request ()

let with_selection_anchor ~scope ~trigger uuids open_popup =
  let snapshot = selection_context (Runtime.model ()) uuids in
  let ticket = Ui_effect.issue selection_anchor_requests in
  let anchor_scope = Signal.child_scope "selection-action-anchor" scope in
  let measurement = Ui_services.dom_measure_rect trigger in
  Ui_effect.task ~scope:anchor_scope measurement
    ~ok:(fun ((_,_,width,height) as rect) ->
      let current = Ui_effect.is_current selection_anchor_requests ticket
        && selection_matches snapshot uuids && width > 0. && height > 0. in
      Signal.dispose_scope anchor_scope;
      if current then open_popup rect)
    ~error:(fun error ->
      Signal.dispose_scope anchor_scope;
      Ui_services.log_error ("selection action anchor failed", error))

let open_prop_dlg ~scope ~trigger ~remove uuids =
  match uuids with
  | uuid :: _ ->
      let db_id = Option.bind (S.find uuid) (fun b -> b.Model.block_db_id) in
      with_selection_anchor ~scope ~trigger uuids (fun rect ->
        let placement = Properties_dialog.Anchor_rect rect in
        Properties_dialog.open_at ~on_close:(restore_bar uuids) ~remove
          ~phase:Properties_dialog.Prop_select placement
          { Properties_dialog.uuid; uuids; db_id; is_tag = false; title = "" })
  | [] -> ()

let open_tags ~scope ~trigger = function
  | uuid :: _ as uuids ->
      let context_revision () =
        let model = Runtime.model () in
        match
          resolve_parent model ~scope:(S.selection_scope ()) ~selected:uuids
        with
        | Ready _ -> Some model.context_revision
        | Pending | Invalid _ | Unsupported_scope _ -> None
      in
      with_selection_anchor ~scope ~trigger uuids (fun rect ->
        let placement = Properties_dialog.Anchor_rect rect in
        Properties_dialog.open_for_block_with_property ~scope ~context_revision
          ~placement ~on_close:(restore_bar uuids) ~uuids uuid ~ident:"block/tags")
  | [] -> ()

let comment_targets uuids =
  List.filter_map S.find uuids
  |> Comments.eligible_targets ~parent_of
  |> List.filter_map (fun b -> b.Model.block_uuid)

let child_layer_open () =
  Properties_dialog.is_open ()
  ||
  match !Popups_state.active with
  | Some st -> (Popups_state.get st).Popups_state.cm <> None
  | None -> false

(* cljs mounts the bar as a radix popover (:selection-action-bar): an
   outside pointerdown dismisses it, and container.cljs on-mouse-up
   raises it when a selection exists and the target is not inside a
   block control, button/input/textarea or link. Selection alone never
   shows it — S.action_bar is armed only by those two triggers
   (cljs show-action-bar!). Without the fixed bar's pointer-events:none
   it overlays drag targets and intercepts pointer events (e2e drag
   tests). *)
let listeners_installed = State_cell.Once.make ()
let pending_show = ref None

let cancel_pending_show () =
  Option.iter Ui_services.timers_clear_timeout !pending_show;
  pending_show := None

let install_listeners () =
  State_cell.Once.run listeners_installed (fun () ->
      Ui_services.dom_on_document_event ~capture:true "pointercancel" (fun _ ->
          cancel_pending_show ());
      Ui_services.dom_on_window_event "blur" (fun _ -> cancel_pending_show ());
      Ui_services.dom_on_document_event ~capture:true "pointerdown" (fun e ->
          cancel_pending_show ();
          if child_layer_open () then ()
          else
            match e.Ui_services.target with
            | Some el -> (
                match el.Ui_services.closest ".selection-action-bar" with
                | Some _ -> ()
                | None ->
                    let inside sel =
                      match el.Ui_services.closest sel with
                      | Some _ -> true
                      | None -> false
                    in
                    (* cljs container.cljs window pointerdown →
                   hide-context-menu-and-clear-selection: a plain click
                   outside any block/input clears the selection, so the
                   later mouseup never re-raises the bar *)
                    if
                      Editor_actions.selected_uuids () <> []
                      && (not (inside ".ls-block"))
                      && (not (inside "[data-keep-selection]"))
                      && (not
                            (inside "input,textarea,select,[contenteditable]"))
                      && (not e.Ui_services.shift) && (not e.Ui_services.meta)
                      && (not e.Ui_services.ctrl)
                      && Editor_state.editing_uuid () = None
                    then Editor_actions.clear_selection ()
                    (* Transient selection-preserving surfaces already hide
                       the bar reactively while open. Keeping the logical
                       action_bar flag lets cancellation rearm the same bar. *)
                    else if
                      Editor_actions.selected_uuids () <> []
                      && not (inside "[data-keep-selection]")
                    then Editor_actions.hide_action_bar ())
            | None -> ());
      Ui_services.dom_on_document_event ~capture:true "pointerup" (fun e ->
          (* cljs show-selection-action-bar-for-pointer!: only a primary-
           button release can raise the bar *)
          let tgt =
            if e.Ui_services.button = 0 then e.Ui_services.target else None
          in
          let context =
            (Runtime.repo (), Runtime.route (), S.selection_scope ())
          in
          let selection = S.selected () in
          cancel_pending_show ();
          pending_show :=
            Some
              (Ui_services.timers_timeout
                 (fun () ->
                   pending_show := None;
                   if
                     context
                     <> (Runtime.repo (), Runtime.route (), S.selection_scope ())
                     || not (S.String_set.equal selection (S.selected ()))
                   then ()
                   else
                     match tgt with
                     | Some el -> (
                         match
                           el.Ui_services.closest
                             ".block-control-wrap,button,input,textarea,a"
                         with
                         | Some _ -> ()
                         | None ->
                             if
                               (not (child_layer_open ()))
                               && Editor_state.editing_uuid () = None
                               && Editor_actions.selected_uuids () <> []
                             then Editor_actions.show_action_bar ())
                     | None -> ())
                 0)))

let bar_hidden (state : S.t) popup cmdk dialog =
  popup || cmdk || Option.is_some dialog || Option.is_some state.S.editing
  || not state.S.action_bar || S.String_set.is_empty state.S.selected

(* Pages own the bar of their selection. The panes of a split share one. *)
let view ?(panes = false) ~model () : t =
 Lui_elements.scoped (fun ctx ->
  S.ensure ctx;
  install_listeners ();
  let owner_scope = ctx.Lui_ui.ui_scope in
  let transition =
    if Ui_services.env_native_block_controls () then None
    else Some Ui_components.popover_transition in
  let popup = match Popups_state.non_cm_popup_signal () with
    | Some signal -> signal
    | None -> Signal.constant ctx.ui_scheduler false in
  let cmdk = match Cmdk_state.open_signal () with
    | Some signal -> signal
    | None -> Signal.constant ctx.ui_scheduler false in
  let dialog = Properties_dialog.state_signal ctx.ui_scheduler in
  (* Membership changes update the actions and the anchor in place. A new
     route, owner or model revision starts a new toolbar lifetime. *)
  keyed
    ~source:(reactive (fun (state : S.t) popup cmdk dialog model ->
      if bar_hidden state popup cmdk dialog
         || Option.is_some (Layout_state.pane_of_scope state.S.selection_scope) <> panes then []
      else
        let selected = Editor_actions.selected_uuids () in
        let context = selection_context model selected in
        let _, _, _, _, parent = context in
        match selected, parent with
        | _ :: _, Ready uuid -> [context, uuid, selected]
        | _ -> [])
      (S.signal ()) popup cmdk (Signal.value dialog) model)
    ~key:(fun (context, _, _) -> context)
    ~cmp:Stdlib.compare
    ~mount:(fun selection ->
      Lui_elements.scoped (fun ctx ->
        let ((_, _, scope, _, _) as context), parent, _ = Signal.get selection in
        let own signal = Signal.own_signal ctx.ui_scope signal in
        let mounted = Lazy_children.mounted_uuids ~scope ctx in
        let anchor = own (Signal.cutoff ( = ) (own (Signal.map2
          (fun mounted (_, _, selected) ->
            List.find_opt (fun uuid -> Lazy_children.Mounted_uuids.mem uuid mounted) selected)
          mounted selection))) in
        let parent = Ui_effect.load ~sched:ctx.ui_scheduler ~scope:ctx.ui_scope
          (Subs_state.task_of_promise (D.entity_by_uuid parent)) in
        let eligibility = function
          | Ui_effect.Ready entity ->
              (match D.untag entity with
               | Wire.Map _ as entity when D.entity_id_of entity <> None ->
                   Some (context, D.getk entity "db/ident" <> Some "logseq.class/Page")
               | _ -> None)
          | Ui_effect.Loading | Ui_effect.Failed _ -> None in
        let allow_cut (_, _, selected) status = can_cut selected (eligibility status) in
        let button ~key ~label ?icon ?text ~action () =
          let text = match text, icon with
            | Some text, _ -> text
            | None, Some _ -> ""
            | None, None -> invalid_arg "selection action requires text or an icon" in
          let children = match icon with
            | Some name -> [Icons.icon ~size:13. name]
            | None -> [] in
          Ui_components.with_props
            [ Ui_components.Prop.font_size "12px"
            ; Ui_components.Prop.line_height "16px"
            ; Ui_components.Prop.margin_left (if key = "sb-tag" then 0 else -1) ]
            (Ui_components.button ~key ~variant:`ghost ~accessibility_identifier:key
               ~size:`sm ~label ~text ~height:32 ~padding_horizontal:8 ~padding_vertical:0
               ~background:"hsl(var(--background))" ~border_color:"hsl(var(--border))"
               ~border_width:1 ~corner_radius:0
               ~on_press:(fun _ ->
                 let _, _, selected = Signal.get selection in
                 if selection_matches context selected then action selected)
               children) in
        if_ ~test:(reactive Option.is_some anchor)
          (popover ?transition ~key:"sbar"
             ~target:(reactive (function
               | None -> Cover
               | Some uuid -> Anchor { side = `above; source = Target (S.row_id ~scope uuid)
                                     ; align = `start; offset = 0.; align_offset = 0. }) anchor)
             ~margin_left:(-5) ~padding:0 ~background:"transparent" ~border_width:0 ~corner_radius:0
             ~style_class:"selection-action-bar" ~data_attrs:["data-keep-selection", "true"]
             [ Uc.action_bar_capsule ~key:"sbg"
                 (Ui_components.with_props [Ui_components.Prop.overflow `hidden]
                    (row ~key:"sbr" ~gap:0 ~cross:`stretch ~corner_radius:6
                       [ button ~key:"sb-tag" ~label:(I18n.t "property/set-tags") ~icon:"hash"
                           ~action:(open_tags ~scope:owner_scope ~trigger:"sb-tag") ()
                       ; if_ ~test:(reactive (fun (_, _, selected) -> comment_targets selected <> []) selection)
                           (button ~key:"sb-cmt" ~label:(I18n.t "block.comments/add-comment")
                              ~icon:"message-circle"
                              ~action:(fun selected -> Comments.ensure_for (comment_targets selected)) ())
                       ; button ~key:"sb-cpy" ~label:(I18n.t "ui/copy") ~text:(I18n.t "ui/copy")
                           ~action:(fun _ ->
                             Editor_actions.copy_selection_text ();
                             Editor_actions.clear_selection ()) ()
                       ; button ~key:"sb-set" ~label:(I18n.t "property/set-property")
                           ~text:(I18n.t "property/set-property")
                           ~action:(open_prop_dlg ~scope:owner_scope ~trigger:"sb-set" ~remove:false) ()
                       ; button ~key:"sb-uns" ~label:(I18n.t "property/unset-property")
                           ~text:(I18n.t "property/unset-property")
                           ~action:(open_prop_dlg ~scope:owner_scope ~trigger:"sb-uns" ~remove:true) ()
                       ; if_ ~test:(reactive allow_cut selection parent)
                           (button ~key:"sb-del" ~label:(I18n.t "editor/delete-selection") ~icon:"trash"
                              ~action:(fun selected ->
                                if can_cut selected (eligibility (Signal.get parent)) then
                                  Editor_actions.delete_selection ()) ())
                       ; button ~key:"sb-mor" ~label:(I18n.t "ui/show-more") ~icon:"dots"
                           ~action:(function
                             | [] -> ()
                             | first :: _ as selected ->
                                 with_selection_anchor ~scope:owner_scope ~trigger:"sb-mor" selected
                                   (fun (x, y, w, h) ->
                                     Option.iter (fun st ->
                                       let allow_cut = can_cut selected (eligibility (Signal.get parent)) in
                                       Popups_state.open_cm ~scope ~allow_cut ~allow_delete:allow_cut st
                                         ~ax:(x +. w /. 2.) ~atop:y ~abot:(y +. h) ~block_id:first ~multi:true)
                                       !Popups_state.active)) () ])) ]))))
