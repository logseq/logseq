let default_config = {|;; This global config file applies a configuration to all graphs. Any config
;; keys from a graph's logseq/config.edn can used here. A graph's
;; logseq/config.edn overrides config keys in this file except for maps which
;; are merged. As an example of merging, the following global and local configs:
;;   {:shortcuts {:ui/toggle-theme "t z"}}
;;   {:shortcuts {:ui/toggle-brackets "t b"}}
;;
;;  would result in the final config:
;;   {:shortcuts {:ui/toggle-theme "t z"
;;                :ui/toggle-brackets "t b"}}

{}
|}

let dot_path name = Filename.concat (Filename.concat (Daemon_client.home ()) ".logseq") name
let path name = Filename.concat (dot_path "config") name

let read file =
  match Unix.stat file with
  | { Unix.st_kind = Unix.S_REG; _ } ->
      Some (In_channel.with_open_bin file In_channel.input_all)
  | _ -> raise (Sys_error (file ^ " is not a regular file"))
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> None
  | exception Unix.Unix_error (error, _, _) -> raise (Sys_error (Unix.error_message error))

let update_file file initial transform =
  try
    Platform_native.with_file_lock (file ^ ".lock") (fun () ->
      let previous = read file in
      let text = match previous with Some text -> text | None -> initial () in
      let content, result = transform text in
      if previous <> Some content then begin
        (* Follow an existing symlink instead of replacing the link on save. *)
        let target = match Unix.lstat file with
          | { Unix.st_kind = Unix.S_LNK; _ } -> Unix.realpath file
          | _ -> file
          | exception Unix.Unix_error (Unix.ENOENT, _, _) -> file in
        Platform_native.write_atomic_file target "config-" content
      end;
      result)
  with Unix.Unix_error (error, _, path) ->
    raise (Sys_error (path ^ ": " ^ Unix.error_message error))

let update name = update_file (path name)

let ensure name initial =
  match read (path name) with
  | Some text -> text
  | None -> update name initial (fun text -> text, text)

let config () = ensure "config.edn" (fun () -> default_config)
