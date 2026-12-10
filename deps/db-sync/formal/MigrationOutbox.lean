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

end Logseq.MigrationOutbox
