(* Hooks owned by the native host. Rendering stays UI-layer code; these null
   hooks are inert for web/test consumers that do not install portable-plugin
   hosting. *)

let fire_macro_hook :
  (Plugin_protocol.plugin_id -> slot:string -> name:string -> arguments:string list -> block_uuid:string -> phase:string -> unit) ref =
  ref (fun _ ~slot:_ ~name:_ ~arguments:_ ~block_uuid:_ ~phase:_ -> ())

let dispatch_macro_hook : (Plugin_protocol.plugin_id -> slot:int -> args:Json.t -> unit) ref =
  ref (fun _ ~slot:_ ~args:_ -> ())

let fire_link_hover_hook : (Json.t -> unit) ref = ref (fun _ -> ())

type macro_dispatch = slot:int -> args:Json.t -> unit

(* Installed by the SDK surface renderer at module initialization. Keeping
   the hook here avoids a render_inline -> plugin_surface_view -> editor
   dependency cycle while preserving one rendering implementation. *)
let render_tree_hook : (macro_dispatch -> Plugin_ui.node -> Lui_elements.t) ref =
  ref (fun _ _ -> Lui_elements.box [])
