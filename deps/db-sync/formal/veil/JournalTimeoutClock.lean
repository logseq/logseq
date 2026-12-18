import Veil

/- One tick inspects the request deadline. A calendar correction can put
   the wall clock on either side of the deadline independently of elapsed time. -/
veil module JournalTimeoutClock

immutable individual useElapsed : Bool
immutable individual rollBack : Bool

individual elapsed : Bool
individual calendarReached : Bool
individual checked : Bool
individual fired : Bool

after_init {
  elapsed := false
  calendarReached := false
  checked := false
  fired := false
}

action waitUntilDeadline {
  require !checked
  elapsed := true
  calendarReached := true
}

action adjustCalendar {
  require !checked
  calendarReached := !rollBack
}

action checkDeadline {
  require !checked
  checked := true
  fired := if useElapsed then elapsed else calendarReached
}

safety [do_not_fire_early] !fired || elapsed
safety [a_due_deadline_fires] !(checked && elapsed) || fired

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { useElapsed := false, rollBack := false } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { useElapsed := false, rollBack := true } (sequential := true)

#model_check interpreted {} { useElapsed := true, rollBack := false } (sequential := true)
#model_check interpreted {} { useElapsed := true, rollBack := true } (sequential := true)

end JournalTimeoutClock
