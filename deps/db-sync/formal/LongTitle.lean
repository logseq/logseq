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

#print axioms hydration_preserves_digest
#print axioms stale_download_cannot_replace_newer_title

end Logseq.LongTitle
