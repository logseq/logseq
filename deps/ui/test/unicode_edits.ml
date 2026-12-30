(* The oracle is a list of complete UTF-8 scalars with independently supplied
   UTF-16 widths. No production index or slice computes expected results. *)
type position = { bytes : int; units : int }

let alphabet =
  [| "a", 1; "中", 1; "😀", 2; "e", 1; "́", 1; "\n", 1; "\t", 1;
     "İ", 1; "👩", 2; "‍", 1; "💻", 2; "ि", 1; "क", 1; "𐐀", 2 |]

let extended_alphabet =
  Array.append alphabet
    [| "ג", 1; "ا", 1; "्", 1; "ᄀ", 1; "ᅡ", 1; "🏽", 2; "🇺", 2; "🇳", 2;
       "️", 1; "𠮷", 2; "ß", 1; "é", 1; "Σ", 1; "ก", 1; "ะ", 1 |]

let packed xs = String.concat "" (List.map fst xs)

let position xs =
  { bytes = String.length (packed xs)
  ; units = List.fold_left (fun n (_, width) -> n + width) 0 xs }

let run ?(alphabet = alphabet) ~target ~seed ~steps apply =
  (* Keep arithmetic within a signed JS integer, including multiplication. *)
  let state = ref seed in
  let pick n =
    state := (25173 * !state + 13849) land 0xffff;
    (!state lsr 4) mod n
  in
  let insert () = List.init (1 + pick 4) (fun _ -> alphabet.(pick (Array.length alphabet))) in
  let document = ref [] and history = Stack.create () in
  for step = 1 to steps do
    let n = List.length !document in
    let lo, hi, replacement =
      match pick 5 with
      | 0 when not (Stack.is_empty history) -> Stack.pop history
      | action ->
          let lo = pick (n + 1) in
          let hi = if action < 3 || lo = n then lo else lo + 1 + pick (n - lo) in
          let replacement = if action = 3 && lo < hi then [] else insert () in
          let removed = List.take (hi - lo) (List.drop lo !document) in
          Stack.push (lo, lo + List.length replacement, removed) history;
          lo, hi, replacement
    in
    let left = List.take lo !document and through = List.take hi !document in
    let next = left @ replacement @ List.drop hi !document in
    let first = position left and last = position through in
    (try
       apply first last (packed replacement) (packed next) (position (left @ replacement))
     with exn ->
       failwith (Printf.sprintf "%s --seed %d --steps %d, bytes [%d,%d), UTF-16 [%d,%d): %s"
                   target seed step first.bytes last.bytes first.units last.units (Printexc.to_string exn)));
    document := next
  done
