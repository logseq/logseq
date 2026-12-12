let digits = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"

let digit_index char = String.index digits char
let digit_at index = digits.[index]
let zero = digits.[0]
let last_digit = digits.[String.length digits - 1]

let integer_length head =
  let code = Char.code head in
  if code >= Char.code 'a' && code <= Char.code 'z' then code - Char.code 'a' + 2
  else if code >= Char.code 'A' && code <= Char.code 'Z' then Char.code 'Z' - code + 2
  else invalid_arg "invalid order key head"

let validate_integer value =
  if String.length value = 0 || String.length value <> integer_length value.[0] then
    invalid_arg ("invalid integer part of order key: " ^ value)

let integer_part key =
  if key = "" then invalid_arg "invalid empty order key";
  let length = integer_length key.[0] in
  if length > String.length key then invalid_arg ("invalid order key: " ^ key);
  String.sub key 0 length

let validate key =
  let minimum = "A" ^ String.make 26 zero in
  if key = minimum then invalid_arg ("invalid order key: " ^ key);
  let integer = integer_part key in
  if String.length key > String.length integer && key.[String.length key - 1] = zero then
    invalid_arg ("invalid order key: " ^ key)

let increment_digits chars =
  let rec loop index carry =
    if index < 0 then chars, carry
    else if not carry then chars, false
    else begin
      let next = digit_index chars.(index) + 1 in
      if next = String.length digits then begin
        chars.(index) <- zero;
        loop (index - 1) true
      end else begin
        chars.(index) <- digit_at next;
        chars, false
      end
    end
  in
  loop (Array.length chars - 1) true

let decrement_digits chars =
  let rec loop index borrow =
    if index < 0 then chars, borrow
    else if not borrow then chars, false
    else begin
      let next = digit_index chars.(index) - 1 in
      if next < 0 then begin
        chars.(index) <- last_digit;
        loop (index - 1) true
      end else begin
        chars.(index) <- digit_at next;
        chars, false
      end
    end
  in
  loop (Array.length chars - 1) true

let string_of_array chars = String.init (Array.length chars) (Array.get chars)

let increment_integer value =
  validate_integer value;
  let head = value.[0] in
  let chars = Array.init (String.length value - 1) (fun index -> value.[index + 1]) in
  let chars, carry = increment_digits chars in
  if not carry then Some (String.make 1 head ^ string_of_array chars)
  else if head = 'Z' then Some ("a" ^ String.make 1 zero)
  else if head = 'z' then None
  else begin
    let next_head = Char.chr (Char.code head + 1) in
    let adjusted =
      if next_head > 'a' then Array.append chars [| zero |]
      else Array.sub chars 0 (max 0 (Array.length chars - 1))
    in
    Some (String.make 1 next_head ^ string_of_array adjusted)
  end

let decrement_integer value =
  validate_integer value;
  let head = value.[0] in
  let chars = Array.init (String.length value - 1) (fun index -> value.[index + 1]) in
  let chars, borrow = decrement_digits chars in
  if not borrow then Some (String.make 1 head ^ string_of_array chars)
  else if head = 'a' then Some ("Z" ^ String.make 1 last_digit)
  else if head = 'A' then None
  else begin
    let next_head = Char.chr (Char.code head - 1) in
    let adjusted =
      if next_head < 'Z' then Array.append chars [| last_digit |]
      else Array.sub chars 0 (max 0 (Array.length chars - 1))
    in
    Some (String.make 1 next_head ^ string_of_array adjusted)
  end

let slice value start =
  if start >= String.length value then "" else String.sub value start (String.length value - start)

let rec midpoint a b =
  if (match b with Some b when compare a b >= 0 -> true | _ -> false) then invalid_arg (a ^ " >= " ^ Option.value ~default:"" b);
  let ends_zero value = String.length value > 0 && value.[String.length value - 1] = zero in
  if ends_zero a || (match b with Some value -> ends_zero value | None -> false) then invalid_arg "trailing zero";
  let differing_index =
    match b with
    | None -> None
    | Some b ->
      let rec loop index =
        if index >= String.length b then None
        else
          let a_char = if index < String.length a then a.[index] else zero in
          if a_char = b.[index] then loop (index + 1) else Some index
      in
      loop 0
  in
  match differing_index with
  | Some index when index > 0 ->
    let prefix = String.sub (Option.get b) 0 index in
    prefix ^ midpoint (slice a index) (Some (slice (Option.get b) index))
  | _ ->
    let digit_a = if String.length a > 0 then digit_index a.[0] else 0 in
    let digit_b = match b with Some b when String.length b > 0 -> digit_index b.[0] | _ -> String.length digits in
    if digit_b - digit_a > 1 then String.make 1 (digit_at ((digit_a + digit_b) / 2))
    else match b with
      | Some b when String.length b > 1 -> String.sub b 0 1
      | _ -> String.make 1 (digit_at digit_a) ^ midpoint (slice a 1) None

let generate_key_between a b =
  (match a with Some key -> validate key | None -> ());
  (match b with Some key -> validate key | None -> ());
  (match a, b with
   | Some a, Some b when compare a b >= 0 -> invalid_arg (a ^ " >= " ^ b)
   | _ -> ());
  let result =
    match a, b with
    | None, None -> "a" ^ String.make 1 zero
    | None, Some b ->
      let ib = integer_part b in
      let fb = slice b (String.length ib) in
      if compare ib b < 0 || ib = "A" ^ String.make 26 zero then ib ^ midpoint "" (Some fb)
      else
        (match decrement_integer ib with
         | Some result -> result
         | None -> invalid_arg "cannot decrement any more")
    | Some a, None ->
      let ia = integer_part a in
      let fa = slice a (String.length ia) in
      (match increment_integer ia with
       | Some result -> result
       | None -> ia ^ midpoint fa None)
    | Some a, Some b ->
      let ia = integer_part a in
      let fa = slice a (String.length ia) in
      let ib = integer_part b in
      let fb = slice b (String.length ib) in
      if ia = ib then ia ^ midpoint fa (Some fb)
      else
        (match increment_integer ia with
         | None -> invalid_arg "cannot increment any more"
         | Some incremented ->
           if compare incremented b < 0 then incremented
           else ia ^ midpoint fa None)
  in
  if (match a with Some a when compare a result >= 0 -> true | _ -> false)
     || (match b with Some b when compare result b >= 0 -> true | _ -> false)
  then invalid_arg "generate-key-between failed";
  result

let rec generate_n_keys_between a b n =
  if n <= 0 then []
  else if n = 1 then [ generate_key_between a b ]
  else match b with
    | None ->
      let first = generate_key_between a None in
      let rec loop count start acc =
        if count = 0 then List.rev acc
        else
          let key = generate_key_between (Some start) None in
          loop (count - 1) key (key :: acc)
      in
      first :: loop (n - 1) first []
    | Some finish ->
      (match a with
       | None ->
         let rec loop count finish acc =
           if count = 0 then acc
           else
             let key = generate_key_between None (Some finish) in
             loop (count - 1) key (key :: acc)
         in
         loop n finish []
       | Some start ->
         let mid = n / 2 in
         let center = generate_key_between (Some start) (Some finish) in
         generate_n_keys_between (Some start) (Some center) mid
         @ [ center ]
         @ generate_n_keys_between (Some center) (Some finish) (n - mid - 1))
