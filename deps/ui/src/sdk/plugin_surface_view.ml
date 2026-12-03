(* Renders a validated plugin UI tree as host-owned LUI widgets. The tree
   is data decoded through Plugin_ui; events are opaque callback slots
   routed back to the owning plugin runtime by the dispatch function the
   host injects here. The plugin cannot reach pixels, the DOM, or host
   components beyond this closed vocabulary. *)

open Lui_elements

type dispatch = slot:int -> args:Json.t -> unit

let json_string key value = Json.Object [key, Json.String value]
let json_bool key value = Json.Object [key, Json.Bool value]

let rec render dispatch node =
  match node with
  | Plugin_ui.Text { content; style } ->
      let font_size = Option.map (fun n -> string_of_int (int_of_float n) ^ "px") style.size in
      let font_family = if style.mono then Some "monospace" else None in
      text ~value:content ?font_size ?font_weight:style.weight
        ?foreground:style.color ?font_family []
  | Plugin_ui.Button { label; on_press; primary } ->
      button ~text:label
        ~variant:(if primary then `primary else `default)
        ~on_press:(fun () -> dispatch ~slot:on_press ~args:Json.Null)
        []
  | Plugin_ui.Text_input { value; placeholder; on_change; on_submit } ->
      input ~text:value ~placeholder
        ~on_input:(fun value -> dispatch ~slot:on_change ~args:(json_string "value" value))
        ?on_submit:(match on_submit with
          | Some slot -> Some (fun () -> dispatch ~slot ~args:Json.Null)
          | None -> None)
        []
  | Plugin_ui.Checkbox { checked; label; on_toggle } ->
      checkbox ~label ~checked
        ~on_toggle:(fun checked -> dispatch ~slot:on_toggle ~args:(json_bool "checked" checked))
        []
  | Plugin_ui.Link { label; url_target } -> link ~url:url_target ~text:label []
  | Plugin_ui.Column { gap; padding; children } ->
      column ~gap ~padding
        (List.map (render dispatch) (Array.to_list children))
  | Plugin_ui.Row { gap; padding; children } ->
      row ~gap ~padding
        (List.map (render dispatch) (Array.to_list children))
  | Plugin_ui.Scroll { child } -> scroll [render dispatch child]
  | Plugin_ui.Divider -> divider []
  | Plugin_ui.Spacer { size } -> (
      match size with
      | Plugin_ui.Px n -> spacer ~width:n ~height:n []
      | Plugin_ui.Fraction f -> spacer ~grow:f []
      | Plugin_ui.Hug -> spacer [])
  | Plugin_ui.Progress { value } -> progress ~value []
