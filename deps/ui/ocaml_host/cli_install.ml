(* Install a user-scoped launcher for the portable CLI staged in Resources/cli.
   The launcher invokes Node on the real bundled entry so db-worker-node.js
   stays resolvable from argv[1]. Existing paths are never replaced. *)

type platform = Macos | Linux | Windows

type environment = { home : string option; cli_dir : string }

type outcome =
  [ `Installed of string
  | `Bundle_missing
  | `App_translocated
  | `Conflict of string
  | `Write_failed of string ]

let launcher_name = function
  | Macos -> "logseq"
  | Linux -> "logseq-cli"
  | Windows -> "logseq.cmd"

let display_path = function
  | Macos -> "~/.local/bin/logseq"
  | Linux -> "~/.local/bin/logseq-cli"
  | Windows -> "%USERPROFILE%\\.local\\bin\\logseq.cmd"

let launcher_path platform ~home =
  Filename.concat
    (Filename.concat (Filename.concat home ".local") "bin")
    (launcher_name platform)

let launcher_contents platform ~entry =
  match platform with
  | Macos | Linux ->
      Printf.sprintf
        "#!/bin/sh\n# logseq-cli-install managed launcher\nexec node %s \"$@\"\n"
        (Filename.quote entry)
  | Windows ->
      let entry = String.concat "%%" (String.split_on_char '%' entry) in
      Printf.sprintf
        "@rem logseq-cli-install managed launcher\r\n@node \"%s\" %%*\r\n" entry

let is_regular path =
  match Unix.lstat path with
  | { Unix.st_kind = Unix.S_REG; _ } -> true
  | _ -> false
  | exception Unix.Unix_error _ -> false

let validate_bundle cli_dir =
  if cli_dir = "" then None
  else
    let cli_dir =
      if Filename.is_relative cli_dir then Filename.concat (Sys.getcwd ()) cli_dir
      else cli_dir
    in
    let entry = Filename.concat cli_dir "logseq-cli.js" in
    let worker = Filename.concat cli_dir "db-worker-node.js" in
    let manifest = Filename.concat cli_dir "db-worker-node-assets.json" in
    if is_regular entry && is_regular worker && is_regular manifest then
      try Some (Unix.realpath entry) with Unix.Unix_error _ -> None
    else None

let is_hex_digit = function
  | '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true
  | _ -> false

let is_canonical_hex_uuid value =
  String.length value = 36
  &&
  let rec loop index =
    if index = 36 then true
    else if index = 8 || index = 13 || index = 18 || index = 23 then
      value.[index] = '-' && loop (index + 1)
    else is_hex_digit value.[index] && loop (index + 1)
  in
  loop 0

(* macOS runs translocated apps from AppTranslocation/<uuid>/d. Launchers that
   record that entry path break once the temporary mount goes away. *)
let is_app_translocated_entry path =
  let rec matches = function
    | "AppTranslocation" :: uuid :: "d" :: _ :: _ when is_canonical_hex_uuid uuid -> true
    | _ :: rest -> matches rest
    | [] -> false
  in
  matches (String.split_on_char '/' path)

let ensure_dir path =
  match Unix.stat path with
  | { Unix.st_kind = Unix.S_DIR; _ } -> true
  | _ -> false
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> (
      try
        Unix.mkdir path 0o755;
        true
      with
      | Unix.Unix_error (Unix.EEXIST, _, _) -> (
          match Unix.stat path with
          | { Unix.st_kind = Unix.S_DIR; _ } -> true
          | _ -> false
          | exception Unix.Unix_error _ -> false)
      | Unix.Unix_error _ -> false)
  | exception Unix.Unix_error _ -> false

let matches_existing platform path content =
  match Unix.lstat path with
  | { Unix.st_kind = Unix.S_REG; st_perm; st_size; _ }
    when st_size = String.length content
         && (platform = Windows || st_perm land 0o111 <> 0) -> (
      try In_channel.with_open_bin path In_channel.input_all = content
      with Sys_error _ | Unix.Unix_error _ -> false)
  | _ -> false
  | exception Unix.Unix_error _ -> false

let write_exclusive path content =
  let fd = Unix.openfile path Unix.[ O_WRONLY; O_CREAT; O_EXCL ] 0o755 in
  let close () = try Unix.close fd with Unix.Unix_error _ -> () in
  try
    let length = String.length content in
    let rec loop offset =
      if offset < length then begin
        let written = Unix.write_substring fd content offset (length - offset) in
        if written <= 0 then failwith "short write";
        loop (offset + written)
      end
    in
    loop 0;
    close ();
    Unix.chmod path 0o755
  with exn ->
    close ();
    (try Unix.unlink path with Unix.Unix_error _ -> ());
    raise exn

let home_dir = function
  | None | Some "" -> None
  | Some path -> (
      match Unix.stat path with
      | { Unix.st_kind = Unix.S_DIR; _ } -> Some path
      | _ -> None
      | exception Unix.Unix_error _ -> None)

let install ~platform { home; cli_dir } =
  let display = display_path platform in
  match validate_bundle cli_dir with
  | None -> `Bundle_missing
  | Some entry when platform = Macos && is_app_translocated_entry entry ->
      `App_translocated
  | Some entry -> (
      match home_dir home with
      | None -> `Write_failed display
      | Some home ->
          let local = Filename.concat home ".local" in
          let target_dir = Filename.concat local "bin" in
          let target = Filename.concat target_dir (launcher_name platform) in
          let content = launcher_contents platform ~entry in
          if not (ensure_dir local && ensure_dir target_dir) then
            `Write_failed display
          else
            try
              write_exclusive target content;
              `Installed display
            with
            | Unix.Unix_error (Unix.EEXIST, _, _) ->
                if matches_existing platform target content then `Installed display
                else `Conflict display
            | Unix.Unix_error _ | Sys_error _ | Failure _ -> `Write_failed display)
