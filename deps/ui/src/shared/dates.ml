(* Journal titles — cljs date.cljs: today = journal-name =
   "MMM do, yyyy" (e.g. "Sep 27th, 2026").

   A [t] is an epoch-milliseconds float; everything that needs
   wall-clock fields or the current time goes through
   Ui_services.time, which each platform installs with real host
   semantics (local timezone, JS-style overflow normalization). *)

type t = float

type fields = Ui_services.date_fields = {
  year : int;
  month : int;
  day : int;
  wday : int;
  hours : int;
  minutes : int;
  seconds : int;
  ms : int;
}

let date_now () : t = Ui_services.time_now ()
let of_ms (ms : float) : t = ms
let to_ms (t : t) : float = t
let fields (t : t) : fields = Ui_services.time_local_fields t

let make ?(hours = 0) ?(minutes = 0) ?(seconds = 0) ?(ms = 0) ~year ~month
    ~day () : t =
  Ui_services.time_of_fields
    { year; month; day; wday = 0; hours; minutes; seconds; ms }

(* d + delta days, as elapsed time (matches the pre-shared behavior of
   getTime + delta * 86400e3). *)
let add_days (t : t) (delta : int) : t = t +. (float_of_int delta *. 86400000.)

(* Calendar-day shift — JS setDate/getDate+n semantics, so the result
   lands on the target wall-clock day across DST transitions. *)
let shift_day (t : t) (delta : int) : t =
  let f = fields t in
  Ui_services.time_of_fields { f with day = f.day + delta }

let shift_month (t : t) (delta : int) : t =
  let f = fields t in
  Ui_services.time_of_fields { f with month = f.month + delta }

let shift_year (t : t) (delta : int) : t =
  let f = fields t in
  Ui_services.time_of_fields { f with year = f.year + delta }

let is_leap_year y = (y mod 4 = 0 && y mod 100 <> 0) || y mod 400 = 0

let days_in_month ~y ~m =
  match m with
  | 1 | 3 | 5 | 7 | 8 | 10 | 12 -> 31
  | 4 | 6 | 9 | 11 -> 30
  | 2 -> if is_leap_year y then 29 else 28
  | _ -> invalid_arg "Calendar month must be between one and twelve"

(* Gregorian 0001-01-01 was Monday. Calendar geometry must not depend on
   the host time zone or the range supported by mktime. *)
let weekday ~year ~month ~day =
  (* Weekdays repeat every 400 years. Use a nonnegative cycle index even
     for the leading December cells in the January 0001 grid. *)
  let y = ((year - 1) mod 400 + 400) mod 400 in
  let prior_years = y * 365 + y / 4 - y / 100 in
  let rec add_months m n =
    if m = month then n else add_months (m + 1) (n + days_in_month ~y:year ~m)
  in
  add_months 1 (prior_years + day) mod 7

(* Local date/time input has identical validation and timezone semantics on every host. *)
let parse_local_datetime s =
  let length=String.length s in
  let number start count =
    let rec digits index = index=start+count
      || (s.[index]>='0' && s.[index]<='9' && digits (index+1)) in
    if start+count<=length && digits start then
      int_of_string_opt (String.sub s start count) else None
  in
  let date_shape=length>=10 && s.[4]='-' && s.[7]='-' in
  let time_shape=length=10 || ((length=16 || length=19 || length=23)
    && (s.[10]='T' || s.[10]=' ') && s.[13]=':'
    && (length=16 || s.[16]=':') && (length<>23 || s.[19]='.')) in
  if not (date_shape && time_shape) then None
  else
    let hours=if length=10 then Some 0 else number 11 2
    and minutes=if length=10 then Some 0 else number 14 2
    and seconds=if length<19 then Some 0 else number 17 2
    and ms=if length=23 then number 20 3 else Some 0 in
    match number 0 4,number 5 2,number 8 2,hours,minutes,seconds,ms with
    | Some year,Some month,Some day,Some hours,Some minutes,Some seconds,Some ms
      when month>=1 && month<=12 && day>=1 && day<=days_in_month ~y:year ~m:month
        && hours>=0 && hours<24 && minutes>=0 && minutes<60 && seconds>=0 && seconds<60 ->
          Some (make ~year ~month ~day ~hours ~minutes ~seconds ~ms ())
    | _ -> None

