(* Tooltips for static chrome. Triggers carry
   data-tooltip="Label" (optionally data-tooltip-keys="⌘ K" for the
   keycap row like ui/with-shortcut). Named buttons may use their
   accessible label; names on structural containers are not tooltip text.

   The LUI `tooltip` kind can't serve this: it anchors to its own
   parent trigger child, while this service tooltips arbitrary
   foreign elements found by delegated document listeners. So the
   bubble mounts as a singleton fixed column emitted from
   popups_view's fragment, driven by the state signal below; placement
   is the old arithmetic — mount under the trigger, measure the
   rendered bubble, then clamp to the viewport and flip above when
   there's no room below. *)

open Lui_elements

type tip = {
  tip_label : string;
  tip_keys : string;
  tip_binding : string option;
  tip_x : float; (* bubble left, viewport coords *)
  tip_y : float; (* bubble top *)
  tip_visible : bool;
  tip_hover_area : (float * float * float * float) option;
}

let state : tip option Signal.state option ref = ref None
let armed_on : Ui_services.el option ref = ref None
let timer = ref (-1)
let generation = ref 0
let delay_ms = 550
let default_gap = 6.
let installed = ref false

(* Inspect retained layer ownership on both hosts; tooltip surfaces and
   permanent layer containers do not suppress themselves. *)
let layer_blocks_tip : (unit -> bool) ref = ref (fun () -> false)

let layer_guard (app : Lui_runtime.application) =
  let previous = ref (-1) and blocked = ref false in
  let prop node key =
    Option.bind (Hashtbl.find_opt app.runtime_properties node)
      (Lui_protocol.Property_map.find_opt key) in
  let rec hidden node =
    prop node Lui_protocol.Inert = Some (Lui_protocol.BoolValue true)
    || prop node Lui_protocol.DisplayValue = Some (Lui_protocol.StringValue "none")
    || (match Hashtbl.find_opt app.runtime_parents node with
        | Some parent -> hidden parent | None -> false) in
  fun () ->
    let runtime_generation = Lui_runtime.generation app in
    if runtime_generation <> !previous || !(app.pending_ops) <> [] then begin
      previous := runtime_generation;
      blocked := Hashtbl.fold (fun node kind found ->
        found || (match kind with
          | Lui_protocol.Popover | Dialog | Sheet | DropdownMenu | ContextMenu ->
              let layer_host = match prop node Lui_protocol.DataAttrs with
                | Some (Lui_protocol.StringValue attrs) ->
                    List.mem_assoc "data-overlay-layer" (Lui_protocol.data_attrs_decode attrs)
                | _ -> false in
              let tooltip = prop node Lui_protocol.AccessibilityIdentifier
                = Some (Lui_protocol.StringValue "lui-tooltip") in
              let managed_menu = match Hashtbl.find_opt app.runtime_parents node with
                | Some parent -> Hashtbl.find_opt app.mounted_nodes parent = Some Lui_protocol.MenuTrigger
                | None -> false in
              not layer_host && not tooltip && not managed_menu && not (hidden node)
          | _ -> false)) app.mounted_nodes false
    end;
    !blocked

let set_tip v =
  match !state with
  | Some s ->
      if Runtime.signal_get s <> v then begin
        Signal.set s v;
        Runtime.flush ()
      end
  | None -> ()

let hide () =
  incr generation;
  armed_on := None;
  if !timer <> -1 then begin
    Ui_services.timers_clear_timeout !timer;
    timer := -1
  end;
  set_tip None

let schedule ms f =
  let owner = !generation in
  timer :=
    Ui_services.timers_timeout
      (fun () ->
        if owner = !generation then begin
          timer := -1;
          f ()
        end)
      ms

let label_for (trig : Ui_services.el) =
  if trig.Ui_services.attr "data-tooltip-shortcut" = Some "true"
     && not
          (Settings_state.storage_bool "shortcut-tooltip?" ~default:true
          && Settings_state.config_bool "ui/enable-tooltip?" ~default:true)
  then None
  else
    match trig.Ui_services.attr "data-tooltip" with
    | Some "" -> None
    | Some text -> Some text
    | None ->
        if
          trig.Ui_services.tag () = "BUTTON"
          || trig.Ui_services.attr "role" = Some "button"
        then
          match trig.Ui_services.attr "aria-label" with
          | Some "" | None -> None
          | Some _ as label -> label
        else None

let sidebar_hint (trig : Ui_services.el) =
  trig.attr "data-tooltip-side" = Some "right"
  && trig.closest ".sidebar-navigations" <> None

(* Measure the tooltip before showing it, then clamp its placement to
   the viewport and flip it when there is no room on the preferred side. *)
let show_for (trig : Ui_services.el) =
  (* a present data-tooltip owns the tip decision — an empty value is
     an explicit suppression (its trigger still needs aria-label for
     a11y); only when data-tooltip is absent does aria-label feed the
     tip text *)
  match label_for trig with
  | _ when !layer_blocks_tip () -> hide ()
  | None | Some "" -> ()
  | Some label ->
      hide ();
      armed_on := Some trig;
      let sidebar = sidebar_hint trig in
      let gap = if sidebar then 8. else default_gap in
      let keys =
        Option.value (trig.Ui_services.attr "data-tooltip-keys") ~default:""
      in
      let binding = trig.Ui_services.attr "data-tooltip-binding" in
      let rec mount measure_attempts =
        if !layer_blocks_tip () || not (trig.Ui_services.connected ()) then hide ()
        else begin
          (* Reading a native rect consumes its completed measurement. Check
             readiness first so a retry can use the result it waited for. *)
          if trig.Ui_services.rect_pending () then
            if measure_attempts > 0 then
              schedule 16 (fun () -> mount (measure_attempts - 1))
            else hide ()
          else begin
            let tx, ty, tw, th = trig.Ui_services.rect () in
            let trig_cx = tx +. (tw /. 2.) in
            let trig_bottom = ty +. th in
            (* Render an invisible tooltip to measure its size. *)
            set_tip
              (Some
                 {
                   tip_label = label;
                   tip_keys = keys;
                   tip_binding = binding;
                   tip_x = trig_cx;
                   tip_y = trig_bottom;
                   tip_visible = false;
                   tip_hover_area = None;
                 });
            let rec place tries =
              if !layer_blocks_tip () || not (trig.Ui_services.connected ()) || label_for trig <> Some label
              then hide ()
              else
                match Ui_services.dom_query "#lui-tooltip" with
                | None -> hide ()
                | Some bubble ->
                    (* The first anchor read consumed a native measurement. Wait
                       for the next one here; a direct read would leave that stale
                       result available to a later hover after layout changes. *)
                    let trigger_pending = trig.Ui_services.rect_pending () in
                    let bubble_pending = bubble.Ui_services.rect_pending () in
                    if trigger_pending || bubble_pending then
                      if tries > 0 then schedule 16 (fun () -> place (tries - 1))
                      else hide ()
                    else
                      let tx, ty, tw, th = trig.Ui_services.rect () in
                      let trig_cx = tx +. (tw /. 2.) in
                      let trig_bottom = ty +. th in
                      let _, _, w, h = bubble.Ui_services.rect () in
                      let x =
                        Float.max 5.
                          (Float.min
                             (trig_cx -. (w /. 2.))
                             (Ui_services.dom_viewport_width () -. w -. 5.))
                      in
                      let above =
                        Ui_services.dom_viewport_height () -. trig_bottom -. h < gap +. 5.
                      in
                      let side = match trig.Ui_services.attr "data-tooltip-side" with
                        | Some "right" ->
                            if tx +. tw +. gap +. w <= Ui_services.dom_viewport_width () -. 5.
                            then `right else `left
                        | Some "left" -> if tx -. w -. gap >= 5. then `left else `right
                        | _ -> if above then `above else `below in
                      let horizontal = side = `left || side = `right in
                      let x = if horizontal then
                          Float.max 5. (Float.min
                            (if side = `left then tx -. w -. gap else tx +. tw +. gap)
                            (Ui_services.dom_viewport_width () -. w -. 5.))
                        else x in
                      let y = Float.max 5. (Float.min
                        (if horizontal then ty +. ((th -. h) /. 2.)
                         else if above then ty -. h -. gap else trig_bottom +. gap)
                        (Ui_services.dom_viewport_height () -. h -. 5.)) in
                      set_tip
                        (Some
                           {
                             tip_label = label;
                             tip_keys = keys;
                             tip_binding = binding;
                             tip_x = x;
                             tip_y = y;
                             tip_visible = true;
                             (* Include the gap so the pointer can reach the bubble. *)
                             tip_hover_area = if sidebar then
                               Some (x -. gap, y, x +. w +. gap, y +. h)
                               else None;
                           })
            in
            schedule 16 (fun () -> place 8)
          end
        end in
      mount 8

let tip_view (tip : tip) : t =
  let words value = String.split_on_char ' ' value |> List.filter ((<>) "") in
  let groups = match tip.tip_binding with
    | Some binding -> words binding |> List.map (fun stroke ->
        String.contains stroke '+', Keymap_record.keycaps stroke)
    | None -> words tip.tip_keys |> List.map (fun key -> false, [key]) in
  let combo key keys =
    Ui_components.shortcut_keycaps ~key ~style:`combo ~glow:false
      ~natural_height:true keys in
  let shortcut = match groups with
    | [true, keys] -> combo "keys" keys
    | groups when List.for_all (fun (combo, _) -> not combo) groups ->
        Ui_components.shortcut_keycaps ~key:"keys" ~style:`separate ~glow:false
          (List.concat_map snd groups)
    | groups ->
        Ui_components.shortcut_chord ~key:"keys"
          (List.mapi (fun index (_, keys) ->
            (if index = 0 then [] else [Ui_components.chord_separator
              ~key:("then-" ^ string_of_int index) ()])
            @ [combo ("group-" ^ string_of_int index) keys]) groups
           |> List.concat)
  in
  let label =
    text ~key:"lbl" ~font_size:"12px" ~line_height:"16px" ~font_weight:500
      ~white_space:`pre_wrap
      ?style_class:(Option.map (fun _ -> "sidebar-shortcut") tip.tip_hover_area)
      ~min_width:0 ~value:tip.tip_label [] in
  let body = match groups with
    | [] -> label
    | _ -> row ~key:"tip-row" ~gap:8 ~cross:`center ~flex_wrap:`wrap [label; shortcut]
  in
  Ui_components.tooltip_content ~key:"lui-tip" ~at:(tip.tip_x, tip.tip_y)
    ~visible:tip.tip_visible [body]

(* singleton bubble — one tip at a time, so the reactive can emit the
   popover directly under popups_view's fragment *)
let el : t =
 Lui_elements.custom (fun context parent ->
  let guard = layer_guard context.Lui_ui.ui_application in
  layer_blocks_tip := guard;
  Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
    if !layer_blocks_tip == guard then layer_blocks_tip := (fun () -> false));
  match !state with
  | None -> Lui_elements.mount context ?parent Logseq_el.nothing
  | Some s ->
      Lui_elements.mount context ?parent (reactive
         (function None -> Logseq_el.nothing | Some tip -> tip_view tip)
         (Signal.value s)))

let over_hint (ev : Ui_services.ev) =
  match Option.bind !state Runtime.signal_get with
  | Some { tip_hover_area = Some (left, top, right, bottom); _ } ->
      ev.x >= left && ev.x <= right && ev.y >= top && ev.y <= bottom
  | _ -> false

(* mousemove rather than mouseover: the native host feeds document
   mousemove only
   (no per-element enter/leave), and on web the armed_on guard makes
   the extra per-move calls no-ops — moving off the trigger hits the
   `None -> hide` arm the same way mouseout would. *)
let on_mousemove (ev : Ui_services.ev) =
  if ev.Ui_services.buttons <> 0 then
    (* Pressed motion is a drag or text-selection gesture, not hover. The
       pointerdown that precedes it fires before the delayed tooltip can
       appear, so armed timers must not survive merely because the pointer
       keeps moving. *)
    hide ()
  else if !layer_blocks_tip () then hide ()
  else if over_hint ev then () else
  match ev.Ui_services.target with
  | None -> hide ()
  | Some el -> (
      (* Positioned values omit the property key. Their inner buttons label
         the value itself, so use the surrounding chip for the name. *)
      let trigger =
        match el.Ui_services.closest "[data-positioned-property]" with
        | Some _ as chip -> chip
        | None -> el.Ui_services.closest "[data-tooltip], [aria-label]"
      in
      match trigger with
      | Some trig when label_for trig <> None -> (
          match !armed_on with
          | Some cur when Properties_state.same_el cur trig -> ()
          | _ ->
              hide ();
              armed_on := Some trig;
              schedule (if sidebar_hint trig then 500 else delay_ms) (fun () ->
                  if trig.Ui_services.connected () then show_for trig
                  else hide ()))
      | Some _ | None -> hide ())

let on_dismiss _ = hide ()

let on_keydown (ev : Ui_services.ev) =
  (* Keep Escape from handing focus back to the trigger and reopening its hint. *)
  (match ev.key, !armed_on, Option.bind !state Runtime.signal_get with
   | Some "Escape", Some trig, Some { tip_visible = true; _ }
     when trig.closest "#left-sidebar" <> None -> ev.prevent_default ()
   | _ -> ());
  hide ()

let on_focus (ev : Ui_services.ev) =
  match ev.target with
  | Some el when el.closest "#left-sidebar :focus-visible" <> None ->
      if sidebar_hint el then show_for el
      else Option.iter show_for (el.query ".page-title[data-tooltip]")
  | _ -> ()

(* The native host delivers Tab release to the new focus owner. *)
let on_native_keyup (ev : Ui_services.ev) =
  match ev.key, ev.target with
  | Some "Tab", Some el when sidebar_hint el -> show_for el
  | _ -> ()

let on_blur (ev : Ui_services.ev) =
  match ev.target, !armed_on with
  | Some el, Some trig when el.closest "#left-sidebar" <> None && el.contains trig -> hide ()
  | _ -> ()

let install ~scheduler =
  if not !installed then begin
    installed := true;
    state := Some (Signal.state scheduler None);
    Ui_services.dom_on_document_event "mousemove" on_mousemove;
    if Ui_services.env_native_block_controls () then
      Ui_services.dom_on_document_event "keyup" on_native_keyup;
    Ui_services.dom_on_document_event "focusin" on_focus;
    Ui_services.dom_on_document_event "focusout" on_blur;
    Ui_services.dom_on_document_event ~capture:true "pointerdown" on_dismiss;
    Ui_services.dom_on_document_event ~capture:true "keydown" on_keydown;
    (* tooltips die with their anchor's scroll like the tippy instance *)
    Ui_services.dom_on_document_event ~capture:true "wheel" on_dismiss;
    Ui_services.dom_on_document_event ~capture:true "scroll" on_dismiss;
    Ui_services.dom_on_window_event "resize" on_dismiss
  end
