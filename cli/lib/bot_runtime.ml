open Cli_effect.Infix

module Session = Bot_session
module Manager = Bot_session_manager

type agent = Codex | Devin

let backend = function
  | Codex -> (module Bot_codex : Session.AGENT)
  | Devin -> (module Bot_devin : Session.AGENT)

(* Existing unprefixed checkpoint IDs belong to the default backend. *)
let cloud_prefix = "devin:"
let checkpoint_thread agent id =
  match agent with Codex -> id | Devin -> cloud_prefix ^ id

let resume_thread agent thread =
  match agent, thread with
  | _, None -> Ok None
  | Codex, Some id when not (String.starts_with ~prefix:cloud_prefix id) -> Ok thread
  | Devin, Some id when String.starts_with ~prefix:cloud_prefix id ->
      let offset = String.length cloud_prefix in
      Ok (Some (String.sub id offset (String.length id - offset)))
  | _ -> Error "Saved session uses a different agent. Restart the listener with its original --agent"

type t = {
  repo : Cli_primitive.repo;
  name : string;
  store : Bot_store.t;
  workspace : string;
  agent : agent;
}

let digest text = Digest.string text |> Digest.to_hex
let warn bot message = prerr_endline ("[bot " ^ bot.name ^ "] " ^ message)

let input revision (root : Bot_graph.node) =
  let outline = [ { root with children = Bot_graph.journal_input root.children } ] in
  Session.{ revision; outline_edn = Bot_graph.outline ~include_references:true outline;
    human_blocks = Bot_graph.input_uuids outline;
    legacy_digest = digest (Bot_graph.outline outline) }

let journal_observation config repo ~bot_page =
  Bot_graph.revision config repo >>= fun revision ->
  Bot_graph.journal config repo ~bot_page >>= fun roots ->
  Bot_graph.revision config repo >>= fun observed ->
  Cli_effect.pure
    (if observed <> revision then None
     else Some (List.map (fun (root : Bot_graph.node) ->
       Manager.{ root = root.uuid; input = input revision root }) roots))

let rec first_observation config repo ~bot_page =
  journal_observation config repo ~bot_page >>= function
  | Some roots -> Cli_effect.pure roots
  | None -> Cli_effect.sleep 250. >>= fun () -> first_observation config repo ~bot_page

let publication_ops bot config bot_page ~root ~attachments (result : Session.turn_result) =
  let reply_ops =
    match result.reply with
    | None -> Vec.empty
    | Some reply ->
        Bot_graph.append_ops ~bot_page ~target:root ~uuid:result.response_id
          ~title:reply.conclusion ~children:reply.details ~tasks:reply.tasks ~attachments
  in
  match result.memory with
  | [] -> Cli_effect.pure (reply_ops, false)
  | title :: children ->
      Bot_graph.memory config bot.repo ~bot_page >>= fun (page, nodes) ->
      if digest (Bot_graph.outline nodes) <> result.memory_revision then
        Cli_effect.pure (reply_ops, true)
      else
        let target, page_ops =
          match page with
          | Some (page : Bot_graph.page) -> (page.uuid, Vec.empty)
          | None ->
              let uuid = Add.generate_uuid () in
              (uuid, Vec.singleton (Bot_graph.create_memory_page_op ~bot_page uuid))
        in
        let memory_ops =
          Bot_graph.append_ops ~bot_page ~target ~uuid:result.memory_id
            ~title ~children ~tasks:[] ~attachments:Vec.empty
        in
        Cli_effect.pure (Vec.append reply_ops (Vec.append page_ops memory_ops), false)

let publish bot config bot_page ~root ~(expected : Session.input) ~directory ~active
    (result : Session.turn_result) =
  let repo = bot.repo in
  let batch = Option.bind result.reply (fun reply -> reply.attachments) in
  let cleanup () =
    match directory, batch with
    | Some directory, Some batch ->
        (try Bot_attachments.cleanup directory ~response_id:result.response_id batch
         with _ -> warn bot (root ^ " could not remove unpublished attachment files"))
    | _ -> ()
  in
  let rec check prepared =
    if not (active ()) then Cli_effect.pure Session.Root_unavailable
    else
      (* A stable worker revision covers every query used to check the outline.
         The final write compares that same revision in the worker. *)
      Bot_graph.revision config repo >>= fun revision ->
      let already_committed =
        if Option.is_some result.reply then Bot_graph.creation_revision config repo result.response_id
        else if result.memory <> [] then Bot_graph.creation_revision config repo result.memory_id
        else Cli_effect.pure None
      in
      already_committed >>= function
      | Some revision -> Cli_effect.pure (Session.Committed revision)
      | None ->
          Bot_graph.journal config repo ~bot_page >>= fun roots ->
          let current = List.find_opt (fun (node : Bot_graph.node) -> node.uuid = root) roots in
          let current = Option.map (input revision) current in
          (match current with
          | Some current when Session.same_content current expected ->
              (match prepared, batch with
              | None, Some batch ->
                  Bot_attachments.prepare directory config repo ~active ~response_id:result.response_id batch
                  >>= fun blocks -> check (Some blocks)
              | _ ->
                  let attachments = Option.value prepared ~default:Vec.empty in
                  publication_ops bot config bot_page ~root ~attachments result
                  >>= fun (ops, memory_changed) ->
                  if not (active ()) then Cli_effect.pure Session.Root_unavailable
                  else
                    Bot_graph.commit config repo ~revision ops >>= fun committed ->
                    if committed then (
                      if memory_changed then
                        warn bot "Memory page changed during the turn. Skipped saving new memory.";
                      Cli_effect.pure (Session.Committed revision))
                    else check prepared)
          | _ ->
              Bot_graph.revision config repo >>= fun observed ->
              if observed <> revision then check prepared
              else (
                if active () then cleanup ();
                match current with
                | Some current -> Cli_effect.pure (Session.Input_changed current)
                | None -> Cli_effect.pure Session.Root_unavailable))
  in
  check None

