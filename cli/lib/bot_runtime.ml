open Cli_effect.Infix

type t = {
  repo : Cli_primitive.repo;
  name : string;
  store : Bot_store.t;
  workspace : string;
}

let revision text = Digest.string text |> Digest.to_hex
let memory_name bot = "bot-memory/" ^ bot.name
let warn bot message = prerr_endline ("[bot " ^ bot.name ^ "] " ^ message)

let publish_memory bot config bot_page (result : Bot_state.turn_result) =
  match result.memory with
  | [] -> Cli_effect.pure ()
  | title :: children ->
      Bot_graph.exists config bot.repo result.memory_id >>= function
      | true -> Cli_effect.pure ()
      | false ->
          let name = memory_name bot in
          Bot_graph.memory config bot.repo bot.name >>= fun (page, _) ->
          (match page with
          | Some _ -> Cli_effect.pure ()
          | None ->
              Cli_effect.map ignore
                (Add.create_page config bot.repo name (Add.generate_uuid ())))
          >>= fun () ->
          Bot_graph.memory config bot.repo bot.name >>= fun (page, current) ->
          if revision (Bot_graph.outline current) <> result.memory_revision then (
            warn bot ("Memory changed during the turn. Preserved [[" ^ name ^ "]].");
            Cli_effect.pure ())
          else
            let page : Bot_graph.page = Option.get page in
            Bot_graph.append config bot.repo ~bot_page ~remember_authored:(Bot_store.remember_authored bot.store)
              ~target:page.uuid ~uuid:result.memory_id
              ~title ~children ~tasks:[]

let publish bot config bot_page uuid result =
  Bot_graph.references_bot_page config bot.repo ~bot_page uuid >>= function
  | false -> Cli_effect.pure false
  | true ->
      (match result.Bot_state.reply with
      | None -> Cli_effect.pure ()
      | Some reply ->
          Bot_graph.append config bot.repo ~bot_page ~remember_authored:(Bot_store.remember_authored bot.store)
            ~target:uuid ~uuid:result.response_id
            ~title:reply.conclusion ~children:reply.details ~tasks:reply.tasks)
      >>= fun () ->
      publish_memory bot config bot_page result >>= fun () -> Cli_effect.pure true

