(** Evaluate a Transit-encoded query with the shared SCI bundle.
    The synchronous lookup returns a Transit-encoded entity attribute. *)
val eval : string -> (int -> string -> string) -> string
