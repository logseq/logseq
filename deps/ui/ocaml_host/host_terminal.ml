open Lui_scene

let extension_kind = "extension:" ^ Terminal_pane.identifier
let font_size = 14.
let line_height = 20.

let is_terminal store id = Lui_store.kind store id = extension_kind

let session_of_node store id =
  if is_terminal store id then Lui_store.string_prop store id "session-id" else None

let rgb ?(alpha = 255) value =
  color ((value lsr 16) land 0xff) ((value lsr 8) land 0xff) (value land 0xff) alpha

let solid_fill rect color =
  Fill {
    frect = rect;
    fradii = (0., 0., 0., 0.);
    fcontinuous = false;
    fcolor = color;
    fpaint = Solid;
    fcolor2 = color;
    fgradient = (0., 0., 0., 0.);
    fborder = (0., 0., 0., 0.);
    fborder_color = rgb ~alpha:0 0;
    fdashed = false;
    fwide = 0;
    fopacity = 1.;
  }

let monospace_font = lazy (
  Host_platform.Text.create
    ~families:[ "Fira Code"; "Monaco"; "Menlo"; "Consolas"; "monospace" ]
    ~weight:400 ~italic:false ~size:font_size ()
)

let ascii =
  let payload = Bytes.create (0x7e - 0x20) in
  for i = 0x20 to 0x7e - 1 do Bytes.set payload (i - 0x20) (Char.chr i) done;
  Bytes.unsafe_to_string payload

let cell_metrics =
  let cached = ref (0., 0, 0) in
  fun scale ->
    match !cached with
    | cached_scale, width, height when cached_scale = scale -> width, height
    | _ ->
      let font = Lazy.force monospace_font in
      let lines = Host_platform.Text.shape font ascii in
      let max_advance =
        Array.fold_left
          (fun outer (line : Host_platform.Text.line) ->
             Array.fold_left
               (fun inner (run : Host_platform.Text.run) ->
                  Array.fold_left
                    (fun advance (glyph : Host_platform.Text.glyph) ->
                       Float.max advance glyph.advance)
                    inner run.glyphs)
               outer line.runs)
          0. lines
      in
      let width =
        if max_advance <= 0. then 8 * int_of_float scale
        else int_of_float (ceil (max_advance *. scale -. 0.05))
      in
      let height = int_of_float (ceil (line_height *. scale -. 0.05)) in
      let width = max 4 width and height = max 8 height in
      cached := (scale, width, height);
      width, height

let node_sessions : (int, string) Hashtbl.t = Hashtbl.create 16
let last_focused_terminal = ref None

let register_node store node =
  let id = Lui_store.node_id node in
  match session_of_node store id with
  | Some session -> Hashtbl.replace node_sessions id session
  | None -> Hashtbl.remove node_sessions id

let nodes_for_session session =
  Hashtbl.fold
    (fun node current acc -> if current = session then node :: acc else acc)
    node_sessions []

let prune_unmounted store =
  let stale =
    Hashtbl.fold
      (fun node _ acc -> if is_terminal store node then acc else node :: acc)
      node_sessions []
  in
  List.iter (Hashtbl.remove node_sessions) stale

let paper = "var(--ls-primary-background-color, hsl(var(--background)))"

let theme_rgb token =
  let c = Option.get (Theme_vars.color_of token) in
  (c.r lsl 16) lor (c.g lsl 8) lor c.b

let apply_theme ghost =
  let fg = theme_rgb "foreground" and bg = theme_rgb paper in
  let dark = !Theme_vars.mode = Lui_theme.Dark in
  let color name = theme_rgb ("var(--lx-" ^ name ^ "-11, hsl(var(--foreground)))") in
  let ansi = [| 0x181818; color "red"; color "green"; color "amber"; color "blue";
                color "purple"; color "cyan"; 0xd4d4d4; theme_rgb "muted-foreground";
                color "red"; color "green"; color "amber"; color "blue";
                color "purple"; color "cyan"; 0xffffff |] in
  Ghostty.set_theme ghost ~dark ~fg ~bg ~ansi

