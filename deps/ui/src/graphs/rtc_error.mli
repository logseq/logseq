val fold_maps : f:(Wire.t -> 'a list) -> Wire.t -> 'a list
val texts_of : Wire.t -> string list
val codes_of : Wire.t -> string list
type exceed = Storage_limit | Graph_count_limit | Not_limit
val is_error : Wire.t -> bool
val report : Wire.t -> bool
val report_outcome : string -> Wire.t -> unit
