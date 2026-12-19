open Cli_effect.Infix

let max_file_bytes = 32 * 1024 * 1024
let max_reply_bytes = 64 * 1024 * 1024

type destination = { uuid : string; extension : string; path : string }

let uuid ~response_id ~name =
  Bot_graph.stable_uuid ("journal-bot:attachment:" ^ response_id ^ ":" ^ name)

let destination directory response_id (file : Bot_session.attachment) =
  match Asset_file.extension file.name with
  | Some extension when String.length extension <= 16
      && String.for_all (function 'a' .. 'z' | '0' .. '9' -> true | _ -> false) extension ->
      let uuid = uuid ~response_id ~name:file.name in
      Some { uuid; extension; path = Filename.concat directory (uuid ^ "." ^ extension) }
  | _ -> None

let remove_file path =
  if not (Cli_unix.is_directory path) then Cli_unix.remove_tree path

let cleanup directory ~response_id (batch : Bot_session.attachments) =
  List.iter (fun file ->
    Option.iter (fun dest ->
      remove_file dest.path;
      remove_file (dest.path ^ ".tmp"))
      (destination directory response_id file)) batch

let save directory dest payload =
  let temporary = dest.path ^ ".tmp" in
  Fun.protect ~finally:(fun () -> remove_file temporary) (fun () ->
    Cli_unix.mkdir_p directory;
    Cli_unix.write_binary_file temporary payload;
    Cli_unix.rename temporary dest.path)

let unavailable file reason =
  let title = Printf.sprintf "Attachment: %s (%s)" file.Bot_session.title reason in
  Block.make ~uuid:(Add.generate_uuid ()) ~title ()

let prepare directory config repo ~report_directory ~active ~response_id (batch : Bot_session.attachments) =
  let failures reason =
    Cli_effect.pure (Vec.of_list (List.map (fun file -> unavailable file reason) batch))
  in
  match directory with
  | None -> failures "requires a local graph"
  | Some directory ->
      Asset_file.tag_id config repo >>= function
      | Error _ -> failures "graph asset class is unavailable"
      | Ok tag ->
          let remaining = ref max_reply_bytes in
          let load (file : Bot_session.attachment) dest =
            if Cli_unix.file_exists dest.path then Ok ()
            else
              Bot_codex.load_report ~report_directory ~limit:(min max_file_bytes !remaining) file.name
              |> Result.map (save directory dest)
          in
          let prepare_file (file : Bot_session.attachment) =
            let prepare () =
              match destination directory response_id file with
              | _ when not (active ()) -> Cli_effect.pure (unavailable file "publication stopped")
              | None -> Cli_effect.pure (unavailable file "a supported file extension is required")
              | Some dest ->
                  match load file dest with
                  | Error reason -> Cli_effect.pure (unavailable file reason)
                  | Ok () when not (active ()) -> Cli_effect.pure (unavailable file "publication stopped")
                  | Ok () ->
                      let limit = min max_file_bytes !remaining in
                      let metadata =
                        if (Cli_unix.stat dest.path).st_size > limit then None
                        else Asset_file.describe ~extension:dest.extension dest.path |> Result.to_option
                      in
                      let block =
                        match metadata with
                        | Some metadata when metadata.size <= limit ->
                            remaining := !remaining - metadata.size;
                            let block = Block.make ~uuid:dest.uuid ~title:file.title () in
                            Asset_file.with_metadata block tag metadata
                        | _ ->
                            remove_file dest.path;
                            unavailable file "could not verify the downloaded file"
                      in
                      Cli_effect.pure block
            in
            Cli_effect.catch (Cli_effect.pure () >>= prepare)
              (fun _ -> Cli_effect.pure (unavailable file "could not save the downloaded file"))
          in
          Cli_effect.map_s prepare_file (Vec.of_list batch)
