(* .ls-quick-add — quick-add dialog body (components/quick_add.cljs): the
   built-in "Quick add" page's blocks rendered editable in container
   "quick-add", plus the "Add to today" submit button. *)

open Lui_elements

module U = I18n

let body ?(in_window = false) (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  Quick_add_state.ensure ctx;
  Editor_state.ensure ctx;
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
         ~font_size:"0.8125rem" ~max_width:310 ~white_space:`nowrap
         ~value:(reactive (fun (m : Model.t) ->
           Option.fold ~none:"" ~some:Graphs_ops.short_name m.repo) ms) [])
  in
  let title =
    text ~key:"qa-t" ~style_class:"ls-qa-title" ~font_weight:600
      ~value:(U.t "editor.quick-add/title") []
  in
  let header =
    row ~key:"qa-head" ~style_class:"ls-qa-head"
      ~main:`space_between ~cross:`center ~gap:16
      ~data_attrs:[("style", "border-bottom:1px solid hsl(var(--border));padding-bottom:0.75rem")]
      (if in_window then
        [ row ~gap:10 ~cross:`center
            [title; box ~padding_horizontal:8 ~padding_vertical:3 ~corner_radius:6
                ~background:"var(--lx-gray-03, hsl(var(--muted)))" [graph]]
        ; Ui_components.with_props
            [ Ui_components.Prop.focus_shadow "none"
            ; Ui_components.Prop.focus_within_background "hsl(var(--accent))" ]
            (Ui_components.icon_button ~key:"qa-close" ~variant:`ghost ~size:`icon
               ~width:28 ~height:28 ~icon:(`app "x") ~label:(U.t "ui/close")
               ~on_press:(fun _ -> Dialogs_state.close_named "quick-add") []) ]
      else [title; graph])
  in
  let editor =
    box ~key:"qa-c" ~style_class:"ls-qa-content"
          ~data_attrs:(if in_window then [] else [("style", "margin-left:-1.5rem")])
          (* cljs .page-blocks-inner[data-cid] marks the editable
             container region — carried as the a11y id until the
             imperative [data-cid] lookup migrates *)
          ~accessibility_identifier:"quick-add"
          [ reactive ~equal:( == )
              (fun blocks ->
                column ~key:"qa-list"
                  ~style_class:"page-blocks-inner"
                  (List.map (Tree.block_row ~scope:"quick-add") blocks
                   @ [ (* cljs quick_add page-blocks mounts
                          page-blocks-cp, which carries add-button *)
                       Add_button.el ~scope:"quick-add"
                         ~previous_blank:(reactive
                           (Add_button.previous_blank ~scope:"quick-add" blocks)
                           (Editor_state.collapse_sig ()))
                         ?puuid:
                           (Quick_add_state.value ()).Quick_add_state.page_uuid
                         ~flags:(fun ctx ->
                           Signal.constant ctx.Lui_ui.ui_scheduler
                             (blocks <> [], false)) ()
                     ]))
              blocks_sig ]
  in
  let editor =
    if in_window then scroll ~key:"qa-scroll" ~grow:1. ~min_height:0
      ~orientation:`vertical [editor]
    else editor
  in
  let node =
    column ~key:"qa-root" ~style_class:"ls-quick-add"
      ~padding:(if in_window then 16 else 0)
      ~gap:(if in_window then 10 else 16) ~grow:1. ~min_width:384
      [ header
      ; editor
      ; row ~key:"qa-btns" ~style_class:"ls-qa-btns"
          ~main:`end_
          [ let shortcut =
              match Keymap_data.bindings "editor/quick-add" with
              | binding :: _ ->
                  [ Ui_components.shortcut_keycaps ~key:"qa-shortcut" ~style:`separate ~on_primary:true
                      (String.split_on_char ' ' binding |> List.concat_map Keymap_record.keycaps) ]
              | [] -> []
            in
            Ui_components.button ~key:"qa-add" ~variant:`primary ~size:`sm ~text:""
              ~label:(U.t "editor.quick-add/add-to-today")
              ~on_press:(fun _ -> Editor_actions.quick_add_blocks_to_today ())
              [ row ~key:"qa-add-inner" ~gap:8 ~cross:`center
                  (shortcut @ [text ~value:(U.t "editor.quick-add/add-to-today") []]) ] ]

      ]
  in
  node)
