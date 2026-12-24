(* Only successfully activated sessions enter the stack. Removal is by
   registration identity, so a stale unload cannot undo a newer activation. *)
type projection = Json.t -> Json.t option

let project callback method_ input =
  Option.get (callback (Json.Object ["method", String method_; "input", Object input]))

module Slot (P : sig type t end) = struct
  type provider = { name : string; value : P.t }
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

  let remove provider =
    let active = match !stack with head :: _ -> head == provider | [] -> false in
    stack := List.filter (fun p -> p != provider) !stack;
    if active then changed ()

  let install name value =
    let provider = {name; value} in
    stack := provider :: !stack;
    changed ();
    fun () -> remove provider

  let rec resolve ~linked method_ render =
    match !stack with
    | [] -> linked ()
    | provider :: _ ->
        match render provider.name provider.value with
        | result -> result
        | exception Invalid_argument _ ->
            Printf.eprintf "[workspace:%s] rejected %s, deactivating provider\n%!"
              provider.name method_;
            remove provider;
            resolve ~linked method_ render
end

module Layout = Slot (struct type t = projection end)
module Sidebar = Slot (struct type t = [ `Sections of projection | `Surface ] end)

let install kind name project =
  match kind with
  | `Layout -> Layout.install name project
  | `Sidebar -> Sidebar.install name (`Sections project)
