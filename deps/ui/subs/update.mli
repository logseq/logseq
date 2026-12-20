val update : Model.t -> Action.t -> Model.t
type publication = {
  before : Model.t;
  after : Model.t;
  before_generation : int;
  after_generation : int;
}
val capture_publication : Action.t -> (unit -> bool) -> publication option
val apply : Model.t -> Action.t -> Model.t
