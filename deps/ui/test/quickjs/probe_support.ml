let check name value = if not value then failwith name
let repo = "logseq_db_quickjs_ui_probe"
let model = ref Model.initial

let spin ready =
  let deadline = Unix.gettimeofday () +. 20. in
  let rec loop () =
    Host.drain ();
    if not (ready ()) then begin
      if Unix.gettimeofday () > deadline then failwith "ui probe deadline";
      Thread.delay 0.001;
      loop ()
    end in
  loop ()

let promise task =
  spin (fun () -> match task.Js.Promise.state with Js.Promise.Pending -> false | _ -> true);
  match task.Js.Promise.state with
  | Js.Promise.Resolved value -> value
  | Js.Promise.Rejected error -> raise error
  | Js.Promise.Pending -> assert false

let install () =
  check "owned graph root" (Sys.file_exists
    (Filename.concat (Sys.getenv "LOGSEQ_ROOT_DIR") ".quickjs-sdk-probe"));
  let owner = Thread.id (Thread.self ()) in
  Platform.install_ui_services ~paints_caret:true
    ~assert_owner:(fun () -> check "owner thread" (Thread.id (Thread.self ()) = owner))
    ~request_flush:(fun () -> ()) ~dom:Ui_dom_native.ops
    ~timers:Ui_dom_native.timers ~files:Ui_dom_native.files;
  Runtime.read_model := (fun () -> !model)

let start_graph () =
  install ();
  let worker = Worker_client.create () in
  Runtime.worker := Some worker;
  let invoke name args = promise (Worker_client.invoke worker name args) in
  ignore (invoke "thread-api/create-or-open-db" [
    Wire.String repo;
    Wire.Map [Wire.kw "config", Wire.String "{:feature/enable-git-auto-commit? false}"]]);
  model := {Model.initial with repo=Some repo};
  let scheduler = Signal.scheduler () in
  let backend = {Lui_protocol.backend_profile=Lui_protocol.profile Lui_protocol.MacOS Lui_protocol.GenericHost;
    apply_batch=(fun _ -> true)} in
  let application = Lui_runtime.create scheduler backend in
  Runtime.app_flush := (fun () -> ignore (Lui_runtime.flush application));
  Runtime.schedule_flush := (fun callback -> callback ());
  scheduler, application

module Fixture = struct
  module Runtime = struct
    let current_repo = Runtime.current_repo
    let signal_get = Runtime.signal_get
    let app_flush = Runtime.app_flush
    let flush_now = Runtime.flush_now
    let model_source = Runtime.model_source
    let hooks = Runtime.hooks
  end

  module Layout_state = Plugin_api.Layout_state

  module Layout_model = struct
    include Plugin_api.Layout_model
    let of_page = Layout_model.of_page
  end

  module Host = struct
    let drain = Host.drain
  end

  module Dialogs_state = struct
    let close_confirm = Dialogs_state.close_confirm
    let confirm = Dialogs_state.confirm
    let ensure = Dialogs_state.ensure
  end

  module Js = Plugin_api.Js
  module Ui_unicode = Plugin_api.Ui_unicode
end
