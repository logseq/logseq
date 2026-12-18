namespace Logseq.MigrationOutbox

/- The display database is reconstructed on open. A migration updates
   the schema version and repairs built-in data. Its two reports share
   the client-ops SQLite database. -/
structure Outbox where
  versionQueued : Bool
  repairQueued : Bool
  deriving DecidableEq

def empty : Outbox := ⟨false, false⟩
def complete : Outbox := ⟨true, true⟩

inductive WriteBoundary where
  | beforeWrite
  | betweenReports
  | afterCommit
  deriving DecidableEq

def interruptedWrite (atomic : Bool) : WriteBoundary → Outbox
  | .beforeWrite => empty
  | .betweenReports => if atomic then empty else ⟨true, false⟩
  | .afterCommit => complete

/- Replaying the version report makes the display report the current
   schema, so the migration is skipped on the next open. -/
def reopen (outbox : Outbox) : Outbox :=
  if outbox.versionQueued then outbox else complete

theorem interruptedSeparateWritesSkipRepair :
    reopen (interruptedWrite false .betweenReports) = ⟨true, false⟩ := by
  decide

theorem atomicWriteLeavesNoPartialMigration (boundary : WriteBoundary) :
    interruptedWrite true boundary = empty ∨ interruptedWrite true boundary = complete := by
  cases boundary <;> decide

theorem atomicWriteRecoversBothReports (boundary : WriteBoundary) :
    reopen (interruptedWrite true boundary) = complete := by
  cases boundary <;> decide

/- Three clients share a journal. Each receiver can see the version
   either before the repair or in the same pull as the repair. -/
namespace SharedJournal

structure Replica where
  cursor : Nat
  versionInstalled : Bool
  repairInstalled : Bool
  repairPending : Bool
  deriving DecidableEq

def old : Replica := ⟨1, false, false, false⟩
def origin : Replica := { old with repairPending := true }

def pullVersion (replica : Replica) : Replica :=
  { replica with cursor := 2, versionInstalled := true }

def pullRepair (replica : Replica) : Replica :=
  { replica with cursor := 3, repairInstalled := true, repairPending := false }

def reopen (replica : Replica) : Replica :=
  if replica.versionInstalled then replica else { replica with repairPending := true }

def pullComplete (replica : Replica) : Replica := pullRepair (pullVersion replica)

theorem versionReceiptDoesNotRetireRepair :
    (reopen (pullVersion origin)).repairPending = true := by decide

theorem receiverWaitsForTheRepair :
    (reopen (pullVersion old)).repairInstalled = false ∧
    (reopen (pullVersion old)).repairPending = false := by decide

theorem fullPullAndRestartedPrefixConverge :
    pullRepair (reopen (pullVersion origin)) = pullComplete old ∧
    pullRepair (reopen (pullVersion old)) = pullComplete old ∧
    pullComplete old = ⟨3, true, true, false⟩ := by decide

end SharedJournal

end Logseq.MigrationOutbox
