type error = EAGAIN | EWOULDBLOCK | ETIMEDOUT | ESRCH | EPERM
type access_permission = R_OK | W_OK
type open_flag = O_RDWR
type file_descr = int
type stats = { st_size : int; st_mtime : float }
type process_result = { status : int; stdout : string; stderr : string }
type process = {
  write : string -> unit;
  close_input : unit -> unit;
  stop : unit -> unit;
  finished : int Cli_effect.t;
}
type mkdir_result = Created | Already_exists
type lifecycle_error = { code : string; message : string }

module Lifecycle = struct
  type start_options
  type storage

  external resolve_storage : string -> string -> storage = "resolveStorage"
  [@@mel.module "@logseq/graph-lifecycle"]

  let storage root = resolve_storage root (Filename.concat root "graphs")
  type commit_result
  type delete_result

  external commit_result : ok:bool -> error:string -> unit -> commit_result = ""
  [@@mel.obj]

  external start_options :
    ?generation:string ->
    storage:storage ->
    repo:string ->
    script:string ->
    owner:string ->
    createEmpty:bool ->
    revision:string ->
    ?env:string Js.Dict.t ->
    unit ->
    start_options = ""
  [@@mel.obj]

  external start : start_options -> Js.Json.t Js.Promise.t = "startGraph"
  [@@mel.module "@logseq/graph-lifecycle"]

  external stop : storage -> string -> string -> Js.Json.t Js.Promise.t
    = "stopGraph"
  [@@mel.module "@logseq/graph-lifecycle"]

  external retire : storage -> string -> string -> Js.Json.t array Js.Promise.t
    = "stopOutdatedWorkers"
  [@@mel.module "@logseq/graph-lifecycle"]

  let revision : string =
    [%mel.raw
      {|typeof LOGSEQ_CLI_REVISION !== "undefined" ? LOGSEQ_CLI_REVISION : "dev"|}]

  let build_time : string =
    [%mel.raw
      {|typeof LOGSEQ_CLI_BUILD_TIME !== "undefined" ? LOGSEQ_CLI_BUILD_TIME : "unknown"|}]

  external delete :
    storage ->
    string ->
    (unit -> commit_result Js.Promise.t) ->
    string Js.undefined ->
    delete_result Js.Promise.t = "deleteGraph"
  [@@mel.module "@logseq/graph-lifecycle"]

  external create : storage -> string -> bool -> string Js.Promise.t = "createGraph"
  [@@mel.module "@logseq/graph-lifecycle"]

  external existed : delete_result -> bool = "existed" [@@mel.get]

  external error_code : Js.Promise.error -> string option = "code"
  [@@mel.get] [@@mel.return { undefined_to_opt }]

  external error_message : Js.Promise.error -> string = "message" [@@mel.get]

  let of_promise promise =
    let task, resolver = Cli_effect.wait () in
    ignore
      (promise
       |> Js.Promise.then_ (fun value ->
           Cli_effect.wakeup resolver (Ok value);
           Js.Promise.resolve ())
       |> Js.Promise.catch (fun error ->
           Cli_effect.wakeup resolver
             (Error
                {
                  code =
                    Option.value (error_code error)
                      ~default:"server-stop-failed";
                  message = error_message error;
                });
           Js.Promise.resolve ())
        : unit Js.Promise.t);
    task
end

let start_worker storage ~repo ~script ~owner_source ~create_empty_db
    ~generation =
  Lifecycle.start
    (Lifecycle.start_options ?generation ~storage ~repo ~script
       ~owner:owner_source ~createEmpty:create_empty_db
       ~revision:Lifecycle.revision
       ~env:
         (Js.Dict.fromList
            [
              ("LOGSEQ_BUILD_REVISION", Lifecycle.revision);
              ("LOGSEQ_BUILD_TIME", Lifecycle.build_time);
            ])
       ())
  |> Lifecycle.of_promise
  |> Cli_effect.map (Result.map Js.Json.stringify)

