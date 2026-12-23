type placement = Before | After
type ('context, 'source, 'target) gesture =
    Idle
  | Armed of 'context * 'source * float * float
  | Active of 'context * 'source * 'target option
type ('context, 'source, 'target) t = {
  gesture : ('context, 'source, 'target) gesture;
  suppress_click : bool;
}
val empty : ('a, 'b, 'c) t
val arm : context:'a -> source:'b -> x:float -> y:float -> ('a, 'b, 'c) t
val activate : context:'a -> source:'b -> ('a, 'b, 'c) t
val source : ('a, 'b, 'c) t -> 'b option
val preview : ('a, 'b, 'c) t -> ('b * 'c option) option
val cancel : ('a, 'b, 'c) t -> ('d, 'e, 'f) t
val move :
  distance:float ->
  context:'a ->
  x:float -> y:float -> target:'b option -> ('a, 'c, 'b) t -> ('a, 'c, 'b) t
val release :
  context:'a ->
  target:'b option -> ('a, 'c, 'd) t -> ('a, 'c, 'd) t * ('c * 'b) option
val consume_click : ('a, 'b, 'c) t -> ('d, 'e, 'f) t * bool
val reorder :
  key:('a -> 'b) ->
  source:'b -> target:'b -> 'a list -> ('a list * placement) option
val contains :
  ?slop:float -> x:float -> y:float -> float * float * float * float -> bool
val hit_row :
  ?slop:float ->
  x:float -> y:float -> (Ui_services.el * 'a) list -> 'a option
module Preview :
  sig
    type preview_frame = {
      label : string;
      x : float;
      y : float;
      visible : bool;
    }
    val layer : (preview_frame Signal.state * (unit -> unit)) option ref
    val show : label:string -> x:float -> y:float -> unit
    val hide : unit -> unit
    val view : flush:(unit -> unit) -> Lui_elements.t
  end
val marker :
  ?left:float ->
  source:'a Signal.signal -> ('a -> placement option) -> Lui_elements.t list
module Pointer :
  sig
    type session = {
      mutable cancel : unit -> unit;
      mutable dragged : bool;
      mutable release_click : (unit -> unit) option;
    }
    val create : unit -> session
    val cancel : session -> unit
    val dragged : session -> bool
    val consume_click : session -> bool
    val reset : session -> unit
    val start :
      ?ghost:bool ->
      session ->
      distance:float ->
      x:float ->
      y:float ->
      label:string ->
      move:(Ui_services.ev -> unit) ->
      drop:(Ui_services.ev -> unit) -> on_cancel:(unit -> unit) -> unit
  end
