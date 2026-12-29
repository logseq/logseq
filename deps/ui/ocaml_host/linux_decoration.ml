let is_gnome = function
  | Some desktop -> List.mem "GNOME" (String.split_on_char ':' desktop)
  | None -> false

let parse_layout value =
  let open Window_chrome in
  match String.split_on_char ':' value with
  | [left; right] ->
      (* GNOME lists each side in physical left-to-right order. Ignore
         unsupported tokens (such as appmenu) and repeated controls. *)
      let seen = ref [] in
      let parse side =
        String.split_on_char ',' side
        |> List.filter_map (fun token ->
          let button = match String.trim token with
            | "minimize" -> Some Minimize
            | "maximize" -> Some Maximize
            | "close" -> Some Close
            | _ -> None in
          Option.bind button (fun button ->
            if List.mem button !seen then None
            else begin seen := button :: !seen; Some button end)) in
      let left = parse left in
      Some { left; right = parse right }
  | _ -> None

external button_layout : unit -> string option = "logseq_gnome_button_layout"
external take_layout_change : unit -> bool = "logseq_gnome_take_layout_change"

let changed_layout () =
  if take_layout_change () then Option.bind (button_layout ()) parse_layout else None

external enable : int -> bool = "logseq_gnome_enable_csd"
external take_double_click : int -> bool = "logseq_gnome_take_double_click"
external decoration_active : int -> bool = "logseq_gnome_decoration_active"
(* Return the toolkit radius, or zero when the window is not floating. *)
external update_shadow : int -> int -> bool -> int -> bytes option -> int = "logseq_gnome_update_shadow"
external disable : int -> unit = "logseq_gnome_disable_csd"

let layout ~gnome ~wayland ~eligible read =
  if gnome && wayland && eligible then Option.bind (read ()) parse_layout else None