let stop_worker ~root_dir ~repo ~owner_source =
  let storage = Lifecycle.storage root_dir in
  Lifecycle.retire storage Lifecycle.revision repo
  |> Js.Promise.then_ (fun retired ->
      if Array.length retired > 0 then Js.Promise.resolve Js.Json.null
      else Lifecycle.stop storage repo owner_source)
  |> Lifecycle.of_promise
  |> Cli_effect.map (Result.map (fun _ -> ()))

let delete_graph ~generation ~root_dir ~repo ~on_removed =
  let commit () =
    Js.Promise.make (fun ~resolve ~reject:_ ->
        Cli_effect.on_any (on_removed ())
          (fun result ->
            let value =
              match result with
              | Ok () -> Lifecycle.commit_result ~ok:true ~error:"" ()
              | Error (err : lifecycle_error) ->
                  Lifecycle.commit_result ~ok:false ~error:err.message ()
            in
            (resolve value [@u]))
          (fun exn ->
            (resolve
               (Lifecycle.commit_result ~ok:false
                  ~error:(Printexc.to_string exn) ()) [@u])))
  in
  let storage = Lifecycle.storage root_dir in
  let delete () =
    Lifecycle.delete storage repo commit (Js.Undefined.fromOption generation)
  in
  (* Owned rollback must check the generation before stopping any worker. *)
  (match generation with
  | Some _ -> delete ()
  | None ->
      Lifecycle.retire storage Lifecycle.revision repo
      |> Js.Promise.then_ (fun _ -> delete ()))
  |> Lifecycle.of_promise
  |> Cli_effect.map (Result.map Lifecycle.existed)

let create_graph ~exclusive ~root_dir ~repo =
  Lifecycle.create (Lifecycle.storage root_dir) repo exclusive
  |> Lifecycle.of_promise

exception Cli_unix_error of error * string * string

module Fs = struct
  type mkdir_options
  type rm_options
  type stat

  external mkdir_options : mode:int -> unit -> mkdir_options = "" [@@mel.obj]

  external rm_options : recursive:bool -> force:bool -> unit -> rm_options = ""
  [@@mel.obj]

  external mkdir_sync : string -> mkdir_options -> unit = "mkdirSync"
  [@@mel.module "fs"]

  external stat_sync : string -> stat = "statSync" [@@mel.module "fs"]

  external read_fd_utf8_sync : int -> (_[@mel.as "utf8"]) -> string
    = "readFileSync"
  [@@mel.module "fs"]

  external copy_file_sync : string -> string -> unit = "copyFileSync"
  [@@mel.module "fs"]

  external rm_sync : string -> rm_options -> unit = "rmSync" [@@mel.module "fs"]
  external chmod_sync : string -> int -> unit = "chmodSync" [@@mel.module "fs"]

  external access_sync : string -> int -> unit = "accessSync"
  [@@mel.module "fs"]

  external size : stat -> int = "size" [@@mel.get]
  external mtime_ms : stat -> float = "mtimeMs" [@@mel.get]
  external is_directory : stat -> bool = "isDirectory" [@@mel.send]
end

module Os = struct
  external hostname : unit -> string = "hostname" [@@mel.module "os"]
end

module Process = struct
  type writable

  type process
  external current : process = "process"
  external on : process -> string -> (unit -> unit) -> unit = "on" [@@mel.send]
  external off : process -> string -> (unit -> unit) -> unit = "off" [@@mel.send]
  external pid : int = "pid" [@@mel.module "process"]
  external stdout : writable = "stdout" [@@mel.module "process"]
  external kill : int -> int -> unit = "kill" [@@mel.module "process"]
  external write : writable -> string -> bool = "write" [@@mel.send]
end

