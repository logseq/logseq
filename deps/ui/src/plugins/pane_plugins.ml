(* Search and restoration use the same provider. Only choosing a result
   allocates a fresh payload, in particular a new terminal session id. *)
open Lui_elements
module C = Core_plugins
module L = Layout_model

type provider = {
  icon : string;
  create : unit -> L.payload;
  render : frame:Layout_plugin.frame -> L.id -> string -> t;
}

let providers = Hashtbl.create 3

let register id ~icon ~create render =
  Hashtbl.replace providers id { icon; create; render }

let available model =
  C.available () |> List.filter_map (fun (plugin : C.plugin) ->
    if not (C.enabled plugin.id model) then None else
    Option.map (fun provider -> plugin, provider.icon, provider.create)
      (Hashtbl.find_opt providers plugin.id))

let unavailable () =
  column ~grow:1. ~main:`center ~cross:`center ~padding:16
    [text ~value:(I18n.t "settings.core-plugins/disabled") []]

let view ~frame plugin leaf data =
  let enabled = C.enabled plugin in
  reactive ~equal:(fun a b -> enabled a = enabled b)
    (fun model ->
      if enabled model then (Hashtbl.find providers plugin).render ~frame leaf data
      else frame None (unavailable ())) (Runtime.model_signal ())

type terminal_view = frame:Layout_plugin.frame -> L.id -> string -> t
type terminal_provider = {
  wrap : view:terminal_view -> terminal_view;
  scope : Model.t -> string option;
  live : string option -> string list -> string list;
  reconcile : string list -> unit;
}

type scopes = (C.id * string option) list
let terminals : (C.id, terminal_provider) Hashtbl.t = Hashtbl.create 2
let register_terminal id ~wrap ~scope ~live ~reconcile =
  Hashtbl.replace terminals id {wrap; scope; live; reconcile}

let terminal_view view =
  Hashtbl.fold (fun _ provider view -> provider.wrap ~view) terminals view

let terminal_scopes model =
  Hashtbl.fold (fun id provider scopes -> (id, provider.scope model) :: scopes) terminals []

let live_sessions scopes ids =
  List.fold_left (fun ids (id, scope) -> (Hashtbl.find terminals id).live scope ids) ids scopes

let reconcile ids = Hashtbl.iter (fun _ provider -> provider.reconcile ids) terminals
