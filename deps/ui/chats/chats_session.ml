open Chats_core

type provider =
  | OpenAI of Chats_oauth.account
  | Other of (job -> json -> prepared -> send -> reply)

type connection = {provider:provider; name:string; models:json list}
type turn = {id:json; job:job; mutable waiting:(int * json option ref) option}
type t = {
  lock: Mutex.t;
  changed: Condition.t;
  mutable active: turn option;
  mutable connection: connection option;
  emit: json -> unit;
  desktop: bool;
}

let create ~desktop emit =
  {lock=Mutex.create (); changed=Condition.create (); active=None; connection=None; emit; desktop}

let current t turn = Option.exists ((==) turn) t.active
let event name fields = ("type",`String name) :: fields
let emit t turn fields = t.emit (`Assoc (("id", turn.id) :: fields))

let stop t =
  let previous = Mutex.protect t.lock (fun () ->
    let previous = t.active in
    t.active <- None;
    Condition.broadcast t.changed;
    previous) in
  Option.iter (fun turn -> cancel turn.job) previous

let run t turn cmd kind previous =
  let job = turn.job in
  let send fields = Mutex.protect t.lock (fun () ->
    if current t turn then emit t turn fields) in
  let invoke ~step ~name ~args =
    Mutex.protect t.lock (fun () ->
      poll job;
      check (current t turn && t.desktop) "unsupported";
      let reply = ref None in
      turn.waiting <- Some (step,reply);
      emit t turn (event "tool" ["step",`Int step; "name",`String name; "args",args]);
      while !reply = None && current t turn do Condition.wait t.changed t.lock done;
      turn.waiting <- None;
      match !reply with Some value -> value | None -> raise (Problem "cancelled"))
  in
  let finish connection fields =
    Mutex.protect t.lock (fun () ->
      if current t turn then (
        t.active <- None;
        t.connection <- connection;
        Condition.broadcast t.changed;
        emit t turn fields))
  in
  let connection = ref previous in
  let fail reason =
    finish (if kind = "ask" then !connection else None)
      (event "error" ["reason",`String (if kind = "signout" then "revoke" else reason)]) in
  try
    let name = str "provider" cmd in
    match kind with
    | "signin" ->
        let provider,models = if name = "chatgpt" then (
          let account = Chats_oauth.authorize job ~retry:t.desktop cmd send in
          OpenAI account, Chats_responses.models job ~access:account.access)
        else
          let models,ask = Chats_providers.connect job cmd in Other ask,models in
        finish (Some {provider;name;models}) (event "connected" ["models",`List models])
    | "signout" ->
        (match previous with
         | Some {provider=OpenAI account;_} -> Chats_oauth.revoke job account
         | _ -> ());
        finish None (event "signedOut" [])
    | "ask" ->
        let connected = match previous with
          | Some c when c.name = name -> c | _ -> raise (Problem "auth") in
        let slug = str "model" cmd in
        let model = match List.find_opt (fun m -> str "slug" m = slug) connected.models with
          | Some m -> m | None -> raise (Problem "auth") in
        let tools = optional "tools" cmd in
        check (tools = [] || (t.desktop && name = "chatgpt")) "unsupported";
        let supports k = name = "chatgpt" || get k model = `Bool true in
        let prepared = prepare cmd ~vision:(supports "vision") ~pdf:(supports "pdf") in
        let text,usage = match connected.provider with
          | Other ask -> ask job model prepared send
          | OpenAI old ->
              let account = Chats_oauth.refresh job old in
              connection := Some {connected with provider=OpenAI account};
              Mutex.protect t.lock (fun () -> if current t turn then t.connection <- !connection);
              Chats_responses.turn job ~access:account.access ~model:slug ~tools prepared send invoke in
        check (String.trim text <> "") "incomplete";
        let measured = match usage with Some n when n > 0 -> ["inputTokens",`Int n] | _ -> [] in
        finish !connection (event "complete" (("text",`String text)::measured))
    | _ -> fail "unsupported"
  with
  | Problem reason -> fail reason
  | Invalid_grant -> fail "sign-in-exchange"
  | _ -> fail "network"

let handle t cmd =
  let kind = str "type" cmd and id = get "id" cmd in
  match kind with
  | "cancel" -> stop t
  | "result" ->
      Mutex.protect t.lock (fun () ->
        match t.active with
        | Some {id=request;waiting=Some (step,value);_}
          when id = request && get "step" cmd = `Int step && !value = None ->
            value := Some (get "value" cmd);
            Condition.signal t.changed
        | _ -> ())
  | _ ->
      let seconds = match kind with "signin" -> 180. | "signout" -> 10. | _ -> 600. in
      let turn = {job=job ~seconds;id;waiting=None} in
      Mutex.protect t.lock (fun () ->
        if t.active <> None then emit t turn (event "error" ["reason",`String "busy"])
        else (
          let previous = t.connection in
          t.active <- Some turn;
          ignore (Thread.create (fun () -> run t turn cmd kind previous) ());
          let rec timer () =
            Thread.delay 0.25;
            let active = Mutex.protect t.lock (fun () ->
              if not (current t turn) then false else
              match poll turn.job with
              | () -> true
              | exception Problem _ ->
                  t.active <- None;
                  Condition.broadcast t.changed;
                  emit t turn (event "error" ["reason",`String "timeout"]);
                  false) in
            if active then timer () else cancel turn.job
          in ignore (Thread.create timer ())))

let channel emit =
  let session = create ~desktop:true emit in
  function None -> stop session | Some command -> handle session command
