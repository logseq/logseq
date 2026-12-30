(* ex-info equivalent: message + structured data map that survives
   the transit round-trip, so callers can match on ex-data keys like
   :type/:code/:repo the way cljs callers do. *)
exception Exn_info of string * (Wire.t * Wire.t) list
