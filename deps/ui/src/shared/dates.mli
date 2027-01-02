type t = float
type fields =
  Ui_services.date_fields = {
  year : int;
  month : int;
  day : int;
  wday : int;
  hours : int;
  minutes : int;
  seconds : int;
  ms : int;
}
val date_now : unit -> t
val of_ms : float -> t
val to_ms : t -> float
val fields : t -> fields
val make :
  ?hours:int ->
  ?minutes:int ->
  ?seconds:int -> ?ms:int -> year:int -> month:int -> day:int -> unit -> t
val add_days : t -> int -> t
val shift_day : t -> int -> t
val shift_month : t -> int -> t
val shift_year : t -> int -> t
val days_in_month : y:int -> m:int -> int
val parse_local_datetime : string -> t option
val parse : string -> t option
val weekday : year:int -> month:int -> day:int -> int
val weekday_offset : week_starts_on:int -> int -> int
val calendar_navigate :
  week_starts_on:int ->
  year:int ->
  month:int -> day:int -> key:string -> shift:bool -> int * int * int
val month_keys : string array
val ordinal_suffix : int -> string
val journal_title_of : t -> string
val journal_title_ymd : y:int -> m:int -> d:int -> string
val journal_day_of : t -> int
val today : unit -> string
val today_journal_day : unit -> int
val journal_title_parts : string -> (int * int * int) option
val is_journal_title : string -> bool
val short_date_of_ts : t -> string
val parse_natural : ?week_starts_on:int -> ?now:t -> string -> t option
