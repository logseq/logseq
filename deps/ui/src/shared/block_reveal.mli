type block_reveal =
  { target_uuid : string
  ; page_uuid : string option
  ; zoom : bool
  }

val resolve : invoke:(string -> Wire.t list -> Wire.t Ui_task.t) -> string -> string -> block_reveal option Ui_task.t
