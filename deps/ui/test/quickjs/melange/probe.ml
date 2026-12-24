(* Exercise both SDK bundles in the native sandbox without a graph or a window. *)
open Plugin_protocol
module Runtime = Quickjs_runtime
module Broker = Plugin_broker

let queue = Queue.create ()
let owner = Domain.self ()
let () = Ui_task.install {
  enqueue = (fun callback -> Queue.add callback queue);
  assert_owner = (fun () -> assert (Domain.self () = owner));
}

let get = function Ok x -> x | Error e -> failwith (error_name e)

let await runtime task =
  let result = ref None in
  ignore (Ui_task.catch
    (Ui_task.bind task (fun x -> result := Some (Ok x); Ui_task.resolve ()))
    (fun exn -> result := Some (Error exn); Ui_task.resolve ()));
  let deadline = Unix.gettimeofday () +. 3. in
  while !result = None do
    if Unix.gettimeofday () > deadline then failwith "Plugin timed out";
    ignore (Runtime.pump runtime);
    Option.iter (fun callback -> callback ()) (Queue.take_opt queue)
  done;
  match Option.get !result with Ok x -> get x | Error exn -> raise exn

let rec controls = function
  | Plugin_ui.Button b -> [b.label, Some b.on_press]
  | Text t -> [t.content, None]
  | Row r -> children r.children
  | Column c -> children c.children
  | _ -> failwith "Unexpected node"
and children nodes = List.concat_map controls (Array.to_list nodes)

let run key path exercise =
  let source = In_channel.with_open_bin path In_channel.input_all in
  let broker = Broker.create () in
  let session = Broker.open_session broker (get (plugin_id key)) [Editor_command] in
  let runtime = get (Runtime.create broker session) in
  Fun.protect ~finally:(fun () -> Runtime.close runtime; Broker.close_session broker session)
    (fun () ->
      let invoke () = Broker.begin_invocation broker session {
        current = (fun () -> true);
        get_editing_context = (fun () -> Ui_task.resolve (Error Unsupported));
      } in
      let callback = get (Runtime.load runtime ~source) in
      let activation = invoke () in
      await runtime (Runtime.invoke_read_only runtime activation callback);
      Broker.cancel broker activation;
      get (Broker.activate_commands broker session);
      let read () = Option.get (Broker.surface_tree broker session ~key) |> controls in
      let expect labels =
        let actual = List.map fst (read ()) in
        if actual <> labels then failwith (key ^ ": " ^ String.concat ", " actual) in
      let press label =
        let slot = Option.get (List.assoc label (read ())) in
        let callback = get (Runtime.event_callback runtime slot) in
        let program = await runtime (Runtime.invoke_event runtime (invoke ()) callback (Json.Object [])) in
        if actions program <> [] then failwith "Unexpected editor action" in
      exercise expect press;
      Printf.printf "PASS %s\n%!" key)

let () =
  run "layout" Sys.argv.(1) (fun expect press ->
    let check panes = expect ("Split right" :: "Split down" :: panes) in
    check ["Pane 2"; "Minimize"];
    press "Split right";
    let split = ["Pane 2"; "Minimize"; "Pane 3"; "Minimize"] in
    check split;
    press "Minimize";
    check ["Pane 3"; "Minimize"; "Restore"];
    press "Restore";
    check split;
    press "Split down";
    (* Restore focuses the restored pane, so the next split lands beside it. *)
    check ["Pane 2"; "Minimize"; "Pane 6"; "Minimize"; "Pane 3"; "Minimize"]);
  let grade (label, due) =
    run "flashcards" Sys.argv.(2) (fun expect press ->
      expect ["Capital of Japan?"; "Reveal"];
      press "Reveal";
      expect ["Tokyo"; "again - 1 minute"; "hard - 5 minutes"; "good - 10 minutes"; "easy - 6 days"];
      press label;
      expect ["Due " ^ due])
  in
  List.iter grade [
    "again - 1 minute", "1800000060000";
    "hard - 5 minutes", "1800000300000";
    "good - 10 minutes", "1800000600000";
    "easy - 6 days", "1800518400000";
  ]
