(* Native whole-db Transit writer. Schema and individual datoms still use the
   shared Wire conversion, but datoms are emitted one at a time under one
   Transit cache instead of materializing a whole-database Wire tree, a
   whole-database Transit tree, and a Yojson tree. *)

module Json = Transit_native.Transit.Json

let write_wire_value writer buffer wire =
  Json.write_fragment writer buffer (Wire_transit.to_transit wire)

let write_wire_key writer buffer wire =
  Json.write_map_key writer buffer (Wire_transit.to_transit wire)

let write_serializable_db (db : Datascript.serializable_db) : string =
  let writer = Json.make_writer () in
  let buffer = Buffer.create 65_536 in
  Buffer.add_char buffer '[';
  Json.write_tag writer buffer "datascript/DB";
  Buffer.add_char buffer ',';
  Buffer.add_string buffer "[\"^ \"";
  Buffer.add_char buffer ',';
  write_wire_key writer buffer (Wire.Keyword "schema");
  Buffer.add_char buffer ',';
  write_wire_value writer buffer (Ds_wire.transit_of_schema db.serializable_schema);
  Buffer.add_char buffer ',';
  write_wire_key writer buffer (Wire.Keyword "datoms");
  Buffer.add_char buffer ',';
  Buffer.add_char buffer '[';
  List.iteri
    (fun index datom ->
      if index > 0 then Buffer.add_char buffer ',';
      write_wire_value writer buffer (Ds_wire.transit_of_datom datom))
    db.serializable_datoms;
  Buffer.add_string buffer "]]]";
  Buffer.contents buffer

let install () = Ds_wire.set_serializable_db_writer write_serializable_db
