val sprintf : ('a, unit, string, string) format4 -> 'a
val bprintf : Buffer.t -> ('a, unit, unit, unit) format4 -> 'a
val eprintf : ('a, unit, unit, unit) format4 -> 'a
val printf : ('a, unit, unit, unit) format4 -> 'a
val ifprintf : 'a -> ('b, unit, unit, unit) format4 -> 'b
val ibprintf : 'a -> ('b, unit, unit, unit) format4 -> 'b
