(* Flashcards modal view — #cards-modal > selector row + card list.
   Mirrors cljs fsrs.cljs :div#cards-modal markup. *)

open Lui_elements

let t_ = I18n.t

let opt_row st i label =
  Ui_components.dropdown_menu_item ~key:("opt-" ^ string_of_int i) ~text:label
    ~selection_placement:`leading ~min_height:32
    ~selected:(reactive (fun sel -> sel = i) (Signal.value st.Cards_state.sel))
    ~on_press:(fun _ -> Cards_state.select_deck st i)
    []

(* the deck picker is a select trigger + anchored dropdown_menu —
   mounted = presented on every host; on_dismiss covers outside-tap *)
let opts_box st =
 Lui_elements.scoped (fun ctx ->
  (reactive
    (fun (opts_open, decks) ->
      if not opts_open then spacer ~key:"opts-closed" []
      else
        let options =
          opt_row st (-1) (t_ "flashcard/all-cards")
          :: List.filter_map
               (fun (i, d) ->
                 if String.trim d.Cards_state.deck_label = "" then None
                 else Some (opt_row st i d.Cards_state.deck_label))
               (List.mapi (fun i deck -> i, deck) decks)
        in
        dropdown_menu_view (Ui_components.dropdown_menu ~key:"opts" ~target:(Menu_anchor {side=`below; align=`start; offset=0.})
          ~on_dismiss:(fun _ -> Cards_state.close_opts st)
          options))
    (Logseq_el.own ctx
       (Signal.map2 (fun a b -> (a, b))
          (Signal.value st.Cards_state.opts_open)
          (Signal.value st.Cards_state.decks)))))

let selected_label sel decks =
  if sel < 0 then t_ "flashcard/all-cards"
  else
    match List.nth_opt decks sel with
    | Some d when String.trim d.Cards_state.deck_label <> "" -> d.Cards_state.deck_label
    | _ -> t_ "flashcard/select-cards"

let selector_row st =
  (* cljs header row: flex flex-row items-center gap-2 — the fixed 32px
     height keeps the select, + button and n/N text on one center line *)
  row ~key:"sel-row" ~style_class:"ls-row ls-gap" ~cross:`center
    ~height:32 ~gap:8
    [ Ui_components.with_props
        [ Ui_components.Prop.position `relative ]
        (box ~key:"combo" ~style_class:"ls-cards-select"
           ~display:`inline_flex
        [ (* cljs shui/select-trigger: the select kind already renders
             role=combobox + its own ::after chevron on web and a native
             picker on the native host — no icon child needed *)
          select ~key:"selv" ~style_class:"ls-cards-select-value"
            ~width:256 ~height:32 ~padding_horizontal:8 ~padding_vertical:0
            ~style:(Slot_style.typography ~font_size:"0.875rem" ~line_height:"1.25rem" ())
            ~text:(reactive selected_label
                     (Signal.value st.Cards_state.sel)
                     (Signal.value st.Cards_state.decks))
            ~on_press:(fun _ -> Cards_state.toggle_opts st)
            []
        ; opts_box st ])
    ; Ui_components.with_props
        [ Ui_components.Prop.cursor `pointer ]
        (Ui_components.icon_button ~key:"add" ~accessibility_identifier:"ls-cards-add"
           ~variant:`ghost ~size:`sm ~style_class:"ls-icon-btn"
           ~padding_horizontal:4
           ~foreground:"hsl(var(--muted-foreground))"
           ~tooltip:(t_ "flashcard/add-query")
           ~label:(t_ "flashcard/add-query")
           ~icon:(`app "plus")
           ~on_press:(fun _ -> Cards_state.add_cards_block st)
           [])
    ; Ui_components.with_props [Ui_components.Prop.opacity 0.5]
        (text ~key:"prog" ~style_class:"ls-desc ls-nowrap"
        ~white_space:`nowrap ~font_size:"0.875rem" ~line_height:"1.25rem"
        ~value:(reactive
                  (fun (pos : int) (cards : int list) ->
                    let n = List.length cards in
                    let cur = if n = 0 then 0 else min (pos + 1) n in
                    Printf.sprintf "%d/%d" cur n)
                  (Signal.value st.Cards_state.pos)
                  (Signal.value st.Cards_state.cards))
        [])
    ]

let ratings =
  [ ("again", "flashcard.rating/again", "1", "var(--rx-red-10)")
  ; ("hard", "flashcard.rating/hard", "2", "var(--rx-purple-10)")
  ; ("good", "flashcard.rating/good", "3", "hsl(200 97% 37%)")
  ; ("easy", "flashcard.rating/easy", "4", "var(--rx-green-10)")
  ]

let action_button ~key ~id ~label ~shortcut ~color ?disabled_signal on_press =
  Lui_elements.scoped (fun ctx ->
    let viewport = Ui_services.viewport_width_signal
        ~scheduler:ctx.Lui_ui.ui_scheduler ~scope:ctx.ui_scope in
    let tint percent =
      Printf.sprintf "color-mix(in srgb, %s %d%%, transparent)" color percent in
    Ui_components.with_props [Ui_components.Prop.opacity 0.9; Ui_components.Prop.hover_opacity 1.]
      (Ui_components.button ~text:"" ~key ~accessibility_identifier:id
         ~style_class:id ~variant:`outline ~size:`sm
         ~padding_horizontal:8 ~padding_vertical:4
         ~background:(tint 5) ~border_color:color
         ~foreground:Ui_theme.application_foreground
         ~style:(Slot_style.make ~hover_background:(tint 10)
                  ~hover_foreground:Ui_theme.application_foreground ())
         ~label ?disabled_signal ~tooltip:(I18n.t1 "flashcard/shortcut-tooltip" shortcut)
         ~on_press [ row ~cross:`center ~gap:4
           [ text ~value:label []
           ; if_ ~test:(reactive (fun width -> width >= 640.) viewport)
               (Ui_components.keycap ~key:"shortcut" ~boxed:true ~glow:false
                  ~min_slot:16 ~value:shortcut)
           ] ]))

