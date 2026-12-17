(** Canonical outliner commands derived for sync upload and replay. *)

val rebase_refs_key : string
val op_entry : string -> Wire.t list -> Wire.t

val sanitize_ref_value :
  Datascript.db -> ?tx_data:Wire.t list -> Wire.t -> Wire.t

val sanitize_block_payload :
  Datascript.db ->
  ?created_uuids:Wire.t list ->
  ?tx_data:Wire.t list ->
  Wire.t -> Wire.t

val rewrite_block_title_with_retracted_refs :
  Datascript.db -> Wire.t -> Wire.t

val sanitize_insert_block_payload :
  Datascript.db -> Wire.t list -> Wire.t -> Wire.t

val canonicalize_insert_ops :
  Datascript.db -> Wire.t list -> Wire.t list -> Wire.t list

val derive_upload_ops :
  Datascript.db ->
  Datascript.db -> Wire.t list -> Datascript.tx_meta -> Wire.t list
