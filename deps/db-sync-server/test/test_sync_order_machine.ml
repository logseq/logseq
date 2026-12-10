module Machine = Logseq_db_sync_server.Sync_order_machine
open Machine

let require condition message =
  if not condition then failwith message

let apply state event =
  let transition = Machine.step state event in
  require
    (Sync_order_contract.postcond state event transition)
    (Printf.sprintf
       "postcondition failed for %s in %s"
       (Machine.show_input_event event)
       (Machine.show state));
  transition

let test_deterministic_rejection () =
  let state = Result.get_ok (Machine.initial ()) in
  let transition = apply state (Batch_requested { request_id = 1; t_before = 0; tx_count = 1 }) in
  require
    (List.exists (function Machine.Start_batch request -> request.request_id = 1 | _ -> false) transition.effects)
    "first current batch starts";
  let stale = apply transition.next (Batch_requested { request_id = 2; t_before = 0; tx_count = 1 }) in
  require (stale.next.pending <> []) "concurrent current batch is serialized";
  let finished = apply stale.next (Batch_finished { request_id = 1; committed_entries = 1 }) in
  require (finished.next.current_t = 1) "committed entries advance t";
  require
    (List.exists
       (function Machine.Reject_batch (2, Machine.Stale_t 1) -> true | _ -> false)
       finished.effects)
    "queued batch is rejected once its base becomes stale"

let test_snapshot_rejects_new_batches () =
  let state = Result.get_ok (Machine.initial ()) in
  let uploading = apply state Snapshot_upload_started in
  let rejected = apply uploading.next (Batch_requested { request_id = 3; t_before = 0; tx_count = 1 }) in
  require
    (List.exists
       (function Machine.Reject_batch (3, Machine.Snapshot_upload_in_progress) -> true | _ -> false)
       rejected.effects)
    "snapshot upload rejects new batches"

let test_random_contract () =
  let initial = Result.get_ok (Machine.initial ()) in
  let property =
    QCheck.Test.make ~name:"sync order reducer transition contract" ~count:250 QCheck.int (fun seed ->
      let random = Random.State.make [| seed |] in
      let rec loop state step_index =
        if step_index < 80 then begin
          let event = QCheck.Gen.generate1 ~rand:random (Sync_order_contract.arb_input_event state).gen in
          if Sync_order_contract.precond state event then begin
            let transition = Machine.step state event in
            if not (Sync_order_contract.postcond state event transition) then
              QCheck.Test.fail_reportf
                "invalid transition at step %d: %s from %s"
                step_index
                (Machine.show_input_event event)
                (Machine.show state);
            loop transition.next (step_index + 1)
          end else
            loop state (step_index + 1)
        end
      in
      loop initial 0;
      true)
  in
  QCheck.Test.check_exn ~rand:(Random.State.make [| 0xDB51C |]) property

let () =
  test_deterministic_rejection ();
  test_snapshot_rejects_new_batches ();
  test_random_contract ();
  print_endline "sync order machine tests passed";
  Order_key_contract.test_fixed_vectors ();
  Order_key_contract.test_generated_sequences ();
  print_endline "fractional order key tests passed"
