open Logseq_db_sync_server.Order_key

let require condition message = if not condition then failwith message

let valid key =
  try validate key; true with Invalid_argument _ -> false

let test_fixed_vectors () =
  let equal actual expected label =
    require (actual = expected) (Printf.sprintf "%s: got %S expected %S" label actual expected)
  in
  equal (generate_key_between None None) "a0" "unbounded first key";
  equal (generate_key_between None (Some "a0")) "Zz" "prepend before a0";
  equal (generate_key_between (Some "a0") None) "a1" "append after a0";
  let middle = generate_key_between (Some "a0") (Some "a1") in
  require (compare "a0" middle < 0 && compare middle "a1" < 0) "middle key lies between bounds";
  require (valid middle) "middle key validates"

let test_generated_sequences () =
  let property =
    QCheck.Test.make ~name:"fractional order keys preserve strict ordering" ~count:250 QCheck.int (fun seed ->
      let random = Random.State.make [| seed |] in
      let count = 1 + Random.State.int random 24 in
      let keys = generate_n_keys_between None None count in
      let rec strictly_increasing = function
        | left :: right :: rest -> compare left right < 0 && strictly_increasing (right :: rest)
        | _ -> true
      in
      require (List.length keys = count) "generate-n returns requested count";
      require (strictly_increasing keys) "generated keys are strictly increasing";
      require (List.for_all valid keys) "generated keys are valid";
      let pairs =
        let rec collect = function
          | left :: right :: rest -> (left, right) :: collect (right :: rest)
          | _ -> []
        in
        collect keys
      in
      List.iter
        (fun (left, right) ->
          let middle = generate_key_between (Some left) (Some right) in
          require
            (compare left middle < 0 && compare middle right < 0)
            (Printf.sprintf "generated key %S is outside %S..%S" middle left right);
          require (valid middle) "generated middle key validates")
        pairs;
      true)
  in
  QCheck.Test.check_exn ~rand:(Random.State.make [| 0x0EDEA1 |]) property