let process bot config bot_page root =
  let uuid = root.Bot_graph.uuid in
  let authored = Bot_store.authored bot.store in
  let state = ref (Bot_store.load bot.store uuid) in
  let send event =
    let transition = Bot_state.step !state event in
    if transition.next != !state then Bot_store.save bot.store uuid transition.next;
    state := transition.next;
    transition.effects
  in
  (match (Bot_state.snapshot !state).phase with
  | Running _ ->
      ignore (send Interrupted);
      warn bot ("Interrupted turn for " ^ uuid ^ ". Edit the block to continue.")
  | _ -> ());
  let observe (root : Bot_graph.node) =
    let outline =
      [ { root with Bot_graph.children = Bot_graph.journal_input ~authored root.children } ]
    in
    (outline, Bot_state.Observed (revision (Bot_graph.outline outline)))
  in
  let publish_ready result =
    publish bot config bot_page uuid result >>= fun published ->
    if published then ignore (send Published);
    Cli_effect.pure ()
  in
  let execute outline nodes event =
    match send event with
    | [] -> Cli_effect.pure ()
    | [ Bot_state.Execute session ] ->
        let memory_revision = revision (Bot_graph.outline nodes) in
        let memory = Bot_graph.outline ~include_references:true nodes in
        let outline = Bot_graph.outline ~include_references:true outline in
        let on_session id = ignore (send (Started id)) in
        Cli_effect.catch
          (Cli_effect.pure () >>= fun () ->
           Bot_codex.run ~workspace:bot.workspace ~session ~on_session ~outline ~memory
           >>= fun result -> Cli_effect.pure (Ok result))
          (fun exn -> Cli_effect.pure (Error exn))
        >>= (function
          | Error exn ->
              ignore (send Failed);
              warn bot (uuid ^ " " ^ Printexc.to_string exn ^ ". Edit the block to retry.");
              Cli_effect.pure ()
          | Ok (session, reply, updates) ->
              let result =
                Bot_state.{ session; reply; memory = updates;
                  memory_revision; response_id = Add.generate_uuid ();
                  memory_id = Add.generate_uuid () }
              in
              match send (Completed result) with
              | [ Bot_state.Publish result ] -> publish_ready result
              | _ -> failwith "Unexpected completed Journal bot transition")
    | _ -> failwith "Unexpected observed Journal bot transition"
  in
  let outline, event = observe root in
  match (Bot_state.step !state event).effects with
    | [] ->
        if not (Bot_store.inputs_recorded bot.store uuid) then
          Bot_store.save_inputs bot.store uuid
            (Bot_store.Input_ids.of_list (Bot_graph.input_uuids outline));
        Cli_effect.pure ()
    | [ Bot_state.Publish result ] -> publish_ready result
    | [ Bot_state.Execute _ ] ->
        Bot_graph.memory config bot.repo bot.name >>= fun (_, nodes) ->
        Bot_graph.journal config bot.repo ~bot_page >>= fun roots ->
        (match List.find_opt (fun root -> root.Bot_graph.uuid = uuid) roots with
        | None -> Cli_effect.pure ()
        | Some root ->
            let outline, event = observe root in
            (match (Bot_state.step !state event).effects with
            | [ Bot_state.Execute _ ] ->
                let module Ids = Bot_store.Input_ids in
                let seen = Option.value ~default:Ids.empty (Bot_store.load_inputs bot.store uuid) in
                let current = Ids.of_list (Bot_graph.input_uuids outline) in
                let unseen = Ids.diff current seen in
                Bot_graph.acknowledge config bot.repo ~bot_page (Ids.elements unseen) >>= fun () ->
                if not (Ids.is_empty unseen) then
                  Bot_store.save_inputs bot.store uuid (Ids.union seen unseen);
                execute outline nodes event
            | _ -> Cli_effect.pure ()))
    | _ -> failwith "Unexpected Journal bot transition"

let watch bot config bot_page =
  let dirty = ref true in
  let next_scan = ref 0. in
  let stop_watching = ref (fun () -> Cli_effect.pure ()) in
  let next_subscription = ref 0. in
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
  let poll () =
    let now = Time.now () |> Time.time_to_epoch_ms |> Int64.to_float in
    subscribe now >>= fun () ->
    (if !dirty || now >= !next_scan then (
       dirty := false;
       next_scan := now +. 5_000.;
       Bot_graph.journal config bot.repo ~bot_page >>= fun roots ->
       let roots =
         List.filter
           (fun (node : Bot_graph.node) ->
              not (node.bot_authored || Bot_store.authored bot.store node.uuid))
           roots
       in
       Cli_effect.map ignore (Cli_effect.map_s (process bot config bot_page) (Vec.of_list roots)))
     else Cli_effect.pure ())
    >>= fun () -> Cli_effect.sleep 250.
  in
  let rec loop () =
    (* Start each poll after the previous one settles so a long-lived listener
       does not build a chain of pending effects. *)
    let step = Cli_effect.pure () >>= poll in
    Cli_effect.on_any step (fun () -> loop ()) (Cli_effect.wakeup resolver)
  in
  loop ();
  Cli_effect.finally (finished >>= Cli_effect.error) (fun () -> !stop_watching ())

let listen cli_config bot =
  let finished, resolver = Cli_effect.wait () in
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
           if not !connected then
             warn bot ("Listening for [[" ^ bot.name ^ "]] in today's Journal.");
           connected := true;
           watch bot config bot_page >>= fun () -> Cli_effect.pure (Ok ()))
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
