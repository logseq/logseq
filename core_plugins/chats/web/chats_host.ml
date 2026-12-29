(* Each connection owns one provider. The pairing code lives only in this tab. *)
type socket
type message
external connect : string -> socket = "WebSocket" [@@mel.new]
external send : socket -> string -> unit = "send" [@@mel.send]
external close : socket -> unit = "close" [@@mel.send]
external on_message : socket -> (message -> unit) -> unit = "onmessage" [@@mel.set]
external on_close : socket -> (unit -> unit) -> unit = "onclose" [@@mel.set]
external data : message -> string = "data" [@@mel.get]
external base64 : string -> string = "btoa"
let code = ref ""
let pairing = Some code
let unavailable = "bridge"
let refresh_preferences () = ()
(* Authenticate the local service before releasing any queued request. *)
let proofs : string -> string -> string -> string array Js.Promise.t =
  [%mel.raw {|
    async function(code, nonce, challenge) {
      const utf8 = new TextEncoder()
      const key = await crypto.subtle.importKey("raw", utf8.encode(code),
        {name: "HMAC", hash: "SHA-256"}, false, ["sign"])
      return Promise.all(["client", "server"].map(async role => {
        const input = utf8.encode([role, nonce, challenge].join(":"))
        const mac = await crypto.subtle.sign("HMAC", key, input)
        return btoa(String.fromCharCode(...new Uint8Array(mac)))
      }))
    }
  |}]

let open_channel receive =
  let port,secret = match String.split_on_char '.' !code with
    | [p;secret] when String.length secret = 32 ->
        let port = int_of_string p in
        if port < 1 || port > 65535 then invalid_arg "Invalid port";
        port,secret
    | _ -> invalid_arg "Invalid pairing code" in
  let ws = connect ("ws://127.0.0.1:" ^ string_of_int port ^ "/chats") in
  let ready = ref false and pending = Queue.create () in
  let timer = Ui_services.timers_timeout (fun () -> close ws) 5000 in
  on_message ws (fun event ->
    on_message ws (fun _ -> close ws);
    let challenge = Ui_services.env_random_uuid () in
    ignore (proofs secret (data event) challenge |> Js.Promise.then_ (fun signatures ->
      on_message ws (fun reply ->
        if data reply <> signatures.(1) then close ws else begin
          Ui_services.timers_clear_timeout timer;
          on_message ws (fun message -> receive (Some (Js.Json.parseExn (data message))));
          ready := true;
          Queue.iter (send ws) pending;
          Queue.clear pending
        end);
      send ws (challenge ^ ":" ^ signatures.(0));
      Js.Promise.resolve ()) |> Js.Promise.catch (fun _ -> close ws; Js.Promise.resolve ())));
  on_close ws (fun () -> Ui_services.timers_clear_timeout timer; receive None);
  function
  | None -> close ws
  | Some cmd ->
      let line = Js.Json.stringify cmd in
      if !ready then send ws line else Queue.add line pending

(* The browser never grants the local service access to the graph. *)
type grant = unit
let grant _ : grant option = None
let observe _ _ = ()
let cancel_pending () = ()
let finish _ = ()
let revoke _ = ()
let access _ _ = Lui_elements.spacer []
let label _ = None
let confirmation _ = Lui_elements.spacer []
let tools () = None
let invoke () ~valid:_ _ _ _ = invalid_arg "Web chats cannot invoke graph tools"

let listen scope id callback =
  let handle (event : Ui_services.ev) =
    if event.has_files && Option.exists (fun (target:Ui_services.el) ->
      target.closest ("[data-chat-pane='" ^ string_of_int id ^ "']") <> None) event.target
    then begin
      event.prevent_default (); event.stop_immediate ();
      if event.files <> [] then callback event.files
    end in
  List.iter (fun name -> Ui_services.dom_subscribe_document_event ~scope ~capture:true name handle)
    ["paste"; "dragover"; "drop"]

external origin : string = "origin" [@@mel.scope "location"]
let command () = "cd deps/ui && opam exec -- dune exec core_plugins/chats/server/chats_server.exe -- " ^ Filename.quote origin
