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

let attachment_loader session_id =
  match Sys.getenv_opt "DEVIN_ORG_ID", Sys.getenv_opt "DEVIN_API_KEY" with
  | Some org_id, Some token when org_id <> "" && token <> "" ->
      list_attachments ~org_id ~token ~session_id |> Cli_effect.map (Result.map (fun entries ->
        fun ~limit name ->
          match List.filter_map (fun (filename, id) ->
            if filename = name then Some id else None) entries with
          | [ id ] -> download ~org_id ~token ~limit ~id ~name
          | [] -> Cli_effect.pure (Error "file was not found in this cloud session")
          | _ -> Cli_effect.pure (Error "filename is ambiguous in this cloud session")))
  | _ -> Cli_effect.pure (Error "set DEVIN_ORG_ID and DEVIN_API_KEY in the listener environment")
