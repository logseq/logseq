(* Page view — mirrors components/page.cljs essentials:

   .page
     div.ls-page-title.title [data-testid='page title'] > .block-title-wrap
     div.ls-page-blocks > .page-blocks-inner > .ls-block*
     .references (linked refs) / .unlinked-references

   Route views: journals list (#journals > .journal-item), not-found,
   library (title rows only). *)

open Promise_ext
open Lui_elements

(* webview islands are web/Electron-only — the native build compiles this
   file but not the webview modules, so the surface registers itself
   through this hook instead of a compile-time dependency *)
let webview_view_hook : (id:string -> t) option ref = ref None

module S = Editor_state

let dom = Logseq_el.el

(* --- shared pieces ------------------------------------------------ *)

(* crumbs navigate in-app like the old ~url links *)
let nav_crumb hash _ : unit =
  Ui_services.nav_set_hash (Runtime.nav_hash hash)

let page_hash name = "#/page/" ^ Ui_services.uri_encode_component name

(* cljs block-breadcrumb/breadcrumb:
   .breadcrumb.block-parents.breadcrumb--block-page.my-2 with
   link > .breadcrumb__segment > .breadcrumb__label ancestors (root first)
   joined by "/" separators (opacity-50 px-1), each navigating to its route *)
let breadcrumb_row ?(padding_vertical = 8)
    (items : (string * string * string) list) : t list =
  let rec interleave = function
    | [] -> []
    | [ (key_id, label, hash) ] -> [ crumb key_id label hash ]
    | (key_id, label, hash) :: rest ->
        crumb key_id label hash :: separator key_id :: interleave rest
  and separator key_id =
    Ui_components.with_props [ Ui_components.Prop.opacity 0.5 ]
      (text ~key:("bcsep-" ^ key_id) ~style_class:"breadcrumb__separator"
         ~padding_horizontal:4 ~value:"/" [])
  and crumb key_id label hash =
    row ~key:("bcseg-" ^ key_id) ~min_width:0 ~max_width:224 ~shrink:1.
      ~style_class:"breadcrumb__segment"
      [link ~key:("bclink-" ^ key_id) ~min_width:0 ~grow:1.
      ~url:(Runtime.nav_hash hash) ~target:`self_
      ~foreground:"var(--ls-primary-text-color)"
      ~on_press:(nav_crumb hash)
      [ text ~style_class:"breadcrumb__label"
          ~truncate:true ~value:label [] ]]
  in
  match items with
  | [] -> []
  | items ->
      (* Typed layout only — raw style attrs would not reach native hosts. *)
      [ Ui_components.with_props
          [ Ui_components.Prop.overflow `hidden ]
          (row ~key:"bc" ~min_width:0 ~grow:1. ~padding_vertical ~gap:0
             ~cross:`center
             ~style_class:"breadcrumb block-parents breadcrumb--block-page"
             (interleave items)) ]

(* block zoom: .breadcrumb lists ancestor block titles (root first),
   each linking to its own page/zoom route separated by "/" *)
let zoom_breadcrumbs (page : Model.page) : t list =
  (* cljs page-inner omits the breadcrumb node entirely when there's
     nothing to show — an empty placeholder div would still consume a
     grid gap slot *)
  breadcrumb_row
    (List.mapi
       (fun i (p : Model.block) ->
         let uuid = Option.value p.block_uuid ~default:"" in
         let key_id = if uuid <> "" then uuid else string_of_int i in
         (key_id, p.block_title, page_hash uuid))
       page.page_parents)

let breadcrumbs (page : Model.page) : t list =
  (* cljs page-inner breadcrumb = :block/parent namespace chain (links)
     + the leaf title. Pages whose title still carries "/" but
     have no parent chain (pre-split legacy) fall back to splitting. *)
  match page.Model.page_parents with
  | _ :: _ ->
      breadcrumb_row
        (List.mapi
           (fun i (p : Model.block) ->
             let target = Option.value p.block_uuid ~default:p.block_title in
             (string_of_int i ^ "-" ^ target, p.block_title, page_hash target))
           page.page_parents
         @ [ ( "leaf"
             , page.page_title
             , page_hash (Option.value page.Model.page_uuid ~default:page.page_title) ) ])
  | [] -> (
      match String.split_on_char '/' page.page_title with
      | [] | [ _ ] -> []
      | parts ->
          let rec crumbs acc prefix i = function
            | [] -> List.rev acc
            | last :: [] ->
                ("leaf", last, page_hash page.page_title) :: acc |> List.rev
            | part :: rest ->
                let here = if prefix = "" then part else prefix ^ "/" ^ part in
                crumbs
                  ((string_of_int i ^ "-" ^ here, part, page_hash here) :: acc)
                  here (i + 1) rest
          in
          breadcrumb_row (crumbs [] "" 0 parts))

(* cljs page-inner block? = (some? (:block/page page)): the route
   entity is a contained block (e.g. a #Tag object living on another
   page) — it renders breadcrumb + the block itself as the outline
   root, without the page title/properties chrome. The object's own
   block arrives as a page_blocks root whose uuid is the route uuid —
   no child of a normal page can share the page's own uuid, so a uuid
   match alone detects the shape (the wire does not carry block/page
   on page blocks). *)
let is_block_route (page : Model.page) : bool =
  match page.page_uuid with
  | Some pu ->
      List.exists
        (fun (b : Model.block) -> b.block_uuid = Some pu)
        page.page_blocks
  | None -> false

let block_page_breadcrumb (page : Model.page) : t list =
  zoom_breadcrumbs page

let title_ctx_row ~key (page : Model.page) (children : t list) : t =
  row ~key ~main:`space_between ~style_class:"ls-page-title-context"
    ~data_attrs:["data-page-uuid", Option.value page.page_uuid ~default:""]
    children

(* generic: works for any entity uuid (page or block) *)
let set_icon (u : string) (c : Icon_picker.choice) =
  let op =
        match c with
        | Icon_picker.Remove ->
            Outliner_ops.op "remove-block-property"
              [ Wire.Uuid u; Wire.Keyword "logseq.property/icon" ]
        | Icon_picker.Emoji id ->
            Outliner_ops.op "set-block-property"
              [ Wire.Uuid u; Wire.Keyword "logseq.property/icon"
              ; Wire.Map
                  [ Wire.Keyword "type", Wire.Keyword "emoji"
                  ; Wire.Keyword "id", Wire.String id ]
              ]
        | Icon_picker.Tabler (id, color) ->
            Outliner_ops.op "set-block-property"
              [ Wire.Uuid u; Wire.Keyword "logseq.property/icon"
              ; Wire.Map
                  ([ Wire.Keyword "type", Wire.Keyword "tabler-icon"
                   ; Wire.Keyword "id", Wire.String id ]
                  @ (match color with
                     | Some c -> [ Wire.Keyword "color", Wire.String c ]
                     | None -> []))
              ]
  in
  ignore
    (let* _ = Outliner_ops.apply [ op ] in
    !Runtime.reload_current_view ())

let set_page_icon (page : Model.page) (c : Icon_picker.choice) =
  match page.page_uuid with
  | None -> ()
  | Some u -> set_icon u c

let page_icon_picker (page : Model.page) (anchor : string) =
  match Ui_services.dom_query anchor with
  | None -> ()
  | Some anchor ->
      Icon_picker.open_picker ~anchor
        ~del:(page.page_icon <> None)
        ~on_chosen:(fun c -> set_page_icon page c)

let title_editor (page : Model.page) : t =
 Lui_elements.scoped (fun ctx ->
  let scope = ctx.Lui_ui.ui_scope in
  let uuid = Option.value page.page_uuid ~default:"" in
  (* the title's own model — block editing state lives in
     Editor_state.editing, the title editor keeps a per-mount model on
     the same Edit_model/Edit_input stack *)
  let model_st =
    Signal.state ctx.Lui_ui.ui_scheduler
      (let m =
         Edit_model.create ~units:S.edit_units page.Model.page_title
       in
       let n = String.length page.Model.page_title in
       Edit_model.select m ~anchor:n ~focus:n)
  in
  let frame =
    Signal.state ctx.Lui_ui.ui_scheduler Edit_input.empty_frame
  in
  let click = (Runtime.model ()).Model.title_edit_click in
  let placing_click = ref (Option.is_some click) in
  S.set_standalone_editor (Some (uuid, page.Model.page_title));
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
    placing_click := false;
    S.set_standalone_editor None);
  let place_click () =
    match click with
    | Some (x, y) when !placing_click ->
        (match Editor_actions.click_offset uuid (uuid, x, y) with
         | Some offset ->
             placing_click := false;
             let model = Runtime.signal_get model_st in
             let model = Edit_model.select model ~anchor:offset ~focus:offset in
             Runtime.signal_set model_st model;
             Option.iter (fun conduit ->
               Runtime.signal_set frame (Edit_input.measure conduit model))
               (Editor_sink.conduit uuid);
             Editor_sink.select_range uuid offset offset
         | None -> ())
    | _ -> ()
  in
  let discard ?(select = false) () =
    Runtime.send Action.Title_edit_done;
    (match page.page_uuid with
     | Some u when select -> Editor_actions.select_single u
     | _ -> ());
    Runtime.flush ()
  in
  let saving = ref None and select_on_save = ref false in
  let saved_title = ref page.page_title in
  let select_after_refresh = ref false in
  let draft () = String.trim (Runtime.signal_get model_st).Edit_model.source in
  let finish_title_edit saved =
    saved_title := saved;
    if not (Ui_effect.alive scope) then None
    else
      let value = draft () in
      if value <> "" && value <> saved then Some value
      else begin
        select_after_refresh := !select_on_save;
        discard ();
        None
      end
  in
  let commit ?(select = false) () =
    match !saving with
    | Some write ->
        select_on_save := !select_on_save || select;
        write
    | None ->
        let value = draft () in
        match page.page_uuid with
        | Some u when not page.page_built_in && value <> "" && value <> !saved_title ->
            select_on_save := select;
            let after_refresh () =
              if !select_after_refresh then Editor_actions.select_single u
            in
            let write =
              let rejected = ref None in
              let* () = Page_ops.rename ~finish_title_edit ~after_refresh
                  ~on_rejected:(fun title -> rejected := Some title) u value in
              Js.Promise.resolve !rejected
            in
            saving := Some write;
            ignore
              (write
               |> Js.Promise.then_ (fun _ ->
                 saving := None;
                 Js.Promise.resolve ())
               |> Js.Promise.catch (fun _ ->
                 (* Keep the draft open when a write fails. *)
                 saving := None;
                 Js.Promise.resolve ()));
            write
        | Some u when !saved_title <> page.page_title ->
            discard ();
            let* () = Page_ops.refresh_renamed_title u ~after_refresh:(fun () ->
              if select then Editor_actions.select_single u) in
            Js.Promise.resolve None
        | _ ->
            discard ~select ();
            Js.Promise.resolve None
  in
  Ui_services.dom_subscribe_document_event ~scope ~capture:true
    "ls:exit-editing" (fun _ -> ignore (commit ()));
  (* Enter/Escape both exit selecting the title block (cljs parity);
     built-in pages discard via [commit] without renaming. Blur exits
     without the selection. *)
  let route =
    { Edit_input.split_block = (fun () -> ignore (commit ~select:true ()))
    ; merge_prev = (fun () -> ())
    ; indent = (fun () -> ())
    ; outdent = (fun () -> ())
    ; cancel = (fun () -> ignore (commit ~select:true ()))
    ; focused = (fun b -> S.focused_block := (if b then Some uuid else None))
    ; menu = (fun _ -> ()) }
  in
  let read_model () = Runtime.signal_get model_st in
  let update_model apply =
    let conduit = Option.value (Editor_sink.conduit uuid) ~default:Edit_input.no_conduit in
    let m = read_model () in
    let m' = apply conduit m in
    if m' != m then begin
      Signal.update model_st (fun _ -> m');
      S.set_standalone_editor (Some (uuid, m'.Edit_model.source));
      (* Flush before measuring the updated text and selection. *)
      Runtime.flush ()
    end;
    let m2 =
      match conduit.Edit_input.line_ranges () with
      | rs when Editor_actions.measured_partitions m'.Edit_model.source rs ->
          Edit_model.set_lines m' rs
      | _ -> m'
    in
    if m2 != m' then begin
      Signal.update model_st (fun _ -> m2);
      Runtime.flush ()
    end;
    Signal.update frame (fun _ -> Edit_input.measure conduit m2)
  in
  let on_input ev =
    (match ev with Edit_input.Focus | Edit_input.Blur -> () | _ -> placing_click := false);
    match ev with
    | Edit_input.Blur -> ignore (commit ())
    | _ -> update_model (fun conduit m -> Edit_input.handle ~route ~conduit m ev)
  in
  let standalone =
    { Edit_view.read_model
    ; update_model = (fun update ->
        placing_click := false;
        update_model (fun _ -> update))
    ; input = on_input }
  in
  let id = "editor-edit-block-" ^ uuid in
  if Lui_ui.host ctx = Lui_protocol.GenericHost then begin
    let rec commit_on_leave () =
      commit ()
      |> Js.Promise.then_ (function
        | None -> Js.Promise.resolve true
        | Some title when Ui_effect.alive scope ->
            (* Leave on deliberate navigation, but save any draft typed
               while the rejected request was in flight first. *)
            if draft () = title then Js.Promise.resolve true
            else commit_on_leave ()
        | Some _ -> Js.Promise.resolve false)
      |> Js.Promise.catch (fun _ -> Js.Promise.resolve false)
    in
    Page_ops.register_title_commit ~scope ~editor_id:id commit_on_leave
  end;
  (Ui_parts.editor_wrapper ~key:"pt-edit" ~id
     ~on_appear:(fun _ ->
       Editor_sink.focus_input uuid;
       List.iter (fun delay ->
         ignore (Ui_effect.timeout ~scope:ctx.Lui_ui.ui_scope delay place_click))
         [0; 40; 120; 300])
     [ Edit_view.standalone_view
         ~model:(Signal.value (model_st))
         ~standalone ~frame:(Signal.value (frame)) ~block_id:uuid ~on_input ~cls:""
     ]))


(* cljs title-tag chip: .block-tag > .flex.items-center > a.hash-symbol +
   a.tag[draggable][data-ref] > span. The .ls-block-right/.hover wrappers
   render even when the page has no tags (empty container). *)
(* cljs tags-cp drops internal/private/hide-from-node class idents —
   journal pages never show a #Journal chip *)
let title_tag_chips ~hover ~focused (page : Model.page) : t list =
  let opt_at l i =
    match List.nth_opt l i with
    | Some x -> x
    | None -> ""
  in
  let visible =
    List.filter_map
      (fun (i, tag) ->
        let ident = opt_at page.Model.page_tag_idents i in
        if Tree.hidden_tag_ident ident
           && ident <> "logseq.class/Tag" && ident <> "logseq.class/Property" then
          None
        else Some (i, tag))
      (List.mapi (fun i tag -> (i, tag)) page.Model.page_tags)
  in
  [ Ui_components.with_props
      [Ui_components.Prop.font_size "14px"; Ui_components.Prop.line_height "20px"]
    (row ~key:"pt-right" ~gap:4 ~cross:`center
      ~style_class:"ls-block-right"
      [ box ~key:"ptr-ghost"
          (match visible with
           | [] -> []
           | _ ->
               [ row ~key:"pt-tags" ~gap:4 ~style_class:"block-tags" ~margin_top:17
                   ~opacity:(reactive (fun h f -> if h || f then 1. else 0.)
                     (Signal.value hover) (Signal.value focused))
                   ~transition:"opacity 150ms ease-in"
                   (List.map
                      (fun (i, tag) ->
                        Tree.tag_chip
                          ~key:("p" ^ string_of_int i)
                          ~owner_uuid:
                            (Option.value page.Model.page_uuid ~default:"")
                          ~tag
                          ~tuuid:(opt_at page.Model.page_tag_uuids i)
                          ~ident:(opt_at page.Model.page_tag_idents i)
                          ~dbid:
                            (Option.value
                               (List.nth_opt page.Model.page_tag_db_ids i)
                               ~default:0))
                      visible)
               ])
      ])
  ]

(* display-mode title: #block-content-<page-uuid>.block-content >
   .block-content-inner > .block-head-wrap > .w-full.inline >
   span.block-title-wrap — mirrors block.cljs for page-title blocks *)
(* cljs: pointer-down on .block-content starts editing via
   block-content-on-pointer-down (journal titles redirect instead, which is
   a no-op on their own page — so journals get no edit handler) *)
let title_content (page : Model.page) : t =
  let uuid = Option.value page.page_uuid ~default:"" in
  let events, on_event =
    match page.page_journal_day with
    | Some _ ->
        (* cljs journal titles redirect to the day's page (a no-op on
           their own page) — route through the hash like goto_page *)
        ( [ "click" ]
        , Some
            (fun _name payload ->
              let shift, interactive =
                ( Json_payload.bool payload "shiftKey"
                , Json_payload.bool payload "interactive" )
              in
              match page.page_uuid with
              | Some uuid when not shift && not interactive ->
                  Editor_actions.exit_edit ~select:false;
                  Runtime.mark_nav ();
                  Ui_services.nav_set_hash
                    (Runtime.nav_hash ("#/page/" ^ uuid))
              | _ -> ()) )
    | None ->
        ( [ "click" ]
        , Some
            (fun _name payload ->
              let shift, interactive =
                ( Json_payload.bool payload "shiftKey"
                , Json_payload.bool payload "interactive" )
              in
              (* shift+click opens the page in the right sidebar (handled by
                 the document-level listener); starting title edit would
                 replace the clicked node mid-dispatch *)
              if page.page_uuid <> None && not shift && not interactive then (
                (* cljs edit entry clears any block selection *)
                if S.ready () then Editor_actions.clear_selection ();
                Runtime.send (Action.Title_edit_start_at
                  (Json_payload.num payload "clientX", Json_payload.num payload "clientY"));
                Runtime.flush ())) )
  in
  (* TODO(component): click needs the DOM payload (targetId/
     interactive closest-walk/shiftKey) and blockid/containerid/
     data-type are non-data-* attrs — needs a pointer_detail extension
     (target element identity + interactive hit) and block attrs on the
     block extension *)
  Logseq_el.el ~key:"pt-content"
    ~style_class:"block-content"
    ~id:("block-content-" ^ uuid) ~events:(String.concat " " events)
    ?on_dom_event:on_event
    ~attrs:
      [ ("data-blockid", uuid); ("data-containerid", uuid); ("data-type", "default")
      ; ("style", "width: 100%;display:inline;cursor:pointer") ]
    [ row ~key:"pt-bci" ~main:`space_between
        [ Ui_components.with_props
            [ Ui_components.Prop.flex_wrap `wrap ]
            (row ~key:"pt-bh" ~style_class:"block-head-wrap"
               ~main:`space_between ~cross:`center ~grow:1.
               ~data_attrs:[ ("style", "width:100%") ]
               [ box ~key:"pt-w"
                   ?accessibility_identifier:
                     (if uuid = "" then None else Some ("page-menu-title-" ^ uuid))
                   [ Render.wrap ~cls:"block-title-wrap"
                       ~self:uuid page.page_title ]
               ])
        ]
    ]

(* plugin page-head injections — cljs plugin.cljs hook-ui-items :pagebar
   renders slotted divs in the title-actions area, and hook-ui-slot
   :page-head-actions emits :page-head-actions-slotted once per mount with
   the slot id so plugins can provideUI({slot: <id>, ...}) *)
let head_slot_fired : string ref = ref ""

let page_plugin_slots ctx (page : Model.page) : t list =
  let slot = "lsp-page-head-actions" in
  if !head_slot_fired <> page.Model.page_title then (
    head_slot_fired := page.Model.page_title;
    Signal.enqueue_effect ctx.Lui_ui.ui_scheduler (fun () ->
        Plugin_host.hook_app
          "page-head-actions-slotted"
          (Js.Json.object_
             (Js.Dict.fromList
                [ ("type", Js.Json.string "slotted")
                ; ("slot", Js.Json.string slot)
                ; ( "payload"
                  , Js.Json.object_
                      (Js.Dict.fromList
                         [ ("page", Js.Json.string page.Model.page_title)
                         ]) ) ]))
          Js.Json.null;
        Plugin_host.inject_toolbar_ui ()));
  box ~key:"lsp-slot" ~accessibility_identifier:slot
    []
  :: List.map
       (fun it ->
         box ~key:("pb-" ^ Plugin_host.item_slot it)
           ~accessibility_identifier:(Plugin_host.item_slot it)
           [])
       (Plugin_host.ui_items_of_type "pagebar")

let scope_of_route (r : Model.route) =
  match r with Model.Block_zoom u -> "zoom-" ^ u | _ -> "main"

let page_title_el (m : Model.t) (page : Model.page) : t =
 Lui_elements.custom (fun ctx parent ->
  if Ui_services.env_publishing () then
    Lui_elements.mount ctx ?parent (column ~style_class:"ls-page-title title"
      [ heading ~level:`h1 ~value:page.page_title []
      ; Properties_area.page_area ~scope:(scope_of_route m.route) page ])
  else
  (* title rows also render in the journals list before any block row
     mounts the editor state — the .ls-block class signal needs it *)
  let () = S.ensure ctx in
  Lui_elements.mount ctx ?parent (
  let icon_el =
    Option.map (Icon_picker.icon_el ~size:38.) (Model.page_node_icon page)
  in
  let uuid = Option.value page.page_uuid ~default:"" in
  (* cljs db-page-title: tag/class and property pages render collapsed
     by default; the fold state lives in the same collapsed/expanded
     sets as blocks. Collapsing property pages hides LUI-only extras
     (Hide empty value / Enable property history / Add property). *)
  let collapse = S.collapse_sig () in
  let default_collapsed =
    page.page_is_tag || page.page_is_property
  in
  let title_collapsed (state : S.collapse_view) =
    not (S.String_set.mem uuid state.cv_expanded)
    && (S.String_set.mem uuid state.cv_collapsed || default_collapsed)
  in
  let toggle_title_collapse () =
    Editor_actions.blur_commit ();
    if S.ready () then
      S.set (fun (st : S.t) ->
          if not (S.String_set.mem uuid st.S.expanded)
             && (S.String_set.mem uuid st.S.collapsed || default_collapsed) then
            { st with
              S.collapsed = S.String_set.remove uuid st.S.collapsed
            ; S.expanded = S.String_set.add uuid st.S.expanded
            }
          else
            { st with
              S.collapsed = S.String_set.add uuid st.S.collapsed
            ; S.expanded = S.String_set.remove uuid st.S.expanded
            })
  in
  let properties = match page.page_uuid with
    | Some _ -> Signal.value (Properties_area.page_state ctx page)
    | None -> Signal.constant ctx.Lui_ui.ui_scheduler Properties_state.empty_area_data in
  let collapsable_title (data : Properties_state.area_data) =
    page.page_db_collapsable || default_collapsed
    || data.rows <> [] || data.hidden <> [] in
  (* cljs *control-show? atom: the fold caret appears only while the
     pointer is over the title row, and only for collapsable titles *)
  let caret_hover = Signal.state (Signal.signal_owner collapse) false in
  let title_focused = Signal.state ctx.Lui_ui.ui_scheduler false in
  (* cljs shows .ls-page-title-actions on .block-content-wrapper:hover
     with delay-300 (opacity 0 at rest); no stylesheet on native
     backends, so pointer enter/leave feeds a 300ms reveal timer that
     drives the opacity prop instead. A leave before the timer fires
     cancels the reveal — matching the CSS transition's behavior *)
  let actions_hover = Signal.state ctx.Lui_ui.ui_scheduler false in
  let actions_timer : int option ref = ref None in
  let actions_reveal () =
    match !actions_timer with
    | Some _ -> ()
    | None ->
        actions_timer :=
          Some
            (Ui_effect.timeout ~scope:ctx.Lui_ui.ui_scope 300 (fun () ->
                 actions_timer := None;
                 Signal.set actions_hover true;
                 Runtime.flush ()))
  in
  let actions_hide () =
    (match !actions_timer with
     | Some t ->
         Ui_services.timers_clear_timeout t;
         actions_timer := None
     | None -> ());
    if Runtime.signal_get actions_hover then (
      Signal.set actions_hover false;
      Runtime.flush ())
  in
  let body =
    (* cljs db-page-title: the page title is a full block row —
       .ls-block > .is-page-title-row > bullet control + nested
       flex-col wrappers > .ls-page-title-container > .block-row >
       .block-content-wrapper(.ls-page-title-actions + content|editor) +
       .ls-block-right(.block-tags). Tags render while editing too. *)
    [ (* flex-1: cljs .ls-block was the flex child directly; the wrapper
         must fill .ls-page-title's row axis or the title collapses *)
      Ui_components.with_props
        [ Ui_components.Prop.position `relative ]
        (box ~key:"pt-inner" ~grow:1.
        [ (* TODO(component): .ls-block title row keeps the imperative
             block attr contract (blockid/containerid/data-… attrs) and
             a dynamic selected class — migrates with the block
             extension *)
          Ui_parts.class_signal (S.selected_sig ())
            (fun selected ->
              if S.String_set.mem uuid selected then "selected ls-block"
              else "ls-block")
            (column ~key:"pt-block" ~padding_vertical:2 ~corner_radius:4
               ~transition:Ui_components.block_transition
               ~accessibility_identifier:("ls-block-" ^ uuid)
               ~data_attrs:
              [ ("data-blockid", uuid); ("data-containerid", uuid)
              ; ("data-block-title", page.page_title)
              ; ("data-haschild", "false")
              ; ("data-comment-item", "false")
              ; ("data-comments-area", "false"); ("data-level", "0")
              ; ("data-collapsed", "false")
              ; ( "data-db-collapsable"
                , if page.Model.page_db_collapsable then "true" else "false" )
              ; ("data-block-format", "markdown") ]
            [ (* The negative leading margin exposes the disclosure control
                 while stretch preserves the content's trailing edge. *)
              row ~key:"pt-row"
                ?on_focus_within:(if Ui_services.env_native_block_controls () then None
                  else Some (fun focused -> Runtime.signal_set title_focused focused))
                ~gap:8 ~min_height:24 ~grow:1. ~min_width:0
                ~style_class:
                  ("block-main-container is-page-title-row"
                   ^ if icon_el = None then " ls-pt-no-icon" else "")
                ~margin_left:(if icon_el = None then -30 else -36)
                ~on_pointer_enter:(fun _ ->
                  Signal.set caret_hover true;
                  Runtime.flush ())
                ~on_pointer_leave:(fun _ ->
                  if Runtime.signal_get caret_hover then (
                    Signal.set caret_hover false;
                    Runtime.flush ()))
                [ reactive ~equal:(fun before after -> collapsable_title before = collapsable_title after)
                    (fun data ->
                    let collapsable = collapsable_title data in
                    Ui_parts.string_prop Lui_protocol.StyleClass
                    ~value:(reactive
                      (fun state -> "is-with-icon"
                        ^ (if title_collapsed state then " bullet-closed" else "")
                        ^ " bullet-hidden block-control-wrap") collapse)
                    (row ~key:"pt-ctrl" ~cross:`center ~width:24 ~height:24
                      ~margin_top:(if Ui_services.env_native_block_controls () then 10 else 0)
                      ~data_attrs:
                        [ ( "style"
                          , "position:relative;top:calc((\
                             var(--ls-page-title-size, 32px) * 1.38 - 24px)\
                             / 2)" ) ]
                      [ Ui_parts.pressable
                          ~on_press:(fun _ ->
                            if collapsable || (not (S.is_expanded uuid) && S.is_collapsed uuid)
                            then toggle_title_collapse ())
                          (Ui_components.with_props
                            [Ui_components.Prop.pressed_opacity 0.3]
                            (Ui_parts.string_prop Lui_protocol.Cursor
                              ~value:(reactive
                                (fun hover -> if hover && collapsable then "pointer" else "default")
                                (Signal.value caret_hover))
                              (box ~key:"pt-ca" ~style_class:"block-control"
                                ~accessibility_identifier:("control-" ^ uuid)
                                ~min_width:22 ~min_height:22 ~padding:2 ~margin_top:1
                                ~opacity:0.4 ~foreground:"var(--ls-primary-text-color)"
                                [ Ui_parts.string_prop Lui_protocol.StyleClass
                                    ~value:(reactive
                                      (fun hover state ->
                                        (if hover && (collapsable || title_collapsed state) then "" else "control-hide ")
                                        ^ "rotating-arrow"
                                        ^ if title_collapsed state then " collapsed" else " not-collapsed")
                                      (Signal.value caret_hover) collapse)
                                    (box ~key:"pt-ra"
                                      ~opacity:(reactive
                                        (fun hover state ->
                                          if hover && (collapsable || title_collapsed state)
                                          then 1. else 0.)
                                        (Signal.value caret_hover) collapse)
                                      [ reactive
                                          (fun state ->
                                            if title_collapsed state
                                               || not (Ui_services.env_native_block_controls ()) then
                                              Ui_parts.rotating_arrow "pt-arw"
                                            else
                                              icon ~key:"pt-arw" ~point_size:13
                                                ~name:(`app "rotating-arrow-down") [])
                                          collapse ]) ])))
                      ])) properties

        ; column ~key:"pt-col1" ~grow:1. ~cross:`stretch ~min_width:0
            ~data_attrs:[ ("style", "width:100%") ]
            [ column ~key:"pt-col2" ~cross:`stretch
                        [ row ~key:"pt-bmc" ~gap:8
                            ~data_attrs:[ ("style", "width:100%") ]
                            ((match icon_el with
                              | None -> []
                              | Some ic ->
                                  [ Ui_components.with_props
                                      [ Ui_components.Prop.padding_top 8
                                      ; Ui_components.Prop.line_height "1" ]
                                      (row ~key:"pt-icon"
                                      ~style_class:"ls-page-icon" ~height:46
                                      [ Ui_components.button ~text:"" ~key:"pt-icbtn"
                                          ~variant:`ghost
                                          ~label:(I18n.t "context-menu/set-icon")
                                          ~style_class:"ui__button as-ghost ls-page-icon-btn"
                                          ~width:38 ~min_width:38 ~height:38 ~min_height:38 ~padding:0
                                          ~foreground:"hsl(var(--muted-foreground))"
                                          ~on_press:(fun _ ->
                                            page_icon_picker page
                                              ".ls-page-title .ls-page-icon")
                                          [ row ~key:"pt-cw" ~cross:`center
                                              ~style_class:"ls-icon-color-wrap"
                                              [ ic ]
                                          ]
                                      ])
                                  ])
                            @ [ column ~key:"pt-col3" ~grow:1. ~cross:`stretch
                                ~min_width:0
                                [ Ui_components.with_props
                                    [ Ui_components.Prop.font_size
                                        "var(--ls-page-title-size, 32px)"
                                    ; Ui_components.Prop.font_weight 500 ]
                                    (row ~key:"pt-wrap" ~grow:1. ~gap:4 ~cross:`start
                                       ~foreground:
                                         "var(--lx-gray-12, \
                                          var(--ls-title-text-color))"
                                       ~style_class:"ls-page-title-container block-content-or-editor-wrap"
                                       ~data_attrs:[ ("style", "width:100%") ]
                                    [ (if List.mem "logseq.class/Task" page.page_tag_idents then
                                         Properties_area.block_left_chips
                                           ~page_title:true ~scope:(scope_of_route m.route) ~uuid
                                       else Logseq_el.nothing)
                                    ; box ~key:"pt-inner2" ~grow:1.
                                        ~style_class:"block-content-or-editor-inner"
                                        ~data_attrs:
                                          [ ("style", "width:100%;\
                                             padding-right:0.25rem") ]
                                        [ row ~key:"pt-row2" ~grow:1.
                                            ~gap:4 ~cross:`center
                                            ~min_width:0
                                            ~style_class:"block-row"
                                            ([ Ui_components.with_props
                                                 [ Ui_components.Prop.position `static_ ]
                                                 (column ~key:"pt-cw" ~gap:8
                                                 ~grow:1. ~cross:`stretch
                                                 ~style_class:"block-content-wrapper"
                                                 ~data_attrs:
                                                   [ ("style", "user-select:text;\
                                                      overflow-x:visible") ]
                                                 ~on_pointer_enter:(fun _ ->
                                                   actions_reveal ())
                                                 ~on_pointer_leave:(fun _ ->
                                                   actions_hide ())
                                                 ((if m.editing_title then
                                                    []
                                                  else
                                                    [ (* cljs mounts
                                                         :pagebar hook
                                                         items inside the
                                                         title-actions row;
                                                         there they stay
                                                         out of the wrapper
                                                         column's gap *)
                                                      Properties_area.title_actions
                                                        ~hover:actions_hover
                                                        ~slots:(page_plugin_slots
                                                                  ctx page)
                                                        page ])
                                                @ [ (if m.editing_title then
                                                       title_editor page
                                                     else
                                                       title_content page)
                                                  ]))
                                             ]
                                            @ title_tag_chips ~hover:caret_hover ~focused:title_focused page)
                                        ]
                                    ])
                                ]
                            ]
                        )
                    ]
                ]
            ]
        ; (* cljs db-properties-cp: the page properties area sits
             inside the title's .ls-block, after .block-main-container *)
          Properties_area.page_area ~scope:(scope_of_route m.route) page
        ])
      ])
    ; (* cljs plugin slot extension point after the title block *)
      row ~key:"pt-slot"
        [ box ~key:"pt-slot-i"
            ~accessibility_identifier:
              ("slot__"
               ^ (match page.page_uuid with
                  | Some u when String.length u >= 8 -> String.sub u 0 8
                  | _ -> "lui0000"))
            []
        ]
    ]
  in
  (* Title content owns editing; header actions own their button presses. *)
  (* Page and journal titles sit outside the outliner data-cid containers;
     selection therefore resolves these rows to the main scope. *)
  (match page.page_uuid with
   | Some uuid -> Lazy_children.track_mounted ~scope:"main" ~uuid
   | None -> Fun.id)
    (row ~key:"page-title" ~grow:1. ~cross:`start
    ~style_class:"ls-page-title content title"
    ~data_attrs:
      [ ("data-testid", "page title")
      ; ("style", "border-radius:calc(var(--radius) - 4px)") ]
    body)
    ))

let blocks_inner ?puuid ?(virtualize = false) ?(library = false)
    ?(scope = "main") ?(container = true) (blocks : Model.block list) : t =
  let inner_attrs =
    match puuid with
    | Some u -> [ ("data-pu", u) ]
    | None -> []
  in
  let items = Array.of_list blocks in
  (* cljs plain-block-list: (when (seq block-uuids)
     [:div.blocks-list-wrap ...]) — empty pages emit no wrap *)
  let list_wrap =
    if blocks = [] then []
    else if Virt_list.enabled ~virtualize (Array.length items) then
      (* cljs parity: .blocks-list-wrap carries
         data-level/data-virtuoso-scroller so the visibility sync and
         dnd/drag paths can find the scroller boundary; rows are
         .ls-virt-row[data-index] > .ls-block *)
      [ box ~key:"blw-virt" ~style_class:"blocks-list-wrap"
          ~data_attrs:
            [ ("data-level", "0"); ("data-virtuoso-scroller", "true")
            ; ("style", "position:relative") ]
          [ Virt_list.list ~key_of:Tree.block_key
              ~estimate_size:(fun _ -> 32.) ~initial_rows:48
              (* cljs virtuoso overscan 254px + increase-viewport-by
                 254px ≈ 16 rows at the 32px estimate — keeps a
                 comparable render buffer so fast scrolls don't gap *)
              ~overscan:16
              ~data_sig:(fun ctx ->
                Some
                  (Signal.value
                     (Runtime.page_items_sig ctx.Lui_ui.ui_scheduler
                        ~scope ~puuid items)))
              ~pin_key:(fun () ->
                match S.editing () with
                | Some e when e.S.scope = scope ->
                    Some (S.top_level_uuid e.S.uuid)
                | _ -> None)
              ~pin_sig:(fun () ->
                if S.ready () then Some (S.editing_sig ()) else None)
              ~render:(Tree.block_row ~library ~scope ~virtualize) items ] ]
    else
      [ box ~key:"blw" ~style_class:"blocks-list-wrap"
          ~data_attrs:
            [ ("data-level", "0"); ("style", "position:relative") ]
          (List.map (Tree.block_row ~library ~scope ~virtualize) blocks) ]
  in
  (* cljs page-root-virtual-list: .blocks-container.flex-1[containerid]
     wraps the .blocks-list-wrap block list; journal-page's
     plain-block-list sits directly under .page-blocks-inner *)
  let body =
    if not container then list_wrap
    else
      [ (* TODO(component): containerid is outside the data-* attribute
           vocabulary — stays a dom attr until the block-container
           contract moves *)
        box ~key:"blc" ~grow:1.
          ~data_attrs:
            (match puuid with
             | Some u -> [ ("data-containerid", u) ]
             | None -> [])
          list_wrap ]
  in
  column ~key:"page-blocks" ~style_class:"ls-page-blocks"
    ~min_height:60 ~margin_left:(-20)
    ~data_attrs:[ ("style", "overflow:hidden") ]
    [ Ui_components.with_props
        [ Ui_components.Prop.position `relative ]
        (box ~key:"page-blocks-inner" ~style_class:"page-blocks-inner"
           ~data_attrs:(("data-cid", scope) :: inner_attrs)
        (body
         @ [ (Lui_elements.scoped (fun mount_ctx ->
               S.ensure mount_ctx;
               let add = Add_button.el ?puuid ~scope ~library
               ~previous_blank:(reactive
                 (Add_button.previous_blank ~scope blocks) (S.collapse_sig ()))
               ~flags:(fun ctx ->
                 Signal.constant ctx.Lui_ui.ui_scheduler
                   (blocks <> [], false)) () in
               add))
           ]))
    ]

let fold_arrow ?on_click ?(collapsed = false) key : t =
  let arrow =
    Ui_components.with_props
      [ Ui_components.Prop.opacity 0.4; Ui_components.Prop.hover_opacity 1. ]
    @@ Ui_components.foldable_control ~key
      [ box ~key:"ch"
          ~style_class:(if collapsed then "" else "control-hide")
          [ icon ~key:(key ^ "-svg") ~point_size:16
              ~name:(`app (if collapsed then "rotating-arrow" else "rotating-arrow-down")) []
          ]
      ]
  in
  match on_click with
  | Some f -> Ui_parts.pressable ~on_press:(fun _ -> f ()) arrow
  | None -> arrow

(* cljs ui/foldable-title: .ls-foldable-title > .foldable-title >
   .ls-foldable-header > [a.ls-foldable-title-control] + header —
   the control renders at every level (section and group titles). *)
let foldable_title ?on_click ?(control = true) ?(collapsed = false) key
    inner : t =
  box ~key:(key ^ "-ft") ~style_class:"content"
    [ row ~key:"ftr" ~grow:1. 
        [ row ~key:"fth" ~cross:`center ~gap:4
            ((if control then [ fold_arrow ?on_click ~collapsed (key ^ "-fa") ]
              else [])
             @ [ inner ])
        ]
    ]

let foldable_content key inner : t =
  box ~key:(key ^ "-fc") ~style_class:"ls-foldable-content"
    ~transition:"grid-template-rows 0.2s ease-in-out"
    [ box ~key:"fci"  [ inner ] ]

(* cljs reference/references -> views/view :linked-references DOM —
   the section mounts the shared views machinery with the
   linked-references feature: view-head carries the view tabs + the
   filter-cog/sort/filter/search/display-type/menu actions, the body
   renders the grouped-by-page list *)

let references_view ~page_uuid ~has_refs () : t =
  (* Views owns loading, settled-empty and live worker refreshes. *)
  if not has_refs then Logseq_el.nothing
  else
    column ~key:"refs" ~style_class:"references"
      [ box ~key:"rvw" ~grow:1.
          [ Views_view.route_view ~virtualize:false ~kind:Views_state.KLinkedRefs
              ~owner:(Wire.Uuid page_uuid) ] ]

(* Journals share the page reference view, including filters, grouping,
   loading and worker-driven refreshes, rather than a captured row list. *)
let journal_references_view (p : Model.page) : t =
  match p.Model.page_uuid with
  | None -> Logseq_el.nothing
  | Some uuid -> references_view ~page_uuid:uuid ~has_refs:true ()

let () =
  Router.prepare_views := (fun ~current route pages ->
    let repo = Runtime.repo () in
    let open Promise_ext in
    let prepare (page : Model.page) =
      match page.page_uuid with
      | None -> []
      | Some uuid when not page.page_recycled ->
          let owner = Wire.Uuid uuid in
          let refs = Views_view.prepare ~current ~owner ~kind:Views_state.KLinkedRefs in
          (match route with
           | Model.Home | Model.Journals -> [refs]
           | _ when page.page_is_tag ->
               [refs; Views_view.prepare ~current ~owner ~kind:(Views_state.KTagPage uuid)]
           | _ when page.page_is_property ->
               [refs; Views_view.prepare ~current ~owner ~kind:(Views_state.KPropertyPage uuid)]
           | _ -> [refs])
      | Some _ -> [] in
    let views = match route with
      | Model.All_pages ->
          [Views_view.prepare ~current ~owner:(Wire.String "$$$views") ~kind:Views_state.KAllPages]
      | Model.Page "Recycle" -> []
      | _ -> List.concat_map prepare pages in
    match views with
    | [] -> Js.Promise.resolve (fun () -> Views_view.publish_prepared ~repo ~route [])
    | _ ->
        let* views = Js.Promise.all (Array.of_list views) in
        Js.Promise.resolve (fun () ->
          Views_view.publish_prepared ~repo ~route (Array.to_list views)))

(* cljs lsp-pagebar-slot: a sibling of .ls-page-title inside the title's
   flex-row.space-between wrapper, NOT inside .block-content-wrapper —
   mounting the empty slot box in the wrapper column shifted the whole
   title row down by the column gap. *)
let pagebar_slots_el (page : Model.page) : t =
 Lui_elements.scoped (fun ctx -> (row ~key:"pbar" (page_plugin_slots ctx page)))

(* cljs collapsed unlinked head: no .ls-view-head wrapper — .views
   (tab text, no count) + a visible add-view + directly under
   .ls-foldable-header *)
let unlinked_head_collapsed key : t =
  row ~key:(key ^ "-views") ~gap:8 ~cross:`center ~style_class:"views"
    [ Ui_components.with_props [Ui_components.Prop.font_size "0.875rem"]
      (Ui_components.button ~key:"uvt" ~variant:`ghost ~size:`sm
        ~height:24 ~min_height:24 ~padding_horizontal:0 ~padding_vertical:0
        ~text:(I18n.t "view/unlinked-references")
        ~style_class:"as-text"
        ~accessibility_identifier:("view-tab-" ^ key)
        [])
    ; Ui_components.button ~text:"" ~key:"uva" ~variant:`ghost ~size:`sm
        ~width:24 ~height:24 ~min_width:24 ~min_height:24 ~padding:0
        ~label:(I18n.t "view/add-new-view")
        ~style_class:"as-text"
        [icon ~name:(`app "plus") ~point_size:15 []]
    ]

(* cljs reference/unlinked-references — the section mounts the shared
   views machinery (:defer-resource? maps to the collapsed default:
   nothing fetches until the fold is opened) *)
let unlinked_references_view (m : Model.t) : t =
  (* cljs renders the section (foldable header included) whenever the
     :block-unlinked-ref-exists resource is true *)
  match m.unlinked_exists, m.route_page with
  | true, Some p -> (
      match p.Model.page_uuid with
      | Some uuid -> Lui_elements.scoped (fun ctx ->
          let kind = Views_state.KUnlinkedRefs and owner = Wire.Uuid uuid in
          let opening = ref false in
          let open_refs () =
            if not !opening then begin
              opening := true;
              let repo = Runtime.repo () and route = Runtime.route () in
              let current () =
                let model = Runtime.model () in
                Ui_effect.alive ctx.Lui_ui.ui_scope
                && Runtime.repo () = repo && model.Model.route = route
                && model.Model.unlinked_exists && not model.Model.unlinked_open
                && Option.exists (fun page -> page.Model.page_uuid = Some uuid)
                     model.Model.route_page
              in
              let open Promise_ext in
              ignore (let* prepared = Views_view.prepare ~current ~kind ~owner in
                if current () then begin
                  Views_view.publish_prepared ~repo ~route [prepared];
                  Runtime.send Action.Unlinked_toggle_open
                end;
                opening := false;
                Js.Promise.resolve ())
            end in
          (column ~key:"urefs" ~style_class:"unlinked-references"
            [ column ~key:"uv1" ~gap:8
                [ column ~key:"uv2" ~gap:8
                    [ column ~key:"uv3"
                        [ (if m.unlinked_open
                           then
                             Views_view.route_view ~virtualize:false ~kind ~owner
                           else
                             foldable_title "urefs-t" ~collapsed:true
                               ~on_click:open_refs
                               (unlinked_head_collapsed "urefs"))
                        ]
                    ]
                ]
            ]))
      | None -> Logseq_el.nothing)
  | _ -> Logseq_el.nothing

(* --- route views -------------------------------------------------- *)

(* cljs page-inner: data-page-tags="[\"a\", \"b\"]" on the wrap *)
let page_wrap_attrs (page : Model.page) : (string * string) list =
  match page.page_tags with
  | [] -> []
  | tags ->
      [ ( "data-page-tags"
        , "[" ^ String.concat ", " (List.map (fun t -> "\"" ^ t ^ "\"") tags)
          ^ "]" ) ]

let is_today_journal (page : Model.page) : bool =
  match page.page_journal_day with
  | Some d -> d = Dates.today_journal_day ()
  | None -> false

let is_today_page (m : Model.t) (page : Model.page) : bool =
  match page.page_journal_day with
  | Some d -> d = Dates.today_journal_day () && m.route <> Model.Home
  | None -> false

let today_queries (page : Model.page) : t =
 Lui_elements.scoped (fun _ ->
  (if not (is_today_journal page) then Logseq_el.nothing else
  column ~accessibility_identifier:"today-queries" ~gap:0
    [ reactive ~equal:(fun a b -> a.Model.graph_config=b.Model.graph_config)
        (fun model ->
          let queries = match Wire.get model.Model.graph_config "default-queries" with
            | Some queries -> Option.value (Wire.get queries "journals") ~default:Wire.Nil
            | None -> Wire.Nil in
          column ~gap:0 (List.map (Views_view.configured_query ~page) (Wire.elems queries)))
        (Runtime.model_signal ()) ]))

(* cljs page-inner wrap classes — shared by the page route and each
   journal item in the journals list *)
let page_wrap_cls (m : Model.t) (page : Model.page) : string =
  "page cp__page-inner-wrap"
  ^ (if page.page_journal_day <> None then " is-journals" else "")
  ^ (if is_today_page m page then " is-today-page" else "")
  ^ (if page.page_is_tag || page.page_is_property then " is-node-page"
     else "")

(* Section chrome is ordinary row content. Every displayed block, including
   descendants, is supplied separately by the one main outline projection. *)
let journal_section ?spacing ?body_spacing ms ~footer ~source : t =
 Lui_elements.scoped (fun ctx ->
  let section = Signal.get source in
  let p0 = section.Outliner_projection.page in
  let ps = Signal.own_signal ctx.Lui_ui.ui_scope
      (Signal.map (fun section -> section.Outliner_projection.page) source) in
  let title_eq ((a : Model.page), ea) ((b : Model.page), eb) =
    ea = eb
    && a.page_title = b.page_title && a.page_icon = b.page_icon
    && Model.page_node_icon a = Model.page_node_icon b
    && a.page_tags = b.page_tags && a.page_tag_idents = b.page_tag_idents
    && a.page_tag_uuids = b.page_tag_uuids && a.page_tag_db_ids = b.page_tag_db_ids
    && a.page_is_tag = b.page_is_tag && a.page_is_property = b.page_is_property
    && a.page_db_collapsable = b.page_db_collapsable && a.page_uuid = b.page_uuid
  in
  let title_source = Signal.own_signal ctx.Lui_ui.ui_scope
      (Signal.map2 (fun page (model : Model.t) -> page, model.editing_title) ps ms) in
  let chrome =
    if not footer then
      Ui_components.with_props [Ui_components.Prop.padding_bottom 48]
      (column ~key:"journal-heading"
        [ title_ctx_row ~key:"journal-title" p0
            [ reactive ~equal:title_eq
                (fun (page, editing_title) ->
                  page_title_el {(Signal.get ms) with Model.editing_title} page)
                title_source
            ; pagebar_slots_el p0 ] ])
    else
      column ~key:"journal-footer" ~margin_horizontal:(-8)
        ([ Ui_components.with_props [Ui_components.Prop.padding_bottom 102]
             (column ~key:"journal-footer-content" ~padding_horizontal:8
               [ Ui_components.with_props [Ui_components.Prop.padding_bottom 64]
                   (column ~key:"journal-add" ~margin_left:(-20)
                     ~style_class:"page-blocks-inner"
                     ~data_attrs:(reactive (fun (page : Model.page) ->
                       ("data-cid", section.scope) ::
                       (match page.page_uuid with Some uuid -> ["data-pu", uuid] | None -> [])) ps)
                     [ Ui_parts.int_prop Lui_protocol.MinHeight
                         ~value:(reactive (fun (page : Model.page) -> if page.page_blocks=[] then 60 else 0) ps)
                         (column ~key:"journal-blocks-minimum" ~style_class:"ls-page-blocks"
                         [ Add_button.el ?puuid:p0.page_uuid ~scope:section.scope
                         ~previous_blank:(reactive
                           (fun (page : Model.page) collapse ->
                             Add_button.previous_blank ~scope:section.scope page.page_blocks collapse)
                           ps (S.collapse_sig ()))
                         ~flags:(fun context -> Signal.own_signal context.Lui_ui.ui_scope
                           (Signal.map (fun (page : Model.page) -> page.page_blocks <> [], false) ps)) () ])
                     ; (match body_spacing with
                        | None -> Logseq_el.nothing
                        | Some body_spacing ->
                            Ui_parts.int_prop Lui_protocol.HeightValue
                              ~value:(reactive (fun value -> int_of_float (Float.ceil value)) body_spacing)
                              (box ~key:"journal-blocks-minimum-spacer" ~min_height:0 [])) ])
               ; column ~key:"journal-references" ~gap:32 ~margin_left:4
                   [ reactive
                       ~equal:(fun (a : Model.page) (b : Model.page) ->
                         a.page_uuid = b.page_uuid && is_today_journal a = is_today_journal b)
                       (fun page ->
                         column ~key:"journal-reference-content" ~gap:32
                           ((if is_today_journal page then
                               [ today_queries page
                               ; Scheduled_deadlines.view page ]
                             else [])
                            @ [journal_references_view page])) ps ] ]) ]
         @ (match spacing with
           | None -> []
           | Some spacing ->
                [ if_ ~test:(reactive (fun value -> value > 0.25) spacing)
                    (Ui_parts.int_prop Lui_protocol.HeightValue
                       ~value:(reactive (fun value -> int_of_float (Float.ceil value)) spacing)
                       (box ~key:"journal-min-height-spacer" ~min_height:0
                          ~data_attrs:["data-projection-spacer", ""] [])) ])
         @ [ if_ ~test:(reactive (fun section -> not section.Outliner_projection.is_last) source)
               (box ~key:"journal-separator" ~height:1
                  ~background:"hsl(var(--border))" []) ])
  in
  (Ui_parts.class_signal ps (fun page -> page_wrap_cls (Signal.get ms) page)
    (column ~key:"journal-section" ~padding_horizontal:0 ~min_width:0
      ~data_attrs:(reactive page_wrap_attrs ps) [chrome])))

let journals_view_ms (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let outline = Outline_viewport_state.ensure ctx ms in
  (column ~key:"journals" ~accessibility_identifier:"journals"
    ~grow:1. ~min_width:0 ~style_class:"content"
    [ if_ ~test:(reactive (fun count model ->
          count = 0 && model.Model.journals_status = Model.Journal_pending) outline.row_count ms)
        (column ~key:"journal-placeholder" ~min_height:640 ~padding:24
          ~style_class:"journal-item-placeholder"
          ~data_attrs:["aria-hidden", "true"]
          [ box ~height:32 ~width:192 ~corner_radius:4
              ~background:"hsl(var(--secondary))" []
          ; box ~height:20 ~margin_top:32 ~corner_radius:4
              ~background:"hsl(var(--secondary))" []
          ; row ~margin_top:12
              [ box ~height:20 ~width:0 ~grow:2. ~corner_radius:4
                  ~background:"hsl(var(--secondary))" []
              ; box ~width:0 ~grow:1. [] ] ])
    ; Flat_outliner.view ~state:outline ~library:false ~padding_horizontal:8
        ~section_minimum_height:500.
        ~section_body_minimum_height:(60. -. 28.)
        ~header:(fun ~source ->
          journal_section ms ~footer:false ?spacing:None ?body_spacing:None ~source)
        ~footer:(fun ~source ~body_spacing ~spacing ->
          journal_section ms ~footer:true ?spacing ?body_spacing ~source)
        ~on_end:(fun () -> ignore (!Runtime.journals_load_more ())) () ]))

let not_found_view name : t =
  column ~key:"not-found" ~style_class:"page"
    [ column ~key:"nf-inner" ~opacity:0.75
        [ paragraph ~key:"nf-t" ~margin:0
                 ~foreground:"var(--lx-gray-12, var(--ls-primary-text-color, hsl(var(--foreground))))" ~font_size:"16px" ~line_height:"24px"
            ~value:((I18n.page_not_found ()) ^ name) [] ]
    ]

(* cljs library/add-pages: secondary button opens a page-picker popup *)
let library_add_pages_button : t =
 Lui_elements.scoped (fun _ ->
  (box ~key:"lib-add" ~padding_horizontal:4
    [ Ui_components.button ~key:"lib-add-btn" ~variant:`secondary ~icon:(`app "plus")
        ~text:(I18n.t "library/add-existing-pages")
        ~style_class:"ui__button"
        ~on_press:(fun _ -> Runtime.send Action.Toggle_search)
        []
    ]
  ))

let empty_state () : t =
  column ~key:"empty" ~style_class:"page"
    [ column ~key:"empty-inner" ~cross:`center [] ]

(* --- stable page region --------------------------------------------

   A route page mounts once per navigation. Later publishes — op deltas
   spliced into the model, ref loads, flag changes — repaint through the
   segments below instead of rebuilding the view: the block list is a
   keyed collection so a one-block splice patches one row rather than
   re-rendering the whole tree (~200ms flush on a 200-block page). *)

(* region repaint key: page identity only — splices keep the same page *)
let page_key (p : Model.page option) =
  match p with
  | Some p -> (p.page_uuid, p.page_db_id)
  | None -> (None, None)

let page_route (r : Model.route) =
  (* routes whose content repaints through their own signals — the
     region reactive must stay mounted across data publishes or every
     outliner op rebuilds the whole page (journals: journals_sig pushes
     merged day records into each item; pages: page_sig) *)
  match r with
  | Model.Page _ | Model.Block_zoom _ | Model.Library | Model.Journals
  | Model.Home | Model.All_pages ->
      true
  | _ -> false

let page_cls (m : Model.t) =
  let base = "page cp__page-inner-wrap" in
  match m.route_page with
  | Some page -> page_wrap_cls m page
  | None -> base

let wrap_attrs_of (m : Model.t) =
  match m.route_page with Some p -> page_wrap_attrs p | None -> []

let blocks_sig_of (ms : Model.t Signal.signal) =
  Signal.map
    (fun (m : Model.t) ->
      match m.route_page with
      | Some p -> p.Model.page_blocks
      | None -> [])
    ms

(* top-level block rows as a keyed collection: keyed republishes only
   items whose record actually changed, so a delta splice remounts the
   touched row instead of re-diffing every mounted block *)
let blocks_area ~scope ~library ?puuid (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  S.ensure ctx;
  let blocks_sig = Logseq_el.own ctx (blocks_sig_of ms) in
  let nonempty =
    Logseq_el.own ctx (Signal.map (fun bs -> bs <> []) blocks_sig)
  in
  (* incremental mount: a page swap used to re-emit every row in a
     single flush (~500ms for a 200-block page). Feed keyed only a
     growing prefix and extend it over deferred tasks — each republish
     appends one chunk of Insert patches, so first paint and every step
     stay inside a frame. The per-page reset lives inside the signal
     chain (spine_sig -> windowed) so a route change can't publish a
     full spine before the new limit lands. *)
  let mount_chunk = 16 in
  let rec take n xs =
    match xs with
    | x :: rest when n > 0 -> x :: take (n - 1) rest
    | _ -> []
  in
  let tick = Signal.state (Signal.signal_owner ms) 0 in
  let spine_sig =
    Logseq_el.own ctx
      (Signal.map
         (fun (m : Model.t) ->
           match m.Model.route_page with
           | Some p -> (p.Model.page_uuid, p.Model.page_blocks)
           | None -> (None, []))
         ms)
  in
  let emitted = ref mount_chunk and last_uuid = ref None in
  let windowed =
    Logseq_el.own ctx
      (Signal.map2
         (fun (u, bs) _t ->
           if u <> !last_uuid then begin
             last_uuid := u;
             emitted := mount_chunk
           end;
           (* A long page must not pass through the keyed prefix at
              all, including the flush that crosses the threshold. *)
           if Virt_list.enabled ~virtualize:true (List.length bs) then []
           else take (min !emitted (List.length bs)) bs)
         spine_sig (Signal.value tick))
  in
  (* The threshold is live. Sampling it once at mount left a page that
     loaded empty (or under 64 blocks) on the keyed path, which then
     chunk-mounted all 1500 rows and painted for minutes. *)
  let virt_on =
    Logseq_el.own ctx
      (Signal.map
         (fun bs -> Virt_list.enabled ~virtualize:true (List.length bs))
         blocks_sig)
  in
  let virt_now () = Signal.get virt_on in
  (* growth driver: deferred tasks bump the window until the whole
     spine is emitted; a spine republish (splice or route change)
     re-arms the loop via the spine_sig subscriber. Stops once the
     virtual list takes over — otherwise 1500/16 timeouts still run. *)
  begin
    let grow_pending = ref false and alive = ref true in
    let rec grow () =
      grow_pending := false;
      if (not !alive) || virt_now () then emitted := max_int
      else begin
        let total = List.length (snd (Signal.get spine_sig)) in
        if !emitted < total then begin
          (* Once loaded, edits must not truncate the mounted spine. *)
          emitted := if !emitted + mount_chunk >= total then max_int
                     else !emitted + mount_chunk;
          Signal.update tick succ;
          Runtime.flush ();
          schedule_grow ()
        end else emitted := max_int
      end
    and schedule_grow () =
      if not !grow_pending then begin
        grow_pending := true;
        ignore (Ui_services.timers_timeout grow 0)
      end
    in
    ignore
      (Signal.own ctx.Lui_ui.ui_scope
         (Signal.subscribe ~emit_initial:false spine_sig (fun _ ->
              if not (virt_now ()) then schedule_grow ())));
    Signal.on_dispose ctx.Lui_ui.ui_scope (fun () -> alive := false);
    if not (virt_now ()) then schedule_grow ()
  end;
  let keyed_list =
    box ~key:"blw" ~style_class:"blocks-list-wrap"
      ~data_attrs:[ ("data-level", "0") ]
      [ Lui_elements.keyed ~source:windowed ~key:Tree.block_key
          ~cmp:String.compare
          ~mount:(Tree.block_row_sig ~library ~scope ~virtualize:true) ]
  in
  (* A virtualized list captures its data array at mount, so it can't
     ride the keyed path — rebuild it on a new blocks spine; windowed
     rendering stays active for big pages outside rtc-test *)
  let virt_list =
    box ~key:"blw-virt" ~style_class:"blocks-list-wrap"
      ~data_attrs:
        [ ("data-level", "0"); ("data-virtuoso-scroller", "true") ]
      [ Virt_list.rows_sig ~key:Tree.block_key ~cmp:String.compare
          ~mount:(Tree.block_row_sig ~library ~scope ~virtualize:true)
          ~initial_rows:48 ~estimate_size:(fun _ -> 32.)
          (* cljs virtuoso overscan 254px + increase-viewport-by
             254px ≈ 16 rows at the 32px estimate *)
          ~overscan:16 blocks_sig ]
  in
  (* if_ mounts only the live branch. Crossing 64 blocks after the
     region is already up (LongScroll's tree arrives after the shell)
     swaps the keyed prefix for the virtual list. *)
  let keyed_on = Logseq_el.own ctx (Signal.map not virt_on) in
  let list_el =
    box ~key:"bl-switch" ~display:`contents
      [ Lui_elements.if_ ~test:virt_on virt_list
      ; Lui_elements.if_ ~test:keyed_on keyed_list ]
  in
  (* cljs plain-block-list emits no .blocks-list-wrap on empty pages *)
  (column ~key:"page-blocks" ~style_class:"ls-page-blocks"
    ~min_height:60 ~margin_top:16 ~margin_left:(-20)
    ~data_attrs:[ ("style", "overflow:hidden") ]
    [ Ui_components.with_props
        [ Ui_components.Prop.position `relative ]
        (box ~key:"page-blocks-inner"
           ~style_class:"page-blocks-inner"
           ~data_attrs:
             (("data-cid", scope)
              :: (match puuid with
               | Some u -> [ ("data-pu", u) ]
               | None -> []))
        [ (* TODO(component): containerid is outside the data-*
             attribute vocabulary — stays a dom attr until the
             block-container contract moves *)
          box ~key:"blc" ~grow:1.
            ~data_attrs:
              (match puuid with
               | Some u -> [ ("data-containerid", u) ]
               | None -> [])
            [ Lui_elements.if_ ~test:nonempty list_el ]
        ; Add_button.el ?puuid ~scope ~library
            ~previous_blank:(reactive
              (fun (m : Model.t) collapse ->
                match m.Model.route_page with
                | Some page ->
                    Add_button.previous_blank ~scope page.Model.page_blocks collapse
                | None -> None)
              ms (S.collapse_sig ()))
            ~flags:(fun _ ->
              Logseq_el.own ctx
                (Signal.map
                   (fun (m : Model.t) ->
                     match m.Model.route_page with
                     | Some p when is_block_route p -> (
                         match p.Model.page_blocks with
                         | b :: _ -> (S.children_of b <> [], true)
                         | [] -> (false, true))
                     | Some p -> (p.Model.page_blocks <> [], false)
                     | None -> (false, false))
                   ms)) ()
        ])
    ]))

let title_row (m : Model.t) (page : Model.page) : t =
  title_ctx_row ~key:"page-title-row" page
    [ page_title_el m page; pagebar_slots_el page ]

(* reactive bodies mount a single node — display:contents keeps the segment
   transparent to .page-inner's grid so its children lay out like the
   direct rows the static build emitted *)
let top_view (m : Model.t) : t =
  match m.route_page with
  | None -> Logseq_el.nothing
  | Some page ->
      (match m.route with
       | Model.Block_zoom _ ->
           box ~key:"ptz" ~display:`contents
             (zoom_breadcrumbs page)
       | Model.Library ->
           box ~key:"ptl" ~display:`contents
             [ title_row m page; library_add_pages_button ]
       | _ ->
           if is_block_route page then
             (* cljs (when (and block? (not sidebar?)) breadcrumb) — a
                block page skips db-page-title, bidirectional properties
                and the tag chips entirely *)
             box ~key:"ptm" ~display:`contents
               (block_page_breadcrumb page)
           else
             box ~key:"ptm" ~display:`contents
               (breadcrumbs page
                @ [ title_row m page
                  ; (* cljs bidirectional-properties-area: sibling of the
                       blocks list inside .page-inner *)
                    Properties_area.bidi_area page ]
                @
                if page.page_is_library then [ library_add_pages_button ]
                else []))

let top_key (p : Model.page option) =
  match p with
  | Some p ->
      Some
        ( p.page_uuid, p.page_title, p.page_icon, Model.page_node_icon p, p.page_is_tag
        , p.page_is_property
        , p.page_is_library, p.page_db_collapsable, p.page_parents
        , p.page_journal_day, p.page_internal, p.page_built_in, p.page_add_object
        , p.page_tags, p.page_tag_idents, p.page_tag_uuids, p.page_tag_db_ids )
  | None -> None

let top_eq (a : Model.t) (b : Model.t) =
  a.route = b.route
  && a.editing_title = b.editing_title
  && top_key a.route_page = top_key b.route_page

let ref_flags (p : Model.page option) =
  match p with
  | Some p ->
      Some
        ( p.page_journal_day, p.page_is_tag, p.page_is_property
        , p.page_uuid )
  | None -> None

let same_page_route (a : Model.t) (b : Model.t) =
  a.route = b.route
  || match a.route, b.route, a.route_page, b.route_page with
     | Model.Page old_title, Model.Page new_title, Some old_page, Some new_page
       when old_title <> "Recycle" && new_title <> "Recycle" ->
         old_page.page_uuid <> None && old_page.page_uuid = new_page.page_uuid
     | _ -> false

(* Linked refs mount as soon as the page uuid exists. page_ref_count
   is a full index walk and must not gate the section or remount it
   when the count arrives. Unlinked stays on its own equality so that
   flag does not tear the linked rows down. *)
let linked_refs_eq (a : Model.t) (b : Model.t) =
  same_page_route a b && ref_flags a.route_page = ref_flags b.route_page

let unlinked_refs_eq (a : Model.t) (b : Model.t) =
  a.unlinked_exists = b.unlinked_exists
  && a.unlinked_open = b.unlinked_open
  && linked_refs_eq a b

let linked_refs_el (m : Model.t) : t =
  match m.route_page with
  | None -> Logseq_el.nothing
  | Some page -> (
      match page.Model.page_uuid with
      | None -> Logseq_el.nothing
      | Some uuid ->
          column ~key:"refs-wrap" ~gap:32 ~margin_left:4
            (* cljs page-inner: #today-queries, then Scheduled and Deadline,
               then the linked refs section *)
            ((if is_today_page m page then
                [ today_queries page
                ; Scheduled_deadlines.view page ]
              else [])
            @ [ box ~key:"lrefs"
                  [ references_view ~page_uuid:uuid ~has_refs:true () ] ]))

let unlinked_refs_el (m : Model.t) : t =
  match m.route_page with
  | None -> Logseq_el.nothing
  | Some page ->
      (* cljs when-not class-page?/property-page? — the unlinked
         section is omitted entirely on node pages *)
      if page.page_is_tag || page.page_is_property then Logseq_el.nothing
      else box ~key:"urefs" ~margin_left:4 ~margin_top:30 [ unlinked_references_view m ]

(* Class and property objects share the same panel spacing in every container. *)
let object_tabs_el ?(view = Views_view.view) ~key_prefix (page : Model.page) : t =
  match page.Model.page_uuid with
  | None -> Logseq_el.nothing
  | Some uuid ->
      let kind =
        if page.Model.page_is_tag then Views_state.KTagPage uuid
        else Views_state.KPropertyPage uuid
      in
      column ~key:(key_prefix ^ "-" ^ uuid) ~style_class:"page-tabs" ~min_width:0
        [ column ~style_class:"ui__tabs-content" ~margin_top:8 ~min_width:0
            [ box ~margin_left:4 ~min_width:0
                [ view ~kind ~owner:(Wire.Uuid uuid) ] ] ]

let page_tabs_el (m : Model.t) : t =
  match m.Model.route_page with
  | Some page when page.Model.page_is_tag || page.Model.page_is_property ->
      object_tabs_el ~view:(Views_view.route_view ~virtualize:false) ~key_prefix:"ptabs" page
  | _ -> Logseq_el.nothing

(* cljs page.cljs recycled? branch — soft-delete keeps the route and
   replaces the outliner with :page/moved-to-recycle *)
let recycled_page_view () =
  column ~key:"page-recycled" ~style_class:"page cp__page-inner-wrap" ~grow:1.
    ~padding_horizontal:8
    [ column ~key:"page-inner" ~gap:32 ~margin_bottom:64
        [ box ~key:"moved" ~opacity:0.75
            [ paragraph ~key:"moved-t" ~margin:0
                ~value:(I18n.t "page/moved-to-recycle") [] ] ] ]

let page_view_live (ms : Model.t Signal.signal) : t =
 Lui_elements.custom (fun ctx parent ->
  let m0 = Signal.get ms in
  let outline = Outline_viewport_state.ensure ctx ms in
  let scope = scope_of_route m0.route in
  let library = m0.route = Model.Library ||
    (match m0.route_page with Some page -> page.page_is_library | None -> false) in
  let header ~source:_ =
    Ui_components.with_props [Ui_components.Prop.padding_bottom 48]
    (column ~key:"page-heading" ~gap:32
      [ reactive ~equal:top_eq top_view ms
      ; reactive
          ~equal:(fun (a : Model.t) (b : Model.t) ->
            let key model = Option.map (fun page ->
              page.Model.page_uuid, page.page_is_tag, page.page_is_property) model.Model.route_page in
            key a = key b)
          page_tabs_el ms ])
  in
  let footer ~source ~body_spacing:_ ~spacing : t =
   Lui_elements.scoped (fun context ->
    let section = Signal.get source in
    let flags = Signal.own_signal context.Lui_ui.ui_scope
        (Signal.map (fun section ->
          let page = section.Outliner_projection.page in
          if is_block_route page then
            (match page.page_blocks with block :: _ -> S.children_of block <> [], true | [] -> false, true)
          else page.page_blocks <> [], false) source) in
    (column ~key:"page-footer"
      [ Ui_components.with_props [Ui_components.Prop.padding_bottom 64]
        (column ~key:"page-add" ~margin_left:(-20)
          ~style_class:"page-blocks-inner"
          ~data_attrs:(("data-cid", scope) ::
            (match section.page.page_uuid with Some uuid -> ["data-pu", uuid] | None -> []))
          [ Ui_parts.int_prop Lui_protocol.MinHeight
              ~value:(reactive (fun section ->
                if section.Outliner_projection.page.page_blocks = [] then 60 else 0) source)
              (column ~key:"page-blocks-minimum" ~style_class:"ls-page-blocks"
              [ Add_button.el ?puuid:section.page.page_uuid ~scope ~library
              ~previous_blank:(reactive (fun section collapse ->
                Add_button.previous_blank ~scope section.Outliner_projection.page.page_blocks collapse)
                source (S.collapse_sig ()))
              ~flags:(fun _ -> flags) () ])
          ; (match spacing with
             | None -> Logseq_el.nothing
             | Some spacing ->
                 Ui_parts.int_prop Lui_protocol.HeightValue
                   ~value:(reactive (fun value -> int_of_float (Float.ceil value)) spacing)
                   (box ~key:"page-blocks-minimum-spacer" ~min_height:0 [])) ])
      ; reactive ~equal:linked_refs_eq linked_refs_el ms
      ; reactive ~equal:unlinked_refs_eq unlinked_refs_el ms ]))
  in
  Lui_elements.mount ctx ?parent (Ui_parts.class_signal ms page_cls
    (column ~key:"page" ~min_width:0 ~padding_horizontal:8
      ~data_attrs:(reactive wrap_attrs_of ms)
      [ Flat_outliner.view ~state:outline ~library ~header
          ~section_minimum_height:(60. -. 28.) ~section_blocks_only:true ~footer ()
      ; Selection_bar.view ~model:ms () ])))

let page_view_ms (ms : Model.t Signal.signal) : t =
  reactive
    ~equal:(fun (a : Model.t) (b : Model.t) ->
      let recycled = function
        | Some (p : Model.page) -> p.page_recycled
        | None -> false
      in
      recycled a.route_page = recycled b.route_page
      && page_key a.route_page = page_key b.route_page)
    (fun (m : Model.t) ->
      match m.route_page with
      | Some p when p.page_recycled -> recycled_page_view ()
      | _ -> page_view_live ms)
    ms

(* the route-root dynamic segment — page routes keep the region mounted
   across data publishes (the keyed/reactive segments inside repaint
   themselves); diagnostic routes retain their local paste/copy state
   independently of graph data and shell menus *)
let region (ms : Model.t Signal.signal) : t =
  reactive
    ~equal:(fun (a : Model.t) (b : Model.t) ->
      if a.route=Model.Bug_report || a.route=Model.Bug_report_clipboard then
        a.phase=b.phase && a.route=b.route
      else
      let shell =
        a.phase = b.phase
        && same_page_route a b
        && a.page_missing = b.page_missing
        && page_key a.route_page = page_key b.route_page
      in
      if page_route a.route && page_route b.route then
          shell
          &&
          (match a.route, b.route with
           | (Model.Journals | Model.Home), (Model.Journals | Model.Home) ->
               (* Keyed day rows reconcile reloads and pagination without
                  retiring the surviving days' query expansion state. *)
               (a.journals = []) = (b.journals = [])
           | _ -> true)
        else
          shell
          && a.data_gen = b.data_gen
          && a.editing_title = b.editing_title
          && a.unlinked_open = b.unlinked_open)
    (fun (m : Model.t) ->
      match m.phase, m.route with
      | Model.Failed message, _ ->
          column ~key:"boot-failed" ~style_class:"page"
            ~data_attrs:[ ("role", "alert") ]
            [ text ~key:"boot-failed-message" ~value:message [] ]
      | Model.Ready, (Model.Journals | Model.Home) ->
          (* cljs container.cljs: journals render inside a plain
             route-root div *)
          box ~key:"journals-root"
            [ journals_view_ms ms; Selection_bar.view ~model:ms () ]
      | Model.Ready, Model.Not_found n -> not_found_view n
      | Model.Ready, Model.All_pages ->
          (* cljs all_pages.cljs renders .ls-all-pages inside the page
             wrapper — the objects view mounts declaratively here *)
          column ~key:"graphs-view" ~style_class:"ls-all-pages" ~grow:1.
            [ Views_view.route_view ~virtualize:true ~kind:Views_state.KAllPages
                ~owner:(Wire.String "$$$views") ]
      | Model.Ready, Model.All_graphs -> Graphs_view.view ms
      | Model.Ready, Model.Page "Recycle" ->
          (* cljs .page: px-2 like a regular page root *)
          column ~key:"recycle-page" ~gap:32 ~padding_horizontal:8
            [ top_view m; box ~margin_top:(-20) [Recycle.view ms] ]
      | Model.Ready, Model.Settings -> Settings_page.view ms
      | Model.Ready, Model.Plugins ->
          (* cljs plugins/plugins-page — reuse dialog body as full page *)
          column ~key:"plugins-route" ~grow:1. ~padding:16
            [ Plugins_view.body ms ]
      | Model.Ready, Model.Plugin_page id -> (
          match !webview_view_hook with
          | Some view ->
              column ~key:"webview-plugin-route" ~grow:1. ~min_height:0
                [ view ~id ]
          | None -> column ~key:"webview-plugin-route" [])
      | Model.Ready, Model.Login ->
          (* cljs login/page wraps page-impl in pt-10 *)
          (Ui_components.with_props
             [ Ui_components.Prop.padding_top 40 ]
             (column ~key:"login-route" ~grow:1.
                ~main:`center ~cross:`center
                [ Login_view.body ms ]))
      | Model.Ready, Model.File path -> File_view.view ~path ms
      | Model.Ready, Model.Import -> Importer.view ()
      | Model.Ready, Model.Bug_report -> Bug_report.view ()
      | Model.Ready, Model.Bug_report_clipboard -> Bug_report.inspector ()
      | Model.Ready, _ -> (
          match m.route_page, m.page_missing with
          | Some _, _ -> page_view_ms ms
          | None, true ->
              (* cljs page-aux: missing page/block renders inline
                 (t :page/not-found) inside the content wrap *)
              box ~key:"pg-missing" ~opacity:0.75
                [ paragraph ~key:"pgm-t" ~margin:0
                 ~foreground:"var(--lx-gray-12, var(--ls-primary-text-color, hsl(var(--foreground))))" ~font_size:"16px" ~line_height:"24px"
                    ~value:(I18n.t "page/not-found") [] ]
          | None, false -> empty_state ())
      | _ -> empty_state ())
    ms
