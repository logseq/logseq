(* SDL drives the main thread outside NSApplication.run. Drain Cocoa's
   temporary references, including detached WebKit views, after every turn. *)
external pool_push : unit -> nativeint = "logseq_native_pool_push"
external pool_pop : nativeint -> unit = "logseq_native_pool_pop"

let with_autorelease_pool f =
  let pool = pool_push () in
  Fun.protect ~finally:(fun () -> pool_pop pool) f

external updater_start : unit -> int = "logseq_updater_start"
external updater_check : unit -> unit = "logseq_updater_check"
external updater_auto : bool -> unit = "logseq_updater_auto"

external set_drag_regions : int -> float array -> unit = "logseq_native_drag_regions"
external watch_expose : int -> bool -> unit = "logseq_native_watch_expose"
type wheel_source = Precise | Line | Momentum
external wheel_source : int -> int64 -> wheel_source = "logseq_native_wheel_source"
external performance_time : unit -> float = "logseq_native_performance_time"
external reduced_motion : unit -> bool = "logseq_native_reduced_motion"
external prefers_dark : unit -> bool option = "logseq_native_prefers_dark"
external portal_prefers_dark : unit -> bool option = "logseq_portal_prefers_dark"

let resolve_linux_prefers_dark ~omarchy ~sdl_theme ~portal ~gnome_desktop ~gnome_dark =
  match omarchy with
  | Some dark -> dark
  | None ->
      if sdl_theme = Sdl3.Sdl.system_theme_dark then true
      else if sdl_theme = Sdl3.Sdl.system_theme_light then false
      else
        match portal () with
        | Some dark -> dark
        | None -> gnome_desktop && gnome_dark ()
external presentable : int -> bool = "logseq_native_window_presentable"
external is_wayland : unit -> bool = "logseq_native_wayland_video"
external set_icon_png : int -> string -> string option = "logseq_native_set_icon_png"
external cpu_presenter_create : int -> int -> int -> string option
  = "logseq_native_cpu_presenter_create"
external cpu_presenter_resize : int -> int -> int -> string option
  = "logseq_native_cpu_presenter_resize"
external cpu_presenter_update : int -> int * int * int * int -> bytes -> int -> string option
  = "logseq_native_cpu_presenter_update"
external cpu_presenter_present : int -> int * int * bool -> unit = "logseq_native_cpu_presenter_present"
external set_metal_layer_style : int -> float -> int * int * int * int -> unit
  = "logseq_native_set_metal_layer_style"
external memory_usage : unit -> int * int * int = "logseq_native_memory_usage"
external software_begin : int -> int * int * int -> unit = "logseq_native_software_begin"
external software_tile : int -> int * int * int * bytes -> unit = "logseq_native_software_tile"
external software_shift : int -> int -> int = "logseq_native_software_shift"

type scroll_bands = { mutable phase : int; mutable spare : bytes list }
let scroll_phase state = state.phase
let scroll_bands () = { phase = 0; spare = [] }

(* Raster workers deliver borrowed, screen-aligned tiles in arbitrary order.
   Join fragments only until a document-aligned band is complete. An
   aligned crop can upload directly from the borrowed staging pixels. *)
let scroll_tiles state id ~width ~height ~rows ~dy =
  if dy = 0 && state.phase = 0 then software_tile id
  else begin
    let phase = software_shift id dy in
    state.phase <- phase;
    if phase = 0 then software_tile id
    else
      let last = (height - 1) / rows in
      let pending = Array.make (last + 1) None in
      let capacity = width * 4 * rows in
      let take size =
        if size > capacity then Bytes.create size
        else match state.spare with
          | b :: rest when Bytes.length b = capacity -> state.spare <- rest; b
          | _ -> state.spare <- []; Bytes.create capacity
      in
      fun (y, h, stride, pixels) ->
        let rec copy start =
          let index = min last ((start + phase) / rows) in
          let top = max 0 (index * rows - phase) in
          let bottom = if index = last then height else (index + 1) * rows - phase in
          if start = y && y = top && y + h = bottom then
            software_tile id (y, h, stride, pixels)
          else begin
            let stop = min (y + h) bottom in
            let size = (bottom - top) * stride in
            let buffer, filled = match pending.(index) with
              | Some entry -> entry
              | None -> take size, 0 in
            let length = (stop - start) * stride in
            Bytes.blit pixels ((start - y) * stride) buffer ((start - top) * stride) length;
            if filled + length = size then begin
              software_tile id (top, bottom - top, stride, buffer);
              pending.(index) <- None;
              if Bytes.length buffer = capacity && List.length state.spare < 4 then
                state.spare <- buffer :: state.spare
            end else pending.(index) <- Some (buffer, filled + length);
            if stop < y + h then copy stop
          end
        in
        copy y
  end

