(* Host hook boundary for portable theme packages. Shared settings and
   command-palette code must not depend on the native package store; the
   platform that owns package storage registers these operations. *)

type info = {
  id : string;
  name : string;
  version : string;
  active : bool;
  disabled : bool;
  error : string option;
  preview : Theme_compile.compiled option;
}

let list_hook : (unit -> info list) ref = ref (fun () -> [])
let activate_hook : (string -> bool) ref = ref (fun _ -> false)
let clear_hook : (unit -> unit) ref = ref (fun () -> ())

let list () = !list_hook ()
let activate id = !activate_hook id
let clear () = !clear_hook ()
