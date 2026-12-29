(* Journal formatting shared by the worker and the app. *)

let month_short =
  [| "Jan"; "Feb"; "Mar"; "Apr"; "May"; "Jun"; "Jul"; "Aug"; "Sep"; "Oct";
     "Nov"; "Dec" |]

let month_long =
  [| "January"; "February"; "March"; "April"; "May"; "June"; "July";
     "August"; "September"; "October"; "November"; "December" |]

let weekday_names =
  [| "mon"; "tue"; "wed"; "thu"; "fri"; "sat"; "sun"; "monday"; "tuesday";
     "wednesday"; "thursday"; "friday"; "saturday"; "sunday" |]

(* ---- formatter lexer ---- *)

(* Token widths recorded for the inverse (format) direction:
   yy vs yyyy, MMM vs MMMM, E/EEE vs EEEE. *)
type tok =
  | TokYear of int
  | TokMonthNum
  | TokMonthName of int
  | TokDay
  | TokDayOrd
  | TokWeekday of int
  | TokLit of char

let tokens_of_formatter (fmt : string) : tok list =
  let n = String.length fmt in
  let try_at i t tok =
    let l = String.length t in
    if i + l <= n && String.sub fmt i l = t then Some (tok, i + l) else None
  in
  let rec lex i acc =
    if i >= n then List.rev acc
    else
      match
        List.find_map Fun.id
          [ try_at i "yyyy" (TokYear 4); try_at i "yy" (TokYear 2);
            try_at i "MMMM" (TokMonthName 4); try_at i "MMM" (TokMonthName 3);
            try_at i "MM" TokMonthNum; try_at i "dd" TokDay;
            try_at i "do" TokDayOrd; try_at i "EEEE" (TokWeekday 4);
            try_at i "EEE" (TokWeekday 3); try_at i "E" (TokWeekday 3) ]
      with
      | Some (t, i') -> lex i' (t :: acc)
      | None -> lex (i + 1) (TokLit fmt.[i] :: acc)
  in
  lex 0 []

(* ---------- journal title formatting ---------- *)

let ordinal_suffix d =
  if d >= 11 && d <= 13 then "th"
  else match d mod 10 with
       | 1 -> "st" | 2 -> "nd" | 3 -> "rd" | _ -> "th"

(* Zeller-congruence weekday index aligned with weekday_names:
   0 = Mon .. 6 = Sun. *)
let weekday_index (y, m, d) =
  let y', m' = if m < 3 then (y - 1, m + 12) else (y, m) in
  let k = y' mod 100 and j = y' / 100 in
  (* h: 0 = Saturday *)
  let h =
    (d + ((13 * (m' + 1)) / 5) + k + (k / 4) + (j / 4) + (5 * j)) mod 7
  in
  let h = ((h mod 7) + 7) mod 7 in
  (h + 5) mod 7

(* tf/format inverse of date_of_formatter for the tokenized
   journal-title formatters. *)
let formatter_of_date (fmt : string) (year, month, day : int * int * int)
    : string =
  let pad2 n = Printf.sprintf "%02d" n in
  let b = Buffer.create 32 in
  List.iter
    (fun tok ->
      match tok with
      | TokLit c -> Buffer.add_char b c
      | TokYear w ->
          if w = 2 then Buffer.add_string b (pad2 (year mod 100))
          else Buffer.add_string b (Printf.sprintf "%04d" year)
      | TokMonthNum -> Buffer.add_string b (pad2 month)
      | TokMonthName w ->
          Buffer.add_string
            b
            (if w = 4 then month_long.(month - 1)
             else month_short.(month - 1))
      | TokDay -> Buffer.add_string b (pad2 day)
      | TokDayOrd ->
          Buffer.add_string
            b
            (string_of_int day ^ ordinal_suffix day)
      | TokWeekday w ->
          let i = weekday_index (year, month, day) in
          let name =
            if w = 4 then weekday_names.(i + 7) else weekday_names.(i)
          in
          (* tf/format emits capitalized English weekday names *)
          Buffer.add_string b (String.capitalize_ascii name))
    (tokens_of_formatter fmt);
  Buffer.contents b
