val ksprintf : (string -> 'r) -> ('a, unit, 'r, 'r) format4 -> 'a
val sprintf : ('a, unit, string, string) format4 -> 'a
val bprintf : Buffer.t -> ('a, unit, unit, unit) format4 -> 'a
val fprintf : out_channel -> ('a, unit, unit, unit) format4 -> 'a
val eprintf : ('a, unit, unit, unit) format4 -> 'a
val printf : ('a, unit, unit, unit) format4 -> 'a
val ifprintf : 'a -> ('b, unit, unit, unit) format4 -> 'b
val ibprintf : 'a -> ('b, unit, unit, unit) format4 -> 'b
