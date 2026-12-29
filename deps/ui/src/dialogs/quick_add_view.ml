(* .ls-quick-add — quick-add dialog body (components/quick_add.cljs): the
   built-in "Quick add" page's blocks rendered editable in container
   "quick-add", plus the "Add to today" submit button. *)

open Lui_elements

module U = I18n

let capture_inset = 20

let destination ctx ms graph ~set_busy =
  let opened = Signal.state ctx.Lui_ui.ui_scheduler false in
  let toggle active =
    if not active then Runtime.signal_set opened false
    else ignore (Graphs_ops.refresh ~notify:false ()
      |> Js.Promise.then_ (fun _ ->
        Runtime.signal_set opened true;
        Js.Promise.resolve ()))
  in
  let menu (model : Model.t) =
    Ui_components.menu_card ~key:"qa-graphs" ~anchor:`below ~anchor_alignment:`end_
      ~max_height:156 ~on_dismiss:(fun _ -> toggle false)
      (List.map (fun repo ->
         Ui_components.dropdown_menu_item ~key:repo ~text:(Graphs_ops.short_name repo)
           ~selected:(model.repo = Some repo) ~selection_placement:`leading
           ~padding_horizontal:8 ~padding_vertical:5 ~min_height:30 ~corner_radius:4
           ~on_press:(fun _ -> toggle false; Boot.switch_capture ~set_busy repo) [])
         model.repos)
  in
  let glyph name = icon ~name:(`app name) ~width:14 ~height:14
      ~foreground:"hsl(var(--muted-foreground))" [] in
  box ~key:"qa-destination"
    [ Ui_components.button ~text:"" ~accessibility_identifier:"quick-add-graph"
        ~variant:`ghost ~label:(U.t "graph.switch/select-prompt")
        ~data_attrs:(reactive (fun active -> [("aria-haspopup", "menu");
          ("aria-expanded", string_of_bool active)]) (Signal.value opened))
        ~height:28 ~padding_horizontal:9 ~corner_radius:6
        ~background:"var(--lx-gray-03, hsl(var(--muted)))"
        ~on_press:(fun _ -> toggle (not (Runtime.signal_get opened)))
        [row ~gap:6 ~cross:`center [glyph "database"; graph; glyph "chevron-down"]]
    ; reactive (fun active model -> if active then menu model else spacer [])
        (Signal.value opened) ms ]

