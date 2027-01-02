let api_fn = function
  | "close_msg" -> Sdk_ui.close_msg
  | "set_theme_mode" ->
      (fun mode _ _ _ ->
        match Sdk_util.arg_string mode with
        | Some (("dark" | "light" | "system") as mode) ->
            Settings_view.use_mode mode;
            Sdk_util.resolved_nil
        | _ -> invalid_arg "Expected dark, light or system for setThemeMode")
  | method_name ->
      match List.assoc_opt method_name Sdk_api.api_methods with
      | Some fn -> fn
      | None -> invalid_arg ("unknown SDK API method: " ^ method_name)

let positional_arg args index =
  if index < Array.length args then args.(index) else Js.Json.JNull

let error_message error = Printexc.to_string error

let call_on_main ~timeout_seconds call =
  let lock = Mutex.create () in
  let read_fd, write_fd =
    if Sys.win32 then Unix.socketpair ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0
    else Unix.pipe ~cloexec:true () in
  let outcome = ref None in
  let deliver value =
    Mutex.protect lock (fun () ->
      if !outcome = None then begin
        outcome := Some value;
        Unix.close write_fd
      end)
  in
  let timeout = Error "desktop API invocation timed out" in
  let wait () =
    Host.enqueue (fun () ->
      try
        let promise = call () in
        ignore
          (Js.Promise.catch
             (fun error ->
               deliver (Error (error_message error));
               Js.Promise.resolve Js.Json.JNull)
             (Js.Promise.then_
                (fun value ->
                  deliver (Ok value);
                  Js.Promise.resolve Js.Json.JNull)
                promise))
      with exn -> deliver (Error (Printexc.to_string exn)));
    (* The transport thread owns the deadline even if the UI stops pumping. *)
    let deadline = Host.timer_time () +. timeout_seconds in
    let rec await () =
      let remaining = max 0. (deadline -. Host.timer_time ()) in
      match Unix.select [read_fd] [] [] remaining with
      | [], _, _ -> deliver timeout
      | _ -> ()
      | exception Unix.Unix_error (Unix.EINTR, _, _) -> await () in
    await ();
    Mutex.protect lock (fun () -> Option.get !outcome)
  in
  Fun.protect ~finally:(fun () -> deliver timeout; Unix.close read_fd) wait

let invoke_on_main ?(timeout_seconds = 42.) method_name args =
  call_on_main ~timeout_seconds (fun () ->
          match method_name with
          | "datascript_query" when Array.length args > 0 ->
              (* HTTP supplies the actual arity, including explicit null inputs. *)
              let inputs = List.tl (Array.to_list args) |> List.map Sdk_util.arg_wire in
              Sdk_read.datascript_query_with_inputs args.(0) inputs
          | _ ->
              let fn = api_fn method_name in
              fn (positional_arg args 0) (positional_arg args 1)
                (positional_arg args 2) (positional_arg args 3))
