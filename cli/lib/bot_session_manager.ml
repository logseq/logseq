type init_error = Invalid_scope
type root = string
type session = { key : Bot_session.key; generation : int }
type observation = { root : root; input : Bot_session.input }
type config = { graph : string; bot_page : string; startup : observation list }

type restored = {
  snapshot : Bot_session.snapshot;
  outcomes : Bot_session.input_event list;
}

type open_result = New | Restored of restored | Open_failed of string

type input_event =
  | Journal_observed of { sequence : int; roots : observation list }
  | Session_opened of { session : session; result : open_result }
  | Session_event of { session : session; event : Bot_session.input_event }
  | Session_blocked of { session : session; reason : string }
  | Retry_session of root

type output_instruction =
  | Open_session of session
  | Dispatch of {
      session : session;
      checkpoint : Bot_session.snapshot;
      effects : Bot_session.output_instruction list;
    }
  | Report_failure of { key : Bot_session.key; reason : string }

module Roots = Map.Make (String)

type phase = Opening | Open of Bot_session.t | Blocked
type entry = { session : session; phase : phase }
type t = {
  graph : string;
  bot_page : string;
  startup : Bot_session.input Roots.t;
  sequence : int option;
  roots : Bot_session.input Roots.t;
  sessions : entry Roots.t;
}
type transition = { next : t; effects : output_instruction list }

let index observations =
  List.fold_left (fun roots { root; input } -> Roots.add root input roots)
    Roots.empty observations

let initial ({ graph; bot_page; startup } : config) =
  if graph = "" || not (Cli_primitive.is_uuid_string bot_page) then Error Invalid_scope
  else
    Ok { graph; bot_page; startup = index startup; sequence = None;
         roots = Roots.empty; sessions = Roots.empty }

let entry_for state session =
  match Roots.find_opt session.key.root state.sessions with
  | Some entry when entry.session = session -> Some entry
  | _ -> None

let is_open state session =
  match entry_for state session with Some { phase = Open _; _ } -> true | _ -> false

let is_eligible state session =
  Roots.mem session.key.root state.roots && is_open state session

let store state session phase =
  { state with sessions = Roots.add session.key.root { session; phase } state.sessions }

let unchanged state = { next = state; effects = [] }

let open_session (state : t) root generation =
  let key = Bot_session.{ graph = state.graph; bot_page = state.bot_page; root } in
  let session = { key; generation } in
  { next = store state session Opening; effects = [ Open_session session ] }

let dispatch state session child effects =
  { next = store state session (Open child);
    effects = [ Dispatch { session; checkpoint = Bot_session.snapshot child; effects } ] }

let route state session child event =
  let transition = Bot_session.step child event in
  if transition.next == child && transition.effects = [] then unchanged state
  else dispatch state session transition.next transition.effects

let block state session reason =
  { next = store state session Blocked; effects = [ Report_failure { key = session.key; reason } ] }

let restore state session snapshot outcomes =
  match Bot_session.initial snapshot with
  | Error Invalid_snapshot -> block state session "Invalid Bot session snapshot"
  | Ok child when Bot_session.key child <> session.key ->
      block state session "Bot session snapshot belongs to another block"
  | Ok child ->
      (* Reconciled outcomes can settle work that would otherwise be replayed.
         Recover the outstanding effects from the resulting checkpoint. *)
      let child =
        List.fold_left (fun child event -> (Bot_session.step child event).next)
          child outcomes
      in
      let recovery, replay = Bot_session.recovery (Bot_session.snapshot child) in
      let events =
        match Roots.find_opt session.key.root state.roots with
        | Some input -> recovery @ [ Bot_session.Observed input ]
        | None -> recovery
      in
      let child, reversed_effects =
        List.fold_left (fun (child, effects) event ->
          let transition = Bot_session.step child event in
          (transition.next, List.rev_append transition.effects effects))
          (child, []) events
      in
      dispatch state session child (replay @ List.rev reversed_effects)

let observe state sequence roots =
  let previous = state.roots in
  let inputs = index roots in
  let state = { state with sequence = Some sequence; roots = inputs } in
  let next, effects =
    Roots.fold (fun root input (state, effects) ->
      let transition =
        match Roots.find_opt root state.sessions with
        | None -> open_session state root 0
        | Some { session; phase = Open child } ->
            route state session child (Bot_session.Observed input)
        | Some { session; phase = Blocked } when not (Roots.mem root previous) ->
            open_session state root (session.generation + 1)
        | Some { phase = Opening | Blocked; _ } -> unchanged state
      in
      (transition.next, List.rev_append transition.effects effects)) inputs (state, [])
  in
  { next; effects = List.rev effects }

let step state = function
  | Journal_observed { sequence; roots } ->
      if Option.exists (fun previous -> sequence <= previous) state.sequence then unchanged state
      else observe state sequence roots
  | Session_opened { session; result } ->
      (match entry_for state session with
      | Some { phase = Opening; _ } ->
          (match result with
          | Open_failed reason -> block state session reason
          | New ->
              let snapshot =
                match Roots.find_opt session.key.root state.startup with
                | Some input -> Bot_session.at_startup session.key input
                | None -> Bot_session.empty session.key
              in
              restore state session snapshot []
          | Restored { snapshot; outcomes } -> restore state session snapshot outcomes)
      | _ -> unchanged state)
  | Session_event { session; event } ->
      (match entry_for state session with
      | Some { phase = Open child; _ } -> route state session child event
      | _ -> unchanged state)
  | Session_blocked { session; reason } ->
      (match entry_for state session with
      | Some { phase = Opening | Open _; _ } -> block state session reason
      | _ -> unchanged state)
  | Retry_session root ->
      (match Roots.find_opt root state.sessions with
      | Some { session; phase = Blocked } when Roots.mem root state.roots ->
          open_session state root (session.generation + 1)
      | _ -> unchanged state)

let show_input_event = function
  | Journal_observed _ -> "journal-observed"
  | Session_opened _ -> "session-opened"
  | Session_event _ -> "session-event"
  | Session_blocked _ -> "session-blocked"
  | Retry_session _ -> "retry-session"

let show state = Printf.sprintf "%d Bot sessions" (Roots.cardinal state.sessions)
