open Logseq_tui
open Lui_tui

let () =
  let terminal = create ~cols:40 ~rows:6 () in
  let page = Outline.[| { id = 1; title = "Parent"; display = "Parent"; linked = false; depth = 0 };
                        { id = 2; title = "Child"; display = "Child"; linked = false; depth = 1 };
                        { id = 3; title = "Next"; display = "Next"; linked = false; depth = 0 } |] in
  let app = Session.create terminal "Home" page in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    assert (Lui_app.start app && Lui_app.flush app);
    let key k =
      if Session.key ~save:(fun _ _ -> Error "Offline") ~reload:(fun () -> Ok page)
           terminal app k then assert (Lui_app.flush app)
      else handle terminal app k
    in
    List.iter key [Left; Down; Enter; Paste "中😀é"; Backspace; Escape];
    match (Lui_app.model app).mode with
    | Edit (Update 3, "Next中😀") -> assert ((Lui_app.model app).error = Some "Offline")
    | _ -> failwith "A failed save must keep the selected block and draft")
