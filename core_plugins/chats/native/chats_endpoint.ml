let create () =
  match Sys.getenv_opt "LOGSEQ_CHATS_ORIGIN" with
  | None -> Ok None
  | Some origin ->
      Result.map (fun bridge -> Some (Plugin_native.endpoint
        ~path:"/chats"
        ~handle:(Chats_bridge.route bridge)
        ~announce:(Chats_bridge.announce bridge)
      )) (Chats_bridge.create origin)
