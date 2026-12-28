open Chats_core

type outcome = {code:int; output:string}

let home () =
  match Sys.getenv_opt "HOME" with
  | Some value -> value
  | None ->
      match Sys.getenv_opt "USERPROFILE" with
      | Some value -> value
      | None -> Filename.get_temp_dir_name ()

let binary () =
  let home = home () in
  let executable = if Sys.win32 then "claude.exe" else "claude" in
  let candidates =
    [ Sys.getenv_opt "LOGSEQ_CLAUDE_BIN"
    ; Some (Filename.concat (Filename.concat home ".local/bin") executable)
    ; Some "/opt/homebrew/bin/claude"
    ; Some "/usr/local/bin/claude"
    ; Some "/usr/bin/claude" ]
  in
  match List.find_opt (fun path -> not (Filename.is_relative path) && Sys.file_exists path)
          (List.filter_map Fun.id candidates) with
  | Some path -> path
  | None -> raise (Problem "claude-missing")

let environment max_output =
  let required =
    [ "HOME=" ^ home ()
    ; "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1" ]
  in
  let required = match Sys.getenv_opt "PATH" with
    | Some path -> ("PATH=" ^ path) :: required
    | None -> required in
  let required = match max_output with
    | Some n -> ("CLAUDE_CODE_MAX_OUTPUT_TOKENS=" ^ string_of_int n) :: required
    | None -> required in
  let copied =
    List.filter_map
      (fun key -> Option.map (fun value -> key ^ "=" ^ value) (Sys.getenv_opt key))
      [ "USERPROFILE"; "SystemRoot"; "TMPDIR"; "TEMP"; "LANG"; "XDG_RUNTIME_DIR"
      ; "DISPLAY"; "DBUS_SESSION_BUS_ADDRESS" ]
  in
  copied @ required

let close_noerr fd = try Unix.close fd with Unix.Unix_error _ -> ()

let rec write_all fd data off =
  let remaining = String.length data - off in
  if remaining > 0 then
    let written = Unix.write_substring fd data off remaining in
    if written = 0 then raise End_of_file else write_all fd data (off + written)

let rec remove_tree path =
  match Unix.lstat path with
  | stat when stat.Unix.st_kind = Unix.S_DIR ->
      let dir = Unix.opendir path in
      (try
         while true do
           let entry = Unix.readdir dir in
           if entry <> "." && entry <> ".." then remove_tree (Filename.concat path entry)
         done
       with End_of_file -> Unix.closedir dir);
      Unix.rmdir path
  | _ -> Unix.unlink path

let remove_tree_noerr path = try remove_tree path with Unix.Unix_error _ -> ()

let make_temp_dir () =
  let rec attempt count =
    if count = 0 then raise (Problem "network");
    let path = Filename.concat (Filename.get_temp_dir_name ()) ("logseq-chat-" ^ random 12) in
    try Unix.mkdir path 0o700; path
    with Unix.Unix_error (Unix.EEXIST, _, _) -> attempt (count - 1)
  in
  attempt 8

let strip_cr line =
  let length = String.length line in
  if length > 0 && line.[length - 1] = '\r' then String.sub line 0 (length - 1) else line

let with_setup f =
  let cwd = make_temp_dir () and cleanup = ref [] in
  let own fd =
    let closed = ref false in
    let close () = if not !closed then (closed := true; close_noerr fd) in
    cleanup := close :: !cleanup;
    fd, close in
  let pipe () =
    let r, w = Unix.pipe ~cloexec:true () in
    own r, own w in
  Fun.protect ~finally:(fun () ->
    List.iter (fun close -> close ()) !cleanup;
    remove_tree_noerr cwd) (fun () ->
    let input = pipe () in
    let output = pipe () in
    let null_device = if Sys.win32 then "NUL" else "/dev/null" in
    let stderr, _ = own (Unix.openfile null_device [Unix.O_WRONLY] 0) in
    f cwd input output stderr)

let run job ?on_event ?max_output args input =
  poll job;
  let bin = binary () in
  with_setup (fun cwd ((stdin_r, close_read_end), (stdin_w, close_writer))
      ((stdout_r, _), (stdout_w, close_write_end)) stderr ->
  let pid = Atomic.make None in
  let finished = Atomic.make false in
  let kill () =
    match Atomic.get pid with
    | Some child when not (Atomic.get finished) ->
        (try Unix.kill child Sys.sigkill with Unix.Unix_error _ -> ())
    | _ -> ()
  in
  with_cancel job kill (fun () ->
    let writer_thread = ref None in
    let writer_joined = ref false in
    let writer_error = ref None in
    let wait_status = ref None in
    let reap () =
      match !wait_status, Atomic.get pid with
      | Some code, _ -> code
      | None, Some child ->
          let _, status = Unix.waitpid [] child in
          let code = match status with
            | Unix.WEXITED code -> code
            | Unix.WSIGNALED _ | Unix.WSTOPPED _ -> -1
          in
          wait_status := Some code;
          Atomic.set finished true;
          code
      | None, None -> -1
    in
    let join_writer () =
      if not !writer_joined then begin
        writer_joined := true;
        Option.iter Thread.join !writer_thread
      end
    in
    Fun.protect
      ~finally:(fun () ->
        if !wait_status = None then kill ();
        (try ignore (reap ()) with Unix.Unix_error _ -> ());
        join_writer ())
      (fun () ->
        let child =
          Spawn.spawn
            ~env:(Spawn.Env.of_list (environment max_output))
            ~cwd:(Spawn.Working_dir.Path cwd)
            ~prog:bin
            ~argv:(bin :: args)
            ~stdin:stdin_r
            ~stdout:stdout_w
            ~stderr
            ()
        in
        Atomic.set pid (Some child);
        close_read_end ();
        close_write_end ();
        poll job;
        let write_input () =
          (try write_all stdin_w input 0
           with
           | Unix.Unix_error (Unix.EPIPE, _, _) -> ()
           | exn -> writer_error := Some exn);
          close_writer ()
        in
        writer_thread := Some (Thread.create write_input ());
        let output = Buffer.create 1024 in
        let line = Buffer.create 1024 in
        let size = ref 0 in
        let handle_line () =
          let text = strip_cr (Buffer.contents line) in
          Buffer.clear line;
          match on_event with
          | Some emit -> emit (Yojson.Safe.from_string text)
          | None -> ()
        in
        let rec scan chunk start =
          if start < String.length chunk then
            match String.index_from_opt chunk start '\n' with
            | None ->
                Buffer.add_substring line chunk start (String.length chunk - start)
            | Some newline ->
                Buffer.add_substring line chunk start (newline - start);
                handle_line ();
                scan chunk (newline + 1)
        in
        let buf = Bytes.create 65536 in
        let rec read_loop () =
          poll job;
          let count = Unix.read stdout_r buf 0 (Bytes.length buf) in
          if count > 0 then begin
            size := !size + count;
            if !size > 8 * limit then begin
              kill ();
              raise (Problem "large")
            end;
            let chunk = Bytes.sub_string buf 0 count in
            (match on_event with
             | None -> Buffer.add_string output chunk
             | Some _ -> ());
            if Option.is_some on_event then scan chunk 0;
            read_loop ()
          end
        in
        read_loop ();
        if Buffer.length line > 0 then handle_line ();
        poll job;
        let code = reap () in
        join_writer ();
        (match !writer_error with
         | Some exn -> raise exn
         | None -> ());
        poll job;
        {code; output=Buffer.contents output})))
