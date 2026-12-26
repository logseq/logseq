(* Host hook boundary for portable package management. Shared dialog code
   must not depend on the native package store; the platform that owns
   package storage registers these operations. Mirrors theme_host for the
   management surface the plugins dialog needs: enumeration of every
   installed package — themes included, which never have a QuickJS
   instance and so are invisible to the runner-based enumeration — plus
   the disable/uninstall lifecycle operations. *)

type info = {
  id : string;
  name : string;
  version : string;
  minimum_host : string option;
  capabilities : Plugin_protocol.capability list;
  running : (string * Plugin_protocol.capability list) option;
  description : string;
  author : string;
  is_theme : bool;
  active : bool;
  disabled : bool;
  error : string option;
}

let list_hook : (unit -> info list) ref = ref (fun () -> [])
let set_disabled_hook : (string -> bool -> unit) ref = ref (fun _ _ -> ())
let uninstall_hook : (string -> unit) ref = ref (fun _ -> ())

let list () = !list_hook ()
let set_disabled id disabled = !set_disabled_hook id disabled
let uninstall id = !uninstall_hook id
