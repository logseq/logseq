(* Win32 create_process returns a process HANDLE. The daemon registry
   stores OS process IDs, while waitpid still needs the original handle. *)
let of_handle =
  let open Ctypes in
  let get = Foreign.foreign "GetProcessId" ~from:(Dl.dlopen ~filename:"kernel32.dll" ~flags:[Dl.RTLD_NOW])
      (nativeint @-> returning uint32_t) in
  fun handle ->
    let pid = Unsigned.UInt32.to_int (get (Nativeint.of_int handle)) in
    if pid = 0 then failwith "Cannot determine database worker PID";
    pid
