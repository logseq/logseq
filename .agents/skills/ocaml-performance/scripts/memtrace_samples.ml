(* Emit sampled bytes followed by frames from the allocation site outwards. *)
open Memtrace.Trace

let () =
  if Array.length Sys.argv <> 2 then invalid_arg "expected one Memtrace file";
  let reader = Reader.open_ ~filename:Sys.argv.(1) in
  Fun.protect ~finally:(fun () -> Reader.close reader) (fun () ->
    let info = Reader.info reader in
    let bytes_per_sample = float (info.word_size / 8) /. info.sample_rate in
    Reader.iter reader (fun _ -> function
      | Event.Alloc { nsamples; backtrace_buffer; backtrace_length; _ } ->
          Printf.printf "%.17g" (float nsamples *. bytes_per_sample);
          for i = backtrace_length - 1 downto 0 do
            (* Inlined locations within a slot also run from caller to callee. *)
            Reader.lookup_location_code reader backtrace_buffer.(i)
            |> List.rev
            |> List.iter (fun (loc : Location.t) ->
                Printf.printf "\t%s:%d" loc.defname loc.line)
          done;
          print_char '\n'
      | Event.Promote _ | Event.Collect _ -> ()))
