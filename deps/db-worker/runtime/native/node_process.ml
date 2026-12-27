(* POSIX equivalents of the node process surface. *)

external real_pid : unit -> int = "caml_logseq_process_id"
external probe_pid_win32 : int -> int = "caml_logseq_probe_pid"

let argv () = Array.to_list Sys.argv
(* win32unix Unix.getpid returns a duplicated self HANDLE value, not the
   OS pid; the lifecycle JS records and probes real OS pids. *)
let pid () = if Sys.os_type = "Win32" then real_pid () else Unix.getpid ()
let exit = Stdlib.exit
let cwd = Unix.getcwd
let home_dir () =
  match Sys.getenv_opt "HOME" with
  | Some h -> h
  | None ->
      (* win32 *)
      (match Sys.getenv_opt "USERPROFILE" with
       | Some h -> h
       | None ->
           (match Sys.getenv_opt "HOMEDRIVE", Sys.getenv_opt "HOMEPATH" with
            | Some d, Some p -> d ^ p
            | _ -> failwith "no home directory"))
let set_env = Unix.putenv

type pid_status =
  | Alive
  | Not_found
  | No_permission
  | Error

(* win32unix has no signal-0 probe; probe the process handle directly. *)
let kill0_win32 pid =
  match probe_pid_win32 pid with
  | 0 -> Alive
  | 1 -> Not_found
  | 2 -> No_permission
  | _ -> Error

let kill0 pid =
  if Sys.os_type = "Win32"
  then kill0_win32 pid
  else
    try Unix.kill pid 0; Alive
    with
    | Unix.Unix_error (Unix.ESRCH, _, _) -> Not_found
    | Unix.Unix_error (Unix.EPERM, _, _) -> No_permission
    | _ -> Error

let on_signal name f =
  let sig_num =
    match String.uppercase_ascii name with
    | "SIGINT" | "INT" -> Sys.sigint
    | "SIGTERM" | "TERM" -> Sys.sigterm
    | "SIGHUP" | "HUP" -> Sys.sighup
    | "SIGQUIT" | "QUIT" -> Sys.sigquit
    | _ -> invalid_arg ("Node_process.on_signal: unknown signal " ^ name)
  in
  Sys.set_signal sig_num (Sys.Signal_handle (fun _ -> f ()))

let sleep_sync_ms ms =
  ignore (Unix.select [] [] [] (Float.of_int ms /. 1000.))

let spawn_stdout cmd args =
  let ic = Unix.open_process_args_in cmd (Array.of_list args) in
  let out = In_channel.input_all ic in
  match Unix.close_process_in ic with
  | Unix.WEXITED status -> Some (status, out)
  | Unix.WSIGNALED _ | Unix.WSTOPPED _ -> None

let stdout_is_tty () = Unix.isatty Unix.stdout
