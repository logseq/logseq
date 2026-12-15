(* The worker cannot infer intent from an operation name. A property write
   can be a user edit, a PDF reading position, or an SDK request. *)
type origin = User_edit | Maintenance | Sdk

let submit ~origin invoke3 repo operations options =
  let options = match origin, options with
    | User_edit, Wire.Map fields ->
        Wire.Map ((Wire.kw "gen-undo-ops?", Wire.Bool true) :: fields)
    | (Maintenance | Sdk), Wire.Map _ -> options
    | _, _ -> invalid_arg "Outliner options must be a map"
  in
  invoke3 "thread-api/apply-outliner-ops" repo operations options