(* Zoned dates and journal titles use host parsing; unzoned datetime input is shared. *)
let parse s =
  let length=String.length s in
  if List.mem length [10;16;19;23] && s.[4]='-' && s.[7]='-'
     && (length = 10 || s.[10]='T' || s.[10]=' ') then parse_local_datetime s
  else Ui_services.time_parse s

let weekday_offset ~week_starts_on weekday =
  if week_starts_on<0 || week_starts_on>6 || weekday<0 || weekday>6 then
    invalid_arg "Calendar weekdays must be between zero and six";
  (weekday-week_starts_on+7) mod 7

let calendar_navigate ~week_starts_on ~year ~month ~day ~key ~shift =
  let month_at delta =
    let m = month + delta in
    if m < 1 then year - 1, m + 12
    else if m > 12 then year + 1, m - 12
    else year, m
  in
  let month_step delta =
    let y, m = month_at delta in
    y, m, min day (days_in_month ~y ~m)
  in
  let day_step delta =
    let d = day + delta in
    let days = days_in_month ~y:year ~m:month in
    if d < 1 then
      let y, m = month_at (-1) in y, m, days_in_month ~y ~m + d
    else if d > days then
      let y, m = month_at 1 in y, m, d - days
    else year, month, d
  in
  let offset () = weekday_offset ~week_starts_on (weekday ~year ~month ~day) in
  match key with
  | "ArrowLeft" -> day_step (-1)
  | "ArrowRight" -> day_step 1
  | "ArrowUp" -> day_step (-7)
  | "ArrowDown" -> day_step 7
  | "Home" -> day_step (-(offset ()))
  | "End" -> day_step (6 - offset ())
  | "PageUp" -> month_step (if shift then -12 else -1)
  | "PageDown" -> month_step (if shift then 12 else 1)
  | _ -> invalid_arg "Unsupported calendar navigation key"

let month_keys =
  [| "format.month/january"; "format.month/february"; "format.month/march";
     "format.month/april"; "format.month/may"; "format.month/june";
     "format.month/july"; "format.month/august"; "format.month/september";
     "format.month/october"; "format.month/november"; "format.month/december" |]

let month_abbr =
  [| "Jan"; "Feb"; "Mar"; "Apr"; "May"; "Jun"
   ; "Jul"; "Aug"; "Sep"; "Oct"; "Nov"; "Dec" |]

let ordinal_suffix day =
  let d = day mod 100 in
  if d >= 11 && d <= 13 then "th"
  else match day mod 10 with 1 -> "st" | 2 -> "nd" | 3 -> "rd" | _ -> "th"

(* journal title for a date *)
let journal_title_of (t : t) =
  let f = fields t in
  Printf.sprintf "%s %d%s, %d" month_abbr.(f.month - 1) f.day
    (ordinal_suffix f.day) f.year

(* journal title for a calendar day — ymd stays in wall-clock space;
   routing it through a UTC-midnight Date and local getters would
   shift the day in timezones behind UTC *)
let journal_title_ymd ~y ~m ~d =
  Printf.sprintf "%s %d%s, %d" month_abbr.(m - 1) d (ordinal_suffix d) y

(* journal-day int YYYYMMDD (cljs date-time-util/date->int) *)
let journal_day_of (t : t) =
  let f = fields t in
  (f.year * 10000) + (f.month * 100) + f.day

let today () = journal_title_of (date_now ())
let today_journal_day () = journal_day_of (date_now ())

(* "MMM do, yyyy" -> Some (day, month, year); the journal nav target of
   a date that has no page yet is created on the fly like cljs *)
