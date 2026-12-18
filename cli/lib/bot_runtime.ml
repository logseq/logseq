open Cli_effect.Infix

module Session = Bot_session
module Manager = Bot_session_manager

type agent = Codex | Devin

let backend ~report_directory = function
  | Codex ->
      let module Agent = struct
        include Bot_codex
        let start = Bot_codex.start ~report_directory
        let attachment_loader = Bot_codex.attachment_loader ~report_directory
      end in
      (module Agent : Session.AGENT)
  | Devin -> (module Bot_devin : Session.AGENT)

let resume_thread ~prefix thread =
  match thread with
  | None -> Ok None
  | Some id when prefix = "" && not (String.contains id ':') -> Ok thread
  | Some id when prefix <> "" && String.starts_with ~prefix id ->
      let offset = String.length prefix in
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
let report_directory bot = Filename.concat bot.store.directory "reports"

let input revision (root : Bot_graph.node) (claimed, tasks) =
  let root = Bot_graph.without_progress root in
  let tasks = Bot_graph.submitted_tasks ~claimed tasks in
  let outline = [ { root with children = tasks } ] in
  let root_digest = Option.value (Bot_graph.title root) ~default:"" |> Bot_task_input.title_digest in
  let task_digest = if tasks = [] then "" else digest (Bot_graph.outline tasks) in
  Session.{ revision; outline_edn = Bot_graph.outline ~include_references:true outline;
    human_blocks = Bot_graph.input_uuids outline;
    legacy_digest = Bot_task_input.digest ~root:root_digest task_digest }

let tasks bot (bot_page : Bot_graph.page) (root : Bot_graph.node) =
  let rec has_claim (node : Bot_graph.node) =
    Bot_graph.status node = Some Bot_graph.doing || List.exists has_claim node.children
  in
  let claimed =
    if List.exists has_claim root.children then
      Bot_store.claimed bot.store
        Session.{ graph = Cli_primitive.string_of_repo bot.repo; bot_page = bot_page.uuid; root = root.uuid }
    else []
  in
  (claimed, Bot_graph.journal_tasks ~claimed root.children)

let journal_observation bot config ~bot_page =
  let repo = bot.repo in
  Bot_graph.revision config repo >>= fun revision ->
  Bot_graph.journal config repo ~bot_page >>= fun roots ->
  Bot_graph.revision config repo >>= fun observed ->
  Cli_effect.pure
    (if observed <> revision then None
     else Some (List.map (fun (root : Bot_graph.node) ->
       Manager.{ root = root.uuid; input = input revision root (tasks bot bot_page root) }) roots))

let rec first_observation bot config ~bot_page =
  journal_observation bot config ~bot_page >>= function
  | Some roots -> Cli_effect.pure roots
  | None -> Cli_effect.sleep 250. >>= fun () -> first_observation bot config ~bot_page

let rec task_transactions ~status ~into nodes =
  List.concat_map (fun (node : Bot_graph.node) ->
    let children = task_transactions ~status ~into node.children in
    if Bot_graph.status node = Some status
    then Bot_graph.task_transition node ~from:status ~into @ children
    else children) nodes

let claim bot config bot_page ~root ~valid ~(expected : Session.input) =
  Bot_graph.revision config bot.repo >>= fun revision ->
  Bot_graph.journal config bot.repo ~bot_page >>= fun roots ->
  match List.find_opt (fun (node : Bot_graph.node) -> node.uuid = root) roots with
  | None -> Cli_effect.pure false
  | Some node ->
      let (_, pending as current_tasks) = tasks bot bot_page node in
      if not (valid () && Session.same_content expected (input revision node current_tasks))
      then Cli_effect.pure false
      else
        let tx = task_transactions ~status:Bot_graph.todo ~into:(Some Bot_graph.doing) pending in
        Bot_graph.write_tasks config bot.repo Vec.empty tx
        |> Cli_effect.map (fun () -> true)

