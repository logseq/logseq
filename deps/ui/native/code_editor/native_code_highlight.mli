val extension : string -> Codemirror_ml_state.Extension.t
(** Add a native parser to the block's existing editor state. *)

val spans : Lezer_common.Tree.t -> string -> Native_code_backend.highlight_span array
(** Project syntax spans onto the LF-normalized UTF-8 text of the tree.
    Ranges are sorted byte offsets. *)
