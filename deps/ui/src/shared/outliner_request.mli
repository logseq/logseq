type origin = User_edit | Maintenance | Sdk
val submit :
  origin:origin ->
  (string -> 'a -> 'b -> Wire.t -> 'c) -> 'a -> 'b -> Wire.t -> 'c