let release_tasks bot config bot_page ~root =
  Bot_graph.journal config bot.repo ~bot_page >>= fun roots ->
  match List.find_opt (fun (node : Bot_graph.node) -> node.uuid = root) roots with
  | None -> Cli_effect.pure ()
  | Some node ->
      let _, pending = tasks bot bot_page node in
      let tx = task_transactions ~status:Bot_graph.doing ~into:(Some Bot_graph.todo) pending in
      Bot_graph.write_tasks config bot.repo Vec.empty tx

let publication_ops bot config bot_page ~root ~attachments (result : Session.turn_result) =
  let reply_ops =
    match result.reply with
    | None -> Vec.empty
    | Some reply ->
        let response_id = result.response_id in
        let ops =
          Bot_graph.append_ops ~bot_page ~target:root ~uuid:response_id
            ~title:reply.conclusion ~children:reply.details ~tasks:reply.tasks ~attachments
        in
        (match bot.agent, reply.attachments with
        | Codex, Some { files = [ file ]; _ } ->
            let uuid = Bot_attachments.uuid ~response_id ~name:file.name in
            if Vec.exists (fun (block : Block.t) -> block.uuid = Some uuid) attachments then
              let title = Printf.sprintf "%s [[%s]]" reply.conclusion uuid in
              (* Resolve the reference after the batch has inserted its asset block. *)
              Vec.push_back ops (Bot_graph.save_title response_id title)
            else ops
        | _ -> ops)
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

let publish bot config bot_page ~attachment_loader ~root ~(expected : Session.input) ~directory ~active
    (result : Session.turn_result) =
  let repo = bot.repo in
  let batch = Option.bind result.reply (fun reply -> reply.attachments) in
  let cleanup_report () =
    match bot.agent, batch with
    | Codex, Some { files = [ file ]; _ } ->
        (try Bot_codex.remove_report (report_directory bot) file.name
         with _ -> warn bot (root ^ " could not remove the staged Markdown report"))
    | _ -> ()
  in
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
      let already_committed =
        if Option.is_some result.reply then Bot_graph.block_exists config repo result.response_id
        else if result.memory <> [] then Bot_graph.block_exists config repo result.memory_id
        else Cli_effect.pure false
      in
      already_committed >>= function
      | true ->
          (* A follow-up can predate the stored reply and still need processing. *)
          cleanup_report ();
          Cli_effect.pure (Session.Committed expected.revision)
      | false ->
          Bot_graph.revision config repo >>= fun revision ->
          Bot_graph.journal config repo ~bot_page >>= fun roots ->
          let current = List.find_opt (fun (node : Bot_graph.node) -> node.uuid = root) roots in
          let current = Option.map (fun node ->
            let (_, pending as current_tasks) = tasks bot bot_page node in
            (input revision node current_tasks, pending)) current in
          (match current with
          | Some (current, current_tasks) when Session.same_content current expected
              && task_transactions ~status:Bot_graph.todo ~into:(Some Bot_graph.doing) current_tasks = [] ->
              (match prepared, batch with
              | None, Some batch ->
                  Bot_attachments.prepare directory config repo ~attachment_loader ~active
                    ~response_id:result.response_id batch
                  >>= fun blocks -> check (Some blocks)
              | _ ->
                  let attachments = Option.value prepared ~default:Vec.empty in
                  publication_ops bot config bot_page ~root ~attachments result
                  >>= fun (ops, memory_changed) ->
                  Bot_graph.revision config repo >>= fun observed ->
                  if not (active ()) then Cli_effect.pure Session.Root_unavailable
                  else if observed <> revision then check prepared
                  else (
                    let tx = task_transactions ~status:Bot_graph.doing ~into:None current_tasks in
                    Bot_graph.write_tasks config repo ops tx >>= fun () ->
                    cleanup_report ();
                    if memory_changed then
                      warn bot "Memory page changed during the turn. Skipped saving new memory.";
                    Cli_effect.pure (Session.Committed revision)))
          | _ ->
              Bot_graph.revision config repo >>= fun observed ->
              if observed <> revision then check prepared
              else (
                if active () then cleanup ();
                match current with
                | Some (current, _) ->
                    if active () then cleanup_report ();
                    Cli_effect.pure (Session.Input_changed current)
                | None -> Cli_effect.pure Session.Root_unavailable))
  in
  check None

