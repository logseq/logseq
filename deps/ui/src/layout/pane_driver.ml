(* What a platform draws while panes move. The shared code changes the
   layout at once and leaves the pictures to the driver, so input, focus and
   persistence never wait for an animation. *)

type move =
  | Arrange
  | Cut (* another tab: no motion, only a clean change of picture *)
  | Carry (* neighbors of a pane that is being dragged *)
  | Make_room (* a gap for a tab from the strip *)
  | Minimize of int
  | Restore of int

type t = {
  transition : move -> (unit -> unit) -> unit;
  (* Pick up a mounted pane where the pointer holds it. A tab becomes a pane
     of the given title and width. *)
  lift : leaf:int -> tab:(string * float) option -> x:float -> y:float -> unit;
  drag : x:float -> y:float -> unit;
  (* Fold the card into a tab, and back into a page. *)
  fold : string option -> unit;
  (* Apply the change while the card flies into the pane, or fades. *)
  drop : leaf:int option -> (unit -> unit) -> unit;
}

let still = {
  transition = (fun _ change -> change ());
  lift = (fun ~leaf:_ ~tab:_ ~x:_ ~y:_ -> ());
  drag = (fun ~x:_ ~y:_ -> ());
  fold = ignore;
  drop = (fun ~leaf:_ change -> change ());
}

let installed = ref still

let current () = if Ui_services.env_reduced_motion () then still else !installed

let thumb_id leaf = Printf.sprintf "pane-thumb-%d" leaf
let canvas_id = "pane-canvas"
let pane_attr = "data-pane"
