type mkdir_options

external mkdir_options : recursive:bool -> unit -> mkdir_options = "" [@@mel.obj]
external mkdir_sync : string -> mkdir_options -> unit = "mkdirSync" [@@mel.module "fs"]
external exists_sync : string -> bool = "existsSync" [@@mel.module "fs"]

type rm_options

external rm_options : recursive:bool -> force:bool -> unit -> rm_options = "" [@@mel.obj]
external rm_sync : string -> rm_options -> unit = "rmSync" [@@mel.module "fs"]

let mkdir_recursive path = mkdir_sync path (mkdir_options ~recursive:true ())
let remove_recursive path = if exists_sync path then rm_sync path (rm_options ~recursive:true ~force:true ())

external read_file_binary : string -> Node_buffer.t = "readFileSync" [@@mel.module "fs"]
external write_file_binary : string -> Node_buffer.t -> unit = "writeFileSync" [@@mel.module "fs"]
external write_file_string : string -> string -> unit = "writeFileSync" [@@mel.module "fs"]
external unlink_sync : string -> unit = "unlinkSync" [@@mel.module "fs"]

let write_binary path data = write_file_binary path data
let read_binary path = if exists_sync path then Some (read_file_binary path) else None
let write_string path data = write_file_string path data
let remove_file path = if exists_sync path then unlink_sync path
