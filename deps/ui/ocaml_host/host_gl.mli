val renderer_string : unit -> string option
val init : unit -> (Lui_scene.t -> caption_pixels:int * int * bool -> unit, string) result