let body ?(in_window = false) (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  Quick_add_state.ensure ctx;
  Editor_state.ensure ctx;
  Editor_state.bind_edit_markup ctx.ui_scope (Quick_add_state.signal ());
  let focus_last_block () =
    match List.rev (Quick_add_state.value ()).Quick_add_state.blocks with
    | last :: _ ->
        Option.iter
          (fun uuid ->
            let caret = String.length (String.trim last.Model.block_title) in
            Editor_actions.focus_or_enter_edit ~scope:"quick-add" uuid caret)
          last.Model.block_uuid
    | [] -> ()
  in
  let focus () = ignore (Ui_effect.timeout ~scope:ctx.Lui_ui.ui_scope 0 focus_last_block) in
  let switching = Signal.state ctx.ui_scheduler false in
  let set_busy busy =
    if Ui_effect.alive ctx.ui_scope then begin
      Runtime.signal_set switching busy;
      if not busy then focus ()
    end
  in
  focus ();
  let unregister =
    Editor_state.register_block_source ~scope:"quick-add" ~kind:Editor_state.Outliner
      ~publish_blocks:(fun blocks ->
        Quick_add_state.set (fun state -> { state with blocks }))
      (fun () -> (Quick_add_state.value ()).blocks)
  in
  Signal.on_dispose ctx.Lui_ui.ui_scope unregister;
  let blocks_sig =
    Signal.map
      (fun (s : Quick_add_state.t) -> s.Quick_add_state.blocks)
      (Quick_add_state.signal ())
  in
  let graph =
    Ui_components.with_props
      [Ui_components.Prop.overflow `hidden; Ui_components.Prop.text_overflow `ellipsis]
      (text ~key:"qa-graph" ~foreground:"hsl(var(--muted-foreground))"
         ~font_size:"0.8125rem" ~max_width:240 ~white_space:`nowrap
         ~value:(reactive (fun (m : Model.t) ->
           Option.fold ~none:"" ~some:Graphs_ops.short_name m.repo) ms) [])
  in
  let title =
    text ~key:"qa-t" ~style_class:"ls-qa-title" ~font_weight:500
      ?foreground:(if in_window then
        Some "var(--lx-gray-11, hsl(var(--muted-foreground)))" else None)
      ~value:(U.t "editor.quick-add/title") []
  in
  let header =
    if in_window then
      row ~key:"qa-head" ~height:48 ~min_height:48 ~padding_horizontal:capture_inset
        ~main:`space_between ~cross:`center ~gap:16
        ~data_attrs:[("data-window-titlebar", "true")]
        [ title
        ; row ~gap:12 ~cross:`center
            [ destination ctx ms graph ~set_busy
            ; Ui_components.with_props
                [ Ui_components.Prop.focus_shadow "none"
                ; Ui_components.Prop.focus_within_background "var(--lx-gray-04, hsl(var(--muted)))" ]
                (Ui_components.icon_button ~key:"qa-close" ~variant:`ghost ~size:`icon
                   ~width:28 ~height:28 ~icon:(`app "x") ~label:(U.t "ui/close")
                   ~on_press:(fun _ -> Dialogs_state.close_named "quick-add") []) ] ]
    else
      row ~key:"qa-head" ~style_class:"ls-qa-head"
        ~main:`space_between ~cross:`center ~gap:16
        ~data_attrs:[("style", "border-bottom:1px solid hsl(var(--border));padding-bottom:0.75rem")]
        [title; graph]
  in
  let editor =
    box ~key:"qa-c" ~style_class:"ls-qa-content"
          ~data_attrs:(if in_window then [] else [("style", "margin-left:-1.5rem")])
          ~accessibility_identifier:"quick-add"
          [ column ~key:"qa-list" ~style_class:"page-blocks-inner"
              ~data_attrs:[("data-cid", "quick-add")]
              [ keyed ~source:blocks_sig ~key:Tree.block_key ~cmp:String.compare
                  ~mount:(Tree.block_row_sig ~scope:"quick-add")
              ; reactive ~equal:(fun a b -> a.Quick_add_state.page_uuid = b.page_uuid)
                  (fun (state : Quick_add_state.t) ->
                    Add_button.el ~scope:"quick-add" ?puuid:state.page_uuid
                      ~previous_blank:(reactive (Add_button.previous_blank ~scope:"quick-add")
                        blocks_sig (Editor_state.collapse_sig ()))
                      ~flags:(fun ctx -> Logseq_el.own ctx
                        (Signal.map (fun blocks -> blocks <> [], false) blocks_sig)) ())
                  (Quick_add_state.signal ()) ] ]
  in
  let editor =
    if in_window then
      Ui_components.with_props [Ui_components.Prop.padding_left 4; Ui_components.Prop.padding_right capture_inset]
        (scroll ~key:"qa-scroll" ~grow:1. ~min_height:0
           ~orientation:`vertical ~padding_vertical:9 [editor])
    else editor
  in
  let footer =
    row ~key:"qa-btns" ~style_class:"ls-qa-btns" ~main:`end_ ~cross:`center
      ?height:(if in_window then Some 48 else None)
      ?min_height:(if in_window then Some 48 else None)
      ?padding_horizontal:(if in_window then Some capture_inset else None)
      ?background:(if in_window then Some "var(--lx-gray-02, hsl(var(--muted)))" else None)
          [ let shortcut =
              if Platform.desktop then [] else
              match Keymap_data.bindings "editor/quick-add" with
              | binding :: _ ->
                  [ Ui_components.shortcut_keycaps ~key:"qa-shortcut" ~style:`separate ~on_primary:true
                      (String.split_on_char ' ' binding |> List.concat_map Keymap_record.keycaps) ]
              | [] -> []
            in
            let tooltip =
              if Platform.desktop && Keymap_data.quick_capture_enabled ()
                 && Keymap_data.bindings Keymap_data.quick_capture_id <> [] then
                ("data-tooltip", U.t "editor.quick-add/add-to-today")
                :: Keymap_data.tooltip_attrs Keymap_data.quick_capture_id
              else []
            in
            Ui_components.button ~key:"qa-add" ~accessibility_identifier:"quick-add-submit"
              ~variant:`primary ~size:`sm ~text:"" ~data_attrs:tooltip
              ~label:(U.t "editor.quick-add/add-to-today")
              ~on_press:(fun _ -> Editor_actions.quick_add_blocks_to_today ())
              [ row ~key:"qa-add-inner" ~gap:8 ~cross:`center
                  (shortcut @ [text ~value:(U.t "editor.quick-add/add-to-today") []]) ] ]
  in
  let divider key = box ~key ~height:1 ~min_height:1 ~background:"hsl(var(--border))" [] in
  let panel =
    column ~key:"qa-root" ~style_class:"ls-quick-add" ~cross:`stretch
      ~gap:(if in_window then 0 else 16) ~grow:1. ~min_width:384 ~min_height:0
      (if in_window then [header; divider "qa-header-rule"; editor; divider "qa-footer-rule"; footer]
       else [header; editor; footer])
  in
  if in_window then
    Ui_components.with_props [Ui_components.Prop.height_viewport 1.]
      (box ~key:"qa-window" ~inert:(reactive Fun.id (Signal.value switching)) [panel])
  else panel)