let rating_btn st i (rating, label_key, shortcut, color) =
  let id = "card-" ^ rating in
  row ~key:id ~cross:`center ~gap:8
    [ action_button ~key:"rate" ~id ~label:(t_ label_key) ~shortcut ~color
        ~disabled_signal:(Signal.value st.Cards_state.grading)
        (fun _ -> Cards_state.rate st rating)
    ; Ui_components.with_props [Ui_components.Prop.opacity 0.5]
        (text ~key:"due" ~style_class:"ls-desc" ~font_size:"0.875rem"
           ~value:(reactive
                     (fun (ls : string list) ->
                       Option.value (List.nth_opt ls i) ~default:"")
                     (Signal.value st.Cards_state.due_labels))
           [])
    ]

(* the ⓘ descriptions popup — cljs rating-desc popup *)
let info_btn st =
  Lui_elements.scoped (fun _ ->
  (box ~key:"info-wrap"
     [ Ui_components.icon_button ~key:"info" ~variant:`ghost ~size:`sm
         ~padding_horizontal:0 ~height:16
         ~foreground:"var(--ls-secondary-text-color, hsl(var(--muted-foreground)))"
         ~icon:(`app "info-circle") ~label:"rating info"
         ~on_press:(fun _ -> Cards_state.toggle_info st)
         []
     ; reactive
         (fun open_ ->
           if not open_ then spacer ~key:"i-closed" []
           else
             Ui_components.popover_card ~key:"i-opts" ~anchor:`below
               ~anchor_alignment:`start
               ~on_dismiss:(fun _ -> Cards_state.close_info st)
               (List.map
                  (fun (_, label_key, _, _) ->
                    let desc_key = label_key ^ "-desc" in
                    column ~key:("info-" ^ label_key) ~padding:16
                      [ text ~font_weight:500
                          ~value:(t_ label_key) []
                      ; text ~value:(t_ desc_key) [] ])
                  ratings))
         (Signal.value st.Cards_state.info_open)
     ]))