let with_rollback ~succeeded ~rollback run =
  let open Cli_effect.Infix in
  let committed = ref false in
  (* A worker response may arrive while cancellation is stopping that worker.
     Both paths must wait for the same cleanup before returning or exiting. *)
  let cleanup =
    lazy
      (Cli_effect.catch
         (Cli_effect.pure () >>= rollback)
         (fun exn ->
           prerr_endline ("Graph cleanup failed: " ^ Printexc.to_string exn);
           Cli_effect.pure ()))
  in
  let cancelled = ref None in
  let cancel code () =
    if Option.is_none !cancelled then (
      cancelled := Some code;
      Cli_effect.on_any (Lazy.force cleanup) (fun () -> exit code)
        (fun _ -> exit code))
  in
  let interrupt = cancel 130 and terminate = cancel 143 in
  Process.on Process.current "SIGINT" interrupt;
  Process.on Process.current "SIGTERM" terminate;
  Cli_effect.finally
    (Cli_effect.pure () >>= run >>= fun result ->
     committed := succeeded result;
     Cli_effect.pure result)
    (fun () ->
      (if !committed && Option.is_none !cancelled then Cli_effect.pure ()
       else Lazy.force cleanup)
      >>= fun () ->
      Process.off Process.current "SIGINT" interrupt;
      Process.off Process.current "SIGTERM" terminate;
      Option.iter exit !cancelled;
      Cli_effect.pure ())

module Child_process = struct
  type spawn_options
  type spawn_sync_options
  type child
  type spawn_result
  type stream

  external spawn_options :
    ?detached:bool ->
    ?stdio:Js.Json.t array ->
    ?env:string Js.Dict.t ->
    ?cwd:string ->
    ?shell:bool ->
    unit ->
    spawn_options = ""
  [@@mel.obj]

  external spawn_sync_options :
    ?encoding:string ->
    ?env:string Js.Dict.t ->
    ?shell:bool ->
    unit ->
    spawn_sync_options = ""
  [@@mel.obj]

  external spawn : string -> string array -> spawn_options -> child = "spawn"
  [@@mel.module "child_process"]

  external spawn_sync :
    string -> string array -> spawn_sync_options -> spawn_result = "spawnSync"
  [@@mel.module "child_process"]

  external pid : child -> int Js.nullable = "pid" [@@mel.get]
  external unref : child -> unit = "unref" [@@mel.send]
  external status : spawn_result -> int Js.nullable = "status" [@@mel.get]
  external stdout : spawn_result -> string Js.nullable = "stdout" [@@mel.get]
  external stderr : spawn_result -> string Js.nullable = "stderr" [@@mel.get]
  external error : spawn_result -> Js.Exn.t Js.nullable = "error" [@@mel.get]
  external stdin : child -> stream = "stdin" [@@mel.get]
  external output : child -> stream = "stdout" [@@mel.get]
  external errors : child -> stream = "stderr" [@@mel.get]
  external on_error : child -> string -> (Js.Exn.t -> unit) -> unit = "once"
  [@@mel.send]
  external on_close : child -> string -> (int Js.nullable -> unit) -> unit = "once"
  [@@mel.send]
  external stream_error : stream -> string -> (Js.Exn.t -> unit) -> unit = "once"
  [@@mel.send]
  external on_data : stream -> string -> (string -> unit) -> unit = "on"
  [@@mel.send]
  external set_encoding : stream -> string -> unit = "setEncoding" [@@mel.send]
  external write : stream -> string -> bool = "write" [@@mel.send]
  external end_input : stream -> unit = "end" [@@mel.send]
  external kill : child -> string -> bool = "kill" [@@mel.send]
end

external error_code : Js.Exn.t -> string option = "code" [@@mel.get]

let js_error_message exn =
  match Js.Exn.asJsExn exn with
  | Some error ->
      Option.value (Js.Exn.message error) ~default:(Printexc.to_string exn)
  | None -> Printexc.to_string exn

let js_error_code exn =
  match Js.Exn.asJsExn exn with Some error -> error_code error | None -> None

let unix_error_of_code = function
  | Some "EAGAIN" -> EAGAIN
  | Some "EWOULDBLOCK" -> EWOULDBLOCK
  | Some "ETIMEDOUT" -> ETIMEDOUT
  | Some ("ENOENT" | "ESRCH") -> ESRCH
  | Some ("EACCES" | "EPERM") -> EPERM
  | _ -> EPERM

let raise_error ?error op detail exn =
  let detail =
    let message = js_error_message exn in
    if String.trim message = "" then detail else message
  in
  let error =
    Option.value error ~default:(unix_error_of_code (js_error_code exn))
  in
  raise (Cli_unix_error (error, op, detail))

