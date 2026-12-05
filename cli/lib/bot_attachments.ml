open Cli_effect.Infix

let max_file_bytes = 32 * 1024 * 1024
let max_reply_bytes = 64 * 1024 * 1024

let path_segment = Js.Global.encodeURIComponent

let request controller ?token ?(redirect = Fetch.Error) url =
  let headers = match token with
    | None -> [||]
    | Some token -> [| "Authorization", "Bearer " ^ token |]
  in
  Fetch.fetchWithInit url
    (Fetch.RequestInit.make ~method_:Fetch.Get ~redirect
       ~headers:(Fetch.HeadersInit.makeWithArray headers)
       ~signal:(Fetch.AbortController.signal controller) ())

let with_timeout millis run =
  let open Js.Promise in
  let controller = Fetch.AbortController.make () in
  let timer = Js.Global.setTimeout ~f:(fun () -> Fetch.AbortController.abort controller) millis in
  let result, resolver = Cli_effect.wait () in
  let finish result =
    Js.Global.clearTimeout timer;
    Cli_effect.wakeup resolver result;
    resolve ()
  in
  resolve () |> then_ (fun () -> run controller) |> then_ finish
  |> catch (fun _ -> finish (Error "Attachment request failed or timed out")) |> ignore;
  result

let attachments_api org_id =
  "https://api.devin.ai/v3/organizations/" ^ path_segment org_id

let list_attachments ~org_id ~token ~session_id =
  with_timeout 15_000 (fun controller ->
    let open Js.Promise in
    request controller ~token
      (attachments_api org_id ^ "/sessions/" ^ path_segment session_id ^ "/attachments")
    |> then_ (fun response ->
        let status = Fetch.Response.status response in
        if status <> 200 then
          resolve (Error (Printf.sprintf "Could not list session attachments (HTTP %d)" status))
        else Fetch.Response.json response |> then_ (fun value ->
          match Js.Json.decodeArray value with
          | None -> resolve (Error "Unexpected session attachment list")
          | Some entries ->
              let uploaded value =
                Option.bind (Js.Json.decodeObject value) (fun entry ->
                  let field = Json_util.string_field entry in
                  match field "source", field "name", field "attachment_id" with
                  | Some "devin", Some name, Some id when id <> "" && id <> "." && id <> ".." ->
                      Some (name, id)
                  | _ -> None)
              in
              resolve (Ok (List.filter_map uploaded (Array.to_list entries))))))

type reader
type chunk

external get_reader : Fetch.readableStream -> reader = "getReader" [@@mel.send]
external read : reader -> chunk Js.Promise.t = "read" [@@mel.send]
external value : chunk -> Js.Typed_array.Uint8Array.t option = "value"
[@@mel.get] [@@mel.return { undefined_to_opt }]

(* Count decoded bytes even if the server omits Content-Length. *)
let read_bytes controller limit response =
  let open Js.Promise in
  let reader = get_reader (Fetch.Response.body response) in
  let payload = Buffer.create 4096 in
  let rec consume remaining =
    read reader |> then_ (fun chunk ->
      match value chunk with
      | None -> resolve (Ok (Buffer.contents payload))
      | Some bytes ->
          let length = Js.Typed_array.Uint8Array.byteLength bytes in
          if length > remaining then (
            Fetch.AbortController.abort controller;
            resolve (Error "Attachment size limit exceeded"))
          else (
            Buffer.add_string payload
              (String.init length (fun i -> Char.chr (Js.Typed_array.Uint8Array.unsafe_get bytes i)));
            consume (remaining - length)))
  in
  consume limit

let download ~org_id ~token ~limit ~id ~name =
  with_timeout 90_000 (fun controller ->
    let open Js.Promise in
    let url = attachments_api org_id ^ "/attachments/" ^ path_segment id ^ "/" ^ path_segment name in
    request controller ~token ~redirect:Fetch.Manual url |> then_ (fun response ->
      let status = Fetch.Response.status response in
      match status, Fetch.Headers.get "location" (Fetch.Response.headers response) with
      | 307, Some location when String.starts_with ~prefix:"https://" location ->
          (* The API credential is only sent to the fixed Devin API origin. *)
          request controller location |> then_ (fun response ->
            let status = Fetch.Response.status response in
            if status = 200 then read_bytes controller limit response
            else resolve (Error (Printf.sprintf "Attachment download failed (HTTP %d)" status)))
      | _ -> resolve (Error (Printf.sprintf "Could not get attachment download (HTTP %d)" status))))

