import Veil

/- The input moves a subtree and deletes its old page. The sanitizer
   appends the page writes required by the surviving blocks. -/
veil module DeletedPageMove

immutable individual keepPageWrites : Bool
individual attempted : Bool
individual oldPage : Bool
individual moved : Bool
individual onDestinationPage : Bool
individual rejected : Bool

after_init {
  attempted := false
  oldPage := true
  moved := false
  onDestinationPage := false
  rejected := false
}

action applyMoveAndDeleteChunk {
  require !attempted
  attempted := true
  oldPage := !keepPageWrites
  moved := keepPageWrites
  onDestinationPage := keepPageWrites
  rejected := !keepPageWrites
}

safety [valid_move_survives_chunking] !attempted || (moved && !oldPage && onDestinationPage && !rejected)

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { keepPageWrites := false } (sequential := true)

#model_check interpreted {} { keepPageWrites := true } (sequential := true)

end DeletedPageMove
