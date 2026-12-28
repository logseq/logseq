let create () =
  match Sys.getenv_opt "LOGSEQ_CHATS_ORIGIN" with
  | None -> Ok None
  | Some origin ->
      Result.map (fun bridge -> Some Native_desktop_server.{
        path = "/chats";
        handle = Chats_bridge.route bridge;
        announce = Chats_bridge.announce bridge;
      }) (Chats_bridge.create origin)
