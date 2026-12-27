open Agent_ledger

let expect_invalid f =
  let raised =
    try
      f ();
      false
    with Invalid_argument _ -> true
  in
  assert raised

let start_entry decision =
  match decision with
  | Start entry -> entry
  | _ -> assert false

let assert_busy decision =
  match decision with
  | Busy -> ()
  | _ -> assert false

let assert_mismatch decision =
  match decision with
  | Mismatch -> ()
  | _ -> assert false

let assert_full decision =
  match decision with
  | Full -> ()
  | _ -> assert false

let assert_replay expected decision =
  match decision with
  | Replay receipt -> assert (receipt = expected)
  | _ -> assert false

let assert_reconcile expected_entry expected_plan decision =
  match decision with
  | Reconcile (entry, plan) ->
      assert (entry == expected_entry);
      assert (plan = expected_plan)
  | _ -> assert false

let test_start_busy_and_discard () =
  let registry = create ~limit:1 in
  let entry = start_entry (acquire registry ~key:"alpha" ~fingerprint:"fp-a") in
  assert_busy (acquire registry ~key:"alpha" ~fingerprint:"fp-a");
  assert_mismatch (acquire registry ~key:"alpha" ~fingerprint:"other");
  expect_invalid (fun () -> uncertain entry);
  expect_invalid (fun () -> finish entry "too-early");
  discard entry;
  let replacement =
    start_entry (acquire registry ~key:"beta" ~fingerprint:"fp-b")
  in
  discard replacement

let test_commit_finish_replay_and_full () =
  let registry = create ~limit:1 in
  let entry = start_entry (acquire registry ~key:"alpha" ~fingerprint:"fp-a") in
  committing entry "plan-a";
  assert_busy (acquire registry ~key:"alpha" ~fingerprint:"fp-a");
  expect_invalid (fun () -> committing entry "plan-again");
  expect_invalid (fun () -> discard entry);
  finish entry "receipt-a";
  assert_replay "receipt-a"
    (acquire registry ~key:"alpha" ~fingerprint:"fp-a");
  assert_mismatch (acquire registry ~key:"alpha" ~fingerprint:"other");
  assert_full (acquire registry ~key:"beta" ~fingerprint:"fp-b");
  expect_invalid (fun () -> committing entry "late-plan");
  expect_invalid (fun () -> uncertain entry);
  expect_invalid (fun () -> finish entry "late-receipt");
  expect_invalid (fun () -> discard entry)

let test_uncertain_reconcile_and_recommit () =
  let registry = create ~limit:2 in
  let entry = start_entry (acquire registry ~key:"write" ~fingerprint:"fp-w") in
  committing entry "plan-w";
  uncertain entry;
  assert_mismatch (acquire registry ~key:"write" ~fingerprint:"other");
  assert_reconcile entry "plan-w"
    (acquire registry ~key:"write" ~fingerprint:"fp-w");
  assert_busy (acquire registry ~key:"write" ~fingerprint:"fp-w");
  uncertain entry;
  assert_reconcile entry "plan-w"
    (acquire registry ~key:"write" ~fingerprint:"fp-w");
  assert_busy (acquire registry ~key:"write" ~fingerprint:"fp-w");
  committing entry "plan-w";
  assert_busy (acquire registry ~key:"write" ~fingerprint:"fp-w");
  finish entry "receipt-w";
  assert_replay "receipt-w"
    (acquire registry ~key:"write" ~fingerprint:"fp-w")

let test_finish_from_reconcile () =
  let registry = create ~limit:1 in
  let entry = start_entry (acquire registry ~key:"write" ~fingerprint:"fp-w") in
  committing entry "plan-w";
  uncertain entry;
  assert_reconcile entry "plan-w"
    (acquire registry ~key:"write" ~fingerprint:"fp-w");
  finish entry "receipt-w";
  assert_replay "receipt-w"
    (acquire registry ~key:"write" ~fingerprint:"fp-w")

let test_uncertain_is_not_evicted () =
  let registry = create ~limit:1 in
  let entry = start_entry (acquire registry ~key:"write" ~fingerprint:"fp-w") in
  committing entry "plan-w";
  uncertain entry;
  assert_full (acquire registry ~key:"other" ~fingerprint:"fp-o")

let test_stale_discard_keeps_replacement () =
  let registry = create ~limit:1 in
  let first = start_entry (acquire registry ~key:"write" ~fingerprint:"fp-w") in
  discard first;
  let replacement =
    start_entry (acquire registry ~key:"write" ~fingerprint:"fp-w")
  in
  assert (not (replacement == first));
  (try discard first with Invalid_argument _ -> ());
  assert_busy (acquire registry ~key:"write" ~fingerprint:"fp-w");
  expect_invalid (fun () -> committing first "stale-plan");
  assert_busy (acquire registry ~key:"write" ~fingerprint:"fp-w");
  discard replacement

let test_negative_limit () =
  expect_invalid (fun () -> ignore (create ~limit:(-1)))

let () =
  test_start_busy_and_discard ();
  test_commit_finish_replay_and_full ();
  test_uncertain_reconcile_and_recommit ();
  test_finish_from_reconcile ();
  test_uncertain_is_not_evicted ();
  test_stale_discard_keeps_replacement ();
  test_negative_limit ()
