type context = { graph : string; graph_dir : string; asset_dir : string; }
val asset_path : asset_dir:string -> string -> string
val publish : repo:string -> graph_dir:string -> asset_dir:string -> unit
val reset : unit -> unit
val current_asset_dir : unit -> string option