let paint ~repaint:_ ctx store node frame_rect =
  let node_id = Lui_store.node_id node in
  register_node store node;
  let scale = ctx.Lui_paint.scale in
  let cell_width, cell_height = cell_metrics scale in
  let chunks = ref [] in
  let emit op = chunks := [ op ] :: !chunks in
  let emit_ops ops = if ops <> [] then chunks := ops :: !chunks in
  (match session_of_node store node_id with
   | None ->
     emit (solid_fill frame_rect (rgb (theme_rgb paper)))
   | Some session ->
     let cols = max 1 (int_of_float (frame_rect.w /. float cell_width)) in
     let rows = max 1 (int_of_float (frame_rect.h /. float cell_height)) in
     Terminal_pane.apply_theme session !Theme_vars.generation apply_theme;
     Terminal_pane.resize session ~cols ~rows ~cell_width ~cell_height;
     (match Terminal_pane.frame session with
      | None ->
        emit (solid_fill frame_rect (rgb (theme_rgb paper)))
      | Some frame ->
        let default_bg = frame.Ghostty.default_background in
        let default_fg = frame.Ghostty.default_foreground in
        emit (solid_fill frame_rect (rgb default_bg));
        emit (Push_clip {
          crect = frame_rect;
          cradii = (0., 0., 0., 0.);
          ccontinuous = false;
        });
        let cw = float cell_width and ch = float cell_height in
        Array.iter
          (fun row ->
             let row_y = frame_rect.y +. float row.Ghostty.y *. ch in
             Array.iter
               (fun cell ->
                  let foreground = Option.value cell.Ghostty.foreground ~default:default_fg in
                  let background = Option.value cell.Ghostty.background ~default:default_bg in
                  let foreground, background =
                    if cell.Ghostty.flags land Ghostty.flag_inverse <> 0 then background, foreground
                    else foreground, background
                  in
                  let x = frame_rect.x +. float cell.Ghostty.x *. cw in
                  let cell_rect = rect x row_y cw ch in
                  if background <> default_bg || cell.Ghostty.selected then
                    emit (solid_fill cell_rect (rgb background));
                  let invisible = cell.Ghostty.flags land Ghostty.flag_invisible <> 0 in
                  if cell.Ghostty.text <> "" && String.trim cell.Ghostty.text <> "" && not invisible then begin
                    let alpha = if cell.Ghostty.flags land Ghostty.flag_faint <> 0 then 155 else 255 in
                    let ink = rgb ~alpha foreground in
                    emit_ops (ctx.Lui_paint.hooks.Lui_paint.text_ops node_id cell_rect ink cell.Ghostty.text);
                    let underline_style = (cell.Ghostty.flags lsr 8) land 0x7 in
                    let deco_color = Option.value cell.Ghostty.underline ~default:foreground |> rgb in
                    let thickness = Float.max 1. (ch *. 0.07) in
                    if underline_style <> 0 then
                      emit (solid_fill
                              (rect x (row_y +. ch -. thickness *. 1.5) cw thickness)
                              deco_color);
                    if cell.Ghostty.flags land Ghostty.flag_strikethrough <> 0 then
                      emit (solid_fill
                              (rect x (row_y +. ch *. 0.48) cw thickness)
                              deco_color);
                    if cell.Ghostty.flags land Ghostty.flag_overline <> 0 then
                      emit (solid_fill (rect x (row_y +. 1.) cw thickness) deco_color)
                  end)
               row.Ghostty.cells)
          frame.Ghostty.viewport_rows;
        if frame.Ghostty.cursor.visible then begin
          let cx = frame_rect.x +. float frame.Ghostty.cursor.x *. cw in
          let cy = frame_rect.y +. float frame.Ghostty.cursor.y *. ch in
          let cursor_color =
            match frame.Ghostty.cursor_color with
            | Some value -> rgb ~alpha:190 value
            | None -> rgb ~alpha:190 default_fg
          in
          match frame.Ghostty.cursor.style with
          | Ghostty.Bar ->
            emit (solid_fill (rect cx cy (Float.max 1. (cw *. 0.12)) ch) cursor_color)
          | Ghostty.Underline ->
            emit (solid_fill (rect cx (cy +. ch -. Float.max 1. (ch *. 0.1)) cw
                                 (Float.max 1. (ch *. 0.1))) cursor_color)
          | Ghostty.Block | Ghostty.Block_hollow ->
            emit (solid_fill (rect cx cy cw ch) cursor_color)
        end;
        emit Pop_clip;
        if frame.Ghostty.scroll_total > frame.Ghostty.scroll_len && frame.Ghostty.scroll_total > 0 then begin
          let track_w = Float.max 3. (6. *. scale) in
          let total = float frame.Ghostty.scroll_total in
          let thumb_h = Float.max 16. (frame_rect.h *. float frame.Ghostty.scroll_len /. total) in
          let available = Float.max 0. (frame_rect.h -. thumb_h) in
          let movable = float (frame.Ghostty.scroll_total - frame.Ghostty.scroll_len) in
          let ratio = if movable <= 0. then 0. else float frame.Ghostty.scroll_offset /. movable in
          emit (solid_fill
                  (rect (frame_rect.x +. frame_rect.w -. track_w)
                     (frame_rect.y +. available *. ratio) track_w thumb_h)
                  (color 128 128 128 96))
        end));
  List.concat (List.rev !chunks)

