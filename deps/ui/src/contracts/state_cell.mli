module type ARG = sig type t val name : string end
module Make :
  (A : ARG) ->
    sig
      val st : A.t Signal.state option ref
      val mount : Lui_ui.ui_context -> A.t -> unit
      val get_or_init : Signal.scheduler -> A.t -> A.t Signal.state
      val ready : unit -> bool
      val state : unit -> A.t Signal.state
      val value : unit -> A.t
      val signal : unit -> A.t Signal.signal
      val set : (A.t -> A.t) -> unit
    end
module Cell :
  (A : ARG) ->
    sig
      val r : A.t option ref
      val install : A.t -> unit
      val current : unit -> A.t option
      val get : unit -> A.t
    end
module Once :
  sig
    type t
    val make : unit -> t
    val run : t -> (unit -> unit) -> unit
    val memo : (unit -> unit) -> unit -> unit
  end
