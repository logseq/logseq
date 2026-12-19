open Cli_effect.Infix

module Graph = Bot_graph

type repeat_edit = Keep | Clear | Set of Bot_session.repeat

type action =
  | List_tasks
  | Create of Bot_session.schedule
  | Update of {
      uuid : string;
      title : string option;
      scheduled_ms : int64 option;
      repeat : repeat_edit;
    }
  | Cancel of string

let units =
  [ "min", "minute"; "h", "hour"; "d", "day"; "w", "week"; "m", "month"; "y", "year" ]

let parse_repeat text =
  let invalid () = invalid_arg "Expected --repeat like ++1d, +2w or .+30min" in
  let kind =
    if String.starts_with ~prefix:"++" text then "++"
    else if String.starts_with ~prefix:".+" text then ".+"
    else if String.starts_with ~prefix:"+" text then "+"
    else invalid ()
  in
  match List.find_opt (fun (suffix, _) -> String.ends_with ~suffix text) units with
  | None -> invalid ()
  | Some (suffix, unit_name) ->
      let start = String.length kind in
      let length = String.length text - start - String.length suffix in
      if length <= 0 then invalid ();
      let digits = String.sub text start length in
      if not (String.for_all (function '0' .. '9' -> true | _ -> false) digits) then invalid ();
      match int_of_string_opt digits with
      | Some frequency when frequency > 0 -> Bot_session.make_repeat ~unit_name ~frequency ~kind
      | _ -> invalid ()

let parse_time text =
  let text = String.trim text in
  (* Check the written date before the UTC offset can move it to another day.
     JavaScript normalizes impossible dates such as February 29 in a common year. *)
  if String.length text >= 10 && text.[4] = '-' then (
    let day = String.sub text 0 10 in
    match Time.parse_date_as_utc day with
    | Some date when String.starts_with ~prefix:day (Time.rfc3339_millis date) -> ()
    | _ -> invalid_arg "Invalid calendar date in --scheduled");
  match Time.parse_time text with
  | Some date -> Bot_session.schedule_time (Time.time_to_epoch_ms date)
  | None -> invalid_arg "Expected --scheduled as an RFC3339 datetime or epoch milliseconds"

let parse_uuid = function
  | Some uuid when Cli_primitive.is_uuid_string uuid -> String.lowercase_ascii uuid
  | _ -> invalid_arg "A valid scheduled task --uuid is required"

let repeat_label raw =
  let property key field = Option.bind (Edn_util.get raw key) (fun v -> Edn_util.get v field) in
  let choice key choices =
    let ident = Option.bind (property key "db/ident") Edn_util.as_string_like in
    List.find_map (fun (label, name) ->
      if ident = Some (key ^ "." ^ name) then Some label else None) choices
  in
  if Edn_util.get_bool raw Graph.repeated_key <> Some true then None
  else
    let kind = choice Graph.repeat_type_key Graph.repeat_types |> Option.value ~default:"++" in
    let frequency =
      Option.bind (property Graph.frequency_key "logseq.property/value") Edn_util.as_int
      |> Option.value ~default:1
    in
    let unit = choice Graph.unit_key units |> Option.value ~default:"d" in
    Some (kind ^ string_of_int frequency ^ unit)

let row ((node : Graph.node), scheduled_ms) =
  let optional = Option.fold ~none:Edn_util.nil ~some:Edn_util.string in
  let status = Option.map (fun ident ->
    match String.rindex_opt ident '.' with
    | Some i -> String.sub ident (i + 1) (String.length ident - i - 1)
    | None -> ident) (Graph.status node) in
  Edn_util.map
    [ Graph.kw "uuid", Edn_util.uuid node.uuid;
      Graph.kw "title", optional (Graph.title node);
      Graph.kw "status", optional status;
      Graph.kw "scheduled", Edn_util.int64 scheduled_ms;
      Graph.kw "scheduled-iso", Edn_util.string (Time.rfc3339_millis (Time.time_of_epoch_ms scheduled_ms));
      Graph.kw "repeat", optional (repeat_label node.raw) ]

let tasks config repo name =
  Graph.find_bot config repo name >>= function
  | None -> Cli_effect.pure []
  | Some bot_page ->
      Graph.schedule config repo ~bot_page
      |> Cli_effect.map (List.filter_map (fun node ->
        if Graph.has_task_tag node then
          Option.map (fun ms -> node, ms) (Edn_util.get_int64 node.raw Graph.scheduled_key)
        else None))

let success uuid =
  Ok (Cli_result.Entity (Edn_util.map [ Graph.kw "uuid", Edn_util.uuid uuid ]))

let edit config repo name uuid make_ops =
  tasks config repo name >>= fun nodes ->
  match List.find_opt (fun ((node : Graph.node), _) -> node.uuid = uuid) nodes with
  | None ->
      Cli_effect.pure (Error (Error.make Error.Entity_not_found
        ("No scheduled task with that UUID on [[" ^ name ^ "/schedule]]")))
  | Some ((node, ms) as task) ->
      (* Recheck membership and time before applying edits in the same transaction. *)
      let guards = match Graph.status node with
        | Some status when Option.is_some (Graph.title node) ->
            Graph.task_transition ~scheduled_ms:ms node ~from:status ~into:(Some status)
        | _ -> Graph.schedule_guards node ms
      in
      let guard = Graph.op "transact" [ Edn_util.vector guards; Edn_util.map [] ] in
      match make_ops task with
      | [] -> Cli_effect.pure (success uuid)
      | ops ->
          Graph.write config repo (Vec.of_list (guard :: ops))
          |> Cli_effect.map (fun () -> success uuid)

let execute config repo name = function
  | List_tasks ->
      tasks config repo name |> Cli_effect.map (fun nodes ->
        Ok (Cli_result.Raw (Edn_util.vector (List.map row nodes))))
  | Create schedule ->
      let uuid = Add.generate_uuid () in
      Graph.register_page config repo name >>= fun bot_page ->
      Graph.schedule_ops config repo ~bot_page ~uuid schedule >>= fun ops ->
      Graph.write config repo ops |> Cli_effect.map (fun () -> success uuid)
  | Update { uuid; title; scheduled_ms; repeat } ->
      edit config repo name uuid (fun (_, current_ms) ->
        let content = Option.to_list (Option.map (Graph.save_title uuid) title) in
        let schedule = match scheduled_ms with
          | None -> []
          | Some ms when ms = current_ms -> []
          | Some ms ->
              [ Graph.set_property uuid Graph.scheduled_key (Edn_util.int64 ms);
                Graph.set_property uuid Graph.status_key (Graph.kw Graph.todo) ]
        in
        let recurrence = match repeat with
          | Keep -> []
          | Clear -> Graph.clear_repeat uuid
          | Set repeat -> Graph.repeat_ops uuid repeat
        in
        content @ schedule @ recurrence)
  | Cancel uuid ->
      edit config repo name uuid (fun (node, _) ->
        let release =
          if Graph.status node = Some Graph.doing then
            [ Graph.set_property uuid Graph.status_key (Graph.kw Graph.todo) ]
          else []
        in
        Graph.clear_repeat uuid @ [ Graph.remove_property uuid Graph.scheduled_key ] @ release)