let terminal_in_path store path = List.find_opt (is_terminal store) path

let clipboard_paste session =
  match Lui_shell.clipboard_read () with
  | Some text when text <> "" -> Terminal_pane.paste session text
  | _ -> ()

let input_is_paste_shortcut (key : Lui_window.Input.key) mods =
  match key with
  | Lui_window.Input.Other 25
    when (mods.Lui_window.Input.meta && not mods.ctrl) ||
         (mods.ctrl && mods.shift && not mods.meta) -> true
  | _ -> false

let input_is_copy_shortcut (key : Lui_window.Input.key) mods =
  match key with
  | Lui_window.Input.Other 6
    when (mods.Lui_window.Input.meta && not mods.ctrl) ||
         (mods.ctrl && mods.shift && not mods.meta) -> true
  | _ -> false

let pointer_position = ref (0., 0.)

let handle_wheel store ~scale ~hit_path x y dy =
  let path = hit_path ~x:(x *. scale) ~y:(y *. scale) in
  match terminal_in_path store path with
  | None -> false
  | Some node ->
    (match session_of_node store node with
     | None -> false
     | Some session ->
       let magnitude = max 1 (min 12 (int_of_float (abs_float dy))) in
       let rows = if dy > 0. then magnitude else -magnitude in
       Terminal_pane.scroll_rows session rows;
       true)

let handle_input store ~scale ~rect_of:_ ~hit_path ~focused ~focus input =
  match input with
  | Lui_window.Input.Move (x, y) ->
    pointer_position := (x, y);
    false, []
  | Lui_window.Input.Button_down (x, y, _, _, _) ->
    pointer_position := (x, y);
    let path = hit_path ~x:(x *. scale) ~y:(y *. scale) in
    (match terminal_in_path store path with
     | Some node -> true, focus node
     | None -> false, [])
  | Lui_window.Input.Wheel (_, dy) when dy <> 0. ->
    let x, y = !pointer_position in
    handle_wheel store ~scale ~hit_path x y dy, []
  | Lui_window.Input.Wheel_mods (_, dy, _) when dy <> 0. ->
    let x, y = !pointer_position in
    handle_wheel store ~scale ~hit_path x y dy, []
  | _ ->
    match input, session_of_node store focused with
    | Lui_window.Input.Key_down (key, mods, _), Some session ->
      if input_is_paste_shortcut key mods then begin
        clipboard_paste session;
        true, []
      end else if input_is_copy_shortcut key mods then
        true, []
      else if mods.Lui_window.Input.shift && not (mods.ctrl || mods.alt || mods.meta)
              && (key = Lui_window.Input.Page_up || key = Lui_window.Input.Page_down) then begin
        let rows =
          match Terminal_pane.frame session with
          | Some frame -> max 1 frame.Ghostty.rows
          | None -> 10
        in
        Terminal_pane.scroll_rows session
          (if key = Lui_window.Input.Page_up then rows else -rows);
        true, []
      end else begin
        Terminal_pane.scroll_bottom session;
        Terminal_pane.input_key session key mods;
        true, []
      end
    | Lui_window.Input.Text_input text, Some session ->
      Terminal_pane.scroll_bottom session;
      Terminal_pane.input_text session text;
      true, []
    | Lui_window.Input.Paste text, Some session ->
      Terminal_pane.scroll_bottom session;
      Terminal_pane.paste session text;
      true, []
    | _ -> false, []

let pump store ~focused =
  prune_unmounted store;
  let focused_terminal =
    if is_terminal store focused then Some focused else None
  in
  if focused_terminal <> !last_focused_terminal then begin
    Option.iter
      (fun old_node ->
         Option.iter (fun session -> Terminal_pane.focus session false)
           (Hashtbl.find_opt node_sessions old_node))
      !last_focused_terminal;
    Option.iter
      (fun node ->
         Option.iter (fun session -> Terminal_pane.focus session true)
           (Hashtbl.find_opt node_sessions node))
      focused_terminal;
    last_focused_terminal := focused_terminal
  end;
  let changed_sessions = Terminal_pane.pump_all () in
  List.concat_map nodes_for_session changed_sessions

let active () = Hashtbl.length node_sessions > 0
