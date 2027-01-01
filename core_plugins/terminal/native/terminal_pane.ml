open Plugin_api
open Lui_protocol

module Pty = Lui_plugin_terminal.P
module Keys = Lui_plugin_terminal.K

let identifier = "logseq-terminal"

let native_profiles =
  [ { profile_os = MacOS; profile_host = GenericHost }
  ; { profile_os = LinuxOS; profile_host = GenericHost }
  ; { profile_os = WindowsOS; profile_host = GenericHost }
  ]

let schema =
  Lui_extension.component identifier native_profiles
    false (* the native host owns the terminal interior *)
    []
    [ Lui_extension.property "leaf-id" Lui_extension.IntScalar true None
    ; Lui_extension.property "session-id" Lui_extension.StringScalar true None
    ; Lui_extension.property "grow" Lui_extension.FloatScalar false None
    ; Lui_extension.property "font-size" Lui_extension.FloatScalar false None
    ; Lui_extension.property "line-height" Lui_extension.FloatScalar false None
    ; Lui_extension.property "font-family" Lui_extension.StringScalar false None
    ; Lui_extension.property "style-class" Lui_extension.StringScalar false None
    ; Lui_extension.property "accessibility-identifier" Lui_extension.StringScalar false None
    ]
    []

let register registry = Lui_extension.register_component registry schema

type session = {
  id : string;
  mutable pty : Pty.t option;
  ghost : Ghostty.t option;
  pending_input : Buffer.t;
  output : bytes;
  mutable theme_generation : int option;
  mutable cols : int;
  mutable rows : int;
  mutable cell_width : int;
  mutable cell_height : int;
}

let sessions : (string, session) Hashtbl.t = Hashtbl.create 8

let initial_cols = 80
let initial_rows = 24
let initial_cell_width = 8
let initial_cell_height = 20

let write_ghostty ghost data =
  match ghost with
  | Some ghost -> Ghostty.write ghost (Bytes.unsafe_of_string data) 0 (String.length data)
  | None -> ()

let rec flush_input session data offset =
  match session.pty with
  | None -> ()
  | Some pty when offset < String.length data ->
    let written = Pty.write_string pty (String.sub data offset (String.length data - offset)) in
    if written > 0 then flush_input session data (offset + written)
    else if written = 0 then
      Buffer.add_string session.pending_input
        (String.sub data offset (String.length data - offset))
  | Some _ -> ()

let flush_pending session =
  if Buffer.length session.pending_input > 0 then begin
    let data = Buffer.contents session.pending_input in
    Buffer.clear session.pending_input;
    flush_input session data 0
  end

let send session data =
  if data <> "" then begin
    Buffer.add_string session.pending_input data;
    flush_pending session
  end

