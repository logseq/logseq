(* Only successfully activated sessions enter the stack. Removal is by
   registration identity, so a stale unload cannot undo a newer activation. *)
type provider = {
  name : string;
  project : Json.t -> Json.t option;
}

module Slot () = struct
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

  let install provider =
    stack := provider :: !stack;
    changed ();
    fun () -> remove provider

  let rec resolve ~linked method_ input decode =
    match !stack with
    | [] -> decode (linked method_ input)
    | provider :: _ ->
        let request = Json.Object ["method", String method_; "input", Object input] in
        match decode (Option.get (provider.project request)) with
        | result -> result
        | exception Invalid_argument _ ->
            Printf.eprintf "[workspace:%s] rejected %s, deactivating provider\n%!"
              provider.name method_;
            remove provider;
            resolve ~linked method_ input decode
end

module Layout = Slot ()
module Sidebar = Slot ()

let install kind name project =
  let provider = {name; project} in
  match kind with
  | `Layout -> Layout.install provider
  | `Sidebar -> Sidebar.install provider