let rating_buttons st =
  row ~key:"ratings" ~style_class:"ls-ratings" ~grow:1. ~min_width:0
    ~main:`center ~cross:`center ~gap:32 ~flex_wrap:`wrap
    (List.mapi (rating_btn st) ratings @ [ info_btn st ])

(* cljs phase-locked option map: :init/:show-cloze hide children,
   :show-answer shows them (plus ignore-block-collapsed? — Decode drops
   collapsed flags so LUI children are already expanded) *)
let rec card_view st b phase =
  let cloze = Cards_state.has_cloze b.Model.block_title in
  let np = Cards_state.next_phase cloze phase in
  let b' =
    if phase = "show-answer" then b
    else { b with Model.block_children = [] }
  in
  (* Let the card body scroll independently of the review actions. *)
  column ~key:"card-cur" ~grow:1. ~style_class:"ls-card content" ~min_height:0
    [ scroll ~key:"scroll" ~orientation:`vertical ~grow:1.
        ~min_height:0 ~style_class:"ls-card-scroll"
        [ (* scroll lays its children out in a single grid cell — the
             crumbs row and the card must sit in ONE column or they
             render on top of each other *)
          column ~key:"sc-body"
            [ reactive
                (fun crumbs ->
                  match crumbs with
                  | [] -> spacer ~key:"bc-none" []
                  | crumbs ->
                      let segments = List.map (fun (uuid, title) ->
                          uuid, title, Page.page_hash uuid) crumbs in
                      Ui_components.with_props
                        [ Ui_components.Prop.opacity 0.7
                        ; Ui_components.Prop.font_size "0.875rem"
                        ; Ui_components.Prop.line_height "1.25rem" ]
                        (row ~key:"bc" ~style_class:"ls-card-bc"
                           ~margin_bottom:16 ~margin_left:8
                           (Page.breadcrumb_row ~padding_vertical:0 segments)))
                (Signal.value st.Cards_state.crumbs)
            ; (* remount per card+phase so clozes take the right initial
                 revealed state (cloze_reveal_all is read at mount) *)
              keyed_card st b'
            ]
        ]
    ; Ui_components.with_props [Ui_components.Prop.padding_bottom 8]
        (row ~key:"actions" ~style_class:"ls-card-actions"
           ~margin_top:32 ~cross:`start ~shrink:0.
           [ if np = "show-cloze" || np = "show-answer" then
               let label = if np = "show-answer" then t_ "flashcard.review/show-answers"
                 else t_ "flashcard.review/show-clozes" in
               action_button ~key:"answers" ~id:"card-answers" ~label ~shortcut:"S"
                 ~color:"hsl(var(--primary))" (fun _ -> Cards_state.advance_phase st)
             else rating_buttons st ])
    ]

(* the card subtree keyed on (eid, phase) — a fresh mount re-reads
   Render_inline.cloze_reveal_all for the new phase *)
and keyed_card st b : t =
 Lui_elements.scoped (fun ctx ->
  let item_sig =
    Logseq_el.own ctx
      (Signal.map (fun ph -> [ (b, ph) ]) (Signal.value st.Cards_state.phase))
  in
  (Lui_elements.keyed ~source:item_sig
    ~key:(fun (bb, ph) ->
      Printf.sprintf "%d-%s"
        (Option.value bb.Model.block_db_id ~default:0)
        ph)
    ~cmp:String.compare
    ~mount:(fun item_sig ->
      Tree.block_row ~scope:"cards" ~editable:false ~library:false
        (fst (Signal.get item_sig)))))

let practice_again_btn st =
  row ~key:"btns" ~margin_top:16
    [ Ui_components.button ~key:"again" ~variant:`outline ~size:`sm
        ~style:(Slot_style.make
          ~hover_background:"var(--lx-gray-02, var(--rx-gray-02))"
          ~hover_foreground:"var(--lx-gray-12, var(--rx-gray-12))" ())
        ~accessibility_identifier:"card-practice-again"
        ~text:(t_ "flashcard.review/practice-again")
        ~on_press:(fun _ -> Cards_state.practice_again st)
        [] ]

(* A rejected deck/card fetch gets its own state with a retry — the
   same empty-looking body must not serve loading, empty, and failure. *)
let status_column ~key ~min_height children =
  column ~key ~style_class:"ls-card content ls-ml" ~margin_left:8
    ~min_height:min_height children

let loading_body () =
  status_column ~key:"loading"
    ~min_height:(int_of_float (0.6 *. Ui_services.dom_viewport_height ()))
    [ paragraph ~key:"d" ~foreground:"hsl(var(--muted-foreground))"
        ~value:(t_ "ui/loading") [] ]

let failed_body st =
  status_column ~key:"failed"
    ~min_height:(int_of_float (0.6 *. Ui_services.dom_viewport_height ()))
    [ heading ~key:"h" ~level:`h2 ~font_size:"1rem" ~font_weight:500
        ~value:(t_ "flashcard/load-error") []
    ; box ~key:"btns" ~margin_top:16
        [ Ui_components.button ~key:"retry" ~variant:`outline ~size:`sm
            ~accessibility_identifier:"card-retry"
            ~text:(t_ "ui/retry")
            ~on_press:(fun _ -> Cards_state.reload st) [] ] ]

