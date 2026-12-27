(* Each connection owns one provider. The pairing code lives only in this tab. *)
type socket
type message
external connect : string -> socket = "WebSocket" [@@mel.new]
external send : socket -> string -> unit = "send" [@@mel.send]
external close : socket -> unit = "close" [@@mel.send]
external on_open : socket -> (unit -> unit) -> unit = "onopen" [@@mel.set]
external on_message : socket -> (message -> unit) -> unit = "onmessage" [@@mel.set]
external on_close : socket -> (unit -> unit) -> unit = "onclose" [@@mel.set]
external data : message -> string = "data" [@@mel.get]
external base64 : string -> string = "btoa"
let code = ref ""
let pairing = Some code
let unavailable = "bridge"
let open_channel _ receive =
  let ws = connect "ws://127.0.0.1:11439" in
  let ready = ref false and pending = Queue.create () in
  on_open ws (fun () ->
    send ws !code;
    ready := true;
    Queue.iter (send ws) pending;
    Queue.clear pending);
  on_message ws (fun event -> receive (Some (Js.Json.parseExn (data event))));
  on_close ws (fun () -> receive None);
  function
  | None -> close ws
  | Some line -> if !ready then send ws line else Queue.add line pending

(* The browser never grants the local service access to the graph. *)
type grant = unit
let grant _ : grant option = None
let observe _ _ = ()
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
let command () = "node deps/ui/native/chats_server.mjs " ^ Filename.quote origin
