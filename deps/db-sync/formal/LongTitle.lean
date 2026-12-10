/- An unencrypted long-title object carries a digest of its plaintext.
   The journal stores the asset reference and the client may materialize
   the title asynchronously. Digest equality verifies the fetched body.
   The model does not assume that digests are collision-free.
-/
set_option autoImplicit false

namespace Logseq.LongTitle

structure Asset where
  id : Nat
  digest : Nat
  deriving DecidableEq

inductive Title where
  | inline (text : Nat)
  | placeholder (asset : Asset)
  | hydrated (asset : Asset) (text : Nat)
  deriving DecidableEq

def canonical : Title → Nat
  | .inline text => text
  | .placeholder asset | .hydrated asset _ => asset.digest

def hydrate (hash : Nat → Nat) (current : Title) (requested : Asset) (body : Nat) : Title :=
  if current = .placeholder requested ∧ hash body = requested.digest
  then .hydrated requested body
  else current

theorem hydration_preserves_digest (hash : Nat → Nat) (current : Title)
    (requested : Asset) (body : Nat) :
    canonical (hydrate hash current requested body) = canonical current := by
  unfold hydrate
  split
  · rename_i matched
    rw [matched.1]
    rfl
  · rfl

theorem stale_download_cannot_replace_newer_title
    (hash : Nat → Nat) (current : Title) (requested : Asset) (body : Nat)
    (changed : current ≠ .placeholder requested) :
    hydrate hash current requested body = current := by
  simp [hydrate, changed]

theorem valid_pending_asset_hydrates (hash : Nat → Nat) (asset : Asset) (body : Nat)
    (valid : hash body = asset.digest) :
    hydrate hash (.placeholder asset) asset body = .hydrated asset body := by
  simp [hydrate, valid]

theorem stale_download_counterexample_to_unconditional_write :
    let oldAsset : Asset := ⟨1, 18⟩
    let current := Title.inline 7
    Title.hydrated oldAsset 18 ≠ current ∧ hydrate id current oldAsset 18 = current := by
  decide

/- The local repository carries the encryption flag. The remote graph ID
   selects the key and the asset URL. These names can differ. -/
def titleKey (isEncrypted : String → Bool) (keyByGraph : String → Option Nat)
    (repo graphId : String) : Option Nat :=
  if isEncrypted repo then keyByGraph graphId else none

theorem graph_id_in_repo_slot_loses_key :
    let encrypted := fun name => name == "local-repo"
    let keys := fun name => if name == "remote-graph" then some 7 else none
    titleKey encrypted keys "remote-graph" "remote-graph" = none ∧
      titleKey encrypted keys "local-repo" "remote-graph" = some 7 := by decide

theorem encrypted_title_selects_remote_key
    (isEncrypted : String → Bool) (keyByGraph : String → Option Nat) (repo graphId : String)
    (encrypted : isEncrypted repo = true) :
    titleKey isEncrypted keyByGraph repo graphId = keyByGraph graphId := by
  simp [titleKey, encrypted]

theorem plaintext_title_ignores_remote_key
    (isEncrypted : String → Bool) (keyByGraph : String → Option Nat) (repo graphId : String)
    (plaintext : isEncrypted repo = false) :
    titleKey isEncrypted keyByGraph repo graphId = none := by
  simp [titleKey, plaintext]

/- A matching object marker causes the client to classify a long inline
   value as hydrated. The server classifies the same inline value as text. -/
def serverInlineInput (encrypted : Bool) (text : Nat) : Option (Nat ⊕ Nat) :=
  if encrypted then none else some (.inl text)

def clientInlineInput (encrypted : Bool) (text : Nat) (matchingObject : Option Asset) :
    Option (Nat ⊕ Nat) :=
  if encrypted then none else
    some (matchingObject.elim (.inl text) fun asset => .inr asset.digest)

theorem retained_matching_object_changes_the_plaintext_projection (text : Nat) (asset : Asset) :
    clientInlineInput false text (some asset) ≠ serverInlineInput false text := by
  simp [clientInlineInput, serverInlineInput]

theorem inline_replacement_and_replay_use_the_same_checksum_input
    (encrypted : Bool) (text : Nat) :
    clientInlineInput encrypted text none = serverInlineInput encrypted text := by
  cases encrypted <;> rfl

#print axioms hydration_preserves_digest
#print axioms stale_download_cannot_replace_newer_title

end Logseq.LongTitle
