type file = private {
  stored : string;  (* file name inside the graph's assets directory *)
  stem : string;
  suffix : string;  (* extension with its leading dot *)
}

val row_files : Wire.t -> file list
val files : Wire.t list -> file list

(** [file_name file n] is the export name for the [n]th file of that name,
    counting from 1: ["Report.pdf"], then ["Report (2).pdf"]. *)
val file_name : file -> int -> string
