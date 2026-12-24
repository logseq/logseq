type scheduled_command = List_tasks | Create_task | Update_task of string option | Cancel_task of string option

type parsed =
  | Parsed_listen of { name : string option; workspace : string option; agent : string option }
  | Parsed_scheduled of {
      command : scheduled_command;
      name : string option;
      content : string option;
      scheduled : string option;
      repeat : string option;
      no_repeat : bool;
    }
type action

include Command_spec.S with type parsed := parsed and type action := action