type active_run = {
  session : Manager.session;
  run : Session.run_id;
  mutable input : Session.input;
  mutable agent_run : Session.agent_run option;
}

let watch bot config (bot_page : Bot_graph.page) ~startup ~roots ~directory =
  let scope =
    Manager.{ graph = Cli_primitive.string_of_repo bot.repo; bot_page = bot_page.uuid; startup }
  in
  let manager = ref (Result.get_ok (Manager.initial scope)) in
  let active = Hashtbl.create 8 in
  let watching = ref true in
  let dirty = ref true in
  let next_scan = ref 0. in
  let sequence = ref 0 in
  let stop_watching = ref (fun () -> Cli_effect.pure ()) in
  let next_subscription = ref 0. in
  let rec send event =
    if !watching then (
      let transition = Manager.step !manager event in
      manager := transition.next;
      List.iter dispatch transition.effects)
  and dispatch = function
    | Manager.Open_session session ->
        let result =
          try
            match Bot_store.load bot.store session.key with
            | None -> Manager.New
            | Some snapshot -> Manager.Restored { snapshot; outcomes = [] }
          with exn -> Manager.Open_failed (Printexc.to_string exn)
        in
        send (Manager.Session_opened { session; result })
    | Manager.Dispatch { session; checkpoint; effects } ->
        (match Bot_store.save bot.store session.key checkpoint with
        | () -> List.iter (execute session) effects
        | exception exn ->
            send (Manager.Session_blocked { session; reason = Printexc.to_string exn }))
    | Manager.Report_failure { key; reason } ->
        let running = Hashtbl.find_opt active key.root in
        Hashtbl.remove active key.root;
        Option.iter (fun slot -> Option.iter (fun run -> run.Session.stop ()) slot.agent_run) running;
        warn bot (key.root ^ " " ^ reason ^ ". Retrying the session in 5 seconds.");
        Cli_effect.on_any (Cli_effect.sleep 5_000.)
          (fun () -> send (Manager.Retry_session key.root)) ignore
  and execute (session : Manager.session) instruction =
    let root = session.key.root in
    let event event = send (Manager.Session_event { session; event }) in
    let block exn = send (Manager.Session_blocked { session; reason = Printexc.to_string exn }) in
    match instruction with
    | Session.Steer { run; input } ->
        (match Hashtbl.find_opt active root with
        | Some slot when slot.session = session && slot.run = run ->
            slot.input <- input;
            Option.iter (fun run -> run.Session.steer input) slot.agent_run
        | _ -> ())
    | Session.Acknowledge ids ->
        let rec acknowledge () =
          if !watching && Manager.is_open !manager session then
            Cli_effect.on_any
              (Cli_effect.pure () >>= fun () -> Bot_graph.acknowledge config bot.repo ~bot_page ids)
              (fun () -> event (Session.Acknowledged ids))
              (fun exn ->
                warn bot (root ^ " could not acknowledge input. " ^ Printexc.to_string exn);
                Cli_effect.on_any (Cli_effect.sleep 5_000.) acknowledge ignore)
        in
        acknowledge ()
    | Session.Publish { run; expected; result; _ } ->
        Cli_effect.on_any (Cli_effect.pure () >>= fun () ->
          publish bot config bot_page ~root ~expected ~directory ~active:(fun () -> !watching) result)
          (fun outcome -> event (Session.Publication_finished (run, outcome)))
          block
    | Session.Start { run; thread; input; _ } ->
        let slot = { session; run; input; agent_run = None } in
        Hashtbl.replace active root slot;
        let current () =
          !watching
          && Option.exists (fun active_slot -> active_slot == slot) (Hashtbl.find_opt active root)
        in
        let finish outcome =
          if current () then (
            Hashtbl.remove active root;
            event outcome)
        in
        let launch () =
          Bot_graph.memory config bot.repo ~bot_page >>= fun (_, nodes) ->
          if not (current ()) then Cli_effect.pure ()
          else if not (Manager.is_eligible !manager session) then (
            finish (Session.Start_deferred run);
            Cli_effect.pure ())
          else
            let memory_revision = digest (Bot_graph.outline nodes) in
            let on_thread id =
              if not (current ()) then failwith "Bot session was closed"
              else if not (Manager.is_eligible !manager session) then (
                finish (Session.Start_deferred run);
                failwith "Bot root is no longer eligible");
              event (Session.Thread_bound (run, checkpoint_thread bot.agent id));
              if not (current ()) then failwith "Could not checkpoint the Bot thread"
            in
            let completed =
              match resume_thread bot.agent thread with
              | Error reason -> Cli_effect.pure (Error (slot.input.revision, reason))
              | Ok thread ->
                  let module Agent = (val backend bot.agent) in
                  let agent_run = Agent.start ~workspace:bot.workspace ~thread ~on_thread
                    ~memory:(Bot_graph.outline ~include_references:true nodes) slot.input
                  in
                  slot.agent_run <- Some agent_run;
                  agent_run.completed
            in
            completed >>= fun outcome ->
            (match outcome with
            | Ok (applied, reply, memory) ->
                let result =
                  Session.{ reply; memory; memory_revision;
                    response_id = Add.generate_uuid (); memory_id = Add.generate_uuid () }
                in
                finish (Session.Finished { run; applied; result })
            | Error (applied, reason) when current () ->
                warn bot (root ^ " " ^ reason ^ ". Edit the block to retry.");
                finish (Session.Failed (run, applied))
            | Error _ -> ());
            Cli_effect.pure ()
        in
        Cli_effect.on_any (Cli_effect.pure () >>= launch) ignore (fun exn ->
          if current () then (
            finish (Session.Start_deferred run);
            block exn))
  in
  let on_event kind _ =
    if Edn_util.keyword_to_string kind = "sync-db-changes" then dirty := true;
    Cli_effect.pure ()
  in
  let subscribe now =
    if now < !next_subscription then Cli_effect.pure ()
    else
      !stop_watching () >>= fun () ->
      next_subscription := now +. 30_000.;
      Cli_effect.catch
        (Transport.connect_events config on_event >>= fun subscription ->
         stop_watching := subscription.close;
         Cli_effect.pure ())
        (fun _ -> Cli_effect.pure ())
  in
  let finished, resolver = Cli_effect.wait () in
  let observe roots =
    incr sequence;
    send (Manager.Journal_observed { sequence = !sequence; roots })
  in
  let poll () =
    let now = Time.now () |> Time.time_to_epoch_ms |> Int64.to_float in
    subscribe now >>= fun () ->
    (if !dirty || now >= !next_scan then (
       dirty := false;
       next_scan := now +. 5_000.;
       Cli_effect.map
         (function None -> dirty := true | Some roots -> observe roots)
         (journal_observation config bot.repo ~bot_page))
     else Cli_effect.pure ())
    >>= fun () -> Cli_effect.sleep 250.
  in
  let rec loop () =
    Cli_effect.on_any (Cli_effect.pure () >>= poll) (fun () -> loop ()) (Cli_effect.wakeup resolver)
  in
  observe roots;
  loop ();
  Cli_effect.finally (finished >>= Cli_effect.error) (fun () ->
    watching := false;
    let runners =
      Hashtbl.to_seq_values active |> List.of_seq |> List.filter_map (fun slot -> slot.agent_run)
    in
    List.iter (fun runner -> runner.Session.stop ()) runners;
    Cli_effect.both (!stop_watching ())
      (Cli_effect.all (Vec.of_list (List.map (fun runner -> runner.Session.completed) runners)))
    |> Cli_effect.map ignore)

