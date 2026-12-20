type 'a t = 'a
type 'a dict = (string, 'a) Hashtbl.t
type 'a null = 'a option
module Dict :
  sig
    type key = string
    type 'a t = (string, 'a) Hashtbl.t
    val empty : unit -> ('a, 'b) Hashtbl.t
    val get : ('a, 'b) Hashtbl.t -> 'a -> 'b option
    val set : ('a, 'b) Hashtbl.t -> 'a -> 'b -> unit
    val unsafeGet : ('a, 'b) Hashtbl.t -> 'a -> 'b
    val keys : ('a, 'b) Hashtbl.t -> 'a array
    val values : ('a, 'b) Hashtbl.t -> 'b array
    val entries : ('a, 'b) Hashtbl.t -> ('a * 'b) array
    val fromList : ('a * 'b) list -> ('a, 'b) Hashtbl.t
    val fromArray : ('a * 'b) array -> ('a, 'b) Hashtbl.t
    val delete : ('a, 'b) Hashtbl.t -> 'a -> unit
  end
module Json :
  sig
    type t =
        JNull
      | JBoolean of bool
      | JNumber of float
      | JString of string
      | JArray of t array
      | JObject of (string * t) list
    val null : t
    val boolean : bool -> t
    val number : float -> t
    val string : string -> t
    val array : t array -> t
    val object_ : (string, t) Hashtbl.t -> t
    val object_list : (string * t) list -> t
    val decodeString : t -> string option
    val decodeNumber : t -> float option
    val decodeBoolean : t -> bool option
    val decodeNull : t -> unit option
    val decodeArray : t -> t array option
    val decodeObject : t -> (string, t) Hashtbl.t option
    type tagged_t =
        JSONFalse
      | JSONTrue
      | JSONNull
      | JSONNumber of float
      | JSONString of string
      | JSONArray of t array
      | JSONObject of t Dict.t
    val classify : t -> tagged_t
    val stringify : t -> string
    val of_yojson : Yojson.Safe.t -> t
    val parseExn : string -> t
    type _ kind =
        String : string kind
      | Number : float kind
      | Object : t dict kind
      | Array : t array kind
      | Boolean : bool kind
      | Null : t null kind
    val test : t -> 'a kind -> bool
    val stringifyAny : 'a -> string option
  end
module Promise :
  sig
    type error = exn
    type 'a state = Pending | Resolved of 'a | Rejected of error
    type 'a t = {
      mutable state : 'a state;
      mutable callbacks : ('a state -> unit) list;
    }
    val new_pending : unit -> 'a t
    val settle : 'a t -> 'a state -> unit
    val pending : unit -> 'a t * ('a -> unit) * (error -> unit)
    val resolve : 'a -> 'a t
    val reject : error -> 'a t
    val unsafe_settle : 'a t -> 'a -> unit
    val unsafe_reject : 'a t -> error -> unit
    val make : (resolve:('a -> unit) -> reject:(error -> unit) -> 'b) -> 'a t
    val chain : 'a t -> ('a -> 'b t) -> (error -> 'b t) -> 'b t
    val then_ : ('a -> 'b t) -> 'a t -> 'b t
    val catch : (error -> 'a t) -> 'a t -> 'a t
    val all : 'a t array -> 'a array t
    val all2 : 'a t * 'b t -> ('a * 'b) t
    val all3 : 'a t * 'b t * 'c t -> ('a * 'b * 'c) t
    val race : 'a t array -> 'a t
  end
module Date :
  sig
    type t = float
    val now : unit -> float
    val fromFloat : 'a -> 'a
    val valueOf : 'a -> 'a
    val getTime : 'a -> 'a
    val tm_of : float -> Unix.tm
    val gmt_of : float -> Unix.tm
    val getDate : float -> float
    val getDay : float -> float
    val getMonth : float -> float
    val getFullYear : float -> float
    val getHours : float -> float
    val getMinutes : float -> float
    val getUTCDate : float -> float
    val getUTCDay : float -> float
    val of_tm : Unix.tm -> float
    val setDate : date:float -> float -> float
    val setMonth : month:float -> float -> float
    val setFullYear : year:float -> float -> float
    val fromString : string -> t
    val toISOString : float -> string
    val utc :
      year:float ->
      month:float ->
      ?date:float ->
      ?hour:float ->
      ?minute:float -> ?second:float -> ?millisecond:float -> unit -> float
    val make :
      ?year:float ->
      ?month:float ->
      ?date:float ->
      ?hours:float ->
      ?minutes:float ->
      ?seconds:float -> ?milliseconds:float -> unit -> float
  end
module String :
  sig
    type t = string
    val normalize : ?form:'a -> 'b -> 'b
    val toLowerCase : string -> string
    val toUpperCase : string -> string
    val length : string -> int
    val get : string -> int -> char
    val charAt : int -> string -> string
    val slice : ?start:int -> ?end_:int -> string -> string
    val includes : search:string -> string -> bool
  end
module Undefined :
  sig
    type 'a t = 'a option
    val empty : 'a option
    val return : 'a -> 'a option
    val toOption : 'a -> 'a
    val to_opt : 'a -> 'a
    val fromOption : 'a -> 'a
    val bind : 'a option -> ('a -> 'b option) -> 'b option
    val test : 'a option -> bool
    val testAny : 'a option -> bool
  end
module Nullable :
  sig
    type 'a t = 'a option
    val empty : 'a option
    val null : 'a option
    val undefined : 'a option
    val return : 'a -> 'a option
    val toOption : 'a -> 'a
    val to_opt : 'a -> 'a
    val fromOption : 'a -> 'a
    val bind : 'a option -> ('a -> 'b option) -> 'b option
    val flatMap : 'a option -> ('a -> 'b option) -> 'b option
    val test : 'a option -> bool
  end
module Null :
  sig
    type 'a t = 'a option
    val empty : 'a option
    val return : 'a -> 'a option
    val toOption : 'a -> 'a
    val fromOption : 'a -> 'a
    val bind : 'a option -> ('a -> 'b option) -> 'b option
  end
module Option :
  sig
    type 'a t = 'a option
    val some : 'a -> 'a option
    val isSome : 'a option -> bool
    val isNone : 'a option -> bool
    val default : 'a -> 'a option -> 'a
    val getExn : 'a option -> 'a
    val map : ('a -> 'b) -> 'a option -> 'b option
    val and_ : ('a -> 'b option) -> 'a option -> 'b option
  end
module Exn :
  sig
    exception Error of Json.t
    val raiseError : string -> 'a
    val message : exn -> string option
    val stack : 'a -> 'b option
    val name : 'a -> 'b option
    val fileName : 'a -> 'b option
    val asJsExn : 'a -> 'a option
  end
module Typed_array :
  sig
    module ArrayBuffer :
      sig
        type t = Bytes.t
        val make : int -> bytes
        val length : bytes -> int
      end
    module Uint8Array :
      sig
        type t = Bytes.t
        val make : int -> bytes
        val fromLength : int -> bytes
        val length : bytes -> int
        val get : bytes -> int -> int
        val unsafe_get : bytes -> int -> int
        val set : bytes -> int -> int -> unit
        val unsafe_set : bytes -> int -> int -> unit
        val fromBuffer : ArrayBuffer.t -> unit -> t
        val buffer : t -> ArrayBuffer.t
        val sub : bytes -> start:int -> end_:int -> bytes
        val to_string : bytes -> string
      end
  end
val typeof : 'a -> string
val unsafe_eq : 'a -> 'a -> bool
val log : string -> unit
