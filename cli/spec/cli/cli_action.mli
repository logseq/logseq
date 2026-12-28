type t =
  | Version
  | Graph of Graph.action
  | List of List_command.action
  | Batch of Cli_primitive.repo * Global_opts.t * string
  | Upsert of Upsert.action
  | Remove of Remove.action
  | Search of Search.action
  | Query of Query.action
  | Show of Show.action
  | Server of Server_command.action
  | Sync of Sync.action
  | Auth of Auth_command.action
  | Bot of Bot.action
  | Doctor of Doctor.action
  | Debug of Debug.action
  | Skill of Skill.action
  | Completion of Completion.action
  | Example of Example.action

val build : Cli_config.t -> Cli_request.t -> t Error.build_result Cli_effect.t
val execute : t -> Cli_config.t -> Cli_result.t Cli_effect.t
val requires_missing_graph : t -> bool
val repo : t -> Cli_primitive.repo option
val graph : t -> Cli_primitive.graph option
