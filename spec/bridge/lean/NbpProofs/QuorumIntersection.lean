/-
Theorem L1 — Accountable finality via quorum intersection.

Guardians are indices `0..n-1` with transparent bond weights `w`. A
"quorum" is any set of guardians whose total weight is ≥ q (the design
sets q = ⌈2/3·W⌉). We prove, with no cryptographic assumptions:

  * `quorum_intersection`: any two quorums overlap in weight
    ≥ 2q − W (stated additively over ℕ as  overlap + W ≥ 2q  to avoid
    truncated subtraction);
  * `accountable_safety`: if two conflicting checkpoints for the same
    epoch each gathered a quorum of signatures, then guardians of total
    weight ≥ 2q − W each signed BOTH — i.e. each holds self-verifying
    S1 slashing evidence (two signatures, same epoch, different hashes).

With q = ⌈2/3·W⌉ this pins ≥ ⅓·W of slashable bond, which is design
goal G4 (docs/bridge/DESIGN.md §5.3, §13).

Self-contained: Lean 4 core only, no Mathlib.
-/

namespace Nbp

/-- Weighted size of a guardian set (given as a Boolean membership
predicate over indices `< n`). -/
def wsum (n : Nat) (w : Nat → Nat) (s : Nat → Bool) : Nat :=
  ((List.range n).map (fun i => if s i then w i else 0)).sum

/-- Total registered bond weight. -/
def total (n : Nat) (w : Nat → Nat) : Nat :=
  wsum n w (fun _ => true)

theorem sum_map_add {α} (l : List α) (f g : α → Nat) :
    (l.map (fun x => f x + g x)).sum = (l.map f).sum + (l.map g).sum := by
  induction l with
  | nil => simp
  | cons a l ih =>
    simp only [List.map_cons, List.sum_cons, ih]
    omega

theorem sum_map_le {α} (l : List α) (f g : α → Nat)
    (h : ∀ x ∈ l, f x ≤ g x) :
    (l.map f).sum ≤ (l.map g).sum := by
  induction l with
  | nil => simp
  | cons a l ih =>
    simp only [List.map_cons, List.sum_cons]
    have h1 := h a (List.mem_cons_self a l)
    have h2 := ih (fun x hx => h x (List.mem_cons_of_mem a hx))
    omega

theorem map_congr {α β} (l : List α) (f g : α → β)
    (h : ∀ x ∈ l, f x = g x) : l.map f = l.map g := by
  induction l with
  | nil => rfl
  | cons a l ih =>
    simp only [List.map_cons]
    rw [h a (List.mem_cons_self a l),
        ih (fun x hx => h x (List.mem_cons_of_mem a hx))]

/-- Weighted inclusion–exclusion: |A∪B| + |A∩B| = |A| + |B|. -/
theorem wsum_union_inter (n : Nat) (w : Nat → Nat) (A B : Nat → Bool) :
    wsum n w (fun i => A i || B i) + wsum n w (fun i => A i && B i)
      = wsum n w A + wsum n w B := by
  unfold wsum
  rw [← sum_map_add, ← sum_map_add]
  congr 1
  apply map_congr
  intro i _
  cases hA : A i <;> cases hB : B i <;> simp [hA, hB]

/-- Every set weighs at most the total. -/
theorem wsum_le_total (n : Nat) (w : Nat → Nat) (s : Nat → Bool) :
    wsum n w s ≤ total n w := by
  unfold total wsum
  apply sum_map_le
  intro i _
  cases h : s i <;> simp [h]

/-- Monotonicity: a subset weighs no more than its superset. -/
theorem wsum_mono (n : Nat) (w : Nat → Nat) (s t : Nat → Bool)
    (h : ∀ i, s i = true → t i = true) :
    wsum n w s ≤ wsum n w t := by
  unfold wsum
  apply sum_map_le
  intro i _
  cases hs : s i
  · simp
  · simp [h i hs]

/-- **L1a.** Two quorums intersect in weight ≥ 2q − W
(stated as overlap + W ≥ 2q over ℕ). -/
theorem quorum_intersection (n : Nat) (w : Nat → Nat) (A B : Nat → Bool)
    (q : Nat) (hA : wsum n w A ≥ q) (hB : wsum n w B ≥ q) :
    wsum n w (fun i => A i && B i) + total n w ≥ 2 * q := by
  have hui := wsum_union_inter n w A B
  have hle := wsum_le_total n w (fun i => A i || B i)
  omega

/-- S1 slashing evidence: guardian `g` signed two different checkpoint
hashes for the same epoch. `sig g h` = "a valid signature by g on hash h
(for the fixed epoch under consideration) exists". -/
def SlashableS1 {Hash : Type} (sig : Nat → Hash → Bool) (g : Nat) : Prop :=
  ∃ h₁ h₂, h₁ ≠ h₂ ∧ sig g h₁ = true ∧ sig g h₂ = true

/-- **L1.** Conflicting finalized checkpoints (two quorums on different
hashes, same epoch) pin ≥ 2q − W of bond weight all of whose members
hold self-verifying S1 slashing evidence. -/
theorem accountable_safety (n : Nat) (w : Nat → Nat) {Hash : Type}
    (sig : Nat → Hash → Bool) (q : Nat) (h₁ h₂ : Hash) (hne : h₁ ≠ h₂)
    (hq1 : wsum n w (fun g => sig g h₁) ≥ q)
    (hq2 : wsum n w (fun g => sig g h₂) ≥ q) :
    wsum n w (fun g => sig g h₁ && sig g h₂) + total n w ≥ 2 * q
    ∧ ∀ g, (sig g h₁ && sig g h₂) = true → SlashableS1 sig g := by
  refine ⟨quorum_intersection n w _ _ q hq1 hq2, ?_⟩
  intro g hg
  have hp := (Bool.and_eq_true (sig g h₁) (sig g h₂)).mp hg
  exact ⟨h₁, h₂, hne, hp.1, hp.2⟩

/-- Specialization: with a ⅔ quorum (3q ≥ 2W), the slashable overlap is
at least W − q ≥ ⅓·W... stated exactly: overlap ≥ 2q − W. -/
theorem accountable_weight_lower_bound (n : Nat) (w : Nat → Nat)
    {Hash : Type} (sig : Nat → Hash → Bool) (q : Nat) (h₁ h₂ : Hash)
    (_hne : h₁ ≠ h₂)
    (hq1 : wsum n w (fun g => sig g h₁) ≥ q)
    (hq2 : wsum n w (fun g => sig g h₂) ≥ q) :
    wsum n w (fun g => sig g h₁ && sig g h₂) ≥ 2 * q - total n w := by
  have h := quorum_intersection n w (fun g => sig g h₁)
              (fun g => sig g h₂) q hq1 hq2
  -- beta-reduce the intersection predicate so omega sees matching atoms
  have hb : (fun i => (fun g => sig g h₁) i && (fun g => sig g h₂) i)
      = (fun g => sig g h₁ && sig g h₂) := rfl
  rw [hb] at h
  omega

end Nbp
