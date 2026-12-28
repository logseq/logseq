module Http = Logseq_native_http.Http_server

let () =
  if Array.length Sys.argv <> 2 then invalid_arg "Expected a Logseq origin";
  let bridge = Result.fold ~ok:Fun.id ~error:invalid_arg (Chats_bridge.create Sys.argv.(1)) in
  let port = 11439 in
  let server = Http.create ~max_body_bytes:1024 (Chats_bridge.route bridge ~port) in
  match Http.listen server ~host:"127.0.0.1" ~port with
  | Error exn -> raise exn
  | Ok bound ->
      Chats_bridge.announce bridge bound;
      while true do Thread.delay 3600. done
