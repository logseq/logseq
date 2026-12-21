(* Omarchy publishes a flat, generated colors.toml. Import only the roles
   we use and let the portable theme compiler derive the application tokens. *)
let parse source =
  let fields = String.split_on_char '\n' source |> List.filter_map (fun line ->
    match String.index_opt line '=' with
    | None -> None
    | Some i ->
        Some (String.trim (String.sub line 0 i),
              String.trim (String.sub line (i + 1) (String.length line - i - 1)))) in
  let field key =
    match List.filter_map (fun (name, value) -> if name = key then Some value else None) fields with
    | [value] when String.length value >= 2 && value.[0] = '"'
                   && value.[String.length value - 1] = '"' ->
        String.sub value 1 (String.length value - 2)
    | _ -> raise Not_found in
  let color key =
    let s = field key in
    if String.length s <> 7 then raise Not_found;
    Json.String s in
  try
    let mode = match field "mode" with
      | "light" -> Ui_theme.Light | "dark" -> Ui_theme.Dark | _ -> raise Not_found in
    let canvas = color "background" and panel = color "lighter_background"
    and text = color "foreground" and accent = color "accent"
    and selection = color "selection" and border = color "muted" in
    let colors = Json.Object [
      "surface", Json.Object ["canvas", canvas; "raised", panel; "sunken", panel;
                             "selected", selection; "elevated", panel];
      "text", Json.Object ["primary", text; "secondary", text; "title", text; "sidebar", text];
      "accent", Json.Object ["primary", accent; "active", accent; "onAccent", canvas];
      "border", Json.Object ["primary", border; "focus", accent];
      "editor", Json.Object ["link", accent; "linkRef", accent; "bullet", accent];
      "interaction", Json.Object ["selectionBackground", selection; "selectionText", text]] in
    let document = Json.Object ["specVersion", Json.Number 1.;
                                "shared", Json.Object ["colors", colors]] in
    match Theme_document.validate document with
    | Error _ -> None
    | Ok document ->
        (match Theme_compile.compile document with
         | Error _ -> None
         | Ok theme -> Some (match mode with
             | Ui_theme.Light -> theme.light_snapshot
             | Dark -> theme.dark_snapshot))
  with Not_found -> None

let current : Ui_theme.snapshot option ref = ref None

let select ~system ~custom (snap : Ui_services.theme_snapshot) =
  match !current with
  | Some palette when system && not custom && Ui_theme.mode_of_string snap.mode = palette.mode ->
      let theme = Ui_theme.to_service palette in
      {theme with palette_overrides = theme.palette_overrides @ [
        "--ls-left-sidebar-background", "var(--ls-secondary-background-color)";
        "--ls-left-sidebar-current-background", "var(--ls-quaternary-background-color)";
        "--ls-left-sidebar-hover-background", "var(--ls-quaternary-background-color)";
        "--ls-left-sidebar-current-color", "var(--ls-primary-text-color)";
        "--ls-left-sidebar-heading-color", "var(--ls-primary-text-color)";
        "--ls-left-sidebar-focus-color", "var(--ls-active-primary-color)"]}
  | _ -> snap

let prefers_dark fallback =
  match !current with Some theme -> theme.mode = Ui_theme.Dark | None -> fallback ()

(* The theme directory is replaced on a switch, including dark-to-dark
   changes that do not generate an SDL appearance event. *)
let watch path =
  let last = ref None and next = ref 0. in
  fun now ->
    if now < !next then false
    else begin
      next := now +. 1.;
      let stamp = try
          let s = Unix.stat path in
          Some (s.Unix.st_ino, s.st_mtime, s.st_size, s.st_kind)
        with Unix.Unix_error _ -> None in
      if stamp = !last then false
      else begin
        last := stamp;
        let palette = match stamp with
          | Some (_, _, length, Unix.S_REG) when length <= 65536 ->
              (try In_channel.with_open_bin path (fun input ->
                 parse (really_input_string input length))
               with Sys_error _ | End_of_file ->
                 (* Retry a transient read failure even when the inode stays the same. *)
                 last := None;
                 None)
          | _ -> None in
        let changed = palette <> !current in
        current := palette;
        changed
      end
    end

let start () =
  match Sys.getenv_opt "HOME" with
  | Some home ->
      let dir = Filename.concat home ".local/state/omarchy/current" in
      if Sys.file_exists dir then watch (Filename.concat dir "theme/colors.toml")
      else (fun _ -> false)
  | None -> (fun _ -> false)