let rec publish_progress bot config ~bot_page ~root ~valid ~expected ~clear content =
  let repo = bot.repo in
  if not (valid ()) then Cli_effect.pure false
  else
    Bot_graph.revision config repo >>= fun revision ->
    Bot_graph.journal config repo ~bot_page >>= fun roots ->
    match List.find_opt (fun (node : Bot_graph.node) -> node.uuid = root) roots with
    | Some node when valid ()
                     && Option.for_all (fun expected ->
                       Session.same_content (input revision node (tasks bot bot_page node)) expected) expected ->
        Bot_graph.progress_ops config repo ~bot_page node ~clear content >>= fun ops ->
        if Vec.is_empty ops then Cli_effect.pure false
        else
          Bot_graph.revision config repo >>= fun observed ->
          if not (valid ()) then Cli_effect.pure false
          else if observed <> revision then
            publish_progress bot config ~bot_page ~root ~valid ~expected ~clear content
          else
            Cli_effect.map (fun () -> true) (Bot_graph.write config repo ops)
    | _ -> Cli_effect.pure false

type active_run = {
  session : Manager.session;
  run : Session.run_id;
  mutable input : Session.input;
  mutable agent_run : Session.agent_run option;
  mutable claiming : bool;
  mutable last_progress : Session.progress option;
}

type queued_progress = { mutable pending : (unit -> bool Cli_effect.t) option }

let rec claim_latest bot config bot_page ~root ~valid slot =
  let expected = slot.input in
  claim bot config bot_page ~root ~valid ~expected >>= fun claimed ->
  if valid () && expected != slot.input then claim_latest bot config bot_page ~root ~valid slot
  else Cli_effect.pure (claimed, expected)