(* Immutable premultiplied BGRA snapshots, placed in drawable pixels. *)
type overlay = {
  key : int; width : int; height : int; pixels : bytes;
  x : float; y : float; w : float; h : float;
  anchor_x : float; anchor_y : float; angle : float; opacity : float;
}
external present_layers : int -> overlay array -> unit = "logseq_native_software_present"
let software_present ?(overlays = [||]) id = present_layers id overlays
external software_owned_bytes : int -> int = "logseq_native_software_owned_bytes"
external software_read : int -> bytes = "logseq_native_software_read"
external software_hit : int -> bool = "logseq_native_software_hit"
external software_dispose : int -> unit = "logseq_native_software_dispose"
external install_accessibility : int -> nativeint * bool = "logseq_native_install_accessibility"
external remove_accessibility : nativeint -> unit = "logseq_native_remove_accessibility"
external accessibility_publishing : bool -> unit = "logseq_native_accessibility_publishing"
external set_ime_character_rects : int -> string -> float array -> unit = "logseq_native_set_ime_character_rects"

type text_input = {
  window : Lui_sdl3.window;
  mutable held : bool;
  mutable wanted : bool option;
  mutable active : bool option;
}

let text_input window =
  let active = if Lui_sdl3.is_text_input_active window then Some false else None in
  {window; held=false; wanted=active; active}

let sync_text_input input =
  if not input.held then begin
    let active = Lui_sdl3.is_text_input_active input.window in
    if active && input.active <> input.wanted then Lui_sdl3.stop_text_input input.window;
    if not active || input.active <> input.wanted then
      Option.iter (fun secure -> Lui_sdl3.start_text_input ~secure input.window) input.wanted;
    input.active <- input.wanted
  end

let request_text_input ?(secure = false) input enabled =
  input.wanted <- (if enabled then Some secure else None);
  sync_text_input input

let hold_pointer input held = input.held <- held; sync_text_input input

