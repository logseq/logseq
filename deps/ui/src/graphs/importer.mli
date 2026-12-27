module T = I18n
val import_data : unit -> unit
type import_activity = { active_repo : string; cancel_requested : bool; }
type import_terminal = Import_success | Import_warning | Import_failure
val existing_graph_body : unit -> [< `general | `tree_item ] Lui_elements.el
val run_files : string -> Ui_services.file list -> unit
val view : unit -> Lui_elements.t
val body : Model.t Signal.signal -> Lui_elements.t
val zip_entry_data : string -> Zip.zip_entry -> string Js.Promise.t
val practice_graph : string -> (unit -> unit) option