let watch bot config (bot_page : Bot_graph.page) ~startup ~roots ~directory =
  let module Agent = (val backend ~report_directory:(report_directory bot) bot.agent) in
  let scope =
    Manager.{ graph = Cli_primitive.string_of_repo bot.repo; bot_page = bot_page.uuid; startup }
  in
  let manager = ref (Result.get_ok (Manager.initial scope)) in
  let active = Hashtbl.create 8 in
  let watching = ref true in
  let progress = Hashtbl.create 8 in
  let enqueue_progress root write =
    match Hashtbl.find_opt progress root with
    | Some queue -> queue.pending <- Some write
    | None ->
        let queue = { pending = Some write } in
        Hashtbl.add progress root queue;
        let rec flush () =
          match queue.pending with
          | Some write when !watching ->
              queue.pending <- None;
              let cooldown () =
                (* Start the interval at commit completion, including when
                   the result of a write is uncertain. *)
                Cli_effect.on_any (Cli_effect.sleep 5_000.) flush ignore
              in
              Cli_effect.on_any (Cli_effect.pure () >>= write)
                (fun committed -> if committed then cooldown () else flush ())
                (fun exn ->
                  warn bot (root ^ " could not update progress. " ^ Printexc.to_string exn);
                  cooldown ())
          | _ -> Hashtbl.remove progress root
        in
        flush ()
  in
  let clear_progress root slot =
    Option.iter (fun (update : Session.progress) ->
      let valid () = !watching && not (Hashtbl.mem active root) in
      enqueue_progress root (fun () ->
        publish_progress bot config ~bot_page ~root ~valid ~expected:None ~clear:true update.content))
      slot.last_progress
  in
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
        Option.iter (clear_progress key.root) running;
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
            if not slot.claiming then
              Option.iter (fun agent_run ->
                let valid () =
                  !watching && Option.exists (fun current -> current == slot)
                    (Hashtbl.find_opt active root)
                in
                slot.claiming <- true;
                Cli_effect.on_any
                  (claim_latest bot config bot_page ~root ~valid slot)
                  (fun (claimed, expected) ->
                    slot.claiming <- false;
                    if claimed && valid () then agent_run.Session.steer expected)
                  (fun exn -> if valid () then block exn))
                slot.agent_run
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
          publish bot config bot_page ~attachment_loader:Agent.attachment_loader
            ~root ~expected ~directory ~active:(fun () -> !watching) result)
          (fun outcome -> event (Session.Publication_finished (run, outcome)))
          block
    | Session.Start { run; thread; input; _ } ->
        let slot = { session; run; input; agent_run = None; claiming = false; last_progress = None } in
        Hashtbl.replace active root slot;
        let current () =
          !watching
          && Option.exists (fun active_slot -> active_slot == slot) (Hashtbl.find_opt active root)
        in
        let finish outcome =
          if current () then (
            Hashtbl.remove active root;
            clear_progress root slot;
            event outcome)
        in
        let launch () =
          Bot_graph.memory config bot.repo ~bot_page >>= fun (_, nodes) ->
          claim_latest bot config bot_page ~root ~valid:current slot >>= fun (claimed, input) ->
          if not (current ()) then Cli_effect.pure ()
          else if not (Manager.is_eligible !manager session) then (
            finish (Session.Start_deferred run);
            Cli_effect.pure ())
          else if not claimed then (
            send (Manager.Session_blocked { session; reason = "Bot input changed before starting" });
            Cli_effect.pure ())
          else
            let memory_revision = digest (Bot_graph.outline nodes) in
            let on_thread id =
              if not (current ()) then failwith "Bot session was closed"
              else if not (Manager.is_eligible !manager session) then (
                finish (Session.Start_deferred run);
                failwith "Bot root is no longer eligible");
              event (Session.Thread_bound (run, Agent.thread_prefix ^ id));
              if not (current ()) then failwith "Could not checkpoint the Bot thread"
            in
            let on_progress (update : Session.progress) =
              let valid () =
                current () && Manager.is_eligible !manager session
                && slot.input.revision = update.input_revision
              in
              if valid () && slot.last_progress <> Some update then (
                slot.last_progress <- Some update;
                let expected = Some slot.input in
                enqueue_progress root (fun () ->
                  publish_progress bot config ~bot_page ~root ~valid ~expected
                    ~clear:false update.content))
            in
            let completed =
              match resume_thread ~prefix:Agent.thread_prefix thread with
              | Error reason -> Cli_effect.pure (Error (input.revision, reason))
              | Ok thread ->
                  let agent_run = Agent.start ~workspace:bot.workspace ~thread ~on_thread ~on_progress
                    ~memory:(Bot_graph.outline ~include_references:true nodes) input
                  in
                  slot.agent_run <- Some agent_run;
                  agent_run.completed
            in
            completed >>= fun outcome ->
            match outcome with
            | Ok (applied, reply, memory) ->
                let result =
                  Session.{ reply; memory; memory_revision;
                    response_id = Add.generate_uuid (); memory_id = Add.generate_uuid () }
                in
                finish (Session.Finished { run; applied; result });
                Cli_effect.pure ()
            | Error (applied, reason) when current () ->
                warn bot (root ^ " " ^ reason ^ ". Edit the block to retry.");
                release_tasks bot config bot_page ~root >>= fun () ->
                finish (Session.Failed (run, applied));
                Cli_effect.pure ()
            | Error _ -> Cli_effect.pure ()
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
         (journal_observation bot config ~bot_page))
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
           first_observation bot config ~bot_page >>= fun roots ->
           let baseline =
             match !startup with
             | Some (uuid, baseline) when uuid = bot_page.uuid -> baseline
             | _ ->
                 let baseline = List.filter (fun (entry : Manager.observation) ->
                   Bot_task_input.requests ~root:entry.root entry.input.human_blocks = []) roots in
                 startup := Some (bot_page.uuid, baseline);
                 warn bot ("Listening for [[" ^ bot.name ^ "]] in today's Journal.");
                 baseline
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
