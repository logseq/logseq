type favorites = {
  pages : Model.page list Signal.signal;
  toggle : string -> unit;
  toggle_current : unit -> unit;
}

type sidebar = {
  favorites : unit -> favorites option;
  viewport_width : Model.t Signal.signal -> float Signal.signal;
}

let sidebar = ref None
let register_sidebar hooks = sidebar := Some hooks
let favorites () = Option.bind !sidebar (fun hooks -> hooks.favorites ())
let toggle_favorite () = Option.iter (fun f -> f.toggle_current ()) (favorites ())
let viewport_width ms =
  match !sidebar with
  | Some hooks -> hooks.viewport_width ms
  | None -> invalid_arg "Sidebar services have not been registered"

type navigation = {
  key : string;
  label : string;
  icon : string;
  shortcut : string;
  enabled : Model.t -> bool;
  activate : unit -> unit;
  badge : unit -> int Signal.signal;
  mount : Lui_ui.ui_context -> unit;
}

let items : navigation list ref = ref []
let register_navigation item =
  items := item :: List.filter (fun old -> old.key <> item.key) !items

let navigation () = !items
let navigation_keys () = List.map (fun item -> item.key) !items
let navigation_item model key =
  List.find_opt (fun item -> item.key = key && item.enabled model) !items

let link_handler : (shift:bool -> string -> unit) ref = ref (fun ~shift:_ url -> Platform.open_url url)
let register_link_handler handler = link_handler := handler
let open_link ~shift url = !link_handler ~shift url
