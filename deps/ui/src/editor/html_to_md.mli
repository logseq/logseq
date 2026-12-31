module D = Web_dom
type dom_parser
type attrs = { style : string option; }
type ctx = { level : int; in_table : bool; emphasis : bool; }
val convert : ?emphasis:bool -> string -> string option