let listen cli_config bot =
  let directory =
    if Option.is_none cli_config.Cli_config.base_url then Some (Asset_file.directory cli_config bot.repo)
    else None
  in
  let finished, resolver = Cli_effect.wait () in
  let startup = ref None in
  let fail exn =
    Cli_effect.wakeup resolver (Error (Error.make Error.Exception (Printexc.to_string exn)))
  in
  let rec run ~started =
    let connected = ref started in
    let watch_graph =
      (Server_runtime.ensure_server cli_config bot.repo ~create_empty_db:false
       >>= function
       | Error error -> Cli_effect.pure (Error error)
       | Ok config ->
           Bot_graph.register_page config bot.repo bot.name >>= fun bot_page ->
           Bot_graph.ensure_memory_page config bot.repo ~bot_page >>= fun () ->
           connected := true;
           first_observation config bot.repo ~bot_page >>= fun roots ->
           let baseline =
             match !startup with
             | Some (uuid, baseline) when uuid = bot_page.uuid -> baseline
             | _ ->
                 startup := Some (bot_page.uuid, roots);
                 warn bot ("Listening for [[" ^ bot.name ^ "]] in today's Journal.");
                 roots
           in
           watch bot config bot_page ~startup:baseline ~roots ~directory >>= fun () ->
           Cli_effect.pure (Ok ()))
    in
    Cli_effect.on_any watch_graph (Cli_effect.wakeup resolver)
      (fun exn ->
        let message = Printexc.to_string exn in
        if !connected then (
          warn bot ("Graph scan failed. Retrying in 5 seconds. " ^ message);
          Cli_effect.on_any (Cli_effect.sleep 5_000.) (fun () -> run ~started:true) fail)
        else fail exn)
  in
  run ~started:false;
  finished
