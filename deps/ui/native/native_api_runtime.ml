let api_fn method_name =
  match List.assoc_opt method_name Sdk_api.api_methods with
  | Some fn -> fn
  | None -> invalid_arg ("unknown SDK API method: " ^ method_name)

let positional_arg args index =
  if index < Array.length args then args.(index) else Js.Json.JNull

let error_message error = Printexc.to_string error

let invoke_on_main ?(timeout_seconds = 42.) method_name args =
  let lock = Mutex.create () in
  let condition = Condition.create () in
  let outcome = ref None in
  let deliver value =
    Mutex.lock lock;
    if !outcome = None then begin
      outcome := Some value;
      Condition.signal condition
    end;
    Mutex.unlock lock
  in
  Host.enqueue (fun () ->
      try
        let fn = api_fn method_name in
        let promise =
          fn (positional_arg args 0) (positional_arg args 1)
            (positional_arg args 2) (positional_arg args 3)
        in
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
  ignore
    (Thread.create
       (fun () ->
         Thread.delay timeout_seconds;
         deliver (Error "desktop API invocation timed out"))
       ());
  Mutex.lock lock;
  while !outcome = None do
    Condition.wait condition lock
  done;
  let result = Option.get !outcome in
  Mutex.unlock lock;
  result
