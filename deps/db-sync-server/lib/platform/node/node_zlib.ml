external gzip_sync : Node_buffer.t -> Node_buffer.t = "gzipSync" [@@mel.module "zlib"]
external gunzip_sync : Node_buffer.t -> Node_buffer.t = "gunzipSync" [@@mel.module "zlib"]