let cards_body st =
 Lui_elements.scoped (fun ctx ->
  (* each map level owns its upstream subscription on the shared cells *)
  let cp_sig =
    Logseq_el.own ctx
      (Signal.map2 (fun a b -> (a, b))
         (Signal.value st.Cards_state.cards)
         (Signal.value st.Cards_state.pos))
  in
  let all_sig =
    Logseq_el.own ctx (Signal.value st.Cards_state.all_cards)
  in
  let loading_sig =
    Logseq_el.own ctx (Signal.value st.Cards_state.loading)
  in
  let failed_sig =
    Logseq_el.own ctx (Signal.value st.Cards_state.failed)
  in
  (reactive
    (fun (cards, pos, phase, cur, all, loading, failed) ->
      if failed then failed_body st
      else if loading then loading_body ()
      else
      match List.nth_opt cards pos, cur with
      | Some _, Some b ->
          column ~key:"cards" ~style_class:"ls-cards-col" ~grow:1. ~min_height:0
            [ card_view st b phase ]
      | Some _, None -> spacer ~key:"loading" []
      | None, _ ->
          (* cljs: (empty? block-ids) -> no-due (or create-a-card when the
             scope has no cards at all); a consumed list -> finished *)
          if List.length cards = 0 && all = [] then
            column ~key:"empty" ~style_class:"ls-card content ls-ml"
              ~margin_left:8
              ~min_height:(int_of_float (0.6 *. Ui_services.dom_viewport_height ()))
              [ heading ~key:"h" ~level:`h2 ~font_size:"1rem" ~font_weight:500
                  ~value:(t_ "flashcard.empty/title") []
              ; paragraph ~key:"d"
                  ~value:(I18n.t1 "flashcard.empty/desc" "#Card")
                  [] ]
          else if List.length cards = 0 then
            column ~key:"nodue" ~style_class:"ls-card content ls-ml"
              ~margin_left:8
              ~min_height:(int_of_float (0.6 *. Ui_services.dom_viewport_height ()))
              [ heading ~key:"h" ~level:`h2 ~font_size:"1rem" ~font_weight:500
                  ~value:(t_ "flashcard.empty/no-due-title") []
              ; paragraph ~key:"d"
                  ~value:(t_ "flashcard.empty/no-due-desc") []
              ; practice_again_btn st ]
          else
            column ~key:"fin" ~style_class:"ls-card content ls-ml"
              ~margin_left:8
              ~min_height:(int_of_float (0.6 *. Ui_services.dom_viewport_height ()))
              [ paragraph ~key:"d"
                  ~value:(t_ "flashcard.review/finished") []
              ; if all = [] then Logseq_el.nothing else practice_again_btn st ])
    (Logseq_el.own ctx
       (Signal.map2
          (fun (a, b) (phase, cur, all, loading, failed) ->
             (a, b, phase, cur, all, loading, failed))
          cp_sig
          (Logseq_el.own ctx
             (Signal.map2
                (fun (a, b) (c, d, e) -> (a, b, c, d, e))
                (Logseq_el.own ctx
                   (Signal.map2 (fun x y -> (x, y))
                      (Signal.value st.Cards_state.phase)
                      (Signal.value st.Cards_state.cur)))
                (Logseq_el.own ctx
                   (Signal.map2 (fun (x, y) f -> (x, y, f))
                      (Signal.map2 (fun x y -> (x, y)) all_sig loading_sig)
                      failed_sig))))))))

