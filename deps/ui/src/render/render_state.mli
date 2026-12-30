val with_repo : (string -> unit) -> unit
val property_blocks :
  (scope:string -> Model.block list Signal.signal -> Lui_elements.t) ref
val block_row_static :
  (?highlight:string ->
   collapse_scope:string ->
   persist_collapse:bool -> Model.block -> Lui_elements.t)
  ref
