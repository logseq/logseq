let wrap_response (r : Native_mcp_transport.response) : Native_mcp_backend.response =
  let body =
    match r.body with
    | Native_mcp_transport.Empty -> Native_mcp_backend.Empty
    | Native_mcp_transport.Json s -> Native_mcp_backend.Json s
    | Native_mcp_transport.Text s -> Native_mcp_backend.Text s
    | Native_mcp_transport.Sse_messages msgs -> Native_mcp_backend.Sse_messages msgs
    | Native_mcp_transport.Open_sse_stream -> Native_mcp_backend.Open_sse_stream
  in
  { status = r.status; headers = r.headers; body }

let wrap_transport (transport : Native_mcp_transport.t) : Native_mcp_backend.transport =
  {
    handle_post =
      (fun ~headers ~body ->
        wrap_response (Native_mcp_transport.handle_post transport ~headers ~body));
    handle_get =
      (fun ~headers ->
        wrap_response (Native_mcp_transport.handle_get transport ~headers));
    handle_delete =
      (fun ~headers ->
        wrap_response (Native_mcp_transport.handle_delete transport ~headers));
    session_count = (fun () -> Native_mcp_transport.session_count transport);
  }

let create_desktop_transport ~invoke ~host ~port =
  let server = Native_mcp_tools.create_server invoke in
  wrap_transport (Native_mcp_transport.create ~server ~host ~port)

let create_scoped_transport ~version ~tools ~call ~host ~port =
  let requests = Native_mcp_transport.requests () in
  let make (tool : Native_mcp_backend.scoped_tool) =
    Mcp_kit.Tool.make ~title:tool.title ~description:tool.description
      ~input_schema:tool.input_schema ~output_schema:tool.output_schema tool.name
      (fun args ->
        let cancelled = Native_mcp_transport.cancellation requests in
        let value = call ~cancelled tool.name args in
        let text = Yojson.Safe.to_string value in
        match value with
        | `Assoc [ ("error", _) ] -> Ok (Mcp_kit.Tool.error_text text)
        | _ -> Ok { (Mcp_kit.Tool.text text) with structured_content = Some value })
  in
  let server =
    Mcp_kit.Server.create ~name:"Logseq scoped tools"
      ~version:(string_of_int version) ()
  in
  let server =
    match Mcp_kit.Server.add_tools server (List.map make tools) with
    | Ok result -> result
    | Error _ -> invalid_arg "Duplicate agent tool declaration"
  in
  wrap_transport (Native_mcp_transport.scoped ~requests ~server ~host ~port)

let install () =
  Native_mcp_backend.register
    { create_desktop_transport; create_scoped_transport }