(* cljs :modal/show-cards -> shui/dialog-open! {:id :srs :label
   :flashcards__cp} — scrim and dialog content are SIBLINGS here, like
   cmdk: the native backend hoists each fillsOverlay element into the
   window overlay layer, and a nested content would render inside its
   parent's overlay copy instead of being its own layer. The shared
   parent is a plain box — fragment can't be returned from a reactive
   branch (it has no parent to mount into). *)
let modal st : t =
 Lui_elements.scoped (fun context ->
  let viewport = Ui_services.viewport_height_signal
      ~scheduler:context.Lui_ui.ui_scheduler ~scope:context.ui_scope in
  (* cp__overlay-layer/cp__dialog-shell are inert on web; on the
     native host the
     registered class dictionary makes the shell a window-sized layer
     and centers the content by flex alignment. On web the dialog kind
     portals itself out — the shell mounts empty there. *)
  (box ~key:"cards-shell" ~style_class:"cp__overlay-layer cp__dialog-shell"
    [ (* Flashcards use the standard card below the desktop breakpoint. *)
      Ui_components.dialog ~key:"cards-dlg" ~style_class:"ls-dialog-flashcards"
        ~width:(fun viewport -> if viewport >= 820. then Float.max 800. (Float.min 980. (viewport *. 0.85)) else Ui_components.dialog_width viewport)
        ~padding:24 ~padding_horizontal:20 ~padding_bottom:16
        ~on_dismiss:(fun _ -> Cards_state.close st)
        [ (* no ~grow on the main column — the dialog hugs its
             content height instead of filling the window *)
          column ~key:"cards-main"
            [ Ui_parts.int_prop Lui_protocol.HeightValue
                ~value:(reactive (fun height -> min 1024 (int_of_float (height *. 0.7))) viewport)
              (column ~key:"cards-modal" ~max_height:1024 ~min_height:0
                ~accessibility_identifier:"cards-modal"
                ~style_class:"ls-cards-stack" ~grow:1. ~gap:32
                [ if_ ~test:(reactive not (Signal.value st.Cards_state.loading))
                    (selector_row st)
                ; cards_body st ]) ]
        ; Ui_components.dialog_close ~key:"cards-close"
            ~label:(t_ "ui/close")
            ~on_press:(fun _ -> Cards_state.close st)
        ]
      |> Ui_components.with_props
        [ Ui_components.Prop.accessibility_label (t_ "nav/flashcards") ]
    ]))

let render (ms : Model.t Signal.signal) : t =
  let st = Cards_state.init ms in
  reactive
    (fun open_ -> if open_ then modal st else Logseq_el.nothing)
    (Signal.value st.Cards_state.open_)
