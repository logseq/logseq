module State = Codemirror_ml_state
module View = Codemirror_ml_view
module Editor = View.Editor_view
module Browser = Codemirror_ml_melange
module Dom = Browser.Dom
module Commands = Codemirror_ml_commands
module Language = Codemirror_ml_language.Language
module Indent = Codemirror_ml_language.Indent
module Editor_highlight = Codemirror_ml_language.Editor_highlight
module Close_brackets = Codemirror_ml_autocomplete.Closebrackets
module Lezer = Codemirror_ml_lezer_highlight.Highlight
module Native_modes = Logseq_native_modes
module D = Web_dom
type editor_options = {
  line_wrapping : bool;
  line_numbers : bool;
  read_only : bool;
  auto_close_brackets : bool;
  match_brackets : bool;
  style_active_line : bool;
  tab_size : int;
  indent_unit : int;
}
type compartments = {
  language : State.Compartment.t;
  line_wrapping : State.Compartment.t;
  line_numbers : State.Compartment.t;
  read_only : State.Compartment.t;
  close_brackets : State.Compartment.t;
  match_brackets : State.Compartment.t;
  active_line : State.Compartment.t;
  tab_size : State.Compartment.t;
  indent_unit : State.Compartment.t;
}
type resize_observer
type t = {
  mutable view : Editor.t option;
  root : Dom.element;
  scroller : Dom.element;
  content : Dom.element;
  compartments : compartments;
  mutable options : editor_options;
  mutable language : string;
  mutable suppress_change : bool;
  mutable composition_active : bool;
  mutable composition_dirty : bool;
  mutable calc_resize_observer : resize_observer option;
}
type rect
type edit_context
val languageNames : string array
val createEditor : Dom.element -> Js.Json.t -> t
val getValue : t -> Js.String.t
val setValue : t -> Js.String.t -> unit
val applyOptions : t -> Js.Json.t -> unit
val setLanguage : t -> Js.String.t -> bool Js.Promise.t
val getInputField : t -> Dom.element
val getWrapperElement : t -> Dom.element
val selectionStart : t -> int
val selectionEnd : t -> int
val docLength : t -> int
val setCursorOffset : t -> int -> unit
val isComposing : t -> bool
val hasFocus : t -> bool
val currentOptions : t -> Js.Json.t
val setReadOnly : t -> bool -> unit
