(* Shared web JSON helpers and the desktop-shell flag used by modules
   copied into the native host. The browser build is never a desktop
   shell; native/daemon_client.ml owns the desktop implementation. *)

let open_graph_folder _repo = ()

external getf : Js.Json.t -> string -> Js.Json.t = "" [@@mel.get_index]

external json_stringify : Js.Json.t -> string = "stringify"
  [@@mel.scope "JSON"]

let jobj (kvs : (string * Js.Json.t) list) : Js.Json.t =
  let d = Js.Dict.empty () in
  List.iter (fun (k, v) -> Js.Dict.set d k v) kvs;
  Js.Json.object_ d

let is_electron () = false
