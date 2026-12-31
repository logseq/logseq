(** User-scoped launcher installer for the portable CLI shipped in the app bundle. *)

type platform = Macos | Linux | Windows

type environment = { home : string option; cli_dir : string }

type outcome =
  [ `Installed of string
  | `Bundle_missing
  | `App_translocated
  | `Conflict of string
  | `Write_failed of string ]

val launcher_name : platform -> string
val launcher_path : platform -> home:string -> string
val display_path : platform -> string
val launcher_contents : platform -> entry:string -> string
val install : platform:platform -> environment -> outcome
