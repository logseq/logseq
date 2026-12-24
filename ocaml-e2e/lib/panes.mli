(** Panes of the current tab. Selectors end with a space, so a descendant
    selector can follow. *)

type t = { main : string; side : string }

val selected : string

(** Open a page or block to the right and wait for its document. *)
val open_beside : Env.t -> string -> t Js.Promise.t

(** Leave one pane in the tab. *)
val close_all : Env.t -> unit Js.Promise.t
