val contains : string -> string -> bool
val index_ci : ?start:int -> string -> string -> int option
val contains_ci : string -> string -> bool
val replace_all : string -> pat:string -> rep:string -> string
val sub : string -> string list -> string
val current_lang : unit -> string
val locale_tbls : (string, (string, string) Hashtbl.t option) Hashtbl.t
val tbl_of_text : string -> string -> (string, string) Hashtbl.t
val load : string -> unit Js.Promise.t
val init : unit -> unit Js.Promise.t
val en_text : string -> string
val t_locale : string -> string option
val t : string -> string
val tf : string -> string list -> string
val calendar_month_label : year:int -> month:int -> string
val calendar_day_label :
  today:bool -> year:int -> month:int -> day:int -> string
val t1 : string -> string -> string
val asset_already_exists : string -> string -> string
val page_not_found : unit -> string
val live_query : int -> string
val result_count : int -> string
val library_move_label : int -> string
val no_group_value : string -> string
val selected_count : int -> string
val exported_files : int -> string
val exported_files_missing : saved:int -> missing:int -> string
val total : int -> string
val operator_text : string -> string
val timestamp_options : unit -> (string * string) list
val builder_between_journal : string -> string -> string
val builder_search : string -> string
val new_option : string -> string
val last_opened_at : string -> string
val already_exists : string -> string
val delete_local_confirm : string -> string
val delete_remote_confirm : string -> string
val removed : string -> string
val removed_redirecting : string -> string -> string
val import_unsupported : 'a -> string
val import_zip_error : string -> string
val import_assets_imported : int -> string
val import_assets_skipped : int -> string
val import_assets_partial : int -> int -> string
val recycle_page_deleted : string -> string
val recycle_block_deleted : string -> string
val restored : string -> string
val switch_to_theme : string -> string
val revision_title : string -> string
val page_not_found_msg : string -> string
val built_in_ident_to_i18n_key : string -> string option
val built_in_display_title :
  ?ident:string -> fallback:string -> unit -> string
val locale_loads : (string, unit Js.Promise.t) Hashtbl.t
val locale_tbl : string -> (string, string) Hashtbl.t option
