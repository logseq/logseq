type sample = {
  panel_open : bool;
  heap_words : int;
  minor_collections : int;
  major_collections : int;
}
val toggle : unit -> unit
val panel : unit -> Lui_elements.t
