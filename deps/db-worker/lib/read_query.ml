(* Only synchronous reads may inherit this deadline. Mixed requests and
   asynchronous handlers scope it to the individual read when it runs. *)
let run ~repo ~name f =
  Slow_query.with_read (fun () ->
      Slow_query.measure ~source:(Slow_query.Repo repo) ~operation:"read" ~caller:name
        (fun () -> Datascript.with_timeout_ms 5_000L f))

let register name f =
  Dispatcher.register name (fun args ->
      let repo = match args with Wire.String repo :: _ -> Some repo | _ -> None in
      run ~repo ~name (fun () -> f args))
