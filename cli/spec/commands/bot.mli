type parsed = Parsed_listen of {
  name : string option;
  workspace : string option;
  agent : string option;
}
type action

include Command_spec.S with type parsed := parsed and type action := action