let shell_command () =
  if Sys.win32 then
    (* ConPTY needs a Windows console program even when launched from Git Bash. *)
    [| Sys.getenv "COMSPEC"; "/d" |], Sys.getenv "USERPROFILE"
  else
    let shell = Option.value (Sys.getenv_opt "SHELL") ~default:"/bin/sh" in
    let home = Sys.getenv "HOME" in
    (* macOS GUI launches can lack a locale, making readline treat UTF-8 as Meta keys. *)
    let locale_set name = Option.exists (( <> ) "") (Sys.getenv_opt name) in
    let locale =
      if Platform.is_mac () && not (List.exists locale_set ["LC_ALL"; "LC_CTYPE"; "LANG"])
      then ["LC_CTYPE=UTF-8"] else []
    in
    (* The PTY changes directory but execvp inherits the desktop host's PWD. *)
    Array.of_list (["/usr/bin/env"; "TERM=xterm-256color"; "PWD=" ^ home] @ locale @ [shell; "-l"]), home

let spawn ?command id =
  let ghost = Ghostty.create ~cols:initial_cols ~rows:initial_rows in
  let pty =
    try
      let argv, cwd = match command with
        | None -> shell_command ()
        | Some argv -> argv, Sys.getenv (if Sys.win32 then "USERPROFILE" else "HOME") in
      Some (Pty.spawn ~argv ~env:(Unix.environment ()) ~cwd
              ~cols:initial_cols ~rows:initial_rows)
    with Failure _ | Not_found -> None
  in
  let session = {
    id;
    pty;
    ghost;
    theme_generation = None;
    pending_input = Buffer.create 256;
    output = Bytes.create 8192;
    cols = initial_cols;
    rows = initial_rows;
    cell_width = initial_cell_width;
    cell_height = initial_cell_height;
  } in
  if Option.is_none pty then
    write_ghostty ghost (I18n.t "terminal/start-failed" ^ "\r\n");
  session

let start_with ?command id =
  match Hashtbl.find_opt sessions id with
  | Some _ -> ()
  | None -> Hashtbl.add sessions id (spawn ?command id)

let start id = start_with id

let running id =
  Option.exists (fun session -> Option.is_some session.pty) (Hashtbl.find_opt sessions id)

(* Bound each drain so a noisy process cannot monopolize the UI loop. *)
let drain session pty consume =
  let rec read remaining =
    if remaining > 0 then begin
      let count = Pty.read pty session.output 0 (Bytes.length session.output) in
      if count > 0 then (consume count; read (remaining - 1))
      else if Option.is_some (Pty.poll pty) then begin
        Pty.close pty;
        session.pty <- None;
        Buffer.clear session.pending_input
      end
    end
  in
  read 32

let close_session session =
  (* Unread output from the last prompt can block tty teardown on macOS. *)
  Option.iter (fun pty -> drain session pty ignore) session.pty;
  Option.iter Pty.close session.pty;
  Option.iter Ghostty.close session.ghost

let attach id argv =
  if not (running id) then begin
    Option.iter close_session (Hashtbl.find_opt sessions id);
    Hashtbl.remove sessions id;
    start_with ~command:argv id
  end

let reconcile live_ids =
  let live = Hashtbl.create (List.length live_ids) in
  List.iter (fun id -> Hashtbl.replace live id ()) live_ids;
  let removed =
    Hashtbl.fold
      (fun id session acc -> if Hashtbl.mem live id then acc else (id, session) :: acc)
      sessions []
  in
  List.iter
    (fun (id, session) ->
       Hashtbl.remove sessions id;
       close_session session)
    removed

let shutdown () =
  let all = Hashtbl.fold (fun id session acc -> (id, session) :: acc) sessions [] in
  Hashtbl.reset sessions;
  List.iter (fun (_, session) -> close_session session) all

let pump_session session =
  flush_pending session;
  let changed = ref false in
  (match session.pty, session.ghost with
   | Some pty, Some ghost ->
     drain session pty (fun count ->
       changed := true;
       Ghostty.write ghost session.output 0 count);
     let replies = Ghostty.take_replies ghost in
     if replies <> "" then send session replies
   | _ -> ());
  !changed

let pump_all () =
  Hashtbl.fold
    (fun id session acc -> if pump_session session then id :: acc else acc)
    sessions []

let ghost id = Option.bind (Hashtbl.find_opt sessions id) (fun session -> session.ghost)
let frame id = Option.bind (ghost id) Ghostty.frame
let select id selection = Option.iter (fun g -> Ghostty.select g selection) (ghost id)
let selected id point = Option.exists (fun g -> Ghostty.selected g point) (ghost id)
let selection_text id = Option.bind (ghost id) Ghostty.selection_text

let mode_cursor_keys = 1
let mode_focus_events = 1004
let mode_bracketed_paste = 2004

let with_session id fn =
  match Hashtbl.find_opt sessions id with
  | Some session -> fn session
  | None -> ()

let apply_theme id generation update =
  with_session id (fun session ->
    if session.theme_generation <> Some generation then begin
      Option.iter update session.ghost;
      session.theme_generation <- Some generation
    end)

let input_key id key mods =
  with_session id (fun session ->
    match session.ghost with
    | Some ghost ->
      let appcursor = Ghostty.mode ghost mode_cursor_keys in
      let text_input_will_follow =
        key = Lui_window.Input.Space
        && not (mods.Lui_window.Input.ctrl || mods.alt || mods.meta)
      in
      if not text_input_will_follow then
        Option.iter (send session) (Keys.key_bytes ~appcursor key mods)
    | None -> ())

let mouse_tracking id ~shift =
  Option.exists (fun g -> Ghostty.mouse_tracking g ~shift) (ghost id)

let input_mouse id action button mods position =
  with_session id (fun session ->
    Option.iter (fun g -> send session (Ghostty.mouse g action button mods position)) session.ghost)

let input_text id text =
  with_session id (fun session -> send session (Keys.text_bytes text))

let paste id text =
  with_session id (fun session ->
    match session.ghost with
    | Some ghost ->
      let bracketed = Ghostty.mode ghost mode_bracketed_paste in
      send session (Keys.paste_bytes ~bracketed text)
    | None -> ())

let clipboard_read = ref (fun () -> None)
let clipboard_write = ref (fun (_ : string) -> false)

let set_clipboard_io ~read ~write =
  clipboard_read := read;
  clipboard_write := write

let paste_clipboard id =
  match !clipboard_read () with
  | Some text when text <> "" -> paste id text
  | _ -> ()

let copy_to_clipboard text =
  ignore (!clipboard_write text)

let focus id inside =
  with_session id (fun session ->
    match session.ghost with
    | Some ghost when Ghostty.mode ghost mode_focus_events ->
      send session (Keys.focus_bytes ~inside)
    | _ -> ())

let scroll_rows id rows =
  with_session id (fun session ->
    Option.iter (fun ghost -> Ghostty.scroll_delta ghost (-rows)) session.ghost)

let scroll_bottom id =
  with_session id (fun session ->
    Option.iter Ghostty.scroll_bottom session.ghost)

let resize id ~cols ~rows ~cell_width ~cell_height =
  with_session id (fun session ->
    let cols = max 1 cols and rows = max 1 rows in
    if cols <> session.cols || rows <> session.rows ||
       cell_width <> session.cell_width || cell_height <> session.cell_height then begin
      session.cols <- cols;
      session.rows <- rows;
      session.cell_width <- cell_width;
      session.cell_height <- cell_height;
      Option.iter (fun ghost -> Ghostty.resize ghost ~cols ~rows ~cell_width ~cell_height) session.ghost;
      Option.iter (fun pty -> Pty.resize pty ~cols ~rows) session.pty
    end)

let view leaf_id session_id : Lui_elements.t =
  Lui_elements.custom (fun context parent ->
    start session_id;
    let node = Lui_ui.extension context identifier in
    Lui_ui.extension_property context node "leaf-id" (IntValue leaf_id);
    Lui_ui.extension_property context node "session-id" (StringValue session_id);
    Lui_ui.extension_property context node "accessibility-identifier"
      (StringValue ("terminal-" ^ string_of_int leaf_id));
    Lui_ui.extension_property context node "grow" (FloatValue 1.);
    Lui_ui.extension_property context node "font-family" (StringValue "Fira Code, Monaco, Menlo, Consolas, monospace");
    Lui_ui.extension_property context node "font-size" (FloatValue 14.);
    Lui_ui.extension_property context node "line-height" (FloatValue 20.);
    (match parent with
     | Some parent -> Lui_ui.append context parent node
     | None -> ());
    node)
