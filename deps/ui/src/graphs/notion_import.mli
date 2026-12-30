val files :
  read:(string -> Zip.zip_entry -> string Js.Promise.t) ->
  string -> Wire.t Js.Promise.t