let journal_title_parts (s : string) =
  let len = String.length s in
  match String.index_opt s ',' with
  | Some comma when comma + 2 < len -> (
      match
        int_of_string_opt (String.sub s (comma + 2) (len - comma - 2))
      with
      | Some y -> (
          match String.index_opt s ' ' with
          | Some sp when sp = 3 && comma - sp > 3 -> (
              let mon = String.sub s 0 sp in
              let rest = String.sub s (sp + 1) (comma - sp - 1) in
              let rlen = String.length rest in
              let suf = String.sub rest (rlen - 2) 2 in
              let d = String.sub rest 0 (rlen - 2) in
              match
                ( List.find_index
                    (fun m -> m = mon)
                    (Array.to_list month_abbr)
                , int_of_string_opt d )
              with
              | Some m, Some d
                when (suf = "st" || suf = "nd" || suf = "rd" || suf = "th")
                     && d >= 1 && d <= 31 ->
                  Some (d, m + 1, y)
              | _ -> None)
          | _ -> None)
      | None -> None)
  | _ -> None

let is_journal_title s = journal_title_parts s <> None

(* "Sep 27, 2026" — short month, numeric day, and numeric year. *)
let short_date_of_ts (t : t) =
  let f = fields t in
  let month =
    if f.month >= 1 && f.month <= Array.length month_abbr then
      month_abbr.(f.month - 1)
    else ""
  in
  Printf.sprintf "%s %d, %d" month f.day f.year

(* Natural-language date parsing — a pragmatic subset of chrono-node
   covering the common datepicker inputs. Weekday phrases resolve
   relative to today: a bare weekday is its next occurrence counting
   today, "next <weekday>" skips today, "last <weekday>" is the most
   recent past occurrence. Month-name dates without a year roll forward
   to the next occurrence when already past. Returns a local-midnight
   [t], or None for input outside these patterns. *)
