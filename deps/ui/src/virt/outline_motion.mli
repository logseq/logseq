val journal_footer_height : Outliner_projection.section -> float
type motion = Steady | Fling | Settling
val fast_step :
  distance:float -> height:float -> clipped:bool -> previous:bool -> bool
val advance : motion -> fast:bool -> pending:bool -> motion
val mount_limit : motion -> int
val defer_row : motion -> int ref -> fresh:bool -> bool
