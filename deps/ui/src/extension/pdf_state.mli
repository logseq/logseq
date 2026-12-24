type viewer = Js.Json.t
val current : Model.pdf_asset option ref
val open_request : (Model.pdf_asset option -> unit) ref
val create_today_journal : (unit -> unit Js.Promise.t) ref
val ref_hl : Model.hl option ref
val set_current : ?highlight:Model.hl -> Model.pdf_asset option -> unit
val highlight_request : (Model.hl -> unit) ref
val open_highlight : Model.pdf_asset -> Model.hl -> unit
val active_viewer : viewer option ref
val hls : Model.hl list ref
val set_hls : Model.hl list -> unit
val area_mode : bool ref
val highlight_mode : bool ref
val last_color : string ref
val area_dashed : unit -> bool
val set_area_dashed : bool -> unit
val hl_colored : unit -> bool
val set_hl_colored : bool -> unit
val auto_open_ctx : unit -> bool
val set_auto_open_ctx : bool -> unit
val viewer_theme : unit -> string
val set_viewer_theme : string -> unit
val stored_scale : repo:string -> string option -> string
val set_stored_scale : repo:string -> string option -> string -> unit
val hls_interactables : Js.Json.t list ref

val open_tab : (string -> unit) ref
