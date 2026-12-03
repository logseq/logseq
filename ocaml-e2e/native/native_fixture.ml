(** Node transport and process lifecycle for the isolated native fixture. *)

type t

external with_host : (t -> 'a Js.Promise.t) -> 'a Js.Promise.t = "withHost"
[@@mel.module "./native_runtime.cjs"]

external request : t -> string -> Js.Json.t -> Js.Json.t Js.Promise.t = "request"
[@@mel.module "./native_runtime.cjs"]

external restart : t -> unit Js.Promise.t = "restart"
[@@mel.module "./native_runtime.cjs"]

external read_clipboard : unit -> string Js.Promise.t = "readClipboard"
[@@mel.module "./native_runtime.cjs"]

external write_clipboard : t -> string -> unit Js.Promise.t = "writeClipboard"
[@@mel.module "./native_runtime.cjs"]

external write_clipboard_png : t -> string -> unit Js.Promise.t = "writeClipboardPng"
[@@mel.module "./native_runtime.cjs"]

external delay : float -> unit Js.Promise.t = "setTimeout"
[@@mel.module "node:timers/promises"]

external random_uuid : unit -> string = "randomUUID" [@@mel.module "node:crypto"]
