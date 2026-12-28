open Plugin_api
open Lui_elements

let overlay = Cards_view.render

let pane_selector leaf_id =
  Printf.sprintf "[data-flashcards-pane=\"%d\"]" leaf_id

let inside_pane leaf_id (el : Ui_services.el) =
  el.Ui_services.closest (pane_selector leaf_id) <> None

let modal_open () =
  match !Cards_state.st_ref with
  | Some st -> Runtime.signal_get st.Cards_state.status <> Cards_state.Closed
  | None -> false

let body_target (ev : Ui_services.ev) =
  match ev.Ui_services.target with
  | None -> true
  | Some target ->
      let body = Ui_services.dom_body () in
      target.Ui_services.token = body.Ui_services.token

let focused_leaf leaf_id =
  match !Layout_state.st_ref with
  | Some st ->
      Layout_state.main_leaf_id
        (Runtime.signal_get st.Layout_state.layout) = leaf_id
  | None -> false

let owns_key leaf_id (ev : Ui_services.ev) =
  if modal_open () then false
  else
    let direct =
      Option.fold ~none:false ~some:(inside_pane leaf_id) ev.Ui_services.target
      || Option.fold ~none:false ~some:(inside_pane leaf_id)
           (Ui_services.dom_active_element ())
    in
    direct || (body_target ev && focused_leaf leaf_id)

let header st =
  row ~key:"pane-head" ~height:32 ~cross:`center ~main:`space_between
    [ heading ~key:"title" ~level:`h2 ~font_size:"1rem" ~font_weight:500
        ~value:(I18n.t "nav/flashcards") []
    ; Ui_components.with_props [ Ui_components.Prop.opacity 0.5 ]
        (text ~key:"progress" ~style_class:"ls-desc ls-nowrap"
           ~white_space:`nowrap ~font_size:"0.875rem" ~line_height:"1.25rem"
           ~value:(reactive
                     (fun (pos : int) (cards : int array) ->
                       let n = Array.length cards in
                       let cur = if n = 0 then 0 else min (pos + 1) n in
                       Printf.sprintf "%d/%d" cur n)
                     (Signal.value st.Cards_state.pos)
                     (Signal.value st.Cards_state.cards))
           []) ]

let pane leaf_id =
  Lui_elements.scoped (fun ctx ->
    let st = Cards_state.create ctx.Lui_ui.ui_scheduler in
    let layout = Signal.value (Layout_state.get ()).layout in
    let single = Logseq_el.own ctx (Signal.map Layout_state.single_pane layout) in
    let show_due = Logseq_el.own ctx (Signal.cutoff Bool.equal single) in
    let scope_name = "cards-pane-" ^ string_of_int leaf_id in
    Cards_state.start_all_cards st;
    let repo = ref (Runtime.repo ()) in
    let repo_subscription =
      Signal.subscribe ~emit_initial:false (Runtime.model_signal ()) (fun model ->
        let next = Option.value model.Model.repo ~default:"" in
        if next <> !repo then begin
          repo := next;
          Cards_state.start_all_cards st
        end)
    in
    Signal.on_dispose ctx.Lui_ui.ui_scope
      (fun () -> Signal.dispose_subscription repo_subscription);
    Ui_services.dom_subscribe_document_event
      ~scope:ctx.Lui_ui.ui_scope ~capture:true "keydown" (fun ev ->
        if owns_key leaf_id ev then
          Cards_state.on_keydown ~escape_close:false ev st);
    Signal.on_dispose ctx.Lui_ui.ui_scope (fun () -> Cards_state.close st);
    column ~key:("flashcards-pane-" ^ string_of_int leaf_id)
      ~grow:1. ~min_height:0 ~min_width:0 ~padding:16 ~gap:16
      ~style_class:"ls-flashcards-pane"
      ~accessibility_identifier:("flashcards-pane-" ^ string_of_int leaf_id)
      ~data_attrs:[ "data-flashcards-pane", string_of_int leaf_id ]
      (List.map (function
        | "progress" -> header st
        | "review" -> Cards_view.cards_body ~scope:scope_name ~min_height:0 ~show_due
            ~retry:(fun st -> Cards_state.start_all_cards st) st
        | slot -> invalid_arg ("Unknown Flashcards slot: " ^ slot))
        (Cards_state.descriptor ()).slots))

let register () =
  Panes.register Flashcards ~icon:"cards" ~create:(fun () -> Catalog.cards)
    (fun ~frame id _ -> frame None (pane id));
  Slots.register_navigation {
    key = "flashcards"; label = "nav/flashcards"; icon = "cards";
    shortcut = "go/flashcards"; enabled = Model.flashcards_enabled;
    activate = (fun () ->
      if Model.flashcards_enabled (Runtime.model ()) then begin
        Workspace_badges.update_due_count ();
        Ui_services.dom_dispatch "ls:open-cards"
      end);
    badge = Workspace_badges.Due_count.signal;
    mount = (fun ctx ->
      Workspace_badges.Due_count.mount ctx 0;
      Workspace_badges.update_due_count ());
  }
