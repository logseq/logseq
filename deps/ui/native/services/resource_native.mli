type context = { graph : string; graph_dir : string; asset_dir : string; }
val asset_path : asset_dir:string -> string -> string
val publish : repo:string -> graph_dir:string -> asset_dir:string -> unit
val reset : unit -> unit
