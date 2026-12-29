(* Durable lifecycle state for file-graph imports.

   Browser file handles cannot survive a page reload, so an interrupted
   directory import cannot resume.  A small storage-level pending marker
   makes that uncommitted creation distinguishable after the importing
   worker disappears.  The marker is removed only after the importer has
   written a terminal snapshot whose validation outcome is publishable. *)

module E = Db_worker_effect
open E.Infix

let db_dir repo =
  let base = Root_dir.worker_db_dir () in
  match Graph_dir.repo_to_encoded_graph_dir_name repo with
  | Some dir -> Filename.concat base dir
  | None -> base

let browser_marker_name repo =
  let pool = Graph_dir.pool_name repo in
  let prefix = "logseq-pool-" in
  let suffix =
    if String.length pool >= String.length prefix
       && String.sub pool 0 (String.length prefix) = prefix
    then String.sub pool (String.length prefix) (String.length pool - String.length prefix)
    else pool
  in
  ".logseq-imp-" ^ suffix

let marker_path repo =
  match Runtime_env.kind () with
  | Runtime_env.Browser_worker -> browser_marker_name repo
  | Runtime_env.Node | Runtime_env.Native ->
      Filename.concat (db_dir repo) "file-graph-import-in-progress"

let lock_name repo = "logseq-file-graph-import:" ^ Graph_dir.pool_name repo

type held_lock = unit E.resolver

let held_locks : (string, held_lock) Hashtbl.t = Hashtbl.create 4

let browser_worker () = Runtime_env.kind () = Runtime_env.Browser_worker

(* Keep the lock callback alive until [release] wakes its gate.  The
   outer request promise is intentionally never observed; the acquisition
   task is the single confirmation path. *)
let acquire repo : bool E.t =
  if Hashtbl.mem held_locks repo then E.pure false
  else if not (browser_worker ()) then
    (* Non-browser runtimes expose no cross-process lock through the
       platform interface.  This process-local occupancy bit still prevents
       duplicate in-process creations; only the browser lock below is used
       as authority for storage reclamation. *)
    let _release_gate, release_resolver = E.wait () in
    Hashtbl.replace held_locks repo release_resolver;
    E.pure true
  else
    let acquired, acquired_resolver = E.wait () in
    let release_gate, release_resolver = E.wait () in
    ignore
      (Navigator_locks.request ~name:(lock_name repo) ~mode:"exclusive"
         ~if_available:true
         (fun lock ->
            match lock with
            | None ->
                E.wakeup acquired_resolver false;
                E.pure ()
            | Some _ ->
                E.wakeup acquired_resolver true;
                release_gate));
    acquired >>= fun granted ->
    if granted then Hashtbl.replace held_locks repo release_resolver;
    E.pure granted

let release repo : unit E.t =
  match Hashtbl.find_opt held_locks repo with
  | Some resolver ->
      Hashtbl.remove held_locks repo;
      E.wakeup resolver ();
      E.pure ()
  | None -> E.pure ()

let mark_pending repo : unit E.t =
  match Runtime_env.kind () with
  | Runtime_env.Browser_worker ->
      File_sys.write_text (marker_path repo) "pending\n"
  | Runtime_env.Node | Runtime_env.Native ->
      File_sys.mkdir_p (db_dir repo) >>= fun () ->
      File_sys.write_text (marker_path repo) "pending\n"

let clear_pending repo : unit E.t =
  File_sys.exists (marker_path repo) >>= fun exists ->
  if exists then File_sys.remove (marker_path repo) else E.pure ()

let pending repo : bool E.t = File_sys.exists (marker_path repo)

let abandon repo : unit E.t =
  clear_pending repo >>= fun () -> release repo

(* Re-check the durable marker while the import lock is held.  The first
   pending check happens before lock acquisition, so a publishable import
   can finish and clear its marker in between; deleting without this
   second check would remove the completed graph. *)
let delete_if_still_pending repo delete_storage : bool E.t =
  pending repo >>= fun still_pending ->
  if not still_pending then E.pure false
  else
    delete_storage () >>= fun () ->
    clear_pending repo >>= fun () -> E.pure true

(* Delete [delete_storage] only while holding the import lock.  A live
   importer releases that lock only after either removing the pending
   marker (success) or terminating its import attempt (failure), so a
   successful reclamation cannot race the terminal snapshot write. *)
let reclaim_if_idle repo delete_storage : bool E.t =
  if Hashtbl.mem held_locks repo then E.pure false
  else if not (browser_worker ()) then
    (* Non-browser runtimes have no cross-process lock primitive in the
       platform interface.  Do not guess that another daemon/worker process
       is idle; only the browser implementation may reclaim storage. *)
    E.pure false
  else
    Navigator_locks.request ~name:(lock_name repo) ~mode:"exclusive"
      ~if_available:true
      (fun lock ->
         match lock with
         | None -> E.pure false
         | Some _ -> delete_if_still_pending repo delete_storage)
