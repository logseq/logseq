type placement = Before | After

type ('context, 'source, 'target) gesture =
  | Idle
  | Armed of 'context * 'source * float * float
  | Active of 'context * 'source * 'target option

type ('context, 'source, 'target) t =
  { gesture : ('context, 'source, 'target) gesture; suppress_click : bool }

let empty = { gesture = Idle; suppress_click = false }

let arm ~context ~source ~x ~y =
  { gesture = Armed (context, source, x, y); suppress_click = false }

let activate ~context ~source =
  { gesture = Active (context, source, None); suppress_click = false }

let source state =
  match state.gesture with
  | Idle -> None
  | Armed (_, source, _, _) | Active (_, source, _) -> Some source

let preview state =
  match state.gesture with
  | Active (_, source, target) -> Some (source, target)
  | Idle | Armed _ -> None

let cancel state =
  { gesture = Idle; suppress_click = state.suppress_click || source state <> None }

let crossed ~distance ~x0 ~y0 ~x ~y =
  let dx = x -. x0 and dy = y -. y0 in
  dx *. dx +. dy *. dy >= distance *. distance

let move ~distance ~context ~x ~y ~target state =
  match state.gesture with
  | Idle -> state
  | Armed (owner, _, _, _) | Active (owner, _, _) when owner <> context ->
      cancel state
  | Armed (owner, source, x0, y0) ->
      if crossed ~distance ~x0 ~y0 ~x ~y then
        { state with gesture = Active (owner, source, target) }
      else state
  | Active (owner, source, _) ->
      { state with gesture = Active (owner, source, target) }

let release ~context ~target state =
  match state.gesture with
  | Active (owner, source, _) ->
      let drop =
        if owner = context then Option.map (fun target -> source, target) target
        else None in
      cancel state, drop
  | Idle -> state, None
  | Armed _ -> empty, None

let consume_click state = empty, (cancel state).suppress_click

let reorder ~key ~source ~target items =
  let is id item = key item = id in
  match List.find_index (is source) items, List.find_index (is target) items with
  | Some from, Some onto when from <> onto ->
      let placement = if from < onto then After else Before in
      let moved = List.nth items from in
      let order = List.concat_map (fun item ->
        if is source item then []
        else if is target item then
          match placement with
          | Before -> [moved; item]
          | After -> [item; moved]
        else [item]) items in
      Some (order, placement)
  | _ -> None

let contains ?(slop = 0.) ~x ~y (left, top, width, height) =
  width > 0. && height > 0.
  && x >= left -. slop && x <= left +. width +. slop
  && y >= top -. slop && y <= top +. height +. slop

let hit_row ?(slop = 0.) ~x ~y rows =
  List.filter_map (fun (el, id) ->
    let left, top, width, height as rect = el.Ui_services.rect () in
    if contains ~slop ~x ~y rect then
      let dx = x -. left -. width /. 2. and dy = y -. top -. height /. 2. in
      Some (id, dx *. dx +. dy *. dy)
    else None) rows
  |> List.fold_left (fun best ((_, distance) as row) ->
       match best with
       | Some (_, previous) when previous <= distance -> best
       | _ -> Some row) None
  |> Option.map fst

module Preview = struct
  type preview_frame = { label : string; width : int; x : float; y : float; visible : bool }

  let padding = 10
  let font_size = "1rem"

  (* Match single-line whitespace in the measured and displayed label. *)
  let single_line label =
    let replace s c =
      if String.contains s c then String.concat " " (String.split_on_char c s) else s in
    List.fold_left replace label ['\n'; '\r'; '\t']
    |> String.split_on_char ' ' |> List.filter ((<>) "") |> String.concat " "

  let bounds ~max_width ~viewport ~measured ~pointer =
    let available = max 0 (int_of_float viewport - 12) in
    let limit = min available max_width in
    let width = match measured with
      | Some w -> min limit (int_of_float (Float.ceil w) + 2 * (padding + 1))
      | None -> min limit 200 in
    width, Float.max 0. (Float.min (pointer +. 14.) (float (available - width)))

  let layer : (preview_frame Signal.state * (unit -> unit) * (string -> string * float option)) option ref =
    ref None

  let show ?(max_width = max_int) ~x ~y source =
    Option.iter (fun (state, flush, prepare) ->
      let label, measured = prepare source in
      let width, x = bounds ~max_width ~viewport:(Ui_services.dom_viewport_width ())
        ~measured ~pointer:x in
      let y = Float.max 0. (Float.min (y +. 12.)
          (Ui_services.dom_viewport_height () -. 40.)) in
      Signal.set state { label; width; x; y; visible = true };
      flush ()) !layer

  let hide () =
    Option.iter (fun (state, flush, _) ->
      let frame = Signal.get (Signal.value state) in
      if frame.visible then begin
        Signal.set state { frame with visible = false };
        flush ()
      end) !layer

  let view ~flush ~font_family ~text_width : Lui_elements.t =
    let open Lui_elements in
    scoped (fun context ->
      let state = Signal.state context.Lui_ui.ui_scheduler
          { label = ""; width = 0; x = 0.; y = 0.; visible = false } in
      (* Pointer motion reuses one measurement for the current drag. *)
      let cache = ref None in
      let prepare source =
        match !cache with
        | Some (previous, result) when previous = source && (Signal.get (Signal.value state)).visible ->
            result
        | _ ->
            let apple = Lui_ui.host context = Lui_protocol.SwiftUIHost in
            let label = single_line source in
            let result = label, text_width ~font_family:(font_family ~apple ()) ~font_size [label] in
            cache := Some (source, result);
            result
      in
      layer := Some (state, flush, prepare);
      Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
        match !layer with
        | Some (current, _, _) when state == current -> layer := None
        | _ -> ());
      let frame = Signal.value state in
      let content =
        row ~min_width:0 ~padding_horizontal:padding
          ~height:30 ~cross:`center ~corner_radius:6
          ~border_width:1 ~border_color:"var(--lx-gray-06)"
          ~background:"var(--lx-gray-02)" ~foreground:"var(--ls-primary-text-color)"
          ~opacity:(reactive (fun frame -> if frame.visible then 0.96 else 0.) frame)
          ~transition:"opacity 90ms ease-out"
          [ text ~value:(reactive (fun frame -> frame.label) frame)
              ~font_size ~grow:1. ~min_width:0 ~overflow:`hidden
              ~text_overflow:`ellipsis ~white_space:`nowrap [] ]
        |> Ui_parts.hit_transparent in
      let preview =
        Ui_parts.float_prop Lui_protocol.InsetLeft
          ~value:(reactive (fun (frame : preview_frame) -> frame.x) frame)
          (Ui_parts.float_prop Lui_protocol.InsetTop
            ~value:(reactive (fun (frame : preview_frame) -> frame.y) frame)
            (Ui_parts.int_prop Lui_protocol.WidthValue
               ~value:(reactive (fun (frame : preview_frame) -> frame.width) frame)
               (box ~key:"drag-preview" ~accessibility_identifier:"drag-preview"
                  ~height:30 ~inert:true [content])))
        |> Ui_parts.hit_transparent in
      custom (fun context parent ->
        let node = mount context ?parent preview in
        Lui_ui.position context node "fixed";
        Lui_ui.z_index context node 10000;
        node))

end

let marker ?(left = 0.) ~source placement =
  let open Lui_elements in
  let line side =
    let marker =
      box ~height:2 ~corner_radius:1
        ~background:"var(--ls-link-text-color)"
        ~opacity:(reactive (fun value -> if placement value = Some side then 1. else 0.) source)
        ~transition:"opacity 90ms ease-out" []
      |> Ui_parts.hit_transparent
    in
    custom (fun context parent ->
      let node = mount context ?parent marker in
      Lui_ui.position context node "absolute";
      Lui_ui.inset_left context node left;
      Lui_ui.inset_right context node 0.;
      (match side with
       | Before -> Lui_ui.inset_top context node 0.
       | After -> Lui_ui.inset_bottom context node 0.);
      node)
  in
  [line Before; line After]

module Pointer = struct
  type session =
    { mutable cancel : unit -> unit
    ; mutable dragged : bool
    ; mutable serial : int
    ; mutable release_click : (unit -> unit) option
    }

  let create () =
    { cancel = (fun () -> ()); dragged = false; serial = 0; release_click = None }
  let cancel session = session.cancel ()
  let dragged session = session.dragged

  let reset session =
    session.serial <- session.serial + 1;
    Option.iter (fun remove -> remove ()) session.release_click;
    session.release_click <- None;
    session.dragged <- false

  (* A completed drag still produces the browser click belonging to its
     release. LUI turns that click into a typed press asynchronously, by
     which time the drop may already have remounted the pressed header, so
     a press-time state check alone is too late. Suppress only the click at
     the release position, in capture phase before it can become a press.
     Escape can end a drag before the primary pointer is released, so the
     release position may have to be observed first. A fresh pointer or
     keyboard activation ends the old gesture before that activation is
     dispatched. *)
  let suppress_release_click session release =
    let dom = (Ui_services.get ()).dom in
    let capture name = dom.subscribe_document_event ~capture:true name in
    let serial = session.serial in
    let listeners = ref [] in
    let active = ref true in
    let cleanup () =
      if !active then begin
        active := false;
        List.iter (fun remove -> remove ()) !listeners;
        listeners := [];
        session.release_click <- None
      end
    in
    let clear _ = reset session in
    let position = ref release in
    let finish () =
      ignore
        (Ui_services.timers_timeout
           (fun () ->
             if session.serial = serial then begin
               cleanup ();
               session.dragged <- false
             end)
           0)
    in
    let on_click (click : Ui_services.ev) =
      match !position with
      | Some (x, y)
        when abs_float (click.x -. x) <= 1. && abs_float (click.y -. y) <= 1. ->
          cleanup ();
          click.prevent_default ();
          click.stop_immediate ()
      | Some _ | None ->
          (* A mismatched click cannot be the release click. It is already a
             fresh activation, so clear the old gesture before the click can
             become a typed press. *)
          clear click
    in
    listeners :=
      [ capture "pointerdown" clear
      ; dom.subscribe_window_event "pointercancel" clear
      ; dom.subscribe_window_event "blur" clear
      ; capture "keydown" (fun ev ->
          match ev.key with
          | Some ("Enter" | " ") -> clear ev
          | _ -> ())
      ; capture "click" on_click
      ];
    (match release with
     | Some _ -> ()
     | None ->
         listeners :=
           dom.subscribe_window_event "pointerup" (fun ev ->
             if ev.button = 0 && !position = None then begin
               position := Some (ev.x, ev.y);
               finish ()
             end)
           :: !listeners);
    session.release_click <- Some cleanup;
    finish

  (* [~ghost:false] skips the floating label, for surfaces that move the
     dragged item itself. *)
  let start ?(ghost = true) session ~distance ~x ~y ~label ~move ~drop ~on_cancel =
    cancel session;
    reset session;
    let serial = session.serial in
    let subscribe = (Ui_services.get ()).dom.subscribe_window_event in
    let last_event = ref None in
    let listeners = ref [] in
    let frame = ref None in
    let clear_after_click () =
      ignore
        (Ui_services.timers_timeout
           (fun () ->
             if session.serial = serial then session.dragged <- false)
           0)
    in
    let stop () =
      Option.iter Ui_services.timers_clear_timeout !frame;
      frame := None;
      last_event := None;
      session.cancel <- (fun () -> ());
      List.iter (fun remove -> remove ()) !listeners;
      listeners := [];
      if session.dragged then Preview.hide ()
    in
    let abort ?(wait_for_release = false) () =
      stop ();
      session.dragged <- true;
      if wait_for_release then begin
        let (_ : unit -> unit) = suppress_release_click session None in
        session.cancel <- (fun () -> reset session)
      end
      else clear_after_click ();
      on_cancel ()
    in
    let preview (event : Ui_services.ev) =
      if ghost then Preview.show ~x:event.x ~y:event.y label;
      move event
    in
    let next_frame () =
      frame := None;
      let event = !last_event in
      last_event := None;
      Option.iter preview event
    in
    let on_move (event : Ui_services.ev) =
      if session.dragged then begin
        if event.buttons land 1 = 0 then abort ()
        else begin
          last_event := Some event;
          if !frame = None then frame := Some (Ui_services.timers_timeout next_frame 16)
        end
      end
      else if event.buttons land 1 <> 0
              && crossed ~distance ~x0:x ~y0:y ~x:event.x ~y:event.y then begin
        session.dragged <- true;
        preview event
      end
    in
    let on_up (event : Ui_services.ev) =
      if event.button = 0 then begin
        let was_dragged = session.dragged in
        stop ();
        if was_dragged then begin
          let finish_release =
            suppress_release_click session (Some (event.x, event.y))
          in
          drop event;
          finish_release ()
        end
      end
    in
    session.cancel <- (fun () -> abort ());
    listeners :=
      [ subscribe "pointermove" on_move
      ; subscribe "pointerup" on_up
      ; subscribe "pointercancel" (fun _ -> abort ())
      ; subscribe "blur" (fun _ -> abort ())
      ; subscribe "keydown" (fun ev ->
          if ev.Ui_services.key = Some "Escape" then abort ~wait_for_release:true ())
      ]
end
