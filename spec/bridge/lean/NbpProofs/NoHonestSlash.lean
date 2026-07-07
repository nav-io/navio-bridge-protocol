/-
Theorem L3 — No honest guardian is slashable.

The objective slashing conditions (S1 checkpoint equivocation, S5
resolution-vote equivocation; DESIGN.md §9) are all of the shape "two
valid signatures by the same key on DIFFERENT payloads in the same
signing context (epoch / challenge id)".

An honest guardian's signing discipline is a *function* from context to
at-most-one payload (`Option`): it signs the canonical checkpoint of an
epoch at most once, and votes on a challenge at most once. We prove that
any such log can never contain equivocation evidence — so, assuming
signature unforgeability (axiomatized at the crypto layer, DESIGN.md
§13), no honest guardian can ever be slashed under S1/S5.

(S2 — wrong checkpoint roots — is excluded for honest guardians by
construction: they sign roots recomputed from their own node's canonical
chain, and root correctness is consensus-checked; see §5.2.)
-/

namespace Nbp

/-- Equivocation evidence against a signing log: two different payloads
recorded for the same context. -/
def Equivocation {Ctx Payload : Type}
    (log : Ctx → Option Payload) : Prop :=
  ∃ (c : Ctx) (p₁ p₂ : Payload),
    p₁ ≠ p₂ ∧ log c = some p₁ ∧ log c = some p₂

/-- **L3.** A single-valued signing log (what honest guardians keep, for
checkpoints per epoch and votes per challenge) admits no equivocation
evidence. -/
theorem no_honest_slash {Ctx Payload : Type}
    (log : Ctx → Option Payload) : ¬ Equivocation log := by
  rintro ⟨c, p₁, p₂, hne, h₁, h₂⟩
  rw [h₁] at h₂
  exact hne (Option.some.inj h₂)

end Nbp
