type kind = Plain | Delim | Atomic
type run = {
  start_off : int;
  end_off : int;
  kind : kind;
  text : string;
  reveal : int * int;
  display : string;
  cls : string;
  page_ref_range : (int * int) option;
}
val runs : string -> run list
type math_hit = {
  tex : string;
  display : bool;
  occurrence : int;
  count : int;
  offset : int;
}
val math_caret :
  block:bool -> read_source:string -> string -> math_hit -> int option
val recompose : run list -> string