let drag_regions ~candidates ~store ~rect_of ~scale ~blocked =
  let headers = ref [] and controls = ref blocked in
  Host_interaction.Node_ids.iter (fun id ->
    let rect = rect_of id in
    if rect.Lui_scene.w > 0. && rect.h > 0. && not (Lui_store.inert_in_chain store id) then begin
      if Host_interaction.titlebar_node store id then headers := rect :: !headers;
      if Host_interaction.window_control store id then controls := rect :: !controls
    end) candidates;
  let intersects (a : Lui_scene.rect) (b : Lui_scene.rect) =
    a.x < b.x +. b.w && b.x < a.x +. a.w && a.y < b.y +. b.h && b.y < a.y +. a.h in
  let encode draggable (rect : Lui_scene.rect) =
    [draggable; rect.x /. scale; rect.y /. scale; rect.w /. scale; rect.h /. scale]
  in
  (* Only overlap with a draggable region can make a control relevant to
     native window hit testing. Body controls otherwise follow SDL's default. *)
  let blockers = List.filter (fun rect -> List.exists (intersects rect) !headers) !controls in
  Array.of_list (List.concat_map (encode 0.) blockers
    @ List.concat_map (encode 1.) !headers)

let install window repaint =
  Callback.register "logseq_native_expose" repaint;
  watch_expose (Lui_sdl3.get_window_id window) true

let dispose window =
  let id = Lui_sdl3.get_window_id window in
  watch_expose id false;
  software_dispose id;
  set_drag_regions id [||]


module Sdl = Lui_sdl3
module Input = Lui_window.Input

let mods_of_keymod km =
  Input.
    { ctrl = km land Sdl.Kmod.ctrl <> 0;
      shift = km land Sdl.Kmod.shift <> 0;
      alt = km land Sdl.Kmod.alt <> 0;
      meta = km land Sdl.Kmod.gui <> 0 }

(* AppKit matches Command shortcuts and Cocoa control editing by letter.
   Command needs SDL's modifier-aware key for Dvorak-QWERTY Command;
   Control chords use the unmodified layout key so Option cannot replace
   the letter Cocoa needs. Keep DOM-style physical input elsewhere. *)
let layout_scancode ~scancode ~keycode =
  let keycode =
    if keycode >= Char.code 'A' && keycode <= Char.code 'Z'
    then keycode - Char.code 'A' + Char.code 'a'
    else keycode
  in
  if keycode >= Char.code 'a' && keycode <= Char.code 'z'
  then Sdl.Scancode.a + keycode - Char.code 'a'
  else scancode

let shortcut_scancode ~mac ~scancode ~keycode ~modified_keycode ~keymod =
  let primary_chord =
    keymod land Sdl.Kmod.gui <> 0
    || (mac && keymod land Sdl.Kmod.ctrl <> 0)
  in
  if primary_chord then
    let keycode =
      if keymod land Sdl.Kmod.gui <> 0 then modified_keycode else keycode
    in
    layout_scancode ~scancode ~keycode
  else scancode

type input_state = { mutable keymod : int; mac : bool }
let input_state ~keymod ~mac = {keymod; mac}
let current_modifiers state = mods_of_keymod state.keymod

(* SDL pumping updates its global modifiers before queued events are
   consumed. Follow each dequeued key's own snapshot so rapid releases
   cannot change an earlier click, wheel event or text commit. *)
let input_of_event state e =
  let kind = (Sdl.Event.value e).kind in
  (match kind with
   | Sdl.Event.Key_down key | Key_up key -> state.keymod <- key.keymod
   | Window (Focus_lost, _, _) -> state.keymod <- 0
   | Window (Focus_gained, _, _) -> state.keymod <- Sdl.get_mod_state ()
   | _ -> ());
  let open Input in
  match kind with
  | Sdl.Event.Window (Resized, w, h) -> Some (Resize (w, h))
  | Key_down key ->
    let scancode = shortcut_scancode ~mac:state.mac ~scancode:key.scancode
        ~keycode:key.keycode ~modified_keycode:key.modified_keycode
        ~keymod:key.keymod in
    Some (Key_down (Input.key_of_sdl_scancode scancode,
                    mods_of_keymod key.keymod, key.repeat))
  | Text_input text ->
    (* Keep AltGr commits, but do not insert text generated by shortcuts. *)
    let modifiers = current_modifiers state in
    if (modifiers.ctrl && not modifiers.alt) || modifiers.meta then None
    else Some (Text_input text)
  | Text_editing (text, start, length) -> Some (Text_editing (text, start, length))
  | Mouse_motion motion -> Some (Move (motion.x, motion.y))
  | Mouse_button_down button ->
    Some (Button_down (button.x, button.y, Input.button_of_sdl button.button,
                       button.clicks, current_modifiers state))
  | Mouse_button_up button ->
    Some (Button_up (button.x, button.y, Input.button_of_sdl button.button,
                     current_modifiers state))
  | Mouse_wheel (x, y) -> Some (Wheel_mods (x, y, current_modifiers state))
  | Drop_file file -> Some (Drop_file file)
  | Drop_text text -> Some (Drop_text text)
  | Quit -> Some Quit_input
  | _ -> None

let selection_items ~editing ~label =
  let open Lui_sdl3.Scancode in
  let copy = c, label "ui/copy" and all = a, label "editor/select-all" in
  if editing then [x, label "editor/cut"; copy; v, label "editor/paste"; all]
  else [copy; all]

(* Ctrl+A on a fully selected editor promotes the selection to the block.
   The text menu must keep the selection inside the editor. *)
let selection_action scancode ~copy ~select_all ~clipboard =
  let open Lui_sdl3.Scancode in
  if scancode = c then copy ()
  else if scancode = a then select_all ()
  else if scancode = x then clipboard `Cut
  else if scancode = v then clipboard `Paste
