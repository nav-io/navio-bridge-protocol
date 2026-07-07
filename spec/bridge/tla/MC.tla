------------------------------- MODULE MC -------------------------------
(* Model-checking harness for NBP.tla. Constant instantiations for the    *)
(* configurations described in spec/bridge/VERIFICATION.md. Each .cfg     *)
(* picks the definitions it needs.                                        *)
EXTENDS NBP

MCGuardians == {"g1", "g2", "g3", "g4"}
MCWeight    == [g \in MCGuardians |-> 1]
MCHashes    == {"hA", "hB"}
MCHashes1   == {"hA"}   \* configs where checkpoint forks are out of scope
MCCanon     == [e \in 1..MaxEpoch |-> "hA"]
MCDeposits  == {"d1", "d2"}
MCReal      == {"d1"}
MCBurns     == {"b1"}
MCNoLazy    == {}
MCEmpty     == {}       \* strip a subsystem from a config entirely

\* MC_main / MC_live: 1/4 Byzantine (< 1/3 of weight rounded to quorum 3)
MCByz1      == {"g4"}

\* MC_fraud: honest-but-lazy majority signs a fake attestation; the fraud
\* window (one diligent watcher) must save the peg.
MCLazyFraud == {"g2", "g3"}

\* MC_byz3: 3/4 Byzantine — safety is gone by assumption, but violations
\* must remain accountable (Accountable) and honest guardians unslashable.
MCByz3      == {"g2", "g3", "g4"}

=============================================================================