let parse_natural ?(week_starts_on = 0) ?(now = date_now ()) (s : string) : t option =
  let len = String.length s in
  let buf = Buffer.create len in
  String.iter
    (fun c ->
      match c with
      | ',' | '.' -> Buffer.add_char buf ' '
      | c -> Buffer.add_char buf (Char.lowercase_ascii c))
    s;
  let words =
    Buffer.contents buf |> String.split_on_char ' '
    |> List.filter (fun w -> w <> "")
  in
  let int_of_word w =
    let n = String.length w in
    let core =
      if n > 2 then
        let suf = String.sub w (n - 2) 2 in
        if suf = "st" || suf = "nd" || suf = "rd" || suf = "th" then
          String.sub w 0 (n - 2)
        else w
      else w
    in
    int_of_string_opt core
  in
  let weekday_of = function
    | "sunday" | "sun" -> Some 0
    | "monday" | "mon" -> Some 1
    | "tuesday" | "tue" | "tues" -> Some 2
    | "wednesday" | "wed" -> Some 3
    | "thursday" | "thu" | "thur" | "thurs" -> Some 4
    | "friday" | "fri" -> Some 5
    | "saturday" | "sat" -> Some 6
    | _ -> None
  in
  let month_of = function
    | "january" | "jan" -> Some 1
    | "february" | "feb" -> Some 2
    | "march" | "mar" -> Some 3
    | "april" | "apr" -> Some 4
    | "may" -> Some 5
    | "june" | "jun" -> Some 6
    | "july" | "jul" -> Some 7
    | "august" | "aug" -> Some 8
    | "september" | "sep" | "sept" -> Some 9
    | "october" | "oct" -> Some 10
    | "november" | "nov" -> Some 11
    | "december" | "dec" -> Some 12
    | _ -> None
  in
  let today_f = fields now in
  let today0 =
    make ~year:today_f.year ~month:today_f.month ~day:today_f.day ()
  in
  (* month/year shifts clamp the day to the target month like the
     calendar grid navigation — the raw JS-overflow shift would roll
     e.g. Jan 31 + 1 month into March *)
  let shift_clamped unit n =
    let target = fields (if unit = "month" then shift_month today0 n else shift_year today0 n) in
    make ~year:target.year ~month:target.month
      ~day:(min today_f.day (days_in_month ~y:target.year ~m:target.month)) ()
  in
  let unit_delta unit n =
    match unit with
    | "day" | "days" -> Some (shift_day today0 n)
    | "week" | "weeks" -> Some (shift_day today0 (7 * n))
    | "month" | "months" -> Some (shift_clamped "month" n)
    | "year" | "years" -> Some (shift_clamped "year" n)
    | _ -> None
  in
  let month_day () =
    (* a month word, a day number, and an optional year in any order,
       ignoring filler words like "of" *)
    let month = ref None and day = ref None and year = ref None in
    let extra = ref false in
    List.iter
      (fun w ->
        match month_of w with
        | Some m when !month = None -> month := Some m
        | _ -> (
            match int_of_word w with
            | Some n when n >= 1 && n <= 31 && !day = None -> day := Some n
            | Some n when n >= 1000 && !year = None -> year := Some n
            | _ when w = "of" || w = "the" -> ()
            | _ -> extra := true))
      words;
    match !month, !day with
    | Some m, Some d when not !extra ->
        let y =
          match !year with
          | Some y -> y
          | None ->
              let candidate = today_f.year in
              if
                m < today_f.month
                || (m = today_f.month && d < today_f.day)
              then candidate + 1
              else candidate
        in
        if d <= days_in_month ~y ~m then
          Some (make ~year:y ~month:m ~day:d ())
        else None
    | _ -> None
  in
  match words with
  | [ "today" ] | [ "now" ] | [ "tonight" ] -> Some today0
  | [ "tomorrow" ] -> Some (shift_day today0 1)
  | [ "day"; "after"; "tomorrow" ] -> Some (shift_day today0 2)
  | [ "yesterday" ] -> Some (shift_day today0 (-1))
  | [ "day"; "before"; "yesterday" ] -> Some (shift_day today0 (-2))
  | [ "next"; "week" ] -> Some (shift_day today0 7)
  | [ "last"; "week" ] -> Some (shift_day today0 (-7))
  | [ "next"; "month" ] -> Some (shift_month today0 1)
  | [ "last"; "month" ] -> Some (shift_month today0 (-1))
  | [ "next"; "year" ] -> Some (shift_year today0 1)
  | [ "last"; "year" ] -> Some (shift_year today0 (-1))
  | [ "this"; "week" ] ->
      Some
        (shift_day today0 (-(weekday_offset ~week_starts_on today_f.wday)))
  | [ "this"; "month" ] ->
      Some (make ~year:today_f.year ~month:today_f.month ~day:1 ())
  | [ "this"; "year" ] -> Some (make ~year:today_f.year ~month:1 ~day:1 ())
  | [ modif ; w ]
    when modif = "next" || modif = "last" || modif = "this" -> (
      match weekday_of w with
      | Some target ->
          let fwd = (target - today_f.wday + 7) mod 7 in
          let delta =
            match modif with
            | "next" -> if fwd = 0 then 7 else fwd
            | "last" ->
                let back = (today_f.wday - target + 7) mod 7 in
                -(if back = 0 then 7 else back)
            | _ -> fwd
          in
          Some (shift_day today0 delta)
      | None -> month_day ())
  | [ w ] -> (
      match weekday_of w with
      | Some target ->
          Some (shift_day today0 ((target - today_f.wday + 7) mod 7))
      | None -> month_day ())
  | [ "in"; n ; unit ] -> (
      match int_of_word n with
      | Some n -> unit_delta unit n
      | None -> None)
  | [ n ; unit ; "from"; "now" ] | [ n ; unit ; "later" ] -> (
      match int_of_word n with
      | Some n -> unit_delta unit n
      | None -> None)
  | [ n ; unit ; "ago" ] -> (
      match int_of_word n with
      | Some n -> unit_delta unit (-n)
      | None -> None)
  | _ -> month_day ()
