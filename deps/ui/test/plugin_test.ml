open Test_check

let model_stub = ref Model.initial

let run suite =
  Stub_dom.install ();
  Platform_web.install ~request_flush:Runtime.flush ~dom:Ui_dom_web.ops
    ~timers:Ui_dom_web.timers ~files:Ui_dom_web.files;
  Runtime.read_model := (fun () -> !model_stub);
  let timeout = Js.Global.setTimeout ~f:(fun () -> failwith "Plugin test did not finish") 10000 in
  let finish () =
    Js.Global.clearTimeout timeout;
    if !failures <> 0 then failwith (Printf.sprintf "%d failed checks" !failures);
    Js.log (Printf.sprintf "Passed %d checks" !checks)
  in
  suite ~finish
