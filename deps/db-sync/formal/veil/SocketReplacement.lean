import Veil

/- Check with Veil v4.35.0. Copy this file to the root of a built Veil
   checkout and run `lake env lean SocketReplacement.lean` there.

   The two generations represent an open graph and its replacement. A
   reply keeps the identity of the socket that queued it while another
   reply awaits an asset. A handshake may also span the replacement. -/
veil module SocketReplacement

immutable individual retireSocket : Bool
immutable individual checkQueuedReply : Bool
immutable individual checkHandshake : Bool

individual graph : Bool
individual socketGraph : Bool
individual socketLive : Bool
individual queued : Bool
individual queuedGraph : Bool
individual connecting : Bool
individual connectingGraph : Bool
individual foreignWrite : Bool

after_init {
  graph := false
  socketGraph := false
  socketLive := true
  queued := false
  queuedGraph := false
  connecting := false
  connectingGraph := false
  foreignWrite := false
}

action queueReply {
  require socketLive && !queued
  queued := true
  queuedGraph := socketGraph
}

action replaceGraph {
  require !graph
  graph := true
  if retireSocket then {
    socketLive := false
  }
}

action beginHandshake {
  require !connecting && !socketLive
  connecting := true
  connectingGraph := graph
}

action closeSocket {
  require socketLive
  socketLive := false
}

action finishHandshake {
  require connecting
  let accept := !checkHandshake || connectingGraph == graph
  socketLive := socketLive || accept
  socketGraph := if accept then connectingGraph else socketGraph
  connecting := false
}

action deliverReply {
  require queued
  if !checkQueuedReply || (socketLive && queuedGraph == socketGraph) then {
    foreignWrite := foreignWrite || queuedGraph != graph
  }
  queued := false
}

safety [only_current_graph_receives] !foreignWrite

#gen_spec

-- The historical implementation lets the old socket outlive graph replacement.
set_option veil.violationIsError false in
#model_check interpreted {} { retireSocket := false, checkQueuedReply := false, checkHandshake := false }
  (sequential := true)

-- Closing the socket alone leaves replies that entered its receive queue.
set_option veil.violationIsError false in
#model_check interpreted {} { retireSocket := true, checkQueuedReply := false, checkHandshake := true }
  (sequential := true)

-- A retired handshake can also install a socket if its result is accepted late.
set_option veil.violationIsError false in
#model_check interpreted {} { retireSocket := true, checkQueuedReply := true, checkHandshake := false }
  (sequential := true)

#model_check interpreted {} { retireSocket := true, checkQueuedReply := true, checkHandshake := true }
  (sequential := true)

end SocketReplacement
