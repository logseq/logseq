val read : unit -> (Wire.t * Wire.t) list
val write : (Wire.t * Wire.t) list -> unit
val timestamp_value : Wire.t -> float option
val last_seen : string -> float option
val created_at : string -> float option
val activity_dates : unit -> (string, string option * float option) Hashtbl.t
val upsert : string -> (Wire.t * Wire.t) list -> unit
val touch : string -> unit
val drop : string -> unit
val remember_uuid : string -> string -> unit
val uuid_of : string -> string option
val repo_of_uuid : string -> string option
val key : string
val registry_uuid : (string -> string option) ref
val registry_repo : (string -> string option) ref
val registry_drop : (string -> unit) ref
