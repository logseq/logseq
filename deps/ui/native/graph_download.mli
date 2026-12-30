val save : graph:string -> filename:string -> [ `Sqlite | `Zip ] -> unit Js.Promise.t
val drain : choose:(string -> string option) -> unit
