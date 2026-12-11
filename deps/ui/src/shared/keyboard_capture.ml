(* Exclusive, scope-owned keyboard recording before ordinary UI dispatch. *)
type owner =
  { active_when : Ui_services.ev -> bool
  ; handler : Ui_services.ev -> unit
  }

let owner : owner option ref = ref None
let installed = ref false
let active () = Option.is_some !owner
let owns ev =
  match !owner with
  | None -> false
  | Some owner -> owner.active_when ev

let dispatch ev =
  match !owner with
  | None -> ()
  | Some owner ->
      if owner.active_when ev then begin
        ev.Ui_services.prevent_default ();
        ev.Ui_services.stop_immediate ();
        owner.handler ev
      end

let acquire ?(active_when = fun _ -> true) ~scope handler =
  if active () then invalid_arg "Keyboard capture already owned";
  owner := Some { active_when; handler };
  Signal.on_dispose scope (fun () -> owner := None)

let install () =
  if not !installed then begin
    installed := true;
    Ui_services.dom_on_document_event ~capture:true "keydown" dispatch;
    List.iter
      (fun name ->
        Ui_services.dom_on_document_event ~capture:true name (fun ev ->
            if owns ev then begin
              ev.Ui_services.prevent_default ();
              ev.Ui_services.stop_immediate ()
            end))
      [ "keyup"; "keypress" ]
  end
