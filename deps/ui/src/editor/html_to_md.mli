module D = Web_dom
type dom_parser
type attrs = { style : string option; }
type ctx = { level : int; in_table : bool; }
val convert : string -> string option
