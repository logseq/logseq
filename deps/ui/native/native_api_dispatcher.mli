(** Resolution and invocation of the local desktop HTTP API methods. *)

type invoke = string -> Js.Json.t array -> (Js.Json.t, string) result

type lifecycle = [ `Quit | `Relaunch ]

type error =
  | Missing_method
  | Unknown_method of string
  | Invalid_arguments
  | Unexpected_arguments
  | Invocation_error of string

val resolve_real_api_method : string -> string option
(** Resolve an external method name to the wire namespace form, matching
    the desktop contract: [logseq.cli.getPageData] becomes
    [cli\@get_page_data]. *)

val internal_method : string -> string option
(** Resolve a wire namespace method to the SDK method it exposes. *)

val invoke : invoke -> method_:string -> args:Js.Json.t -> ([ `Json of Js.Json.t | `Lifecycle of lifecycle ], error) result
