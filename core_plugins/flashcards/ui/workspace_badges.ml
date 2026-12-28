(* due-count badge for the sidebar nav — cljs :srs/cards-due-count *)
module Due_count = State_cell.Make (struct
    type t = int
    let name = "cards-due-count"
  end)

let refresh_due_count = ref (fun () -> ())
let update_due_count () = !refresh_due_count ()
