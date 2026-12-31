(* Exercise the application's actual login shell, PTY and renderer together.
   A computed result distinguishes shell output from an echoed command. *)
module T = Terminal_pane

let session = "pty-test"

let read_screen () =
  ignore (T.pump_all ());
  let frame = Option.get (T.frame session) in
  let rows = Array.map (fun (row : Ghostty.row) ->
    let text = Buffer.create frame.cols in
    Array.iter (fun (cell : Ghostty.cell) -> Buffer.add_string text cell.text) row.cells;
    String.trim (Buffer.contents text)) frame.viewport_rows in
  frame, rows

let await_result expected =
  let deadline = Unix.gettimeofday () +. 12. in
  let rec wait () =
    let frame, rows = read_screen () in
    if Array.exists (( = ) expected) rows then frame
    else if Unix.gettimeofday () >= deadline then failwith "No matching shell output"
    else (Unix.sleepf 0.02; wait ())
  in
  wait ()

let run ~exit suffix =
  Fun.protect ~finally:T.shutdown (fun () ->
    T.start session;
    T.resize session ~cols:96 ~rows:28 ~cell_width:8 ~cell_height:18;
    if Sys.win32 then
      T.input_text session ("set /a result=17*31\recho VT-%result%" ^ suffix ^ "\r")
    else
      (* A fast write can echo before the first prompt. Give the computed
         marker its own row even when the prompt arrives after that echo. *)
      T.input_text session ("result=$((17*31)); echo; echo VT-${result}" ^ suffix ^ "\r");
    let frame = await_result ("VT-527" ^ suffix) in
    assert (frame.cols = 96 && frame.rows = 28);
    T.reconcile [session];
    T.start session;
    T.resize session ~cols:84 ~rows:30 ~cell_width:8 ~cell_height:18;
    let command = if Sys.win32 then "echo AGAIN-%result%" else "echo; echo AGAIN-${result}" in
    T.input_text session (command ^ suffix ^ "\r");
    let resized = await_result ("AGAIN-527" ^ suffix) in
    assert (resized.cols = 84 && resized.rows = 30);
    if exit then begin
      T.input_text session "exit\r";
      let deadline = Unix.gettimeofday () +. 5. in
      while T.running session && Unix.gettimeofday () < deadline do
        ignore (T.pump_all ());
        Unix.sleepf 0.02
      done;
      assert (not (T.running session));
      assert (Option.is_some (T.frame session))
    end;
    T.reconcile [];
    assert (T.frame session = None))

let clipboard_roundtrip suffix =
  let written = ref None in
  Fun.protect
    ~finally:(fun () ->
      T.shutdown ();
      T.set_clipboard_io ~read:(fun () -> None) ~write:(fun _ -> false))
    (fun () ->
      T.start session;
      T.resize session ~cols:96 ~rows:28 ~cell_width:8 ~cell_height:18;
      let pasted_command =
        (if Sys.win32 then "echo CLIP-6174" else "echo; echo CLIP-6174") ^ suffix
      in
      T.set_clipboard_io
        ~read:(fun () -> Some pasted_command)
        ~write:(fun text -> written := Some text; true);
      T.copy_to_clipboard ("terminal-copy" ^ suffix);
      assert (!written = Some ("terminal-copy" ^ suffix));
      T.paste_clipboard session;
      T.input_text session "\r";
      ignore (await_result ("CLIP-6174" ^ suffix));
      T.reconcile [];
      assert (T.frame session = None))

let () =
  (* Use POSIX syntax regardless of the developer's interactive shell. *)
  if not Sys.win32 then Unix.putenv "SHELL" "/bin/sh";
  List.iter (fun suffix ->
    run ~exit:true suffix;
    run ~exit:false suffix;
    clipboard_roundtrip suffix) [""; Unicode_samples.terminal_pty]
