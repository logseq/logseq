val class_signal :
  'a Signal.signal -> ('a -> string) -> Lui_elements.t -> Lui_elements.t
val info_icon :
  key:string -> title:string -> [< `general | `tree_item ] Lui_elements.el
val kbd_seq : key:string -> binding:'a -> string list -> Lui_elements.t
val btn_cls :
  ?variant:[< `Outline | `Secondary | `Solid | `Text > `Solid ] ->
  ?size:[< `Default | `Sm > `Default ] -> unit -> string
val btn_variant :
  [< `Outline | `Secondary | `Solid | `Text ] ->
  [> `ghost | `outline | `primary | `secondary ]
val btn_size : [< `Default | `Sm ] -> [> `default | `sm ]
val field_width : int
val field_height : int
val switch_el :
  key:string ->
  on:bool ->
  on_checked:(bool -> unit) -> Lui_elements.general Lui_elements.el
val toggle_row_signal :
  key:string ->
  label:string ->
  ?label_extra:Lui_elements.t list ->
  ?detail:Lui_elements.t list ->
  ?density:Ui_components.form_density ->
  ?binding_hint:Lui_elements.t ->
  on_signal:bool Signal.signal ->
  on_checked:(bool -> unit) -> unit -> Lui_elements.t
val toggle_row :
  key:string ->
  label:string ->
  ?label_extra:Lui_elements.t list ->
  ?detail:Lui_elements.t list ->
  ?density:Ui_components.form_density ->
  ?binding_hint:Lui_elements.t ->
  on:bool ->
  on_checked:(bool -> unit) -> unit -> Lui_elements.general Lui_elements.el
val action_row :
  key:string ->
  label:string ->
  actions:Lui_elements.t list -> ?min_height:int -> unit -> Lui_elements.t
val it_row :
  key:string ->
  label:string ->
  ?density:Ui_components.form_density ->
  ?min_height:int -> Lui_elements.t list -> Lui_elements.t
val group_background : string
val group :
  key:string ->
  ?style_class:string ->
  ?margin_bottom:int ->
  ?padding:int ->
  ?gap:int ->
  ?dividers:bool ->
  Lui_elements.t list -> [< `general | `tree_item ] Lui_elements.el
