namespace Logseq.WebRtcAdmission

/- The Node adapter validates a graph during WebSocket upgrade. The
   shared message handler must also know the graph when processing hello. -/
structure SocketContext where
  graphId : Option Nat
  attachmentGraphId : Option Nat
  deriving DecidableEq

def upgrade (retainGraphId : Bool) (graphId : Nat) : SocketContext :=
  ⟨if retainGraphId then some graphId else none, none⟩

inductive HelloResult where
  | reply (graphId : Nat)
  | close
  deriving DecidableEq

def handleHello (ready : Nat → Bool) (context : SocketContext) : HelloResult :=
  match context.graphId.or context.attachmentGraphId with
  | some graphId => if ready graphId then .reply graphId else .close
  | none => .close

theorem missingGraphIdClosesAReadySocket (ready : Nat → Bool) (graphId : Nat) :
    handleHello ready (upgrade false graphId) = .close := rfl

theorem readySocketAnswersForItsOwnGraph (ready : Nat → Bool) (graphId : Nat)
    (h : ready graphId = true) :
    handleHello ready (upgrade true graphId) = .reply graphId := by
  simp [handleHello, upgrade, h]

theorem lostReadinessStillClosesTheSocket (ready : Nat → Bool) (graphId : Nat)
    (h : ready graphId = false) :
    handleHello ready (upgrade true graphId) = .close := by
  simp [handleHello, upgrade, h]

end Logseq.WebRtcAdmission