type destination = { uuid : string; extension : string; path : string }

let destination directory response_id (file : Bot_session.attachment) =
  match Asset_file.extension file.name with
  | Some extension when String.length extension <= 16
      && String.for_all (function 'a' .. 'z' | '0' .. '9' -> true | _ -> false) extension ->
      let seed = "journal-bot:attachment:" ^ response_id ^ ":" ^ file.name in
      let uuid = Bot_graph.stable_uuid seed in
      Some { uuid; extension; path = Filename.concat directory (uuid ^ "." ^ extension) }
  | _ -> None

let remove_file path =
  if not (Cli_unix.is_directory path) then Cli_unix.remove_tree path

let cleanup directory ~response_id (batch : Bot_session.attachments) =
  List.iter (fun file ->
    Option.iter (fun dest ->
      remove_file dest.path;
      remove_file (dest.path ^ ".tmp"))
      (destination directory response_id file)) batch.files

let save directory dest payload =
  let temporary = dest.path ^ ".tmp" in
  Fun.protect ~finally:(fun () -> remove_file temporary) (fun () ->
    Cli_unix.mkdir_p directory;
    Cli_unix.write_binary_file temporary payload;
    Cli_unix.rename temporary dest.path)

let unavailable file reason =
  let title = Printf.sprintf "Attachment: %s (%s)" file.Bot_session.title reason in
  Block.make ~uuid:(Add.generate_uuid ()) ~title ()

let prepare directory config repo ~active ~response_id (batch : Bot_session.attachments) =
  let failures reason =
    Cli_effect.pure (Vec.of_list (List.map (fun file -> unavailable file reason) batch.files))
  in
  match directory with
  | None -> failures "requires a local graph"
  | Some directory ->
      Asset_file.tag_id config repo >>= function
      | Error _ -> failures "graph asset class is unavailable"
      | Ok tag ->
          let fetch =
            lazy (match Sys.getenv_opt "DEVIN_ORG_ID", Sys.getenv_opt "DEVIN_API_KEY" with
              | Some org_id, Some token when org_id <> "" && token <> "" ->
                  list_attachments ~org_id ~token ~session_id:batch.session_id
                  |> Cli_effect.map (Result.map (fun entries -> (org_id, token, entries)))
              | _ -> Cli_effect.pure (Error "set DEVIN_ORG_ID and DEVIN_API_KEY in the listener environment"))
          in
          let remaining = ref max_reply_bytes in
          let load (file : Bot_session.attachment) dest =
            if Cli_unix.file_exists dest.path then Cli_effect.pure (Ok ())
            else
              Lazy.force fetch >>= function
              | Error reason -> Cli_effect.pure (Error reason)
              | Ok (org_id, token, entries) ->
                  match List.filter_map (fun (name, id) -> if name = file.name then Some id else None) entries with
                  | [ id ] ->
                      let limit = min max_file_bytes !remaining in
                      download ~org_id ~token ~limit ~id ~name:file.name |> Cli_effect.map
                        (Result.map (fun payload -> if active () then save directory dest payload))
                  | [] -> Cli_effect.pure (Error "file was not found in this cloud session")
                  | _ -> Cli_effect.pure (Error "filename is ambiguous in this cloud session")
          in
          let prepare_file (file : Bot_session.attachment) =
            let prepare () =
              match destination directory response_id file with
              | _ when not (active ()) -> Cli_effect.pure (unavailable file "publication stopped")
              | None -> Cli_effect.pure (unavailable file "a supported file extension is required")
              | Some dest ->
                  load file dest >>= function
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
          Cli_effect.map_s prepare_file (Vec.of_list batch.files)