let run_unit op detail fn = try fn () with exn -> raise_error op detail exn

let mkdir path perm =
  run_unit "mkdir" path (fun () ->
      Fs.mkdir_sync path (Fs.mkdir_options ~mode:perm ()))

let rmdir path = run_unit "rmdir" path (fun () -> Node.Fs.rmdirSync path)

let mkdir_exclusive path perm =
  try
    Fs.mkdir_sync path (Fs.mkdir_options ~mode:perm ());
    Created
  with exn -> (
    match js_error_code exn with
    | Some "EEXIST" -> Already_exists
    | _ -> raise_error "mkdir" path exn)

let file_exists = Node.Fs.existsSync

let is_directory path =
  try Fs.is_directory (Fs.stat_sync path) with _ -> false

let readdir path =
  try Node.Fs.readdirSync path with exn -> raise_error "readdir" path exn

let rec mkdir_p path =
  if path = "" || path = Filename.dirname path || file_exists path then ()
  else (
    mkdir_p (Filename.dirname path);
    match mkdir_exclusive path 0o755 with Created | Already_exists -> ())

let write_text_file path content =
  run_unit "write" path (fun () -> Node.Fs.writeFileAsUtf8Sync path content)

let read_text_file path =
  try Node.Fs.readFileAsUtf8Sync path with exn -> raise_error "read" path exn

let read_stdin_all () =
  try Fs.read_fd_utf8_sync 0 with exn -> raise_error "read" "stdin" exn

