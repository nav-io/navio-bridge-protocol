/-
Theorem L2 — Peg conservation (design goal G1).

Abstract accounting state machine of the peg, in unit amounts (weights
generalize; every event moves one unit). The transition preconditions
encode exactly the guarantees established by the layers below:

  * `mint` requires `matured < realDeposits` — "every matured mint is
    backed by a distinct real deposit". This is the conclusion of the
    protocol layer: attestation quorum soundness for < ⅓ corrupt bond,
    or the fraud window with ≥ 1 diligent watcher for < ⅔ (model-checked
    in spec/bridge/tla, configs MC_main and MC_fraud), together with the
    consensus-enforced one-mint-per-depositId rule (DESIGN.md §7.3-4).
  * `burn` requires live circulating supply (consensus balance rule,
    §8.1).
  * `withdraw` requires `withdrawn < burned` — every withdrawal is
    backed by a distinct finalized burn (light-client soundness §5.4 +
    the vault's spent-event set, §8.3).

Given those, we prove the inductive invariant and the solvency theorem:
the vault (realDeposits − withdrawn) always covers circulating wrapped
supply (matured − burned). Machine-checked, core Lean 4 only.
-/

namespace Nbp

structure PegState where
  realDeposits : Nat  -- ERC20 units locked in the vault (cumulative)
  matured      : Nat  -- matured mints on Navio (cumulative)
  burned       : Nat  -- burns on Navio (cumulative)
  withdrawn    : Nat  -- withdrawals paid out by the vault (cumulative)
deriving Repr, DecidableEq

inductive Step : PegState → PegState → Prop
  | deposit (s : PegState) :
      Step s { s with realDeposits := s.realDeposits + 1 }
  | mint (s : PegState) (backed : s.matured < s.realDeposits) :
      Step s { s with matured := s.matured + 1 }
  | burn (s : PegState) (supply : s.burned < s.matured) :
      Step s { s with burned := s.burned + 1 }
  | withdraw (s : PegState) (finalizedBurn : s.withdrawn < s.burned) :
      Step s { s with withdrawn := s.withdrawn + 1 }

inductive Reachable : PegState → Prop
  | init : Reachable ⟨0, 0, 0, 0⟩
  | step {s t : PegState} : Reachable s → Step s t → Reachable t

/-- The inductive invariant: the four cumulative counters are ordered. -/
def Inv (s : PegState) : Prop :=
  s.matured ≤ s.realDeposits ∧ s.burned ≤ s.matured
    ∧ s.withdrawn ≤ s.burned

theorem inv_init : Inv ⟨0, 0, 0, 0⟩ := by
  simp [Inv]

theorem inv_step {s t : PegState} (hInv : Inv s) (hStep : Step s t) :
    Inv t := by
  cases hStep <;> simp_all [Inv] <;> omega

theorem inv_reachable {s : PegState} (h : Reachable s) : Inv s := by
  induction h with
  | init => exact inv_init
  | step _ hs ih => exact inv_step ih hs

/-- **L2 (G1, PegSolvency).** In every reachable state the vault covers
the circulating wrapped supply. -/
theorem peg_solvency {s : PegState} (h : Reachable s) :
    s.realDeposits - s.withdrawn ≥ s.matured - s.burned := by
  have hInv := inv_reachable h
  unfold Inv at hInv
  omega

/-- Corollary: the vault can never be overdrawn. -/
theorem vault_nonneg {s : PegState} (h : Reachable s) :
    s.withdrawn ≤ s.realDeposits := by
  have hInv := inv_reachable h
  unfold Inv at hInv
  omega

end Nbp
