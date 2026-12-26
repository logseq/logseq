val available : bool
val account :
  [ `Status | `Login | `Disconnect ] ->
  ([ `Connected of string * bool | `Disconnected | `Failed ] -> unit) -> unit
val generate : string -> (string, string) result
