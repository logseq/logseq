(* Only successfully activated sessions enter the stack. Removal is by
   registration identity, so a stale unload cannot undo a newer activation. *)
type projection = Json.t -> Json.t option

let project callback method_ input =
  Option.get (callback (Json.Object ["method", String method_; "input", Object input]))

type status = Active | Standby | Rejected of string
type contribution = { status : status; select : unit -> unit }

module Slot (P : sig type t end) = struct
  type provider = { name : string; value : P.t; mutable failure : string option }
  let built_in = ref false
  let stack : provider list ref = ref []
  let version = ref 0
  let listeners : int Signal.state list ref = ref []

  (* Windows and test mounts can have independent schedulers. A projection
     subscribes for exactly the lifetime of the UI scope that uses it. *)
  let revision (context : Lui_ui.ui_context) =
    let state = Signal.state context.ui_scheduler !version in
    listeners := state :: !listeners;
    Signal.on_dispose context.ui_scope (fun () ->
      listeners := List.filter (fun s -> s != state) !listeners;
      Signal.dispose_signal (Signal.value state));
    Signal.value state

  let changed () =
    incr version;
    List.iter (fun state -> Signal.set state !version) !listeners;
    if !listeners <> [] then Ui_services.request_flush ()

  let selected () =
    if !built_in then None else List.find_opt (fun p -> p.failure = None) !stack

  let install name value =
    let provider = {name; value; failure = None} in
    stack := provider :: !stack;
    changed ();
    fun () ->
      if List.memq provider !stack then begin
        stack := List.filter (fun p -> p != provider) !stack;
        if !stack = [] then built_in := false;
        changed ()
      end

  let contribution id =
    let prefix = id ^ "/" in
    List.find_opt (fun p -> String.starts_with ~prefix p.name) !stack
    |> Option.map (fun provider ->
      let current_status () = match provider.failure, selected () with
        | Some method_, _ -> Rejected method_
        | None, Some active when active == provider -> Active
        | _ -> Standby in
      let status = current_status () in
      let select () =
        if List.memq provider !stack && status = current_status () then begin
          built_in := status = Active;
          if not !built_in then begin
            provider.failure <- None;
            stack := provider :: List.filter (fun p -> p != provider) !stack
          end;
          changed ()
        end in
      { status; select })

  let rec resolve ~linked method_ render =
    match selected () with
    | None -> linked ()
    | Some provider ->
        match render provider.name provider.value with
        | result -> result
        | exception Invalid_argument reason ->
            Printf.eprintf "[workspace:%s] rejected %s: %s\n%!" provider.name method_ reason;
            provider.failure <- Some method_;
            changed ();
            resolve ~linked method_ render
end

module Tab = Slot (struct type t = projection end)
module Answer_footer = Slot (struct type t = projection end)
module Layout = Slot (struct type t = projection end)
module Sidebar = Slot (struct type t = [ `Sections of projection | `Surface ] end)

let install kind name project =
  match kind with
  | `Tab -> Tab.install name project
  | `Answer_footer -> Answer_footer.install name project
  | `Layout -> Layout.install name project
  | `Sidebar -> Sidebar.install name (`Sections project)
