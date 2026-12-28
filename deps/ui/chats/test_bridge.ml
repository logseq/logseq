open Chats_core
module H = Logseq_native_http.Http_server

let websocket port origin f =
  let fd = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt_float fd Unix.SO_RCVTIMEO 3.;
  Unix.connect fd (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
  let input = Unix.in_channel_of_descr fd in
  Fun.protect ~finally:(fun () -> close_in_noerr input) (fun () ->
    let write data = Chats_http.write_all fd data 0 in
    Printf.sprintf "GET /chats HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nOrigin: %s\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
      port origin |> write;
    let status = input_line input in
    let rec headers () = if input_line input <> "\r" then headers () in
    headers ();
    let send ?(opcode=129) s =
      let n = String.length s in
      let length = if n < 126 then String.make 1 (Char.chr (128+n))
        else Printf.sprintf "\254%c%c" (Char.chr (n lsr 8)) (Char.chr (n land 255)) in
      let mask = "mask" in
      write (String.make 1 (Char.chr opcode) ^ length ^ mask ^
        String.mapi (fun i c -> Char.chr (Char.code c lxor Char.code mask.[i mod 4])) s) in
    let recv () =
      assert (input_byte input = 129);
      let n = match input_byte input with
        | 126 -> let hi = input_byte input in hi * 256 + input_byte input
        | n -> n in
      really_input_string input n in
    f status send recv)

let () =
  let origin = "https://logseq.example" in
  let bridge = Result.get_ok (Chats_bridge.create origin) in
  let port = ref 0 in
  let server = H.create (fun req res -> Chats_bridge.route bridge ~port:!port req res) in
  port := Result.get_ok (H.listen server ~host:"127.0.0.1" ~port:0);
  let disconnected recv = match recv () with exception End_of_file -> () | _ -> assert false in
  Fun.protect ~finally:(fun () -> H.close server) (fun () ->
    websocket !port "https://other.example" (fun status _ _ ->
      assert (String.starts_with ~prefix:"HTTP/1.1 403" status));
    let pair f = websocket !port origin (fun status send recv ->
      assert (String.starts_with ~prefix:"HTTP/1.1 101" status);
      f send recv (recv ())) in
    pair (fun send recv _ -> send "wrong"; disconnected recv);
    pair (fun send recv _ ->
      send ~opcode:1 (String.make Chats_bridge.pairing_size 'a');
      send ~opcode:0 "b";
      disconnected recv);
    let authenticate fragmented = pair (fun send recv nonce ->
      let challenge = "040c13cc-2240-425b-8c71-f204940812ff" in
      let proof role =
        Digestif.SHA256.(hmac_string ~key:bridge.secret (String.concat ":" [role;nonce;challenge])
          |> to_raw_string |> Base64.encode_string) in
      let answer = challenge ^ ":" ^ proof "client" in
      assert (String.length answer = Chats_bridge.pairing_size);
      if fragmented then (
        send ~opcode:1 challenge;
        send ~opcode:128 (":" ^ proof "client"))
      else send answer;
      assert (recv () = proof "server");
      pair (fun replay read _ -> replay answer; disconnected read);
      send {|{"type":"signin","id":1,"provider":"ollama","endpoint":"https://other.example"}|};
      assert (get "reason" (Yojson.Safe.from_string (recv ())) = `String "endpoint");
      send {|{"type":"ask","id":2,"tools":[{"name":"graph"}]}|};
      disconnected recv) in
    authenticate false;
    authenticate true);
  print_endline "Web Chats origin, mutual pairing, replay rejection and tool isolation passed"
