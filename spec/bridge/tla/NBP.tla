------------------------------- MODULE NBP -------------------------------
(***************************************************************************)
(* Navio Bridge Protocol (NBP) — protocol state machine.                  *)
(*                                                                         *)
(* Models the joint system: Navio guardian committee (checkpoint          *)
(* signing), the Ethereum light client (monotone checkpoint acceptance),  *)
(* peg-in (deposit -> attestation quorum -> mint -> fraud window ->       *)
(* maturity) and peg-out (burn -> checkpointed root -> withdrawal).       *)
(*                                                                         *)
(* Guardian behaviors:                                                     *)
(*   Diligent  — follow the protocol and verify everything they sign.     *)
(*   Lazy      — honest for consensus messages (sign only the canonical   *)
(*               checkpoint) but attest deposits WITHOUT verifying them   *)
(*               (compromised hot key / buggy watcher). They do verify    *)
(*               when voting on an explicit challenge.                    *)
(*   Byz       — arbitrary: sign anything, attest anything, vote          *)
(*               anything, challenge frivolously.                         *)
(*                                                                         *)
(* Abstractions (documented in spec/bridge/VERIFICATION.md):              *)
(*   - one token, unit amounts (weights generalize amounts);              *)
(*   - one committee period (rotation is orthogonal to the invariants);   *)
(*   - cumulative peg-out root (withdraw against any finalized epoch      *)
(*     >= the burn's epoch);                                              *)
(*   - the fraud-window duration is modeled synchronously: a mint         *)
(*     matures only after every diligent guardian inspected it            *)
(*     (window "long enough for honest watchers");                        *)
(*   - challenge timeout (fail-safe revoke) is in Spec but excluded      *)
(*     from LiveSpec, where resolution is driven by fair voting.          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Guardians,      \* committee members, e.g. {"g1","g2","g3","g4"}
  Byz,            \* Byzantine subset of Guardians
  Lazy,           \* honest-but-lazy subset of Guardians \ Byz
  Weight,         \* [Guardians -> Nat] transparent bond weight
  QuorumWeight,   \* quorum threshold (ceil(2/3 * total) in the design)
  MaxEpoch,       \* number of epochs modeled
  Hashes,         \* abstract epoch-boundary block hashes
  Canon,          \* [1..MaxEpoch -> Hashes] canonical hash per epoch
  Deposits,       \* deposit ids
  RealDeposits,   \* subset of Deposits that actually exist on Ethereum
  Burns           \* burn ids

ASSUME Byz \subseteq Guardians
ASSUME Lazy \subseteq (Guardians \ Byz)
ASSUME RealDeposits \subseteq Deposits

Honest   == Guardians \ Byz
Diligent == Honest \ Lazy

RECURSIVE SumW(_)
SumW(S) == IF S = {} THEN 0
           ELSE LET g == CHOOSE x \in S : TRUE
                IN  Weight[g] + SumW(S \ {g})

TotalW == SumW(Guardians)

VARIABLES
  epoch,       \* current Navio epoch
  ckptSigs,    \* [Guardians -> [1..MaxEpoch -> SUBSET Hashes]] ckpt sigs
  lcFin,       \* [1..MaxEpoch -> Hashes \cup {"none"}] light client state
  attSigs,     \* [Deposits -> SUBSET Guardians] deposit attestation sigs
  mint,        \* [Deposits -> mint status]
  inspected,   \* [Deposits -> SUBSET Guardians] fraud-window inspections
  challenged,  \* [Deposits -> SUBSET Guardians] who has challenged (once each)
  votes,       \* [Deposits -> [Guardians -> "none"/"uphold"/"reject"]]
  burnSt,      \* [Burns -> "none"/"onchain"/"withdrawn"]
  burnEp       \* [Burns -> 0..MaxEpoch] epoch the burn landed in

vars == <<epoch, ckptSigs, lcFin, attSigs, mint, inspected, challenged,
          votes, burnSt, burnEp>>

MintStatuses == {"none", "pending", "challenged", "revoked", "matured"}

TypeOK ==
  /\ epoch \in 1..MaxEpoch
  /\ ckptSigs \in [Guardians -> [1..MaxEpoch -> SUBSET Hashes]]
  /\ lcFin \in [1..MaxEpoch -> Hashes \cup {"none"}]
  /\ attSigs \in [Deposits -> SUBSET Guardians]
  /\ mint \in [Deposits -> MintStatuses]
  /\ inspected \in [Deposits -> SUBSET Guardians]
  /\ challenged \in [Deposits -> SUBSET Guardians]
  /\ votes \in [Deposits -> [Guardians -> {"none", "uphold", "reject"}]]
  /\ burnSt \in [Burns -> {"none", "onchain", "withdrawn"}]
  /\ burnEp \in [Burns -> 0..MaxEpoch]

(***************************************************************************)
(* Derived accounting (unit amounts).                                      *)
(***************************************************************************)
Matured     == {d \in Deposits : mint[d] = "matured"}
BurnedAll   == {b \in Burns : burnSt[b] # "none"}
Withdrawn   == {b \in Burns : burnSt[b] = "withdrawn"}
Circulating == Cardinality(Matured) - Cardinality(BurnedAll)
Vault       == Cardinality(RealDeposits) - Cardinality(Withdrawn)

QuorumFor(e, h) == SumW({g \in Guardians : h \in ckptSigs[g][e]}) >= QuorumWeight

HonestVote(d) == IF d \in RealDeposits THEN "reject" ELSE "uphold"

(***************************************************************************)
(* Actions.                                                                *)
(***************************************************************************)
Init ==
  /\ epoch = 1
  /\ ckptSigs = [g \in Guardians |-> [e \in 1..MaxEpoch |-> {}]]
  /\ lcFin = [e \in 1..MaxEpoch |-> "none"]
  /\ attSigs = [d \in Deposits |-> {}]
  /\ mint = [d \in Deposits |-> "none"]
  /\ inspected = [d \in Deposits |-> {}]
  /\ challenged = [d \in Deposits |-> {}]
  /\ votes = [d \in Deposits |-> [g \in Guardians |-> "none"]]
  /\ burnSt = [b \in Burns |-> "none"]
  /\ burnEp = [b \in Burns |-> 0]

AdvanceEpoch ==
  /\ epoch < MaxEpoch
  /\ epoch' = epoch + 1
  /\ UNCHANGED <<ckptSigs, lcFin, attSigs, mint, inspected, challenged,
                 votes, burnSt, burnEp>>

\* Honest (diligent or lazy) guardians sign only the canonical boundary
\* block, at most once per epoch.
SignCkptHonest(g, e) ==
  /\ g \in Honest
  /\ e <= epoch
  /\ ckptSigs[g][e] = {}
  /\ ckptSigs' = [ckptSigs EXCEPT ![g][e] = {Canon[e]}]
  /\ UNCHANGED <<epoch, lcFin, attSigs, mint, inspected, challenged,
                 votes, burnSt, burnEp>>

\* Byzantine guardians sign anything, any number of times.
SignCkptByz(g, e, h) ==
  /\ g \in Byz
  /\ e <= epoch
  /\ h \notin ckptSigs[g][e]
  /\ ckptSigs' = [ckptSigs EXCEPT ![g][e] = @ \cup {h}]
  /\ UNCHANGED <<epoch, lcFin, attSigs, mint, inspected, challenged,
                 votes, burnSt, burnEp>>

\* Ethereum light client accepts any quorum-signed checkpoint (it cannot
\* tell canonical from not — that is exactly what the invariant checks).
LCAccept(e, h) ==
  /\ lcFin[e] = "none"
  /\ QuorumFor(e, h)
  /\ lcFin' = [lcFin EXCEPT ![e] = h]
  /\ UNCHANGED <<epoch, ckptSigs, attSigs, mint, inspected, challenged,
                 votes, burnSt, burnEp>>

\* Deposit attestations: diligent guardians attest only real deposits;
\* lazy and Byzantine guardians attest anything.
Attest(g, d) ==
  /\ g \notin attSigs[d]
  /\ (g \in Diligent) => (d \in RealDeposits)
  /\ attSigs' = [attSigs EXCEPT ![d] = @ \cup {g}]
  /\ UNCHANGED <<epoch, ckptSigs, lcFin, mint, inspected, challenged,
                 votes, burnSt, burnEp>>

\* Consensus admits the mint once the attestation quorum is met; outputs
\* start the fraud window ("pending").
MintClaim(d) ==
  /\ mint[d] = "none"
  /\ SumW(attSigs[d]) >= QuorumWeight
  /\ mint' = [mint EXCEPT ![d] = "pending"]
  /\ UNCHANGED <<epoch, ckptSigs, lcFin, attSigs, inspected, challenged,
                 votes, burnSt, burnEp>>

\* A diligent guardian checks a pending mint against its Ethereum node.
\* Real deposit: recorded as inspected. Fake deposit: it challenges.
InspectReal(g, d) ==
  /\ g \in Diligent
  /\ mint[d] = "pending"
  /\ d \in RealDeposits
  /\ g \notin inspected[d]
  /\ inspected' = [inspected EXCEPT ![d] = @ \cup {g}]
  /\ UNCHANGED <<epoch, ckptSigs, lcFin, attSigs, mint, challenged,
                 votes, burnSt, burnEp>>

ChallengeFake(g, d) ==
  /\ g \in Diligent
  /\ mint[d] = "pending"
  /\ d \notin RealDeposits
  /\ g \notin challenged[d]
  /\ mint' = [mint EXCEPT ![d] = "challenged"]
  /\ inspected' = [inspected EXCEPT ![d] = @ \cup {g}]
  /\ challenged' = [challenged EXCEPT ![d] = @ \cup {g}]
  /\ UNCHANGED <<epoch, ckptSigs, lcFin, attSigs, votes, burnSt, burnEp>>

\* Byzantine guardians may challenge anything (frivolous challenges cost a
\* bond in the design; modeled as one challenge per guardian per deposit).
ChallengeByz(g, d) ==
  /\ g \in Byz
  /\ mint[d] = "pending"
  /\ g \notin challenged[d]
  /\ mint' = [mint EXCEPT ![d] = "challenged"]
  /\ challenged' = [challenged EXCEPT ![d] = @ \cup {g}]
  /\ UNCHANGED <<epoch, ckptSigs, lcFin, attSigs, inspected, votes,
                 burnSt, burnEp>>

\* Resolution votes: honest guardians (incl. lazy — a challenge forces a
\* real check) vote the truth; Byzantine vote arbitrarily.
Vote(g, d) ==
  /\ mint[d] = "challenged"
  /\ votes[d][g] = "none"
  /\ \E v \in {"uphold", "reject"}:
       /\ (g \in Honest) => (v = HonestVote(d))
       /\ votes' = [votes EXCEPT ![d][g] = v]
  /\ UNCHANGED <<epoch, ckptSigs, lcFin, attSigs, mint, inspected,
                 challenged, burnSt, burnEp>>

ResolveUphold(d) ==
  /\ mint[d] = "challenged"
  /\ SumW({g \in Guardians : votes[d][g] = "uphold"}) >= QuorumWeight
  /\ mint' = [mint EXCEPT ![d] = "revoked"]
  /\ UNCHANGED <<epoch, ckptSigs, lcFin, attSigs, inspected, challenged,
                 votes, burnSt, burnEp>>

ResolveReject(d) ==
  /\ mint[d] = "challenged"
  /\ SumW({g \in Guardians : votes[d][g] = "reject"}) >= QuorumWeight
  /\ mint' = [mint EXCEPT ![d] = "pending"]
  /\ UNCHANGED <<epoch, ckptSigs, lcFin, attSigs, inspected, challenged,
                 votes, burnSt, burnEp>>

\* Fail-safe: an unresolved challenge revokes the mint (R_max elapsed).
Timeout(d) ==
  /\ mint[d] = "challenged"
  /\ mint' = [mint EXCEPT ![d] = "revoked"]
  /\ UNCHANGED <<epoch, ckptSigs, lcFin, attSigs, inspected, challenged,
                 votes, burnSt, burnEp>>

\* The fraud window closes only after every diligent watcher had its look
\* (synchrony assumption W >= watcher reaction time).
Mature(d) ==
  /\ mint[d] = "pending"
  /\ Diligent \subseteq inspected[d]
  /\ mint' = [mint EXCEPT ![d] = "matured"]
  /\ UNCHANGED <<epoch, ckptSigs, lcFin, attSigs, inspected, challenged,
                 votes, burnSt, burnEp>>

Burn(b) ==
  /\ burnSt[b] = "none"
  /\ Circulating >= 1
  /\ burnSt' = [burnSt EXCEPT ![b] = "onchain"]
  /\ burnEp' = [burnEp EXCEPT ![b] = epoch]
  /\ UNCHANGED <<epoch, ckptSigs, lcFin, attSigs, mint, inspected,
                 challenged, votes>>

\* Withdrawal pays out iff the burn is covered by a light-client-finalized
\* canonical checkpoint (Merkle proof against PegOutRoot).
Withdraw(b) ==
  /\ burnSt[b] = "onchain"
  /\ \E e \in 1..MaxEpoch : e >= burnEp[b] /\ lcFin[e] = Canon[e]
  /\ burnSt' = [burnSt EXCEPT ![b] = "withdrawn"]
  /\ UNCHANGED <<epoch, ckptSigs, lcFin, attSigs, mint, inspected,
                 challenged, votes, burnEp>>

CoreNext ==
  \/ AdvanceEpoch
  \/ \E g \in Honest, e \in 1..MaxEpoch : SignCkptHonest(g, e)
  \/ \E g \in Byz, e \in 1..MaxEpoch, h \in Hashes : SignCkptByz(g, e, h)
  \/ \E e \in 1..MaxEpoch, h \in Hashes : LCAccept(e, h)
  \/ \E g \in Guardians, d \in Deposits : Attest(g, d)
  \/ \E d \in Deposits : MintClaim(d)
  \/ \E g \in Guardians, d \in Deposits : InspectReal(g, d)
  \/ \E g \in Guardians, d \in Deposits : ChallengeFake(g, d)
  \/ \E g \in Guardians, d \in Deposits : ChallengeByz(g, d)
  \/ \E g \in Guardians, d \in Deposits : Vote(g, d)
  \/ \E d \in Deposits : ResolveUphold(d)
  \/ \E d \in Deposits : ResolveReject(d)
  \/ \E d \in Deposits : Mature(d)
  \/ \E b \in Burns : Burn(b)
  \/ \E b \in Burns : Withdraw(b)

Next == CoreNext \/ \E d \in Deposits : Timeout(d)

Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* Liveness spec: no fail-safe timeout (resolution is driven by fair      *)
(* honest voting), weak fairness on all honest progress actions.          *)
(***************************************************************************)
Fairness ==
  /\ WF_vars(AdvanceEpoch)
  /\ \A g \in Honest : \A e \in 1..MaxEpoch : WF_vars(SignCkptHonest(g, e))
  /\ \A e \in 1..MaxEpoch : WF_vars(LCAccept(e, Canon[e]))
  /\ \A g \in Honest : \A d \in Deposits : WF_vars(Attest(g, d))
  /\ \A d \in Deposits : WF_vars(MintClaim(d))
  /\ \A g \in Guardians : \A d \in Deposits : WF_vars(InspectReal(g, d))
  /\ \A g \in Honest : \A d \in Deposits : WF_vars(Vote(g, d))
  /\ \A d \in Deposits : WF_vars(ResolveUphold(d))
  /\ \A d \in Deposits : WF_vars(ResolveReject(d))
  /\ \A d \in Deposits : WF_vars(Mature(d))
  /\ \A b \in Burns : WF_vars(Burn(b))
  /\ \A b \in Burns : WF_vars(Withdraw(b))

LiveSpec == Init /\ [][CoreNext]_vars /\ Fairness

(***************************************************************************)
(* Invariants (safety).                                                    *)
(***************************************************************************)

\* G1: the vault always covers circulating wrapped supply.
PegSolvency == Vault >= Circulating

CirculatingNonNeg == Circulating >= 0

\* The Ethereum light client only ever finalizes canonical checkpoints
\* (holds whenever conflicting quorums are impossible, i.e. Byz < 1/3).
LCSafety == \A e \in 1..MaxEpoch : lcFin[e] \in {"none", Canon[e]}

\* Honest guardians never produce slashable checkpoint evidence (S1).
NoHonestSlashable ==
  \A g \in Honest : \A e \in 1..MaxEpoch : Cardinality(ckptSigs[g][e]) <= 1

\* Accountable safety: conflicting quorums pin >= 2q - W of double-signing
\* (slashable) weight. Holds for ALL Byz sizes — this is Lean theorem L1.
Accountable ==
  \A e \in 1..MaxEpoch : \A h1, h2 \in Hashes :
    (h1 # h2 /\ QuorumFor(e, h1) /\ QuorumFor(e, h2)) =>
      SumW({g \in Guardians : {h1, h2} \subseteq ckptSigs[g][e]})
        >= 2 * QuorumWeight - TotalW

(***************************************************************************)
(* Liveness properties (checked against LiveSpec).                        *)
(***************************************************************************)
RealMinted == \A d \in RealDeposits : <>(mint[d] = "matured")

BurnWithdrawn ==
  \A b \in Burns : (burnSt[b] = "onchain") ~> (burnSt[b] = "withdrawn")

=============================================================================