let write_binary_file path content =
  run_unit "write" path (fun () -> Node.Fs.writeFileSync path content `latin1)

let read_binary_file path =
  try Node.Fs.readFileSync path `latin1
  with exn -> raise_error "read" path exn

external open_read_fd : string -> string -> int = "openSync" [@@mel.module "fs"]

external read_fd : int -> Node.Buffer.t -> int -> int -> int -> int = "readSync"
[@@mel.module "fs"]

external close_fd : int -> unit = "closeSync" [@@mel.module "fs"]

let read_binary_prefix path count =
  run_unit "read" path (fun () ->
      let fd = open_read_fd path "r" in
      let result =
        try
          let buffer = Node.Buffer.fromString (String.make count '\000') in
          let rec fill offset =
            if offset = count then count
            else
              let read = read_fd fd buffer offset (count - offset) offset in
              if read <= 0 then offset else fill (offset + read)
          in
          let length = fill 0 in
          let text = Node.Buffer.toString ~encoding:`latin1 buffer in
          let prefix =
            if length = count then text else String.sub text 0 length
          in
          Ok prefix
        with exn -> Error exn
      in
      match result with
      | Ok prefix ->
          close_fd fd;
          prefix
      | Error exn ->
          (try close_fd fd with _ -> ());
          raise exn)

let copy_file source destination =
  run_unit "copy" source (fun () -> Fs.copy_file_sync source destination)

let remove_tree path =
  run_unit "rm" path (fun () ->
      Fs.rm_sync path (Fs.rm_options ~recursive:true ~force:true ()))

(* A download preflight needs the account's normal KV root but a private
   graph store. Only the process that created it can stop this worker. *)
let preflight_stops = Hashtbl.create 1

let stop_preflight repo owner_source dir storage =
  Lifecycle.stop storage repo owner_source
  |> Lifecycle.of_promise
  |> Cli_effect.map (function
    | Error err when err.code <> "server-not-found" -> Error err
    | _ ->
        remove_tree dir;
        Ok ())

let stop_graph_runtime ~root_dir ~repo ~owner_source =
  match Hashtbl.find_opt preflight_stops (root_dir, repo) with
  | None -> stop_worker ~root_dir ~repo ~owner_source
  | Some stop -> Lazy.force stop

let start_graph_runtime ~root_dir ~repo ~script ~owner_source ~create_empty_db
    ~generation =
  let start storage generation =
    start_worker storage ~repo ~script ~owner_source ~create_empty_db
      ~generation
  in
  match (create_empty_db, generation) with
  | true, None -> (
      let open Cli_effect.Infix in
      mkdir_p root_dir;
      let dir = Filename.concat root_dir ("." ^ repo) in
      mkdir dir 0o700;
      let storage =
        Lifecycle.resolve_storage root_dir (Filename.concat dir "graphs")
      in
      let startup =
        Lifecycle.create storage repo false |> Lifecycle.of_promise >>= function
        | Error err -> Cli_effect.pure (Error err)
        | Ok generation -> start storage (Some generation)
      in
      (* A signal may arrive during admission or normal shutdown. Wait for
         registration and share one stop operation with the caller's finally. *)
      let interrupted = ref false in
      let interrupt () =
        interrupted := true;
        ignore (stop_graph_runtime ~root_dir ~repo ~owner_source)
      in
      let stop =
        lazy
          (Cli_effect.finally
             (startup >>= fun _ -> stop_preflight repo owner_source dir storage)
             (fun () ->
               Process.off Process.current "SIGINT" interrupt;
               Hashtbl.remove preflight_stops (root_dir, repo);
               if !interrupted then exit 130;
               Cli_effect.pure ()))
      in
      Hashtbl.add preflight_stops (root_dir, repo) stop;
      Process.on Process.current "SIGINT" interrupt;
      startup >>= function
      | Ok _ as result when not !interrupted -> Cli_effect.pure result
      | result -> (
          Lazy.force stop >>= function
          | Error cleanup -> Cli_effect.pure (Error cleanup)
          | Ok () -> Cli_effect.pure result))
  | _ -> start (Lifecycle.storage root_dir) generation

let rename source destination =
  run_unit "rename" source (fun () -> Node.Fs.renameSync source destination)

let getpid () = Process.pid

let process_running pid =
  pid > 0
  &&
    try
      Process.kill pid 0;
      true
    with exn -> (
      match js_error_code exn with Some "ESRCH" -> false | _ -> true)

let chmod path perm = run_unit "chmod" path (fun () -> Fs.chmod_sync path perm)

let access path permissions =
  let flag =
    Rrbvec.fold_left
      (fun acc -> function R_OK -> acc lor 4 | W_OK -> acc lor 2)
      0 permissions
  in
  try Fs.access_sync path flag
  with _ ->
    if file_exists path then raise (Cli_unix_error (EPERM, "access", path))
    else raise (Cli_unix_error (ESRCH, "access", path))

let stat path =
  try
    let stat = Fs.stat_sync path in
    { st_size = Fs.size stat; st_mtime = Fs.mtime_ms stat /. 1000. }
  with exn -> raise_error "stat" path exn

let environment () =
  Node.Process.process##env |> Js.Dict.entries
  |> Array.map (fun (key, value) -> key ^ "=" ^ value)

let gethostname () = try Os.hostname () with _ -> ""
let openfile _path _flags _perm = 0
let close _fd = ()

let copy_env ?(inherit_parent = true) env =
  let result = Js.Dict.empty () in
  if inherit_parent then
    Node.Process.process##env |> Js.Dict.entries
    |> Array.iter (fun (key, value) -> Js.Dict.set result key value);
  Array.iter
    (fun entry ->
      match String.index_opt entry '=' with
      | None -> ()
      | Some index ->
          Js.Dict.set result (String.sub entry 0 index)
            (String.sub entry (index + 1) (String.length entry - index - 1)))
    env;
  result

let stdio_ignore =
  [|
    Js.Json.string "ignore"; Js.Json.string "ignore"; Js.Json.string "ignore";
  |]

let spawn_detached command args env =
  let child =
    Child_process.spawn command (Rrbvec.to_array args)
      (Child_process.spawn_options ~detached:true ~stdio:stdio_ignore
         ~env:(copy_env env) ~shell:false ())
  in
  Child_process.unref child;
  Child_process.pid child |> Js.Nullable.toOption |> Option.value ~default:0

let windows_verbatim_spawn_options env : Child_process.spawn_options =
  let make : string Js.Dict.t -> Js.Json.t array -> Child_process.spawn_options
      =
    [%mel.raw
      {|
function (env, stdio) {
  return {
    detached: true,
    stdio: stdio,
    env: env,
    shell: false,
    windowsVerbatimArguments: true
  };
}
|}]
  in
  make (copy_env env) stdio_ignore

let spawn_detached_windows_verbatim command args env =
  let child =
    Child_process.spawn command (Rrbvec.to_array args)
      (windows_verbatim_spawn_options env)
  in
  Child_process.unref child;
  Child_process.pid child |> Js.Nullable.toOption |> Option.value ~default:0

let nullable_string_default value =
  value |> Js.Nullable.toOption |> Option.value ~default:""

let run_process_capture command args env =
  let result =
    Child_process.spawn_sync command (Rrbvec.to_array args)
      (Child_process.spawn_sync_options ~encoding:"utf8" ~env:(copy_env env)
         ~shell:false ())
  in
  let status =
    result |> Child_process.status |> Js.Nullable.toOption
    |> Option.value ~default:1
  in
  let stderr =
    match result |> Child_process.error |> Js.Nullable.toOption with
    | Some error ->
        Option.value (Js.Exn.message error)
          ~default:(nullable_string_default (Child_process.stderr result))
    | None -> nullable_string_default (Child_process.stderr result)
  in
  {
    status;
    stdout = nullable_string_default (Child_process.stdout result);
    stderr;
  }

let start_process ~cwd ~env ~on_stdout command args =
  let open Child_process in
  let pending, resolver = Cli_effect.wait () in
  let child =
    spawn command (Rrbvec.to_array args)
      (spawn_options ~cwd ~env:(copy_env ~inherit_parent:false env) ~shell:false ())
  in
  let failure = ref None in
  let record_failure exn =
    if Option.is_none !failure then failure := Some exn
  in
  let stop () = ignore (kill child "SIGKILL") in
  let collect stream on_chunk =
    set_encoding stream "utf8";
    on_data stream "data" (fun chunk ->
        if Option.is_none !failure then (
          try on_chunk chunk with exn ->
            record_failure exn;
            stop ()))
  in
  let timer =
    Js.Global.setTimeout
      ~f:(fun () ->
        record_failure (Failure "Worker exceeded its time limit");
        stop ())
      1_800_000
  in
  on_error child "error" (fun _ ->
      record_failure (Failure ("Could not start " ^ command)));
  on_close child "close" (fun code ->
      Js.Global.clearTimeout timer;
      match !failure with
      | Some exn -> Cli_effect.wakeup resolver (Error exn)
      | None ->
          Cli_effect.wakeup resolver (Ok (Option.value ~default:1 (Js.Nullable.toOption code))));
  collect (output child) on_stdout;
  collect (errors child) ignore;
  let input_stream = stdin child in
  stream_error input_stream "error" (fun _ ->
      record_failure (Failure "Could not send input to the worker");
      stop ());
  { write = (fun text -> ignore (write input_stream text));
    close_input = (fun () -> end_input input_stream); stop;
    finished = Cli_effect.bind pending (function
      | Ok status -> Cli_effect.pure status
      | Error exn -> Cli_effect.error exn) }

let kill pid signal =
  try Process.kill pid signal
  with _ -> raise (Cli_unix_error (ESRCH, "kill", string_of_int pid))

let unquote_double_quoted value =
  let len = String.length value in
  if len > 1 && value.[0] = '"' && value.[len - 1] = '"' then
    String.sub value 1 (len - 2)
  else value

let windows_start_url_command url =
  "start \"\" \"" ^ unquote_double_quoted url ^ "\""

let open_url url =
  try
    let platform = Node.Process.process##platform in
    let command, args =
      match platform with
      | "darwin" -> ("open", Rrbvec.of_array [| url |])
      | "linux" -> ("xdg-open", Rrbvec.of_array [| url |])
      | "win32" ->
          ( "cmd.exe",
            Rrbvec.of_array [| "/d"; "/c"; windows_start_url_command url |] )
      | _ -> raise (Cli_unix_error (EPERM, "open", url))
    in
    ignore
      ((if platform = "win32" then spawn_detached_windows_verbatim
        else spawn_detached)
         command args (environment ())
        : int);
    true
  with _ -> false

let write_stdout text = ignore (Process.write Process.stdout text : bool)
