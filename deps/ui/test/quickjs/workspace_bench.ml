module S = Workspace_sdk

let bench name key method_ input run =
  let payload = S.request key method_ input in
  let reply = S.dispatch key payload in
  for _ = 1 to 20 do ignore (run ()) done;
  let samples = Array.make 501 0. in
  let before = Gc.allocated_bytes () in
  for i = 0 to Array.length samples - 1 do
    let start = Unix.gettimeofday () in
    ignore (Sys.opaque_identity (run ()));
    samples.(i) <- 1e6 *. (Unix.gettimeofday () -. start)
  done;
  let allocated = (Gc.allocated_bytes () -. before) /. float (Array.length samples) in
  Array.sort Float.compare samples;
  Printf.printf "%s: %d B in, %d B out, median %.1f us, p95 %.1f us, OCaml %.0f B/call\n%!"
    name (String.length payload) (String.length reply) samples.(250) samples.(475) allocated
